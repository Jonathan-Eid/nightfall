//! The PC's monitors, identified in a way that survives connector renames.
//!
//! Connector names follow enumeration order, not the monitor: one ultrawide on
//! a dock came up as DP-3, DP-4 and DP-1 on different boots. Meteor reports each
//! connected monitor with an identity from its EDID (manufacturer, product and
//! serial), so the headset stores the monitor rather than the name and asks for
//! whatever connector it has now. The host's default display (sunshine.conf
//! `output_name`, read once when the host starts) is kept on the same identity.

use std::path::{Path, PathBuf};

#[derive(Clone, Debug, PartialEq)]
pub struct Display {
    /// The current connector, e.g. "DP-1"; what capture requests name.
    pub connector: String,
    /// Stable across renames: "GSM-7767-258352".
    pub id: String,
    /// Readable: the EDID monitor name, or "Built-in display" for a laptop panel.
    pub name: String,
    /// Showing something (has a CRTC), so it can be captured.
    pub enabled: bool,
}

struct Edid {
    vendor: String,
    product: u16,
    serial: u32,
    name: String,
    serial_text: String,
}

fn parse_edid(bytes: &[u8]) -> Option<Edid> {
    if bytes.len() < 128 || bytes[..8] != [0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0] {
        return None;
    }
    let packed = u16::from_be_bytes([bytes[8], bytes[9]]);
    let vendor: String = [10, 5, 0]
        .iter()
        .map(|shift| (((packed >> shift) & 31) as u8 + b'A' - 1) as char)
        .collect();
    if !vendor.chars().all(|c| c.is_ascii_uppercase()) {
        return None;
    }
    let mut edid = Edid {
        vendor,
        product: u16::from_le_bytes([bytes[10], bytes[11]]),
        serial: u32::from_le_bytes([bytes[12], bytes[13], bytes[14], bytes[15]]),
        name: String::new(),
        serial_text: String::new(),
    };
    for block in bytes[54..126].chunks(18) {
        if block[..3] != [0, 0, 0] {
            continue;
        }
        let text: String = block[5..18]
            .iter()
            .take_while(|&&b| b != b'\n')
            .map(|&b| b as char)
            .filter(|c| c.is_ascii_graphic() || *c == ' ')
            .collect::<String>()
            .trim()
            .to_string();
        match block[3] {
            0xfc => edid.name = text,
            0xff => edid.serial_text = text,
            _ => {}
        }
    }
    Some(edid)
}

fn built_in(connector: &str) -> bool {
    ["eDP-", "LVDS-", "DSI-"].iter().any(|prefix| connector.starts_with(prefix))
}

fn describe(connector: &str, edid: Option<&[u8]>, enabled: bool) -> Display {
    let parsed = edid.and_then(parse_edid);
    let id = match &parsed {
        Some(e) => {
            let serial = if !e.serial_text.is_empty() {
                e.serial_text.clone()
            } else {
                e.serial.to_string()
            };
            format!("{}-{:04X}-{}", e.vendor, e.product, serial)
        }
        // Without an EDID the name is all there is.
        None => format!("connector-{connector}"),
    };
    let name = match &parsed {
        Some(e) if !e.name.is_empty() && !built_in(connector) => e.name.clone(),
        _ if built_in(connector) => "Built-in display".into(),
        Some(e) => format!("{} {:04X}", e.vendor, e.product),
        None => connector.to_string(),
    };
    Display { connector: connector.into(), id, name, enabled }
}

/// Connected monitors under a DRM sysfs class directory, in connector order.
/// Identical monitors without serials get their connector appended, so ids
/// stay unique.
fn list_in(root: &Path) -> Vec<Display> {
    let Ok(entries) = std::fs::read_dir(root) else { return Vec::new() };
    let mut displays: Vec<Display> = entries
        .filter_map(Result::ok)
        .filter_map(|entry| {
            let file = entry.file_name().into_string().ok()?;
            // card0-DP-1; skip card0 itself and render nodes.
            let (card, connector) = file.split_once('-')?;
            if !card.starts_with("card") || connector.starts_with("Writeback") {
                return None;
            }
            let path = entry.path();
            let status = std::fs::read_to_string(path.join("status")).ok()?;
            if status.trim() != "connected" {
                return None;
            }
            let enabled = std::fs::read_to_string(path.join("enabled")).is_ok_and(|e| e.trim() == "enabled");
            let edid = std::fs::read(path.join("edid")).ok();
            Some(describe(connector, edid.as_deref(), enabled))
        })
        .collect();
    displays.sort_by(|a, b| a.connector.cmp(&b.connector));
    let ids: Vec<String> = displays.iter().map(|d| d.id.clone()).collect();
    for display in &mut displays {
        if ids.iter().filter(|id| **id == display.id).count() > 1 {
            display.id = format!("{}@{}", display.id, display.connector);
        }
    }
    displays
}

