use std::collections::{BTreeSet, HashMap, HashSet};
use std::ffi::c_void;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::ptr::{null, null_mut};
use std::sync::Mutex;

use windows_sys::Win32::Foundation::{ERROR_BUFFER_OVERFLOW, ERROR_SUCCESS, HANDLE};
use windows_sys::Win32::NetworkManagement::IpHelper::{
    FreeMibTable, GetAdaptersAddresses, GetIpForwardTable2, GetIpInterfaceTable,
    GetUnicastIpAddressTable, NotifyIpInterfaceChange, NotifyRouteChange2,
    NotifyUnicastIpAddressChange, GAA_FLAG_SKIP_ANYCAST, GAA_FLAG_SKIP_DNS_SERVER,
    GAA_FLAG_SKIP_FRIENDLY_NAME, GAA_FLAG_SKIP_MULTICAST, GAA_FLAG_SKIP_UNICAST,
    IP_ADAPTER_ADDRESSES_LH, MIB_IPFORWARD_ROW2, MIB_IPFORWARD_TABLE2, MIB_IPINTERFACE_ROW,
    MIB_IPINTERFACE_TABLE, MIB_NOTIFICATION_TYPE, MIB_UNICASTIPADDRESS_ROW,
    MIB_UNICASTIPADDRESS_TABLE,
};
use windows_sys::Win32::NetworkManagement::Ndis::IfOperStatusUp;
use windows_sys::Win32::Networking::WinSock::{AF_INET, AF_INET6, AF_UNSPEC, SOCKADDR_INET};

use super::facts::{effective, moved, routable, DefaultRoute};
use super::Notifier;
use crate::api::network::NetworkState;

const IF_TYPE_PPP: u32 = 23;
const IF_TYPE_IEEE80211: u32 = 71;
const IF_TYPE_TUNNEL: u32 = 131;

/// An adapter counts once it is up and holds a default route, which is what
/// puts it in a connected network for NLM. Wi-Fi and the tunnel and PPP
/// types are the ones connectivity_plus reported as wifi and vpn; wintun,
/// the Core's TUN, is a virtual adapter and neither.
pub fn state() -> Option<NetworkState> {
    let routed = default_route_interfaces()?;
    let mut state = NetworkState {
        wifi: false,
        vpn: false,
    };
    for (if_type, luid) in up_adapters()? {
        if !routed.contains(&luid) {
            continue;
        }
        state.wifi |= if_type == IF_TYPE_IEEE80211;
        state.vpn |= matches!(if_type, IF_TYPE_PPP | IF_TYPE_TUNNEL);
    }
    Some(state)
}

fn default_route_interfaces() -> Option<HashSet<u64>> {
    let mut table: *mut MIB_IPFORWARD_TABLE2 = null_mut();
    // SAFETY: the table is read within its entry count and freed once.
    unsafe {
        if GetIpForwardTable2(AF_UNSPEC, &mut table) != ERROR_SUCCESS {
            return None;
        }
        let rows =
            std::slice::from_raw_parts((*table).Table.as_ptr(), (*table).NumEntries as usize);
        let interfaces = rows
            .iter()
            .filter(|row| row.DestinationPrefix.PrefixLength == 0)
            .map(|row| row.InterfaceLuid.Value)
            .collect();
        FreeMibTable(table.cast());
        Some(interfaces)
    }
}

fn up_adapters() -> Option<Vec<(u32, u64)>> {
    let flags = GAA_FLAG_SKIP_UNICAST
        | GAA_FLAG_SKIP_ANYCAST
        | GAA_FLAG_SKIP_MULTICAST
        | GAA_FLAG_SKIP_DNS_SERVER
        | GAA_FLAG_SKIP_FRIENDLY_NAME;
    let mut size = 16 * 1024u32;
    let mut buffer: Vec<u64> = Vec::new();
    for _ in 0..4 {
        buffer.resize((size as usize).div_ceil(8), 0);
        let first = buffer.as_mut_ptr().cast::<IP_ADAPTER_ADDRESSES_LH>();
        // SAFETY: `buffer` is 8-byte aligned and `size` bytes long.
        let status =
            unsafe { GetAdaptersAddresses(u32::from(AF_UNSPEC), flags, null(), first, &mut size) };
        if status == ERROR_BUFFER_OVERFLOW {
            continue;
        }
        if status != ERROR_SUCCESS {
            return None;
        }
        let mut adapters = Vec::new();
        let mut adapter = first.cast_const();
        // SAFETY: the list lives in `buffer` and ends with a null `Next`.
        while let Some(current) = unsafe { adapter.as_ref() } {
            if current.OperStatus == IfOperStatusUp {
                adapters.push((current.IfType, unsafe { current.Luid.Value }));
            }
            adapter = current.Next;
        }
        return Some(adapters);
    }
    None
}

/// A pulled cable leaves the adapter's address and route in place and only clears `Connected`.
#[derive(PartialEq)]
struct Snapshot {
    routes: BTreeSet<(u64, IpAddr)>,
    addresses: BTreeSet<(u64, IpAddr, u8)>,
}

static KNOWN: Mutex<Option<Snapshot>> = Mutex::new(None);

