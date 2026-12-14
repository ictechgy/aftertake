//! This machine's IPv4 addresses, and which of them are Tailscale's (`localIPv4Addresses` and
//! `tailscaleIPv4Addresses` on the Mac). The phone reaches the desktop app over the tailnet: the pairing link
//! carries a 100.64.0.0/10 address.
//!
//! - Unix (`getifaddrs`): interfaces that are up and not loopback; a Mac's Tailscale interface is `utun*`.
//! - Windows (`GetAdaptersAddresses`): adapters that are up and not loopback; Tailscale's adapter is named
//!   "Tailscale" (its description "Tailscale Tunnel").

use std::net::Ipv4Addr;

use crate::model::link::is_tailscale_host;

/// One address of one interface.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct InterfaceAddress {
    /// the interface's name (`en0`, `utun4`; on Windows the adapter's friendly name, `Tailscale`, `Wi-Fi`)
    pub name: String,
    pub ip: Ipv4Addr,
}

/// Where an interface sorts among the others, as on the Mac: `en0`, other `en*`, `bridge*`, then tunnels
/// (`utun*`, Tailscale), then the rest. Windows adapters keep their own names: Wi-Fi and Ethernet come with
/// "the rest", Tailscale with the tunnels.
fn priority(name: &str) -> u8 {
    if name == "en0" {
        0
    } else if name.starts_with("en") {
        1
    } else if name.starts_with("bridge") {
        2
    } else if is_tunnel(name) {
        3
    } else {
        4
    }
}

/// A Tailscale tunnel's interface: `utun*` on a Mac, the adapter named for Tailscale on Windows.
pub fn is_tunnel(name: &str) -> bool {
    name.starts_with("utun") || name.to_ascii_lowercase().contains("tailscale")
}

/// The usable addresses among `found`, sorted (by priority, then name, then address) and without repeats:
/// loopback (127/8) and link-local (169.254/16) are left out.
pub fn sort_addresses(found: Vec<InterfaceAddress>) -> Vec<InterfaceAddress> {
    let mut list: Vec<InterfaceAddress> = found.into_iter().filter(|a| !a.ip.is_loopback() && !a.ip.is_link_local()).collect();
    list.sort_by(|a, b| (priority(&a.name), &a.name, a.ip.to_string()).cmp(&(priority(&b.name), &b.name, b.ip.to_string())));
    let mut seen = std::collections::BTreeSet::new();
    list.retain(|a| seen.insert((a.name.clone(), a.ip)));
    list
}

/// The Tailscale addresses among `all` (100.64.0.0/10), tunnel interfaces first (a stable partition).
pub fn tailscale_of(all: &[InterfaceAddress]) -> Vec<InterfaceAddress> {
    let found: Vec<&InterfaceAddress> = all.iter().filter(|a| is_tailscale_host(&a.ip.to_string())).collect();
    found.iter().filter(|a| is_tunnel(&a.name)).chain(found.iter().filter(|a| !is_tunnel(&a.name))).map(|a| (*a).clone()).collect()
}

/// This machine's IPv4 addresses, best first (`localIPv4Addresses`).
pub fn local_ipv4_addresses() -> Vec<InterfaceAddress> {
    sort_addresses(os_addresses())
}

/// This machine's Tailscale IPv4 addresses (100.64.0.0/10), tunnel interfaces first. Empty when Tailscale is off.
pub fn tailscale_ipv4_addresses() -> Vec<InterfaceAddress> {
    tailscale_of(&local_ipv4_addresses())
}

#[cfg(unix)]
fn os_addresses() -> Vec<InterfaceAddress> {
    let mut out = Vec::new();
    let mut head: *mut libc::ifaddrs = std::ptr::null_mut();
    // SAFETY: getifaddrs fills `head` with a list it allocated, freed below with freeifaddrs
    if unsafe { libc::getifaddrs(&mut head) } != 0 {
        return out;
    }
    let mut cur = head;
    while !cur.is_null() {
        // SAFETY: `cur` is a node of the list getifaddrs returned, which stays valid until freeifaddrs
        let entry = unsafe { &*cur };
        cur = entry.ifa_next;
        let flags = entry.ifa_flags as libc::c_int;
        if flags & libc::IFF_UP == 0 || flags & libc::IFF_LOOPBACK != 0 || entry.ifa_addr.is_null() {
            continue;
        }
        // SAFETY: ifa_addr is not null; sa_family says which sockaddr it is
        if i32::from(unsafe { (*entry.ifa_addr).sa_family }) != libc::AF_INET {
            continue;
        }
        // SAFETY: an AF_INET address is a sockaddr_in
        let sin = unsafe { &*(entry.ifa_addr as *const libc::sockaddr_in) };
        let ip = Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr));
        // SAFETY: ifa_name is a NUL-terminated string while the list lives
        let name = unsafe { std::ffi::CStr::from_ptr(entry.ifa_name) }.to_string_lossy().into_owned();
        out.push(InterfaceAddress { name, ip });
    }
    // SAFETY: `head` came from getifaddrs and is freed once
    unsafe { libc::freeifaddrs(head) };
    out
}

