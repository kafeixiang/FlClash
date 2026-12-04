use std::collections::BTreeSet;
use std::ffi::{c_char, c_int, c_void, CStr};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::ptr::{null, null_mut};
use std::sync::Mutex;

use block2::RcBlock;
use objc2_core_foundation::{CFArray, CFRetained, CFString};

use super::Notifier;
use crate::api::network::NetworkState;

const NW_PATH_STATUS_SATISFIED: c_int = 1;
const NW_INTERFACE_TYPE_WIFI: c_int = 1;

#[repr(C)]
struct SCDynamicStoreContext {
    version: isize,
    info: *mut c_void,
    retain: *const c_void,
    release: *const c_void,
    copy_description: *const c_void,
}

type StoreCallout = extern "C" fn(*mut c_void, *const CFArray, *mut c_void);

#[link(name = "Network", kind = "framework")]
unsafe extern "C" {
    fn nw_path_monitor_create() -> *mut c_void;
    fn nw_path_monitor_set_queue(monitor: *mut c_void, queue: *mut c_void);
    fn nw_path_monitor_set_update_handler(
        monitor: *mut c_void,
        handler: &block2::Block<dyn Fn(*mut c_void)>,
    );
    fn nw_path_monitor_start(monitor: *mut c_void);
    fn nw_path_get_status(path: *mut c_void) -> c_int;
    fn nw_path_uses_interface_type(path: *mut c_void, kind: c_int) -> bool;
}

#[link(name = "SystemConfiguration", kind = "framework")]
unsafe extern "C" {
    fn SCDynamicStoreCreate(
        allocator: *const c_void,
        name: &CFString,
        callout: StoreCallout,
        context: *mut SCDynamicStoreContext,
    ) -> *mut c_void;
    fn SCDynamicStoreSetNotificationKeys(
        store: *mut c_void,
        keys: *const CFArray,
        patterns: *const CFArray,
    ) -> u8;
    fn SCDynamicStoreSetDispatchQueue(store: *mut c_void, queue: *mut c_void) -> u8;
}

unsafe extern "C" {
    fn dispatch_queue_create(label: *const c_char, attr: *mut c_void) -> *mut c_void;
}

static WIFI: Mutex<Option<bool>> = Mutex::new(None);
static ADDRESSES: Mutex<Addresses> = Mutex::new(BTreeSet::new());

type Addresses = BTreeSet<(String, IpAddr)>;

pub fn state() -> Option<NetworkState> {
    let wifi = (*WIFI.lock().ok()?)?;
    Some(NetworkState { wifi, vpn: false })
}

/// The path monitor answers whether the default path runs over Wi-Fi, as
/// connectivity_plus read it; the dynamic store adds the address and primary
/// service changes a path update does not carry. Both live for the process.
pub fn watch(notifier: Notifier) {
    // SAFETY: the queue, monitor, handler and store are never released, so
    // every callback finds them alive.
    unsafe {
        let queue = dispatch_queue_create(c"network-watch".as_ptr(), null_mut());
        let monitor = nw_path_monitor_create();
        let paths = notifier.clone();
        let handler = RcBlock::new(move |path: *mut c_void| {
            let wifi = nw_path_get_status(path) == NW_PATH_STATUS_SATISFIED
                && nw_path_uses_interface_type(path, NW_INTERFACE_TYPE_WIFI);
            let changed = WIFI
                .lock()
                .is_ok_and(|mut current| current.replace(wifi) != Some(wifi));
            if changed {
                paths.changed();
            }
        });
        nw_path_monitor_set_queue(monitor, queue);
        nw_path_monitor_set_update_handler(monitor, &handler);
        nw_path_monitor_start(monitor);
        std::mem::forget(handler);
        refresh_addresses(interface_addresses());
        watch_store(queue, notifier);
    }
}

extern "C" fn store_changed(_store: *mut c_void, keys: *const CFArray, info: *mut c_void) {
    // SAFETY: `keys` is the array of changed keys, `info` the notifier `watch_store` leaked.
    let (keys, notifier) = unsafe {
        (
            (*keys).cast_unchecked::<CFString>(),
            &*info.cast::<Notifier>(),
        )
    };
    let primary = keys
        .iter()
        .any(|key| key.to_string().starts_with("State:/Network/Global/"));
    if refresh_addresses(interface_addresses()) || primary {
        notifier.changed();
    }
}

