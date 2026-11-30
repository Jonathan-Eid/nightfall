//! On-demand firewall access for a Quest on the local network (firewalld).
//!
//! Only mDNS (the Quest's scan) and Meteor's discovery port need to stay open
//! on a home network. When a device on the local link scans for streaming
//! hosts (an mDNS question for `_nvstream._tcp.local`) or contacts Meteor's
//! discovery port, Meteor opens the remaining ports for that device's address
//! only, as runtime firewalld rules that expire after the lease. Its scans and
//! Meteor probes renew the lease while it stays around. Connections already
//! established survive expiry (connection tracking); new ones need a fresh
//! scan or probe, which reopens the ports.
//!
//! Leases are given only on networks firewalld calls trusted (`home`,
//! `internal`, `work`, `trusted` zones) and only to on-link addresses, never to
//! routed ones. Nothing is written permanently, so a crash or reboot leaves
//! the ports closed. Pairing and the XR control channel still authenticate
//! everything behind these ports.

use std::collections::{HashMap, HashSet};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::ports::Proto;

/// Zones that firewalld intends for trusted networks.
const TRUSTED_ZONES: &[&str] = &["home", "internal", "work", "trusted"];
/// Lease length unless `METEOR_LAN_LEASE_SECS` says otherwise.
const DEFAULT_LEASE: Duration = Duration::from_secs(15 * 60);
/// How often a cached lease is checked against firewalld (a reload drops
/// runtime rules).
const VERIFY_EVERY: Duration = Duration::from_secs(30);
const MDNS_GROUP: Ipv4Addr = Ipv4Addr::new(224, 0, 0, 251);
const SCAN_SERVICE: &str = "_nvstream._tcp.local";

pub struct LanAccess {
    ports: Vec<(u16, Proto)>,
    lease: Duration,
    leases: Mutex<HashMap<IpAddr, Lease>>,
    /// Addresses with a firewall change in flight.
    busy: Mutex<HashSet<IpAddr>>,
    /// Addresses already logged as refused, so repeated probes stay quiet.
    refused: Mutex<HashSet<IpAddr>>,
}

#[derive(Clone)]
struct Lease {
    zone: String,
    renewed: Instant,
    verified: Instant,
}

#[derive(Debug, PartialEq)]
enum Action {
    None,
    Verify,
    Grant,
}

fn plan(lease: Option<&Lease>, now: Instant, length: Duration) -> Action {
    match lease {
        None => Action::Grant,
        Some(lease) if now.duration_since(lease.renewed) >= length / 2 => Action::Grant,
        Some(lease) if now.duration_since(lease.verified) >= VERIFY_EVERY => Action::Verify,
        Some(_) => Action::None,
    }
}

/// IPv4-mapped IPv6 (`::ffff:a.b.c.d`) as plain IPv4.
fn canonical(ip: IpAddr) -> IpAddr {
    match ip {
        IpAddr::V6(v6) => v6.to_ipv4_mapped().map_or(ip, IpAddr::V4),
        v4 => v4,
    }
}

/// Addresses a LAN device can have. Loopback, multicast, unspecified and
/// IPv6 link-local (the USB link, which keeps its own permanent rules) never
/// get leases.
fn eligible_address(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => !(v4.is_loopback() || v4.is_multicast() || v4.is_unspecified() || v4.is_broadcast() || v4.is_link_local()),
        IpAddr::V6(v6) => {
            !(v6.is_loopback() || v6.is_multicast() || v6.is_unspecified() || (v6.segments()[0] & 0xffc0) == 0xfe80)
        }
    }
}