#[cfg(windows)]
fn os_addresses() -> Vec<InterfaceAddress> {
    use windows_sys::Win32::Foundation::{ERROR_BUFFER_OVERFLOW, NO_ERROR};
    use windows_sys::Win32::NetworkManagement::IpHelper::{
        GetAdaptersAddresses, GAA_FLAG_SKIP_ANYCAST, GAA_FLAG_SKIP_DNS_SERVER, GAA_FLAG_SKIP_MULTICAST, IF_TYPE_SOFTWARE_LOOPBACK,
        IP_ADAPTER_ADDRESSES_LH,
    };
    use windows_sys::Win32::NetworkManagement::Ndis::IfOperStatusUp;
    use windows_sys::Win32::Networking::WinSock::{AF_INET, SOCKADDR_IN};

    let flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER;
    // a u64 buffer: the list's structs need 8-byte alignment
    let mut size: u32 = 16 * 1024;
    let mut buf: Vec<u64> = Vec::new();
    let mut result = ERROR_BUFFER_OVERFLOW;
    for _ in 0..4 {
        buf = vec![0u64; (size as usize).div_ceil(8)];
        // SAFETY: `buf` holds at least `size` bytes, aligned for IP_ADAPTER_ADDRESSES_LH
        result = unsafe { GetAdaptersAddresses(u32::from(AF_INET), flags, std::ptr::null(), buf.as_mut_ptr().cast(), &mut size) };
        if result != ERROR_BUFFER_OVERFLOW {
            break;
        }
    }
    let mut out = Vec::new();
    if result != NO_ERROR {
        return out;
    }
    let mut adapter = buf.as_ptr() as *const IP_ADAPTER_ADDRESSES_LH;
    while !adapter.is_null() {
        // SAFETY: a node of the list GetAdaptersAddresses wrote into `buf`, which lives until the end
        let a = unsafe { &*adapter };
        adapter = a.Next;
        if a.OperStatus != IfOperStatusUp || a.IfType == IF_TYPE_SOFTWARE_LOOPBACK {
            continue;
        }
        let name = wide(a.FriendlyName);
        let mut unicast = a.FirstUnicastAddress;
        while !unicast.is_null() {
            // SAFETY: a node of the adapter's unicast list, inside `buf`
            let u = unsafe { &*unicast };
            unicast = u.Next;
            let sa = u.Address.lpSockaddr;
            // SAFETY: lpSockaddr points at a sockaddr of iSockaddrLength bytes; its family says which
            if sa.is_null() || unsafe { (*sa).sa_family } != AF_INET {
                continue;
            }
            // SAFETY: an AF_INET sockaddr is a SOCKADDR_IN
            let sin = unsafe { &*(sa as *const SOCKADDR_IN) };
            // SAFETY: S_addr is the address as one u32 in network order (every member of the union is the same bytes)
            let ip = Ipv4Addr::from(u32::from_be(unsafe { sin.sin_addr.S_un.S_addr }));
            out.push(InterfaceAddress { name: name.clone(), ip });
        }
    }
    out
}

/// A NUL-terminated UTF-16 string (an adapter's name) as text.
#[cfg(windows)]
fn wide(p: *const u16) -> String {
    if p.is_null() {
        return String::new();
    }
    let mut len = 0usize;
    // SAFETY: a NUL-terminated string from GetAdaptersAddresses: read up to its NUL
    while unsafe { *p.add(len) } != 0 {
        len += 1;
    }
    // SAFETY: `len` u16s before the NUL were just read
    String::from_utf16_lossy(unsafe { std::slice::from_raw_parts(p, len) })
}

#[cfg(not(any(unix, windows)))]
fn os_addresses() -> Vec<InterfaceAddress> {
    Vec::new()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn at(name: &str, ip: &str) -> InterfaceAddress {
        InterfaceAddress { name: name.into(), ip: ip.parse().unwrap() }
    }

    #[test]
    fn addresses_sort_as_on_the_mac_and_tailscale_ones_are_picked_out() {
        let found = vec![
            at("utun4", "100.101.102.103"),
            at("lo0", "127.0.0.1"),
            at("en1", "192.168.0.9"),
            at("en0", "192.168.0.7"),
            at("bridge0", "10.0.0.1"),
            at("awdl0", "169.254.3.4"),
            at("en0", "192.168.0.7"),
            at("Tailscale", "100.64.0.5"),
            at("vpn0", "100.80.0.1"),
            at("Wi-Fi", "192.168.1.20"),
        ];
        let sorted = sort_addresses(found);
        let names: Vec<(&str, String)> = sorted.iter().map(|a| (a.name.as_str(), a.ip.to_string())).collect();
        assert_eq!(names, [
            ("en0", "192.168.0.7".to_string()),
            ("en1", "192.168.0.9".to_string()),
            ("bridge0", "10.0.0.1".to_string()),
            ("Tailscale", "100.64.0.5".to_string()),
            ("utun4", "100.101.102.103".to_string()),
            ("Wi-Fi", "192.168.1.20".to_string()),
            ("vpn0", "100.80.0.1".to_string()),
        ]);
        let tailscale = tailscale_of(&sorted);
        let ts: Vec<&str> = tailscale.iter().map(|a| a.name.as_str()).collect();
        assert_eq!(ts, ["Tailscale", "utun4", "vpn0"]);       // tunnels first, then any other in 100.64/10
        assert!(is_tunnel("utun12") && is_tunnel("Tailscale") && is_tunnel("tailscale0") && !is_tunnel("en0"));
    }
}
