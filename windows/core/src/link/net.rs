//! This machine's addresses, and which of them are Tailscale's (`localIPv4Addresses` and
//! `tailscaleIPv4Addresses` on the Mac). The phone reaches the desktop app over the tailnet: the pairing link
//! carries a 100.64.0.0/10 address.
//!
//! - Unix (`getifaddrs`): interfaces that are up and not loopback; a Mac's Tailscale interface is `utun*`.
//! - Windows (`GetAdaptersAddresses`): adapters that are up and not loopback; Tailscale's adapter is named
//!   "Tailscale" (its description "Tailscale Tunnel").

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

use crate::model::link::is_tailscale_host;

/// One address of one interface.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct InterfaceAddress {
    /// the interface's name (`en0`, `utun4`; on Windows the adapter's friendly name, `Tailscale`, `Wi-Fi`)
    pub name: String,
    pub ip: IpAddr,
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
    let mut list: Vec<InterfaceAddress> = found.into_iter().filter(|a| match a.ip {
        IpAddr::V4(ip) => !ip.is_loopback() && !ip.is_link_local(),
        IpAddr::V6(ip) => !ip.is_loopback() && !ip.is_unicast_link_local(),
    }).collect();
    list.sort_by(|a, b| (priority(&a.name), &a.name, a.ip.to_string()).cmp(&(priority(&b.name), &b.name, b.ip.to_string())));
    let mut seen = std::collections::BTreeSet::new();
    list.retain(|a| seen.insert((a.name.clone(), a.ip)));
    list
}

/// Tailscale IPv4 and IPv6 addresses, tunnel interfaces first (a stable partition).
pub fn tailscale_of(all: &[InterfaceAddress]) -> Vec<InterfaceAddress> {
    let found: Vec<&InterfaceAddress> = all.iter().filter(|a| is_tailscale_host(&a.ip.to_string())).collect();
    found.iter().filter(|a| is_tunnel(&a.name)).chain(found.iter().filter(|a| !is_tunnel(&a.name))).map(|a| (*a).clone()).collect()
}

/// Tailscale addresses limited strictly to verified tunnel interfaces.
pub fn verified_tailscale_of(all: &[InterfaceAddress]) -> Vec<InterfaceAddress> {
    all.iter()
        .filter(|a| is_tunnel(&a.name) && is_tailscale_host(&a.ip.to_string()))
        .cloned()
        .collect()
}

/// This machine's IPv4 addresses, best first (`localIPv4Addresses`).
pub fn local_ipv4_addresses() -> Vec<InterfaceAddress> {
    sort_addresses(os_addresses().into_iter().filter(|a| a.ip.is_ipv4()).collect())
}

/// Prefer IPv4 for compatibility, with Tailscale IPv6 as a fallback.
pub fn tailscale_addresses() -> Vec<InterfaceAddress> {
    let mut addresses = tailscale_of(&sort_addresses(os_addresses()));
    addresses.sort_by_key(|a| a.ip.is_ipv6());
    addresses
}

/// Verified Tailscale tunnel interfaces only (IPv4 preferred, IPv6 fallback).
pub fn tailscale_tunnel_addresses() -> Vec<InterfaceAddress> {
    let raw: Vec<InterfaceAddress> = os_interfaces()
        .into_iter()
        .filter(|i| i.verified_tunnel && is_tailscale_host(&i.addr.ip.to_string()))
        .map(|i| i.addr)
        .collect();
    let mut addresses = sort_addresses(raw);
    addresses.sort_by_key(|a| a.ip.is_ipv6());
    addresses
}

/// This machine's Tailscale IPv4 addresses (100.64.0.0/10), tunnel interfaces first. Empty when Tailscale is off.
pub fn tailscale_ipv4_addresses() -> Vec<InterfaceAddress> {
    tailscale_of(&local_ipv4_addresses())
}

struct OsInterface {
    addr: InterfaceAddress,
    verified_tunnel: bool,
}

fn os_addresses() -> Vec<InterfaceAddress> {
    os_interfaces().into_iter().map(|i| i.addr).collect()
}