pub fn list() -> Vec<Display> {
    if cfg!(target_os = "linux") { list_in(Path::new("/sys/class/drm")) } else { Vec::new() }
}

/// The host's default monitor: the remembered identity wherever it is now,
/// else whatever the configured connector shows. Identity first, because after
/// a rename the old connector name can belong to a different monitor.
fn default_display<'a>(displays: &'a [Display], output_name: Option<&str>, remembered: Option<&str>) -> Option<&'a Display> {
    remembered
        .and_then(|id| displays.iter().find(|d| d.enabled && d.id == id))
        .or_else(|| output_name.and_then(|name| displays.iter().find(|d| d.enabled && d.connector == name)))
}

fn remembered_path() -> Option<PathBuf> {
    let state = std::env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".local/state")))?;
    Some(state.join("nightfall-meteor/default-display"))
}

fn conf_value<'a>(conf: &'a str, key: &str) -> Option<&'a str> {
    conf.lines()
        .filter(|line| !line.trim_start().starts_with('#'))
        .filter_map(|line| line.split_once('='))
        .find(|(k, _)| k.trim() == key)
        .map(|(_, v)| v.trim())
        .filter(|v| !v.is_empty())
}

/// Keeps the host's default display on the same monitor across renames:
/// remembers the identity behind `output_name`, and points `output_name` at
/// that monitor's current connector when it moved. Returns the default.
/// Takes effect for the host at its next start; clients get it at once from
/// `report`.
fn sync_default_in(conf_path: &Path, remembered_path: &Path, displays: &[Display]) -> Option<Display> {
    let conf = std::fs::read_to_string(conf_path).ok()?;
    let output_name = conf_value(&conf, "output_name");
    let remembered = std::fs::read_to_string(remembered_path).ok().map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
    let chosen = default_display(displays, output_name, remembered.as_deref())?.clone();
    if remembered.as_deref() != Some(chosen.id.as_str()) {
        if let Some(parent) = remembered_path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        if std::fs::write(remembered_path, format!("{}\n", chosen.id)).is_ok() {
            log::info!("Default display is {} ({}, {})", chosen.name, chosen.connector, chosen.id);
        }
    }
    if output_name != Some(chosen.connector.as_str()) {
        let text = crate::host::instance::render_config(&conf, &[("output_name", chosen.connector.clone())], &[]);
        match std::fs::write(conf_path, text) {
            Ok(()) => log::info!(
                "Default display {} moved to {}; host output_name updated (was {})",
                chosen.name,
                chosen.connector,
                output_name.unwrap_or("unset")
            ),
            Err(error) => log::warn!("Can't update output_name in {}: {error}", conf_path.display()),
        }
    }
    Some(chosen)
}

pub fn sync_default(conf_path: &Path, displays: &[Display]) -> Option<Display> {
    sync_default_in(conf_path, &remembered_path()?, displays)
}

