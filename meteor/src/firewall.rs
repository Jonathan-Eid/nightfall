//! Checks that the firewall lets the Quest reach Meteor. A blocked port is
//! silent: the Quest doesn't find Meteor and quietly uses on-device depth,
//! so the tray says so.
//!
//! firewalld is queried without privileges: the `nightfall-usb` zone when
//! the USB link has one, else the zone of the interface the default route
//! uses. ufw's rules need root to read, so an active ufw is reported as
//! unknown. When the Quest needs ports, Meteor opens them for the headset
//! specifically: permanent source-scoped rich rules for its link-local subnet
//! (same style as the rules already in use for desktop streaming), applied
//! directly — this desktop's polkit policy lets the user manage firewalld
//! without prompts. On hosts without that policy the same commands fall back
//! to `pkexec`, which still asks. With a `nightfall-usb` zone the permanent
//! rules stay on the USB link: otherwise every network the PC joins would
//! accept them from its IPv6 neighbours. Wi-Fi/Ethernet access is opened per
//! device on demand instead (lan_access.rs).
//!
//! On Windows, Firewall-Meteor.ps1 beside the executable does both: Setup
//! runs it elevated to add the rules, and `-Check` reads them without rights.

use std::process::Command;

use crate::ports::{CHANNELS, PortMap, Proto};

/// The ports the Quest connects to, by protocol. `host` adds the host's
/// own ports, for a host Meteor runs (pairing goes to it directly).
pub fn ports(map: &PortMap, side: crate::config::SidePorts, host: bool) -> Vec<(u16, Proto)> {
    let mut ports = vec![(side.discovery, Proto::Tcp), (side.depth, Proto::Tcp), (side.mic, Proto::Udp)];
    ports.extend(CHANNELS.iter().map(|c| (map.meteor(*c), c.proto)));
    if host {
        ports.extend(CHANNELS.iter().map(|c| (map.sunshine(*c), c.proto)));
    }
    ports.sort_by_key(|&(port, proto)| (proto == Proto::Udp, port));
    ports
}

/// Configured XR uses a small fixed TCP set; local runtime IPC stays loopback.
pub fn ports_with_xr(map: &PortMap, side: crate::config::SidePorts, host: bool, xr: Option<(u16, u16, u16)>) -> Vec<(u16, Proto)> {
    let mut result = ports(map, side, host);
    if let Some((control, video, tracking)) = xr {
        result.extend([control, video, tracking].map(|port| (port, Proto::Tcp)));
        result.sort_by_key(|&(port, proto)| (proto == Proto::Udp, port));
        result.dedup();
    }
    result
}

fn spec((port, proto): (u16, Proto)) -> String {
    format!("{port}/{}", if proto == Proto::Tcp { "tcp" } else { "udp" })
}

#[derive(Clone, Debug, PartialEq)]
pub enum Status {
    Checking,
    /// No firewall, or every port is open.
    Open,
    /// firewalld blocks these in this zone.
    Blocked { zone: String, ports: Vec<(u16, Proto)> },
    /// ufw is active; its rules can't be read without root.
    Ufw,
    /// Windows Firewall has no rule letting the Quest in, or blocks it.
    #[cfg_attr(not(windows), allow(dead_code))]
    Windows { reason: String },
}

fn run(cmd: &str, args: &[&str]) -> Option<String> {
    let out = Command::new(cmd).args(args).output().ok()?;
    out.status.success().then(|| String::from_utf8_lossy(&out.stdout).trim().to_string())
}

/// Queries the firewall. Takes a few hundred milliseconds.
pub fn check(ports: &[(u16, Proto)]) -> Status {
    #[cfg(windows)]
    {
        let _ = ports;
        windows::check()
    }
    #[cfg(not(windows))]
    check_unix(ports)
}