/// AirDrop's awdl0 and llw0 gain and drop link-local addresses all day.
fn refresh_addresses(found: impl IntoIterator<Item = (String, IpAddr)>) -> bool {
    let next: Addresses = found
        .into_iter()
        .filter(|(_, address)| match address {
            IpAddr::V4(v4) => !v4.is_loopback() && !v4.is_link_local(),
            IpAddr::V6(v6) => !v6.is_loopback() && (v6.segments()[0] & 0xffc0) != 0xfe80,
        })
        .collect();
    ADDRESSES.lock().map_or(true, |mut current| {
        let changed = *current != next;
        *current = next;
        changed
    })
}

fn interface_addresses() -> Vec<(String, IpAddr)> {
    let mut found = Vec::new();
    let mut list: *mut libc::ifaddrs = null_mut();
    // SAFETY: the list is freed once; each address is read as the family it declares.
    unsafe {
        if libc::getifaddrs(&mut list) != 0 {
            return found;
        }
        let mut next = list.cast_const();
        while let Some(entry) = next.as_ref() {
            next = entry.ifa_next;
            let Some(address) = entry.ifa_addr.as_ref() else {
                continue;
            };
            let ip = match c_int::from(address.sa_family) {
                libc::AF_INET => {
                    let v4 = &*entry.ifa_addr.cast::<libc::sockaddr_in>();
                    IpAddr::V4(Ipv4Addr::from(v4.sin_addr.s_addr.to_ne_bytes()))
                }
                libc::AF_INET6 => {
                    let v6 = &*entry.ifa_addr.cast::<libc::sockaddr_in6>();
                    IpAddr::V6(Ipv6Addr::from(v6.sin6_addr.s6_addr))
                }
                _ => continue,
            };
            let name = CStr::from_ptr(entry.ifa_name).to_string_lossy();
            found.push((name.into_owned(), ip));
        }
        libc::freeifaddrs(list);
    }
    found
}

unsafe fn watch_store(queue: *mut c_void, notifier: Notifier) {
    let mut context = SCDynamicStoreContext {
        version: 0,
        info: Box::into_raw(Box::new(notifier)).cast(),
        retain: null(),
        release: null(),
        copy_description: null(),
    };
    let name = CFString::from_static_str("FlClash network watch");
    let keys = strings(&["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"]);
    let patterns = strings(&[
        "State:/Network/Interface/[^/]+/IPv4",
        "State:/Network/Interface/[^/]+/IPv6",
    ]);
    unsafe {
        let store = SCDynamicStoreCreate(null(), &name, store_changed, &mut context);
        if store.is_null() {
            return;
        }
        SCDynamicStoreSetNotificationKeys(store, &*keys, &*patterns);
        SCDynamicStoreSetDispatchQueue(store, queue);
    }
}

fn strings(values: &[&str]) -> CFRetained<CFArray> {
    let strings: Vec<CFRetained<CFString>> = values
        .iter()
        .map(|value| CFString::from_str(value))
        .collect();
    let array = CFArray::from_retained_objects(&strings);
    // SAFETY: an array of CFString is a CFArray of CFType.
    unsafe { CFRetained::cast_unchecked(array) }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn address(interface: &str, ip: &str) -> (String, IpAddr) {
        (interface.to_owned(), ip.parse().unwrap())
    }

    #[test]
    fn only_a_routable_address_counts_as_a_change() {
        let wifi = address("en0", "192.168.1.20");
        let airdrop = address("awdl0", "fe80::1");
        let self_assigned = address("en5", "169.254.9.9");
        refresh_addresses([wifi.clone()]);

        assert!(!refresh_addresses([wifi.clone(), airdrop, self_assigned]));
        assert!(!refresh_addresses([wifi.clone()]));
        assert!(refresh_addresses([
            wifi.clone(),
            address("en0", "2001:db8::2")
        ]));
        assert!(refresh_addresses([address("en0", "192.168.2.20")]));
        assert!(refresh_addresses([]));
    }
}