/// The `displays` entry of Meteor's discovery answer.
pub fn report(displays: &[Display], default: Option<&Display>) -> serde_json::Value {
    serde_json::Value::Array(
        displays
            .iter()
            .map(|d| {
                serde_json::json!({
                    "id": d.id,
                    "connector": d.connector,
                    "name": d.name,
                    "enabled": d.enabled,
                    "default": default.is_some_and(|x| x.id == d.id),
                })
            })
            .collect(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn edid(vendor: &str, product: u16, serial: u32, name: &str, serial_text: &str) -> Vec<u8> {
        let mut e = vec![0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0];
        let v: Vec<u16> = vendor.bytes().map(|b| (b - b'A' + 1) as u16).collect();
        e.extend(((v[0] << 10) | (v[1] << 5) | v[2]).to_be_bytes());
        e.extend(product.to_le_bytes());
        e.extend(serial.to_le_bytes());
        e.resize(54, 0);
        for (tag, text) in [(0xfc, name), (0xff, serial_text)] {
            let mut block = vec![0, 0, 0, tag, 0];
            let mut t = text.as_bytes().to_vec();
            t.push(b'\n');
            t.resize(13, b' ');
            block.extend(t);
            e.extend(block);
        }
        e.resize(128, 0);
        e
    }

    fn connector(root: &Path, name: &str, edid: Option<Vec<u8>>, enabled: bool) {
        let dir = root.join(format!("card0-{name}"));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("status"), "connected\n").unwrap();
        std::fs::write(dir.join("enabled"), if enabled { "enabled\n" } else { "disabled\n" }).unwrap();
        std::fs::write(dir.join("edid"), edid.unwrap_or_default()).unwrap();
    }

    fn scratch(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("meteor-displays-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn identity_follows_the_monitor_not_the_connector() {
        let root = scratch("rename");
        let lg = edid("GSM", 0x7767, 258352, "LG ULTRAWIDE", "");
        connector(&root, "DP-3", Some(lg.clone()), true);
        let before = list_in(&root);
        std::fs::remove_dir_all(root.join("card0-DP-3")).unwrap();
        connector(&root, "DP-1", Some(lg), true);
        let after = list_in(&root);
        assert_eq!(before[0].id, "GSM-7767-258352");
        assert_eq!(after[0].id, before[0].id);
        assert_eq!((after[0].connector.as_str(), after[0].name.as_str()), ("DP-1", "LG ULTRAWIDE"));
    }

    #[test]
    fn lists_connected_monitors_with_readable_names() {
        let root = scratch("list");
        connector(&root, "eDP-1", Some(edid("SDC", 0x41ba, 65441, "", "")), true);
        connector(&root, "HDMI-A-1", Some(edid("ACR", 0x0cb8, 878763044, "XV242 F", "13460DC244200")), true);
        connector(&root, "DP-2", None, false);
        let dir = root.join("card0-DP-5");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("status"), "disconnected\n").unwrap();
        std::fs::create_dir_all(root.join("card0")).unwrap();
        std::fs::create_dir_all(root.join("renderD128")).unwrap();
        let displays = list_in(&root);
        let summary: Vec<_> = displays.iter().map(|d| (d.connector.as_str(), d.id.as_str(), d.name.as_str(), d.enabled)).collect();
        assert_eq!(summary, [
            ("DP-2", "connector-DP-2", "DP-2", false),
            ("HDMI-A-1", "ACR-0CB8-13460DC244200", "XV242 F", true),
            ("eDP-1", "SDC-41BA-65441", "Built-in display", true),
        ]);
    }

    #[test]
    fn identical_monitors_without_serials_stay_distinct() {
        let root = scratch("twins");
        connector(&root, "DP-1", Some(edid("DEL", 0x1234, 0, "DELL P2419H", "")), true);
        connector(&root, "DP-2", Some(edid("DEL", 0x1234, 0, "DELL P2419H", "")), true);
        let ids: Vec<_> = list_in(&root).into_iter().map(|d| d.id).collect();
        assert_eq!(ids, ["DEL-1234-0@DP-1", "DEL-1234-0@DP-2"]);
    }

    #[test]
    fn rejects_garbage_edid() {
        assert!(parse_edid(&[0; 128]).is_none());
        assert!(parse_edid(&[0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0]).is_none());
    }

    fn display(connector: &str, id: &str) -> Display {
        Display { connector: connector.into(), id: id.into(), name: id.into(), enabled: true }
    }

    #[test]
    fn default_display_follows_its_identity_through_renames() {
        let root = scratch("default");
        let (conf, remembered) = (root.join("sunshine.conf"), root.join("state/default-display"));
        std::fs::write(&conf, "port = 47989\noutput_name = DP-3\n").unwrap();
        // First seen on DP-3: the identity is remembered, the conf is left alone.
        let boot1 = [display("DP-3", "LG"), display("eDP-1", "PANEL")];
        assert_eq!(sync_default_in(&conf, &remembered, &boot1).unwrap().id, "LG");
        assert_eq!(std::fs::read_to_string(&remembered).unwrap().trim(), "LG");
        assert_eq!(std::fs::read_to_string(&conf).unwrap(), "port = 47989\noutput_name = DP-3\n");
        // Renamed: the conf follows the monitor, even though another monitor
        // now owns the old name.
        let boot2 = [display("DP-1", "LG"), display("DP-3", "OTHER"), display("eDP-1", "PANEL")];
        assert_eq!(sync_default_in(&conf, &remembered, &boot2).unwrap().connector, "DP-1");
        assert_eq!(std::fs::read_to_string(&conf).unwrap(), "port = 47989\noutput_name = DP-1\n");
        // Unplugged: nothing is guessed and the preference is kept.
        let boot3 = [display("eDP-1", "PANEL")];
        assert!(sync_default_in(&conf, &remembered, &boot3).is_none());
        assert_eq!(std::fs::read_to_string(&remembered).unwrap().trim(), "LG");
        assert_eq!(conf_value(&std::fs::read_to_string(&conf).unwrap(), "output_name"), Some("DP-1"));
    }

    #[test]
    fn report_marks_the_default() {
        let displays = [display("DP-1", "LG"), display("eDP-1", "PANEL")];
        let value = report(&displays, Some(&displays[0]));
        assert_eq!(value[0]["default"], true);
        assert_eq!(value[1]["default"], false);
        assert_eq!(value[0]["connector"], "DP-1");
    }
}
