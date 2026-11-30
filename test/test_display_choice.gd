extends SceneTree
## Monitors are chosen by identity: connector names change between boots
## (the user's ultrawide was DP-3, DP-4 and then DP-1).
const DisplayChoice = preload("res://src/display_choice.gd")

func _init() -> void:
	var info: Dictionary = JSON.parse_string("""{"displays": [
		{"id": "GSM-7767-258352", "connector": "DP-1", "name": "LG ULTRAWIDE", "enabled": true, "default": true},
		{"id": "ACR-0CB8-13460DC244200", "connector": "HDMI-A-1", "name": "XV242 F", "enabled": true, "default": false},
		{"id": "SDC-41BA-65441", "connector": "eDP-1", "name": "Built-in display", "enabled": true, "default": false},
		{"id": "connector-DP-2", "connector": "DP-2", "name": "DP-2", "enabled": false, "default": false},
		{"id": "", "connector": "DP-9"}, {"id": "X", "connector": ""}, "junk", 7
	]}""")
	var displays := DisplayChoice.parse(info)
	assert(displays.size() == 4, "malformed entries are dropped")
	assert(DisplayChoice.parse({}).is_empty())
	assert(DisplayChoice.parse({"displays": "DP-1"}).is_empty())

	# The chosen monitor is streamed on whatever connector it has now.
	var choice := DisplayChoice.resolve(displays, "GSM-7767-258352", "DP-3")
	assert(choice.connector == "DP-1")
	assert(choice.id == "GSM-7767-258352" and choice.name == "DP-1", "the remembered name follows the monitor")

	# A choice saved before identities adopts the monitor that has that name now.
	choice = DisplayChoice.resolve(displays, "", "HDMI-A-1")
	assert(choice.connector == "HDMI-A-1" and choice.id == "ACR-0CB8-13460DC244200")

	# A stale old-style name (DP-3 is gone) is dropped rather than kept: it
	# carries no identity and could later name a different monitor. The host's
	# default monitor streams instead.
	choice = DisplayChoice.resolve(displays, "", "DP-3")
	assert(choice.connector == "DP-1" and choice.id == "" and choice.name == "")

	# A chosen monitor that is unplugged or switched off stays the preference;
	# this session streams the default.
	choice = DisplayChoice.resolve(displays, "connector-DP-2", "DP-2")
	assert(choice.connector == "DP-1" and choice.id == "connector-DP-2" and choice.name == "DP-2")
	choice = DisplayChoice.resolve(displays, "DEL-1234-0", "DP-5")
	assert(choice.connector == "DP-1" and choice.id == "DEL-1234-0")

	# Nothing chosen: the host's default, named explicitly so a renamed default
	# still works before the host restarts.
	assert(DisplayChoice.resolve(displays, "", "").connector == "DP-1")
	var no_default := displays.map(func(d): var c: Dictionary = d.duplicate(); c.default = false; return c)
	assert(DisplayChoice.resolve(no_default, "", "").connector == "", "no default: let the host decide")

	# An older Meteor without a display list: the saved name is all there is.
	choice = DisplayChoice.resolve([], "GSM-7767-258352", "DP-1")
	assert(choice.connector == "DP-1" and choice.id == "GSM-7767-258352")

	# Buttons: live monitors only, readable names with the connector beneath.
	var buttons := DisplayChoice.buttons(displays)
	assert(buttons.size() == 3)
	assert(buttons[0].text == "LG ULTRAWIDE\nDP-1" and buttons[0].id == "GSM-7767-258352")
	assert(buttons[2].text == "Built-in display\neDP-1")
	print("display_choice: ok")
	quit()