#[cfg_attr(windows, allow(dead_code))]
fn check_unix(ports: &[(u16, Proto)]) -> Status {
    if run("firewall-cmd", &["--state"]).as_deref() == Some("running") {
        let zone = checked_zone();
        if run("firewall-cmd", &["--permanent", &format!("--zone={zone}"), "--get-target"]).as_deref() == Some("ACCEPT") {
            return Status::Open;
        }
        let services: Vec<String> = run("firewall-cmd", &[&format!("--zone={zone}"), "--list-services"])
            .unwrap_or_default()
            .split_whitespace()
            .map(str::to_string)
            .collect();
        let service_ports: Vec<String> = services
            .iter()
            .filter_map(|s| run("firewall-cmd", &[&format!("--info-service={s}")]))
            .flat_map(|info| {
                info.lines()
                    .find_map(|l| l.trim().strip_prefix("ports:").map(|p| p.split_whitespace().map(str::to_string).collect::<Vec<_>>()))
                    .unwrap_or_default()
            })
            .collect();
        let rich_rules = run("firewall-cmd", &[&format!("--zone={zone}"), "--list-rich-rules"]).unwrap_or_default();
        let blocked: Vec<(u16, Proto)> = ports
            .iter()
            .copied()
            .filter(|&p| {
                // --query-port understands the zone's port ranges, but not
                // source-scoped rich rules; read those directly.
                let open = run("firewall-cmd", &[&format!("--zone={zone}"), &format!("--query-port={}", spec(p))]).as_deref() == Some("yes");
                !open && !service_ports.iter().any(|s| covers(s, p)) && !covered_by_rich_rule(&rich_rules, p)
            })
            .collect();
        return if blocked.is_empty() { Status::Open } else { Status::Blocked { zone, ports: blocked } };
    }
    if run("systemctl", &["is-active", "--quiet", "ufw"]).is_some() {
        return Status::Ufw;
    }
    Status::Open
}

/// The zone of the default route's interface, else the default zone.
fn zone() -> String {
    let device = run("ip", &["-o", "route", "get", "1.1.1.1"])
        .and_then(|r| r.split_whitespace().skip_while(|w| *w != "dev").nth(1).map(str::to_string));
    device
        .and_then(|d| run("firewall-cmd", &[&format!("--get-zone-of-interface={d}")]))
        .or_else(|| run("firewall-cmd", &["--get-default-zone"]))
        .unwrap_or_else(|| "public".into())
}

/// Whether firewalld knows the USB link's zone. `--get-zones`, not
/// `--list-zones`: the latter can omit a custom zone.
fn usb_zone_exists() -> bool {
    run("firewall-cmd", &["--get-zones"]).is_some_and(|z| has_usb_zone(&z))
}

fn has_usb_zone(zones: &str) -> bool {
    zones.split_whitespace().any(|z| z == "nightfall-usb")
}

/// The zone whose rules decide whether the headset gets in: the USB link's
/// own zone when it has one, else the default route's zone.
fn checked_zone() -> String {
    if usb_zone_exists() { "nightfall-usb".into() } else { zone() }
}

/// The link the Quest rides on: its zone gets the scoped rules, e.g.
/// `nightfall-usb` for a USB tether. The checked zone is the fallback.
fn target_zones(checked_zone: &str) -> Vec<String> {
    target_zones_for(checked_zone, usb_zone_exists())
}

fn target_zones_for(checked_zone: &str, usb_zone: bool) -> Vec<String> {
    if usb_zone {
        return vec!["nightfall-usb".into()];
    }
    vec![checked_zone.to_string()]
}

/// A firewalld rich rule accepting one port from the headset's link-local
/// subnet only (same prefix the streaming rules already use).
fn rich_rule((port, proto): (u16, Proto)) -> String {
    format!(
        "rule family=\"ipv6\" source address=\"fe80::/64\" port port=\"{port}\" protocol=\"{}\" accept",
        if proto == Proto::Tcp { "tcp" } else { "udp" }
    )
}

/// Whether a `--list-rich-rules` dump already accepts this port.
fn covered_by_rich_rule(rules: &str, (port, proto): (u16, Proto)) -> bool {
    let proto = if proto == Proto::Tcp { "tcp" } else { "udp" };
    rules
        .lines()
        .any(|l| l.contains(&format!("port=\"{port}\"")) && l.contains(&format!("protocol=\"{proto}\"")) && l.trim_end().ends_with(" accept"))
}