#[cfg(unix)]
fn os_interfaces() -> Vec<OsInterface> {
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
        // SAFETY: ifa_addr is non-null and its family determines the sockaddr type.
        let ip = match i32::from(unsafe { (*entry.ifa_addr).sa_family }) {
            libc::AF_INET => {
                let sin = unsafe { &*entry.ifa_addr.cast::<libc::sockaddr_in>() };
                IpAddr::V4(Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr)))
            }
            libc::AF_INET6 => {
                let sin = unsafe { &*entry.ifa_addr.cast::<libc::sockaddr_in6>() };
                IpAddr::V6(Ipv6Addr::from(sin.sin6_addr.s6_addr))
            }
            _ => continue,
        };
        // SAFETY: ifa_name is a NUL-terminated string while the list lives
        let name = unsafe { std::ffi::CStr::from_ptr(entry.ifa_name) }.to_string_lossy().into_owned();
        let verified_tunnel = (flags & libc::IFF_POINTOPOINT) != 0 && is_tunnel(&name);
        out.push(OsInterface { addr: InterfaceAddress { name, ip }, verified_tunnel });
    }
    // SAFETY: `head` came from getifaddrs and is freed once
    unsafe { libc::freeifaddrs(head) };
    out
}

#[cfg(windows)]
fn os_interfaces() -> Vec<OsInterface> {
    use windows_sys::Win32::Foundation::{ERROR_BUFFER_OVERFLOW, NO_ERROR};
    use windows_sys::Win32::NetworkManagement::IpHelper::{
        GetAdaptersAddresses, GAA_FLAG_SKIP_ANYCAST, GAA_FLAG_SKIP_DNS_SERVER, GAA_FLAG_SKIP_MULTICAST, IF_TYPE_SOFTWARE_LOOPBACK,
        IP_ADAPTER_ADDRESSES_LH,
    };
    use windows_sys::Win32::NetworkManagement::Ndis::IfOperStatusUp;
    use windows_sys::Win32::Networking::WinSock::{AF_INET, AF_INET6, AF_UNSPEC, SOCKADDR_IN, SOCKADDR_IN6};

    let flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER;
    // a u64 buffer: the list's structs need 8-byte alignment
    let mut size: u32 = 16 * 1024;
    let mut buf: Vec<u64> = Vec::new();
    let mut result = ERROR_BUFFER_OVERFLOW;
    for _ in 0..4 {
        buf = vec![0u64; (size as usize).div_ceil(8)];
        // SAFETY: `buf` holds at least `size` bytes, aligned for IP_ADAPTER_ADDRESSES_LH
        result = unsafe { GetAdaptersAddresses(u32::from(AF_UNSPEC), flags, std::ptr::null(), buf.as_mut_ptr().cast(), &mut size) };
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
        let desc = wide(a.Description);
        let verified_tunnel = is_tunnel(&name) || desc.to_ascii_lowercase().contains("tailscale");
        let mut unicast = a.FirstUnicastAddress;
        while !unicast.is_null() {
            // SAFETY: a node of the adapter's unicast list, inside `buf`
            let u = unsafe { &*unicast };
            unicast = u.Next;
            let sa = u.Address.lpSockaddr;
            if sa.is_null() { continue; }
            // SAFETY: the address family determines the sockaddr layout and union field.
            let ip = match unsafe { (*sa).sa_family } {
                AF_INET => {
                    let addr = unsafe { (*sa.cast::<SOCKADDR_IN>()).sin_addr.S_un.S_addr };
                    IpAddr::V4(Ipv4Addr::from(u32::from_be(addr)))
                }
                AF_INET6 => {
                    let addr = unsafe { (*sa.cast::<SOCKADDR_IN6>()).sin6_addr.u.Byte };
                    IpAddr::V6(Ipv6Addr::from(addr))
                }
                _ => continue,
            };
            out.push(OsInterface { addr: InterfaceAddress { name: name.clone(), ip }, verified_tunnel });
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
fn os_interfaces() -> Vec<OsInterface> {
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

    #[test]
    fn verified_tailscale_of_excludes_non_tunnel_cgnat() {
        let verified = verified_tailscale_of(&[
            at("Tailscale", "100.64.0.5"),
            at("utun4", "100.101.102.103"),
            at("en0", "100.80.0.1"),
            at("vpn0", "100.80.0.2"),
            at("Wi-Fi", "100.90.1.2"),
            at("utun9", "192.168.1.10"),
        ]);
        let names: Vec<&str> = verified.iter().map(|a| a.name.as_str()).collect();
        assert_eq!(names, ["Tailscale", "utun4"]);
    }
}
