//! What a dial depends on. A notification that leaves these unchanged is noise.

use std::collections::{BTreeMap, BTreeSet};
use std::net::{IpAddr, Ipv6Addr};

/// The address and prefix length a dial can leave by. A privacy address
/// rotates inside a prefix that stays, so IPv6 counts by its prefix.
pub fn routable(address: IpAddr, prefix: u8) -> Option<(IpAddr, u8)> {
    match address {
        IpAddr::V4(v4) => (!v4.is_loopback() && !v4.is_link_local() && !v4.is_unspecified())
            .then_some((address, prefix)),
        IpAddr::V6(v6) => {
            let link_local = v6.segments()[0] & 0xffc0 == 0xfe80;
            if v6.is_loopback() || v6.is_unspecified() || link_local {
                return None;
            }
            let host_bits = 128 - u32::from(prefix.min(128));
            let mask = u128::MAX.checked_shl(host_bits).unwrap_or(0);
            let network = Ipv6Addr::from(u128::from(v6) & mask);
            Some((IpAddr::V6(network), prefix))
        }
    }
}

pub struct DefaultRoute {
    pub interface: u64,
    pub next_hop: IpAddr,
    pub metric: u64,
}

/// The interfaces and next hops traffic takes: the lowest metric of each family.
pub fn effective(routes: impl IntoIterator<Item = DefaultRoute>) -> BTreeSet<(u64, IpAddr)> {
    let mut best: BTreeMap<bool, (u64, BTreeSet<(u64, IpAddr)>)> = BTreeMap::new();
    for route in routes {
        let (metric, taken) = best
            .entry(route.next_hop.is_ipv4())
            .or_insert_with(|| (route.metric, BTreeSet::new()));
        if route.metric < *metric {
            *metric = route.metric;
            taken.clear();
        }
        if route.metric == *metric {
            taken.insert((route.interface, route.next_hop));
        }
    }
    best.into_values().flat_map(|(_, taken)| taken).collect()
}

/// Keeps the last successful reading, and says whether this one differs from it.
pub fn moved<T: PartialEq>(known: &mut Option<T>, read: Option<T>) -> bool {
    let Some(read) = read else {
        return false;
    };
    let moved = known.as_ref() != Some(&read);
    *known = Some(read);
    moved
}

#[cfg(test)]
mod tests {
    use super::*;

    fn reading(address: &str, prefix: u8) -> Option<(IpAddr, u8)> {
        routable(address.parse().unwrap(), prefix)
    }

    fn route(interface: u64, next_hop: &str, metric: u64) -> DefaultRoute {
        DefaultRoute {
            interface,
            next_hop: next_hop.parse().unwrap(),
            metric,
        }
    }

    #[test]
    fn link_local_and_loopback_addresses_are_not_routable() {
        for address in ["127.0.0.1", "169.254.9.9", "0.0.0.0", "::1", "fe80::1"] {
            assert_eq!(reading(address, 64), None, "{address}");
        }
    }

    #[test]
    fn an_address_or_mask_change_differs_and_a_rotated_ipv6_host_does_not() {
        assert_ne!(reading("10.1.2.3", 24), reading("10.1.2.3", 16));
        assert_ne!(reading("10.1.2.3", 24), reading("10.1.2.4", 24));
        assert_eq!(
            reading("2001:db8:1::aaaa", 64),
            reading("2001:db8:1::bbbb", 64)
        );
        assert_ne!(
            reading("2001:db8:1::aaaa", 64),
            reading("2001:db8:2::aaaa", 64)
        );
    }

    #[test]
    fn a_standby_route_does_not_count_until_it_takes_over() {
        let before = effective([route(1, "10.0.0.1", 25), route(2, "10.1.0.1", 50)]);

        assert_eq!(
            effective([route(1, "10.0.0.1", 30), route(2, "10.1.0.1", 40)]),
            before
        );
        assert_eq!(effective([route(1, "10.0.0.1", 25)]), before);
        assert_ne!(
            effective([route(1, "10.0.0.1", 60), route(2, "10.1.0.1", 50)]),
            before
        );
        assert_ne!(
            effective([route(1, "10.0.0.254", 25), route(2, "10.1.0.1", 50)]),
            before
        );
        assert_ne!(effective([route(2, "10.1.0.1", 50)]), before);
    }

    #[test]
    fn each_address_family_has_its_own_effective_route() {
        let routes = effective([route(1, "10.0.0.1", 25), route(2, "fe80::1", 500)]);

        assert_eq!(routes.len(), 2);
    }

    #[test]
    fn a_failed_reading_keeps_the_last_one() {
        let mut known = Some(1);

        assert!(!moved(&mut known, None));
        assert!(!moved(&mut known, Some(1)));
        assert!(moved(&mut known, Some(2)));
        assert_eq!(known, Some(2));
    }
}