/// Whether a service's `1025-65535/udp` or `48010/tcp` covers a port.
fn covers(service_port: &str, (port, proto): (u16, Proto)) -> bool {
    let Some((range, p)) = service_port.split_once('/') else { return false };
    if p != if proto == Proto::Tcp { "tcp" } else { "udp" } {
        return false;
    }
    let (lo, hi) = range.split_once('-').unwrap_or((range, range));
    matches!((lo.parse::<u16>(), hi.parse::<u16>()), (Ok(lo), Ok(hi)) if (lo..=hi).contains(&port))
}

/// Opens the ports for the headset: source-scoped rich rules on the headset
/// link (same style as the desktop streaming rules). Runs directly when
/// polkit permits; falls back to pkexec otherwise. Blocks until done.
pub fn allow(status: &Status, ports: &[(u16, Proto)]) -> Result<(), String> {
    #[cfg(windows)]
    if let Status::Windows { .. } = status {
        return windows::allow();
    }
    match status {
        Status::Blocked { zone, ports } => {
            let rich: Vec<String> = ports.iter().map(|&p| rich_rule(p)).collect();
            // Prefer the direct calls (polkit authorizes the user's own
            // session); fall back to pkexec where that policy is absent.
            let zones = target_zones(zone);
            let adds: Vec<String> = zones
                .iter()
                .flat_map(|z| rich.iter().map(move |r| format!("firewall-cmd --permanent --zone={z} --add-rich-rule='{r}'")))
                .collect();
            let script = format!("{} && firewall-cmd --reload", adds.join(" && "));
            log::info!("Opening the firewall (headset-scoped): {script}");
            let direct = Command::new("sh")
                .args(["-c", &script])
                .status();
            if direct.map(|st| st.success()).unwrap_or(false) {
                return Ok(());
            }
            log::warn!("Direct firewall change failed; asking through pkexec");
            let status = Command::new("pkexec").args(["sh", "-c", &script]).status().map_err(|e| format!("pkexec: {e}"))?;
            if status.success() { Ok(()) } else { Err(format!("the firewall change didn't happen ({status})")) }
        }
        Status::Ufw => {
            let rules: Vec<String> = ports.iter().map(|&p| format!("ufw allow {}", spec(p))).collect();
            let script = rules.join(" && ");
            log::info!("Opening the firewall: {script}");
            let status = Command::new("pkexec").args(["sh", "-c", &script]).status().map_err(|e| format!("pkexec: {e}"))?;
            if status.success() { Ok(()) } else { Err(format!("the firewall change didn't happen ({status})")) }
        }
        _ => Ok(()),
    }
}

/// Firewall-Meteor.ps1 -Check prints "open" or "blocked: <reason>".
#[cfg_attr(not(windows), allow(dead_code))]
fn parse_windows_check(line: &str) -> Status {
    match line.strip_prefix("blocked:") {
        Some(reason) => Status::Windows { reason: reason.trim().to_string() },
        None => Status::Open,
    }
}

#[cfg(windows)]
mod windows {
    use std::os::windows::process::CommandExt;
    use std::path::PathBuf;
    use std::process::{Command, Stdio};

    use super::Status;

    const CREATE_NO_WINDOW: u32 = 0x0800_0000;

    fn script() -> Option<PathBuf> {
        let path = std::env::current_exe().ok()?.parent()?.join("Firewall-Meteor.ps1");
        path.is_file().then_some(path)
    }

    fn powershell() -> Command {
        let mut command = Command::new("powershell.exe");
        command.creation_flags(CREATE_NO_WINDOW).stdin(Stdio::null());
        command
    }

    /// A development build has no script beside it; it can't tell, so says open.
    pub fn check() -> Status {
        let Some(script) = script() else { return Status::Open };
        let output = powershell()
            .args(["-NoProfile", "-ExecutionPolicy", "Bypass", "-File"])
            .arg(&script)
            .arg("-Check")
            .stderr(Stdio::null())
            .output();
        let Ok(output) = output else { return Status::Open };
        let text = String::from_utf8_lossy(&output.stdout);
        let line = text.lines().map(str::trim).find(|l| *l == "open" || l.starts_with("blocked:"));
        super::parse_windows_check(line.unwrap_or("open"))
    }

