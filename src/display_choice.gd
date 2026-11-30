extends RefCounted
## Picks the PC monitor to stream by identity, not connector name.
##
## Connector names (DP-1, DP-3, ...) follow enumeration order and change
## between boots and replugs: one ultrawide on a dock was DP-3, DP-4 and DP-1.
## Meteor reports each connected monitor's EDID identity with its current
## connector (meteor/src/displays.rs, the `displays` entry of /meteor). The
## headset keeps the identity and captures whatever connector it has now.

const MAX_ID := 128
const MAX_CONNECTOR := 64

## Meteor's `displays`, checked: [{id, connector, name, enabled, default}].
static func parse(info: Dictionary) -> Array:
	var displays: Array = []
	var raw = info.get("displays", [])
	if not raw is Array:
		return displays
	for entry in raw:
		if not entry is Dictionary:
			continue
		var id := str(entry.get("id", ""))
		var connector := str(entry.get("connector", ""))
		if id.is_empty() or connector.is_empty() or id.length() > MAX_ID or connector.length() > MAX_CONNECTOR:
			continue
		var name := str(entry.get("name", ""))
		displays.append({
			"id": id,
			"connector": connector,
			"name": name if not name.is_empty() else connector,
			"enabled": entry.get("enabled", true) == true,
			"default": entry.get("default", false) == true,
		})
	return displays

## The connector to capture for the saved choice, plus the choice to keep:
## {"connector": "" lets the host use its own default, "id", "name"}. A chosen
## monitor that is away stays the preference while the default streams.
static func resolve(displays: Array, chosen_id: String, chosen_name: String) -> Dictionary:
	if displays.is_empty():
		# An older Meteor (or none): the saved name is all there is.
		return {"connector": chosen_name, "id": chosen_id, "name": chosen_name}
	var live := displays.filter(func(d): return d.enabled)
	var keep_id := chosen_id
	var keep_name := chosen_name
	if not chosen_id.is_empty():
		for display in live:
			if display.id == chosen_id:
				return {"connector": display.connector, "id": display.id, "name": display.connector}
	elif not chosen_name.is_empty():
		# Saved before identities existed: adopt the monitor that has the name now.
		for display in live:
			if display.connector == chosen_name:
				return {"connector": display.connector, "id": display.id, "name": display.connector}
		# Gone, and with no identity it could later name a different monitor.
		keep_name = ""
	for display in live:
		if display.default:
			return {"connector": display.connector, "id": keep_id, "name": keep_name}
	return {"connector": "", "id": keep_id, "name": keep_name}

## One entry per monitor that can be streamed: {id, connector, text}.
static func buttons(displays: Array) -> Array:
	var entries: Array = []
	for display in displays:
		if display.enabled:
			entries.append({"id": display.id, "connector": display.connector,
				"text": "%s\n%s" % [display.name, display.connector] if display.name != display.connector else display.connector})
	return entries