/// Firewalld rich rules accepting the ports from one address, with runs of
/// adjacent ports merged into ranges.
fn lease_rules(peer: IpAddr, ports: &[(u16, Proto)]) -> Vec<String> {
    let family = if peer.is_ipv4() { "ipv4" } else { "ipv6" };
    let mut sorted: Vec<(Proto, u16)> = ports.iter().map(|&(port, proto)| (proto, port)).collect();
    sorted.sort_by_key(|&(proto, port)| (proto == Proto::Udp, port));
    sorted.dedup();
    let mut rules = Vec::new();
    let mut index = 0;
    while index < sorted.len() {
        let (proto, first) = sorted[index];
        let mut last = first;
        while index + 1 < sorted.len() && sorted[index + 1].0 == proto && sorted[index + 1].1 == last + 1 {
            index += 1;
            last = sorted[index].1;
        }
        let range = if first == last { first.to_string() } else { format!("{first}-{last}") };
        let proto = if proto == Proto::Tcp { "tcp" } else { "udp" };
        rules.push(format!("rule family=\"{family}\" source address=\"{peer}\" port port=\"{range}\" protocol=\"{proto}\" accept"));
        index += 1;
    }
    rules
}

/// `ip -o route get` output: the device, and whether the address is on-link
/// (no gateway between us).
fn parse_route(output: &str) -> Option<(String, bool)> {
    let words: Vec<&str> = output.split_whitespace().collect();
    let device = words.iter().position(|w| *w == "dev").and_then(|i| words.get(i + 1))?.to_string();
    Some((device, !words.contains(&"via")))
}

/// Gateways in `ip -o route show default` output. Routers send the same
/// `_nvstream` scans (mDNS proxies) but never need Nightfall's ports.
fn parse_gateways(output: &str) -> Vec<IpAddr> {
    output
        .lines()
        .filter_map(|line| {
            let words: Vec<&str> = line.split_whitespace().collect();
            words.iter().position(|w| *w == "via").and_then(|i| words.get(i + 1)).and_then(|a| a.parse().ok())
        })
        .collect()
}

fn is_gateway(peer: IpAddr, device: &str) -> bool {
    let family = if peer.is_ipv4() { "-4" } else { "-6" };
    Command::new("ip")
        .args([family, "-o", "route", "show", "default", "dev", device])
        .output()
        .is_ok_and(|o| parse_gateways(&String::from_utf8_lossy(&o.stdout)).contains(&peer))
}

/// Whether an mDNS packet asks for streaming hosts (PTR or ANY for
/// `_nvstream._tcp.local`), the question the Quest's scan sends.
fn is_scan_query(packet: &[u8]) -> bool {
    if packet.len() < 12 || packet[2] & 0x80 != 0 {
        return false; // Too short, or a response.
    }
    let questions = u16::from_be_bytes([packet[4], packet[5]]);
    let mut offset = 12;
    for _ in 0..questions.min(16) {
        let Some((name, next)) = read_name(packet, offset) else { return false };
        let Some(kind) = packet.get(next..next + 2).map(|b| u16::from_be_bytes([b[0], b[1]])) else { return false };
        if name.eq_ignore_ascii_case(SCAN_SERVICE) && (kind == 12 || kind == 255) {
            return true;
        }
        offset = next + 4;
    }
    false
}

/// A DNS name at `offset`, following compression pointers; also returns the
/// offset just past the name in the original position.
fn read_name(packet: &[u8], mut offset: usize) -> Option<(String, usize)> {
    let mut labels = Vec::new();
    let mut end = None;
    for _ in 0..32 {
        let length = *packet.get(offset)? as usize;
        if length == 0 {
            return Some((labels.join("."), end.unwrap_or(offset + 1)));
        }
        if length & 0xc0 == 0xc0 {
            let pointer = ((length & 0x3f) << 8) | *packet.get(offset + 1)? as usize;
            end.get_or_insert(offset + 2);
            offset = pointer;
            continue;
        }
        let label = packet.get(offset + 1..offset + 1 + length)?;
        labels.push(String::from_utf8_lossy(label).into_owned());
        offset += 1 + length;
    }
    None
}

fn run(args: &[&str]) -> Result<String, String> {
    let output = Command::new("firewall-cmd").args(args).output().map_err(|e| format!("firewall-cmd: {e}"))?;
    if output.status.success() {
        Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
    } else {
        Err(String::from_utf8_lossy(&output.stderr).trim().to_string())
    }
}