    /// Adds the rules through UAC. Blocks until the user answers.
    pub fn allow() -> Result<(), String> {
        let script = script().ok_or("Firewall-Meteor.ps1 is missing beside Meteor; reinstall Meteor")?;
        let quoted = script.display().to_string().replace('\'', "''");
        let command = format!(
            "$p = Start-Process powershell.exe -Verb RunAs -Wait -PassThru -WindowStyle Hidden \
             -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File','\"{quoted}\"'; exit $p.ExitCode"
        );
        log::info!("Adding Meteor's Windows Firewall rules (asks for administrator rights)");
        let status = powershell().args(["-NoProfile", "-Command", &command]).status().map_err(|e| format!("powershell: {e}"))?;
        if status.success() { Ok(()) } else { Err(format!("the firewall rules weren't added ({status})")) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lists_the_default_ports() {
        let map = PortMap::new(47989, 1000).unwrap();
        let side = crate::config::Config::default().side_ports(47989);
        let specs: Vec<String> = ports(&map, side, false).into_iter().map(spec).collect();
        assert_eq!(
            specs,
            ["47900/tcp", "47901/tcp", "48984/tcp", "48989/tcp", "49010/tcp", "47902/udp", "48998/udp", "48999/udp", "49000/udp", "49002/udp"]
        );
        let with_host: Vec<String> = ports(&map, side, true).into_iter().map(spec).collect();
        assert_eq!(with_host.len(), 17);
        assert!(with_host.contains(&"47989/tcp".to_string()) && with_host.contains(&"47998/udp".to_string()));
    }

    #[test]
    fn xr_firewall_ports_are_exact_and_optional() {
        let map = PortMap::new(47989, 1000).unwrap();
        let side = crate::config::SidePorts { discovery: 47900, depth: 47901, mic: 47902 };
        assert_eq!(ports_with_xr(&map, side, false, None), ports(&map, side, false));
        let configured = ports_with_xr(&map, side, false, Some((47910, 47911, 47912)));
        for port in [47910, 47911, 47912] { assert!(configured.contains(&(port, Proto::Tcp))); }
        assert_eq!(configured.len(), ports(&map, side, false).len() + 3);
    }

    #[test]
    fn reads_the_windows_check() {
        assert_eq!(parse_windows_check("open"), Status::Open);
        assert_eq!(
            parse_windows_check("blocked: no rule allows Nightfall Meteor on Public networks"),
            Status::Windows { reason: "no rule allows Nightfall Meteor on Public networks".into() }
        );
    }

    #[test]
    fn rich_rules_are_headset_scoped_and_recognized() {
        let rule = rich_rule((47910, Proto::Tcp));
        assert!(rule.contains("source address=\"fe80::/64\""));
        assert!(rule.contains("port=\"47910\"") && rule.contains("protocol=\"tcp\""));
        let rules = format!("{}\n{}", rule,
            "rule family=\"ipv6\" source address=\"fe80::/64\" port port=\"48002\" protocol=\"udp\" accept");
        assert!(covered_by_rich_rule(&rules, (47910, Proto::Tcp)));
        assert!(covered_by_rich_rule(&rules, (48002, Proto::Udp)));
        assert!(!covered_by_rich_rule(&rules, (47911, Proto::Tcp)));
        assert!(!covered_by_rich_rule(&rules, (47910, Proto::Udp)));
    }

    #[test]
    fn permanent_headset_rules_stay_on_the_usb_link() {
        assert!(has_usb_zone("block dmz drop home nightfall-usb public trusted"));
        assert!(!has_usb_zone("block home public nightfall-usb-old"));
        // Never the Wi-Fi zone too: it would accept them on every network.
        assert_eq!(target_zones_for("public", true), ["nightfall-usb"]);
        assert_eq!(target_zones_for("nightfall-usb", true), ["nightfall-usb"]);
        assert_eq!(target_zones_for("public", false), ["public"]);
    }

    #[test]
    fn service_ranges_cover_ports() {
        assert!(covers("1025-65535/udp", (48998, Proto::Udp)));
        assert!(!covers("1025-65535/udp", (48998, Proto::Tcp)));
        assert!(covers("47900/tcp", (47900, Proto::Tcp)));
        assert!(!covers("22/tcp", (47900, Proto::Tcp)));
    }
}
