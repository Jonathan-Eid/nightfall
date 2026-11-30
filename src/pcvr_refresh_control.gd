extends VBoxContainer
## Shared PCVR control, also usable by clients retaining the existing desktop UI.
## Opens the menu's shared choices popup, like the Codec and Sharpen controls: a
## native OptionButton popup is clipped by the VR menu viewport and shows only
## its selected entry.
const Video = preload("res://src/pcvr_stream_settings.gd")
const TOOLTIP := "Target video and headset refresh rate. Higher rates need more rendering and encoding capacity. Applies next VR session."
var main
var control
var config_path := Video.PATH
var button := Button.new()
var selected_rate := Video.STREAM_FPS
var _themed := false
var _host_rates: Array[int] = []
var _display_rate_list: Array = []

static func install(owner, xr_control) -> void:
	# XR control can be constructed before asynchronous main/UI initialization
	# completes. Wait for its page, and stop if the owner leaves the tree.
	while is_instance_valid(owner) and owner.is_inside_tree():
		var ui = owner.get("ui_controller")
		var page = ui.get("_pcvr_page") if ui != null else null
		if page is Control:
			if page.find_child("PCVRRefreshControl", true, false) != null: return
			var widget = load("res://src/pcvr_refresh_control.gd").new()
			widget.name = "PCVRRefreshControl"
			widget.setup(owner, xr_control)
			var resolution = ui.get("_pcvr_resolution_btn")
			if resolution is Control and resolution.get_parent() is HBoxContainer:
				widget.custom_minimum_size = resolution.custom_minimum_size
				resolution.get_parent().add_child(widget)
			else:
				page.add_child(widget)
				page.move_child(widget, mini(1, page.get_child_count() - 1))
			return
		await owner.get_tree().process_frame

func setup(owner: Node, xr_control, path: String = Video.PATH) -> void:
	main = owner
	control = xr_control
	config_path = path
	alignment = BoxContainer.ALIGNMENT_CENTER
	var ui = _ui()
	_themed = ui != null and ui.has_method("make_option_btn") and ui.has_method("update_option_btn")
	if _themed:
		# Same look as the neighbouring Resolution/Bitrate/Codec buttons.
		button = ui.make_option_btn("Refresh rate", "")
		if ui.has_method("_set_button_tooltip"): ui._set_button_tooltip(button, TOOLTIP)
	else:
		button.custom_minimum_size = Vector2(230, 96)
		button.add_theme_font_size_override("font_size", 24)
		button.tooltip_text = TOOLTIP
	button.name = "PCVRRefreshRate"
	button.focus_mode = Control.FOCUS_NONE
	button.pressed.connect(_open)
	add_child(button)
	visibility_changed.connect(_refresh)
	if control.has_signal("changed"): control.changed.connect(_refresh)
	_refresh()

func _ui():
	return main.get("ui_controller") if is_instance_valid(main) else null

func _display_rates() -> Array:
	var interface = XRServer.find_interface("OpenXR")
	return interface.get_available_display_refresh_rates() if interface else [72.0]

func _display_supports(rate: int) -> bool:
	return _display_rate_list.any(func(hz): return absf(float(hz) - rate) < 0.6)

func _supported(rate: int) -> bool:
	return rate in _host_rates and _display_supports(rate)

## One entry per selectable rate for the shared choices popup.
func choices() -> Array:
	var result: Array = []
	for rate in Video.REFRESH_RATES:
		result.append({"id": rate, "label": "%d Hz" % rate, "enabled": _supported(rate)})
	return result

func _note() -> String:
	var lines: PackedStringArray = []
	for rate in Video.REFRESH_RATES:
		if rate not in _host_rates:
			lines.append("%d Hz needs a newer Meteor XR runtime or a faster PC encoder." % rate)
		elif not _display_supports(rate):
			lines.append("%d Hz is not offered by this headset." % rate)
	lines.append("Applies next VR session.")
	return " ".join(lines)

func _refresh() -> void:
	var settings := Video.new()
	settings.load_from(config_path)
	selected_rate = settings.stream_fps
	_host_rates = Video.host_refresh_rates(control.encoder_capabilities)
	_display_rate_list = _display_rates()
	var value := "%d Hz" % selected_rate
	if not _supported(selected_rate): value += " (unavailable)"
	if _themed: _ui().update_option_btn(button, value)
	else: button.text = "Refresh rate\n" + value

func _open() -> void:
	_refresh()
	var ui = _ui()
	var popup = ui.get("_settings_popup") if ui != null else null
	if popup != null and popup.has_method("open_choices"):
		popup.open_choices("Refresh rate", choices(), selected_rate, func(rate): _choose(int(rate)), _note())
		return
	# Without the shared popup, step to the next supported rate.
	var rates: Array = Video.REFRESH_RATES
	for offset in range(1, rates.size() + 1):
		var rate: int = rates[(rates.find(selected_rate) + offset) % rates.size()]
		if _supported(rate):
			_choose(rate)
			return

func _choose(rate: int) -> void:
	if rate not in Video.REFRESH_RATES or not _supported(rate): return
	var settings := Video.new()
	settings.load_from(config_path)
	settings.stream_fps = rate
	if settings.save_to(config_path) != OK:
		push_warning("Could not save PCVR refresh rate")
		return
	_refresh()