impl LanAccess {
    /// On-demand access when firewalld runs; `None` otherwise (nothing to open).
    pub fn detect(ports: Vec<(u16, Proto)>) -> Option<Arc<Self>> {
        if run(&["--state"]).ok().as_deref() != Some("running") {
            return None;
        }
        let lease = std::env::var("METEOR_LAN_LEASE_SECS")
            .ok()
            .and_then(|v| v.parse::<u64>().ok())
            .filter(|s| (10..=86_400).contains(s))
            .map_or(DEFAULT_LEASE, Duration::from_secs);
        log::info!("LAN access: ports open on demand for {} min after a Quest scans or probes", lease.as_secs() / 60);
        Some(Arc::new(Self {
            ports,
            lease,
            leases: Mutex::new(HashMap::new()),
            busy: Mutex::new(HashSet::new()),
            refused: Mutex::new(HashSet::new()),
        }))
    }

    /// A device at `peer` scanned or probed: open or renew its lease. Returns
    /// at once; firewall changes run in the background.
    pub fn touch(self: &Arc<Self>, peer: IpAddr, reason: &'static str) {
        let peer = canonical(peer);
        if !eligible_address(peer) {
            return;
        }
        let action = {
            let leases = self.leases.lock().unwrap_or_else(|e| e.into_inner());
            plan(leases.get(&peer), Instant::now(), self.lease)
        };
        if action == Action::None || !self.busy.lock().unwrap_or_else(|e| e.into_inner()).insert(peer) {
            return;
        }
        let access = self.clone();
        std::thread::spawn(move || {
            access.apply(peer, reason, action);
            access.busy.lock().unwrap_or_else(|e| e.into_inner()).remove(&peer);
        });
    }