fn ip_of(address: &SOCKADDR_INET) -> Option<IpAddr> {
    unsafe {
        match address.si_family {
            AF_INET => {
                let octets = address.Ipv4.sin_addr.S_un.S_addr.to_ne_bytes();
                Some(Ipv4Addr::from(octets).into())
            }
            AF_INET6 => Some(Ipv6Addr::from(address.Ipv6.sin6_addr.u.Byte).into()),
            _ => None,
        }
    }
}

fn connected_interfaces() -> Option<HashMap<(u64, u16), u32>> {
    let mut table: *mut MIB_IPINTERFACE_TABLE = null_mut();
    unsafe {
        if GetIpInterfaceTable(AF_UNSPEC, &mut table) != ERROR_SUCCESS {
            return None;
        }
        let rows =
            std::slice::from_raw_parts((*table).Table.as_ptr(), (*table).NumEntries as usize);
        let connected = rows
            .iter()
            .filter(|row| row.Connected)
            .map(|row| ((row.InterfaceLuid.Value, row.Family), row.Metric))
            .collect();
        FreeMibTable(table.cast());
        Some(connected)
    }
}

fn default_routes(connected: &HashMap<(u64, u16), u32>) -> Option<Vec<DefaultRoute>> {
    let mut table: *mut MIB_IPFORWARD_TABLE2 = null_mut();
    unsafe {
        if GetIpForwardTable2(AF_UNSPEC, &mut table) != ERROR_SUCCESS {
            return None;
        }
        let rows =
            std::slice::from_raw_parts((*table).Table.as_ptr(), (*table).NumEntries as usize);
        let routes = rows
            .iter()
            .filter(|row| row.DestinationPrefix.PrefixLength == 0)
            .filter_map(|row| {
                let interface = row.InterfaceLuid.Value;
                let metric = connected.get(&(interface, row.NextHop.si_family))?;
                Some(DefaultRoute {
                    interface,
                    next_hop: ip_of(&row.NextHop)?,
                    metric: u64::from(row.Metric) + u64::from(*metric),
                })
            })
            .collect();
        FreeMibTable(table.cast());
        Some(routes)
    }
}

fn addresses(connected: &HashMap<(u64, u16), u32>) -> Option<BTreeSet<(u64, IpAddr, u8)>> {
    let mut table: *mut MIB_UNICASTIPADDRESS_TABLE = null_mut();
    unsafe {
        if GetUnicastIpAddressTable(AF_UNSPEC, &mut table) != ERROR_SUCCESS {
            return None;
        }
        let rows =
            std::slice::from_raw_parts((*table).Table.as_ptr(), (*table).NumEntries as usize);
        let found = rows
            .iter()
            .filter_map(|row| {
                let interface = row.InterfaceLuid.Value;
                connected.get(&(interface, row.Address.si_family))?;
                let (address, prefix) = routable(ip_of(&row.Address)?, row.OnLinkPrefixLength)?;
                Some((interface, address, prefix))
            })
            .collect();
        FreeMibTable(table.cast());
        Some(found)
    }
}

fn snapshot() -> Option<Snapshot> {
    let connected = connected_interfaces()?;
    Some(Snapshot {
        routes: effective(default_routes(&connected)?),
        addresses: addresses(&connected)?,
    })
}

/// Read under the lock, so callbacks on different threads cannot store an older reading last.
fn refresh() -> bool {
    KNOWN
        .lock()
        .is_ok_and(|mut known| moved(&mut known, snapshot()))
}

unsafe fn notify_if_moved(context: *const c_void) {
    if refresh() {
        unsafe { &*context.cast::<Notifier>() }.changed();
    }
}

unsafe extern "system" fn interface_changed(
    context: *const c_void,
    _row: *const MIB_IPINTERFACE_ROW,
    _kind: MIB_NOTIFICATION_TYPE,
) {
    unsafe { notify_if_moved(context) };
}

unsafe extern "system" fn address_changed(
    context: *const c_void,
    _row: *const MIB_UNICASTIPADDRESS_ROW,
    _kind: MIB_NOTIFICATION_TYPE,
) {
    unsafe { notify_if_moved(context) };
}

unsafe extern "system" fn route_changed(
    context: *const c_void,
    _row: *const MIB_IPFORWARD_ROW2,
    _kind: MIB_NOTIFICATION_TYPE,
) {
    unsafe { notify_if_moved(context) };
}

/// The three registrations live for the process and call back on system
/// threads, which only hand a signal to the watcher.
pub fn watch(notifier: Notifier) {
    refresh();
    let context = std::ptr::from_ref::<Notifier>(Box::leak(Box::new(notifier))).cast::<c_void>();
    let mut handle: HANDLE = null_mut();
    // SAFETY: the callbacks match the documented signatures and the context
    // outlives every registration.
    unsafe {
        NotifyIpInterfaceChange(
            AF_UNSPEC,
            Some(interface_changed),
            context,
            false,
            &mut handle,
        );
        NotifyUnicastIpAddressChange(
            AF_UNSPEC,
            Some(address_changed),
            context,
            false,
            &mut handle,
        );
        NotifyRouteChange2(AF_UNSPEC, Some(route_changed), context, false, &mut handle);
    }
}
