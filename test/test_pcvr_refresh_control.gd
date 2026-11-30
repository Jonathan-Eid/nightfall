extends SceneTree
const Refresh = preload("res://src/pcvr_refresh_control.gd")
const Video = preload("res://src/pcvr_stream_settings.gd")
const Timing = preload("res://src/pcvr_timing_policy.gd")
class ControlState extends RefCounted:
	signal changed
	var encoder_capabilities := {"refresh_rates": [20.0, 60.0, 72.0, 90.0, 120.0]}
class Harness extends Refresh:
	var rates := [72.0, 80.0, 90.0, 120.0]
	func _display_rates() -> Array: return rates
## Records what the shared in-menu choices popup was asked to show.
class ChoicesPopup extends RefCounted:
	var title := ""
	var choices: Array = []
	var current: Variant
	var commit: Callable
	var note := ""
	func open_choices(title_text: String, values: Array, selected: Variant, on_commit: Callable, note_text: String = "") -> void:
		title = title_text
		choices = values
		current = selected
		commit = on_commit
		note = note_text
class UIState extends RefCounted:
	var _pcvr_page
	var _pcvr_resolution_btn
	var _settings_popup
class DelayedOwner extends Node:
	var ui_controller

func _enabled(choices: Array) -> Array:
	return choices.filter(func(choice): return choice.enabled).map(func(choice): return choice.id)

func _initialize() -> void:
	var owner := DelayedOwner.new()
	owner.ui_controller = UIState.new()
	var popup := ChoicesPopup.new()
	owner.ui_controller._settings_popup = popup
	root.add_child(owner)
	var path := "user://pcvr-refresh-control-unit-test.cfg"
	var settings := Video.new()
	settings.resolution_percent = 75
	settings.bitrate_mbps = 32
	assert(settings.save_to(path) == OK)
	var control := ControlState.new()
	var widget := Harness.new()
	widget.setup(owner, control, path)
	owner.add_child(widget)
	assert(widget.button is Button and not widget.button is OptionButton,
		"A native OptionButton popup is clipped in the VR menu viewport; use the shared choices popup")
	assert(widget.choices().map(func(choice): return choice.id) == [72, 90, 120])
	assert(widget.choices().map(func(choice): return choice.label) == ["72 Hz", "90 Hz", "120 Hz"])
	assert(_enabled(widget.choices()) == [72, 90, 120])
	assert("72 Hz" in widget.button.text)
	widget.button.pressed.emit()
	assert(popup.title == "Refresh rate" and popup.current == 72 and popup.choices.size() == 3)
	assert(_enabled(popup.choices) == [72, 90, 120])
	popup.commit.call(120)
	settings.load_from(path)
	assert(settings.stream_fps == 120 and "120 Hz" in widget.button.text)
	widget._choose(90)
	settings.load_from(path)
	assert(settings.stream_fps == 90 and settings.resolution_percent == 75 and settings.bitrate_mbps == 32)
	# Other video controls load/save the shared preferences without dropping FPS.
	settings.bitrate_mbps = 48
	assert(settings.save_to(path) == OK)
	control.changed.emit()
	assert(widget.selected_rate == 90)
	control.encoder_capabilities = {"refresh_rates": [20, 60, 72]}
	control.changed.emit()
	assert(_enabled(widget.choices()) == [72])
	assert("unavailable" in widget.button.text, "Show that the saved rate cannot run with this host")
	widget._choose(90)
	settings.load_from(path)
	assert(settings.stream_fps == 90, "Choosing a disabled rate keeps the saved preference")
	widget._choose(72)
	settings.load_from(path)
	assert(settings.stream_fps == 72 and settings.bitrate_mbps == 48)
	control.encoder_capabilities = {"refresh_rates": [20, 60, 72, 90]}
	widget._refresh()
	assert(_enabled(widget.choices()) == [72, 90], "Do not offer 120 Hz when the host cannot encode it")
	widget.button.pressed.emit()
	assert("120 Hz" in popup.note and "Meteor" in popup.note, "Explain why 120 Hz is unavailable")
	widget.rates = [72.0]
	widget._refresh()
	assert(_enabled(widget.choices()) == [72], "Do not offer 90 Hz on a display that cannot run it")
	widget.button.pressed.emit()
	assert("headset" in popup.note)
	var timing := Timing.new()
	assert(timing.begin(90, 120))
	assert(timing.display_hz == 90 and timing.effective_fps(60) == 90)
	assert(not timing.begin(72, 90))
	timing.end()
	assert(timing.effective_fps(60) == 60)
	assert(DirAccess.remove_absolute(path) == OK)
	owner.free()
	var delayed := DelayedOwner.new()
	root.add_child(delayed)
	Refresh.install.call_deferred(delayed, control)
	await process_frame
	delayed.ui_controller = UIState.new()
	delayed.ui_controller._pcvr_page = VBoxContainer.new()
	var row := HBoxContainer.new()
	delayed.ui_controller._pcvr_page.add_child(row)
	delayed.ui_controller._pcvr_resolution_btn = Button.new()
	delayed.ui_controller._pcvr_resolution_btn.custom_minimum_size = Vector2(256, 134)
	row.add_child(delayed.ui_controller._pcvr_resolution_btn)
	delayed.add_child(delayed.ui_controller._pcvr_page)
	await process_frame
	await process_frame
	assert(delayed.ui_controller._pcvr_page.find_child("PCVRRefreshControl", true, false) != null)
	Refresh.install(delayed, control)
	assert(delayed.ui_controller._pcvr_page.get_child_count() == 1, "Install once after delayed UI creation")
	assert(row.get_child_count() == 2 and row.get_combined_minimum_size().y == 134, "Use the existing video row without clipping lower controls")
	delayed.free()
	print("All pcvr_refresh_control tests passed")
	quit()