    /// Like `touch`, but a device without a lease gets its ports before this
    /// returns (or after a failed attempt), waiting out a change already in
    /// flight from its scan. The Quest connects to the stream ports right
    /// after its discovery probe; answering first lost that race and the
    /// first connect after a lease ran out failed ("Could not connect").
    pub fn open_now(self: &Arc<Self>, peer: IpAddr, reason: &'static str) {
        let peer = canonical(peer);
        if !eligible_address(peer) {
            return;
        }
        let known = self.leases.lock().unwrap_or_else(|e| e.into_inner()).contains_key(&peer)
            || self.refused.lock().unwrap_or_else(|e| e.into_inner()).contains(&peer);
        if known {
            return self.touch(peer, reason);
        }
        let deadline = Instant::now() + Duration::from_secs(3);
        while !self.busy.lock().unwrap_or_else(|e| e.into_inner()).insert(peer) {
            if Instant::now() >= deadline {
                return;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        let action = plan(self.leases.lock().unwrap_or_else(|e| e.into_inner()).get(&peer), Instant::now(), self.lease);
        if action != Action::None {
            self.apply(peer, reason, action);
        }
        self.busy.lock().unwrap_or_else(|e| e.into_inner()).remove(&peer);
    }

    fn apply(&self, peer: IpAddr, reason: &str, action: Action) {
        let route = Command::new("ip").args(["-o", "route", "get", &peer.to_string()]).output().ok();
        let route = route.and_then(|o| parse_route(&String::from_utf8_lossy(&o.stdout)));
        let Some((device, on_link)) = route else { return };
        let zone = run(&[&format!("--get-zone-of-interface={device}")]).unwrap_or_default();
        let gateway = on_link && is_gateway(peer, &device);
        if !on_link || gateway || !TRUSTED_ZONES.contains(&zone.as_str()) {
            if self.refused.lock().unwrap_or_else(|e| e.into_inner()).insert(peer) {
                let why = if gateway {
                    "the network's router".to_string()
                } else if on_link {
                    format!("{device} is in zone {}", if zone.is_empty() { "none" } else { &zone })
                } else {
                    "routed".into()
                };
                log::info!("LAN access: not opening ports for {peer} ({why}); only on-link devices on a home/internal/work/trusted network get them");
            }
            return;
        }
        let rules = lease_rules(peer, &self.ports);
        if action == Action::Verify {
            let present = run(&[&format!("--zone={zone}"), &format!("--query-rich-rule={}", rules[0])]).ok().as_deref() == Some("yes");
            if present {
                if let Some(lease) = self.leases.lock().unwrap_or_else(|e| e.into_inner()).get_mut(&peer) {
                    lease.verified = Instant::now();
                }
                return;
            }
            log::info!("LAN access: rules for {peer} were dropped (firewalld reload?); reopening");
        }
        let renewing = self.leases.lock().unwrap_or_else(|e| e.into_inner()).contains_key(&peer);
        // A runtime rule's timeout can't be extended: replace it. Connections
        // already open are unaffected by the brief gap (connection tracking).
        let zone_arg = format!("--zone={zone}");
        let mut remove: Vec<String> = vec![zone_arg.clone()];
        remove.extend(rules.iter().map(|r| format!("--remove-rich-rule={r}")));
        let _ = run(&remove.iter().map(String::as_str).collect::<Vec<_>>());
        let mut add: Vec<String> = vec![zone_arg];
        add.extend(rules.iter().map(|r| format!("--add-rich-rule={r}")));
        add.push(format!("--timeout={}s", self.lease.as_secs()));
        match run(&add.iter().map(String::as_str).collect::<Vec<_>>()) {
            Ok(_) => {
                let now = Instant::now();
                self.leases.lock().unwrap_or_else(|e| e.into_inner()).insert(peer, Lease { zone: zone.clone(), renewed: now, verified: now });
                let minutes = self.lease.as_secs().div_ceil(60);
                if renewing {
                    log::debug!("LAN access: renewed {peer} on {zone} for {minutes} min ({reason})");
                } else {
                    log::info!("LAN access: opened {} port rules for {peer} on zone {zone} for {minutes} min ({reason})", rules.len());
                }
            }
            Err(error) => log::warn!("LAN access: could not open ports for {peer} on zone {zone}: {error}"),
        }
    }

    /// Closes every lease (Meteor is stopping). They would expire anyway.
    pub fn close_all(&self) {
        let leases: Vec<(IpAddr, Lease)> = self.leases.lock().unwrap_or_else(|e| e.into_inner()).drain().collect();
        for (peer, lease) in leases {
            let mut args = vec![format!("--zone={}", lease.zone)];
            args.extend(lease_rules(peer, &self.ports).iter().map(|r| format!("--remove-rich-rule={r}")));
            if run(&args.iter().map(String::as_str).collect::<Vec<_>>()).is_ok() {
                log::info!("LAN access: closed ports for {peer}");
            }
        }
    }
}

/// IPv4 addresses of this machine's interfaces (to join the mDNS group on each).
fn interface_addresses() -> Vec<Ipv4Addr> {
    let Ok(output) = Command::new("ip").args(["-o", "-4", "addr", "show", "up"]).output() else { return Vec::new() };
    String::from_utf8_lossy(&output.stdout)
        .lines()
        .filter_map(|line| {
            let words: Vec<&str> = line.split_whitespace().collect();
            let address = words.iter().position(|w| *w == "inet").and_then(|i| words.get(i + 1))?;
            address.split('/').next()?.parse::<Ipv4Addr>().ok()
        })
        .filter(|a| !a.is_loopback())
        .collect()
}

/// Watches for Quest scans: listens alongside the system's mDNS responder
/// (which answers them) and gives the scanning device a lease.
pub async fn watch_scans(access: Arc<LanAccess>) {
    use socket2::{Domain, Protocol, Socket, Type};
    let socket = (|| -> std::io::Result<tokio::net::UdpSocket> {
        let socket = Socket::new(Domain::IPV4, Type::DGRAM, Some(Protocol::UDP))?;
        socket.set_reuse_address(true)?;
        #[cfg(all(unix, not(any(target_os = "solaris", target_os = "illumos"))))]
        socket.set_reuse_port(true)?;
        socket.bind(&SocketAddr::from((Ipv4Addr::UNSPECIFIED, 5353)).into())?;
        socket.set_nonblocking(true)?;
        tokio::net::UdpSocket::from_std(socket.into())
    })();
    let socket = match socket {
        Ok(socket) => socket,
        Err(error) => {
            log::warn!("LAN access: can't watch for Quest scans on UDP 5353 ({error}); Meteor probes still open ports");
            return;
        }
    };
    let mut joined: HashSet<Ipv4Addr> = HashSet::new();
    let mut rejoin = tokio::time::interval(Duration::from_secs(60));
    let mut buffer = vec![0u8; 9000];
    loop {
        tokio::select! {
            _ = rejoin.tick() => {
                // Addresses change with DHCP and Wi-Fi reconnects; join new ones.
                let current: HashSet<Ipv4Addr> = interface_addresses().into_iter().collect();
                for address in current.difference(&joined) {
                    if let Err(error) = socket.join_multicast_v4(MDNS_GROUP, *address) {
                        log::debug!("LAN access: mDNS join on {address} failed: {error}");
                    }
                }
                joined = current;
            }
            received = socket.recv_from(&mut buffer) => {
                if let Ok((length, source)) = received {
                    if is_scan_query(&buffer[..length]) {
                        access.touch(source.ip(), "scan");
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn quest_query(name: &str, kind: u16) -> Vec<u8> {
        // Same layout as the Quest's MdnsBrowser::_build_ptr_query (QU bit set).
        let mut packet = vec![0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0];
        for label in name.split('.') {
            packet.push(label.len() as u8);
            packet.extend_from_slice(label.as_bytes());
        }
        packet.push(0);
        packet.extend_from_slice(&kind.to_be_bytes());
        packet.extend_from_slice(&[0x80, 0x01]);
        packet
    }

    #[test]
    fn recognizes_the_quest_scan_only() {
        assert!(is_scan_query(&quest_query("_nvstream._tcp.local", 12)));
        assert!(is_scan_query(&quest_query("_NVSTREAM._tcp.local", 255)));
        assert!(!is_scan_query(&quest_query("_googlecast._tcp.local", 12)));
        assert!(!is_scan_query(&quest_query("_nvstream._tcp.local", 1)));
        let mut response = quest_query("_nvstream._tcp.local", 12);
        response[2] = 0x84;
        assert!(!is_scan_query(&response), "answers are not scans");
        assert!(!is_scan_query(&[0; 5]));
        let truncated = quest_query("_nvstream._tcp.local", 12);
        assert!(!is_scan_query(&truncated[..truncated.len() - 6]));
    }

    #[test]
    fn follows_compressed_names_in_later_questions() {
        let mut packet = quest_query("_googlecast._tcp.local", 12);
        packet[5] = 2;
        // Second question: "_nvstream" + pointer to "_tcp.local" (offset 24).
        packet.push(9);
        packet.extend_from_slice(b"_nvstream");
        packet.extend_from_slice(&[0xc0, 24, 0, 12, 0, 1]);
        assert!(is_scan_query(&packet));
        let looped = [0u8, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0xc0, 12, 0, 12, 0, 1];
        assert!(!is_scan_query(&looped), "a pointer loop must not hang");
    }

    #[test]
    fn rules_cover_one_address_with_merged_ranges() {
        let ports = [
            (47900, Proto::Tcp), (47901, Proto::Tcp), (47910, Proto::Tcp), (47911, Proto::Tcp), (47912, Proto::Tcp),
            (47984, Proto::Tcp), (47902, Proto::Udp), (47998, Proto::Udp), (47999, Proto::Udp), (48000, Proto::Udp),
            (48002, Proto::Udp), (47984, Proto::Tcp),
        ];
        let rules = lease_rules("192.168.1.186".parse().unwrap(), &ports);
        assert_eq!(rules, [
            r#"rule family="ipv4" source address="192.168.1.186" port port="47900-47901" protocol="tcp" accept"#,
            r#"rule family="ipv4" source address="192.168.1.186" port port="47910-47912" protocol="tcp" accept"#,
            r#"rule family="ipv4" source address="192.168.1.186" port port="47984" protocol="tcp" accept"#,
            r#"rule family="ipv4" source address="192.168.1.186" port port="47902" protocol="udp" accept"#,
            r#"rule family="ipv4" source address="192.168.1.186" port port="47998-48000" protocol="udp" accept"#,
            r#"rule family="ipv4" source address="192.168.1.186" port port="48002" protocol="udp" accept"#,
        ]);
        let v6 = lease_rules("2600:4041::5".parse().unwrap(), &[(47910, Proto::Tcp)]);
        assert_eq!(v6, [r#"rule family="ipv6" source address="2600:4041::5" port port="47910" protocol="tcp" accept"#]);
    }

    #[test]
    fn only_lan_device_addresses_are_eligible() {
        assert_eq!(canonical("::ffff:192.168.1.186".parse().unwrap()), "192.168.1.186".parse::<IpAddr>().unwrap());
        assert!(eligible_address(canonical("::ffff:192.168.1.186".parse().unwrap())));
        assert!(eligible_address("2600:4041:5805:e800::42".parse().unwrap()));
        for address in ["127.0.0.1", "::1", "224.0.0.251", "0.0.0.0", "169.254.3.4", "fe80::1", "ff02::fb", "255.255.255.255"] {
            assert!(!eligible_address(address.parse().unwrap()), "{address}");
        }
        assert!(!eligible_address(canonical("::ffff:127.0.0.1".parse().unwrap())));
    }

    #[test]
    fn reads_device_and_on_link_from_routes() {
        assert_eq!(
            parse_route("192.168.1.186 dev wlo1 src 192.168.1.154 uid 1000 \\    cache "),
            Some(("wlo1".into(), true))
        );
        assert_eq!(parse_route("8.8.8.8 via 192.168.1.1 dev wlo1 src 192.168.1.154 uid 1000"), Some(("wlo1".into(), false)));
        assert_eq!(parse_route(""), None);
    }

    #[test]
    fn finds_the_router_among_default_routes() {
        let routes = "default via 192.168.1.1 dev wlo1 proto dhcp src 192.168.1.154 metric 600 \n\
                      default via fe80::2641:feff:fe98:7085 dev wlo1 proto ra metric 600 pref medium\n";
        assert_eq!(parse_gateways(routes), ["192.168.1.1".parse::<IpAddr>().unwrap(), "fe80::2641:feff:fe98:7085".parse().unwrap()]);
        assert!(!parse_gateways(routes).contains(&"192.168.1.186".parse().unwrap()));
        assert!(parse_gateways("").is_empty());
    }

    #[test]
    fn leases_renew_at_half_life_and_verify_periodically() {
        let length = Duration::from_secs(600);
        let now = Instant::now();
        assert_eq!(plan(None, now, length), Action::Grant);
        let fresh = Lease { zone: "home".into(), renewed: now, verified: now };
        assert_eq!(plan(Some(&fresh), now + Duration::from_secs(5), length), Action::None);
        assert_eq!(plan(Some(&fresh), now + Duration::from_secs(31), length), Action::Verify);
        assert_eq!(plan(Some(&fresh), now + Duration::from_secs(300), length), Action::Grant);
    }

    /// Real firewalld round trip on a TEST-NET address that cannot exist on
    /// the LAN: the lease rules appear, then expire by themselves.
    /// `cargo test lan_access -- --ignored` (needs firewalld and polkit rights).
    #[test]
    #[ignore]
    fn firewalld_lease_expires_by_itself() {
        let rules = lease_rules("192.0.2.77".parse().unwrap(), &[(47910, Proto::Tcp), (47911, Proto::Tcp), (48000, Proto::Udp)]);
        let mut add = vec!["--zone=home".to_string()];
        add.extend(rules.iter().map(|r| format!("--add-rich-rule={r}")));
        add.push("--timeout=3s".into());
        run(&add.iter().map(String::as_str).collect::<Vec<_>>()).unwrap();
        for rule in &rules {
            assert_eq!(run(&["--zone=home", &format!("--query-rich-rule={rule}")]).unwrap(), "yes");
        }
        std::thread::sleep(Duration::from_secs(5));
        for rule in &rules {
            assert_ne!(run(&["--zone=home", &format!("--query-rich-rule={rule}")]).ok().as_deref(), Some("yes"));
        }
    }
}
