class_name VirtualKeyboard
extends VRPanelBase

func _init(owner: Node3D):
	super(owner)
	mesh_size = Vector2(1.04, 0.35)
	viewport_size = Vector2i(2080, 700)
var _kb_width := 1640
var _tp_width := 440
var _key_area_width := 1600
const KEY_ROW_UNITS := 15.0
var _kb_root: Control
var _key_data: Array = []
var _held_keys: Dictionary = {}
var _held_keys_secondary: Dictionary = {}
var _primary_hover_key: int = -1
var _secondary_hover_key: int = -1
var _shift_on: bool = false
var _ctrl_on: bool = false
var _alt_on: bool = false
var _caps_on: bool = false

const SwipeStroke = preload("res://src/keyboard_swipe.gd")
const SWIPE_PRIMARY := 1
const SWIPE_SECONDARY := 2
var _swipe := SwipeStroke.new()
var _swipe_owner := 0
var _swipe_enabled := true
var _swipe_browser: RefCounted
var _swipe_streaming := false
var _swipe_toggle: Button
var _swipe_hint: Label
var _swipe_trail: Line2D
var _swipe_bounds: Rect2
var _futo_app: Object
var _futo_pending: Dictionary = {}
const SwipeBench = preload("res://src/keyboard_swipe_bench.gd")
var _swipe_bench: SwipeBench
var _bench_futo_ticket := 0
var _bench_futo_done := Callable()
var _futo_keys: Array = []
const FUTO_DEADLINE_MSEC := 250
const LEARN_LIMIT := 128
const CORRECTION_MSEC := 5500
var _learn_path := "user://nightfall-swipe-learning-v1.json"
var _learned_swipes: Array[Dictionary] = []
var _swipe_choices: Array[Button] = []
var _swipe_reset: Button
var _replacement: Dictionary = {}
# Suggestions for tapped letters. Nightfall only sees its own keystrokes, so it
# tracks the word being tapped here and drops it on any other input.
const Autocorrect = preload("res://src/keyboard_autocorrect.gd")
var _autocorrect := Autocorrect.new()
var _autocorrect_task := -1
var _tap_word := ""
var _tap_points := PackedVector2Array()
var _tap_capital := false
var _tap_verbatim := false # typed in caps past the first letter (e.g. "NASA")
var _tap_finished := false
var _suggest_generation := 0      # bumped whenever the tracked word changes
var _suggest_wanted := -1         # generation waiting for a worker
var _suggest_task := -1
var _suggest_task_generation := -1
var _suggest_lock := Mutex.new()
var _suggest_result: Array = []   # [generation, words] from the worker

const SHORTCUT_COPY := -100
const SHORTCUT_PASTE := -101
const SHORTCUT_CUT := -102
const SHORTCUT_UNDO := -103
const SHORTCUT_INSERT := -104
const SHORTCUT_SELECT_ALL := -105
const SHORTCUT_ALT_TAB := -106
const SHORTCUT_SHOW_DESKTOP := -107
const SHORTCUT_TASK_MANAGER := -108
const SHORTCUT_CLOSE_WINDOW := -109
const SHORTCUT_SECURITY := -110

const SHORTCUT_CHORDS := {
	SHORTCUT_COPY: [KEY_CTRL, KEY_C],
	SHORTCUT_PASTE: [KEY_CTRL, KEY_V],
	SHORTCUT_CUT: [KEY_CTRL, KEY_X],
	SHORTCUT_UNDO: [KEY_CTRL, KEY_Z],
	SHORTCUT_INSERT: [KEY_INSERT],
	SHORTCUT_SELECT_ALL: [KEY_CTRL, KEY_A],
	SHORTCUT_ALT_TAB: [KEY_ALT, KEY_TAB],
	SHORTCUT_SHOW_DESKTOP: [KEY_META, KEY_D],
	SHORTCUT_TASK_MANAGER: [KEY_CTRL, KEY_SHIFT, KEY_ESCAPE],
	SHORTCUT_CLOSE_WINDOW: [KEY_ALT, KEY_F4],
	SHORTCUT_SECURITY: [KEY_CTRL, KEY_ALT, KEY_DELETE],
}

var trackpad_active: bool = false
var _trackpad_hand: XRController3D = null
var _last_hand_pos: Vector3 = Vector3.ZERO
var _sensitivity: float = 20000.0
var _dead_zone: float = 0.001
var _tp_border: PanelContainer
var _tp_hint_label: Label = null
var _tp_left_clicking: bool = false
var _tp_right_clicking: bool = false
var _tp_was_stick_click: bool = false
var thumbstick_exit_flag: bool = false

var _KEY_ROWS = [
	[{"k": SHORTCUT_COPY, "l": "Copy", "w": 1.15}, {"k": SHORTCUT_PASTE, "l": "Paste", "w": 1.15}, {"k": SHORTCUT_CUT, "l": "Cut"}, {"k": SHORTCUT_UNDO, "l": "Undo", "w": 1.05}, {"k": SHORTCUT_INSERT, "l": "Ins", "w": 1.05}, {"k": SHORTCUT_SELECT_ALL, "l": "Select All", "w": 1.35}, {"k": SHORTCUT_ALT_TAB, "l": "Alt+Tab", "w": 1.35}, {"k": SHORTCUT_SHOW_DESKTOP, "l": "Win+D", "w": 1.15}, {"k": SHORTCUT_TASK_MANAGER, "l": "Task Mgr", "w": 1.55}, {"k": SHORTCUT_CLOSE_WINDOW, "l": "Alt+F4", "w": 1.25}, {"k": SHORTCUT_SECURITY, "l": "Ctrl+Alt+Del", "w": 1.8}],
	[{"k": KEY_ESCAPE, "l": "Esc", "w": 1.5}, {"k": KEY_F1, "l": "F1"}, {"k": KEY_F2, "l": "F2"}, {"k": KEY_F3, "l": "F3"}, {"k": KEY_F4, "l": "F4"}, {"k": KEY_F5, "l": "F5"}, {"k": KEY_F6, "l": "F6"}, {"k": KEY_F7, "l": "F7"}, {"k": KEY_F8, "l": "F8"}, {"k": KEY_F9, "l": "F9"}, {"k": KEY_F10, "l": "F10"}, {"k": KEY_F11, "l": "F11"}, {"k": KEY_F12, "l": "F12"}, {"k": KEY_DELETE, "l": "Del", "w": 1.5}],
	[{"k": KEY_QUOTELEFT, "l": "`", "s": "~"}, {"k": KEY_1, "l": "1", "s": "!"}, {"k": KEY_2, "l": "2", "s": "@"}, {"k": KEY_3, "l": "3", "s": "#"}, {"k": KEY_4, "l": "4", "s": "$"}, {"k": KEY_5, "l": "5", "s": "%"}, {"k": KEY_6, "l": "6", "s": "^"}, {"k": KEY_7, "l": "7", "s": "&"}, {"k": KEY_8, "l": "8", "s": "*"}, {"k": KEY_9, "l": "9", "s": "("}, {"k": KEY_0, "l": "0", "s": ")"}, {"k": KEY_MINUS, "l": "-", "s": "_"}, {"k": KEY_EQUAL, "l": "=", "s": "+"}, {"k": KEY_BACKSPACE, "l": "Bksp", "w": 2.0}],
	[{"k": KEY_TAB, "l": "Tab", "w": 1.5}, {"k": KEY_Q, "l": "Q"}, {"k": KEY_W, "l": "W"}, {"k": KEY_E, "l": "E"}, {"k": KEY_R, "l": "R"}, {"k": KEY_T, "l": "T"}, {"k": KEY_Y, "l": "Y"}, {"k": KEY_U, "l": "U"}, {"k": KEY_I, "l": "I"}, {"k": KEY_O, "l": "O"}, {"k": KEY_P, "l": "P"}, {"k": KEY_BRACKETLEFT, "l": "[", "s": "{"}, {"k": KEY_BRACKETRIGHT, "l": "]", "s": "}"}, {"k": KEY_BACKSLASH, "l": "\\", "s": "|", "w": 1.5}],
	[{"k": KEY_CAPSLOCK, "l": "Caps", "w": 1.75}, {"k": KEY_A, "l": "A"}, {"k": KEY_S, "l": "S"}, {"k": KEY_D, "l": "D"}, {"k": KEY_F, "l": "F"}, {"k": KEY_G, "l": "G"}, {"k": KEY_H, "l": "H"}, {"k": KEY_J, "l": "J"}, {"k": KEY_K, "l": "K"}, {"k": KEY_L, "l": "L"}, {"k": KEY_SEMICOLON, "l": ";", "s": ":"}, {"k": KEY_APOSTROPHE, "l": "'", "s": "\""}, {"k": KEY_ENTER, "l": "Enter", "w": 2.25}],
	[{"k": KEY_SHIFT, "l": "Shift", "w": 2.25, "mod": "shift"}, {"k": KEY_Z, "l": "Z"}, {"k": KEY_X, "l": "X"}, {"k": KEY_C, "l": "C"}, {"k": KEY_V, "l": "V"}, {"k": KEY_B, "l": "B"}, {"k": KEY_N, "l": "N"}, {"k": KEY_M, "l": "M"}, {"k": KEY_COMMA, "l": ",", "s": "<"}, {"k": KEY_PERIOD, "l": ".", "s": ">"}, {"k": KEY_SLASH, "l": "/", "s": "?"}, {"k": KEY_SHIFT, "l": "Shift", "w": 2.75, "mod": "shift"}],
	[{"k": KEY_CTRL, "l": "Ctrl", "w": 1.5, "mod": "ctrl"}, {"k": KEY_ALT, "l": "Alt", "w": 1.5, "mod": "alt"}, {"k": KEY_META, "l": "Super", "w": 1.5}, {"k": KEY_SPACE, "l": "Space", "w": 6.0}, {"k": KEY_META, "l": "Super", "w": 1.5}, {"k": KEY_ALT, "l": "Alt", "w": 1.5, "mod": "alt"}, {"k": KEY_CTRL, "l": "Ctrl", "w": 1.5, "mod": "ctrl"}],
]

func build():
	_setup_viewport("KBViewport")

	_kb_root = Control.new()
	_kb_root.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_kb_root.mouse_filter = Control.MOUSE_FILTER_IGNORE
	viewport.add_child(_kb_root)

	var kb_bg = PanelContainer.new()
	kb_bg.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	var kb_style = StyleBoxFlat.new()
	kb_style.bg_color = Color(0.04, 0.04, 0.1, 0.85)
	kb_style.set_corner_radius_all(48)
	kb_bg.add_theme_stylebox_override("panel", kb_style)
	kb_bg.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_kb_root.add_child(kb_bg)

	_build_keys()
	_build_trackpad()
	_build_swipe_controls()

	_setup_grab_bar(viewport, 38, -79, -37, 19)
	_setup_mesh("KBPanel")
	_setup_collision()
	_hide_initially()

func _build_keys():
	var key_h = 72
	var gap = 6
	var start_y = 16
	var base_w = (_key_area_width - 12 - gap * 14) / 15.0
	for row_idx in range(_KEY_ROWS.size()):
		var row = _KEY_ROWS[row_idx]
		var row_units := 0.0
		for key_data in row:
			row_units += float(key_data.get("w", 1.0))
		var row_width_scale := KEY_ROW_UNITS / maxf(row_units, 0.001)
		var x = 26
		var y = start_y + row_idx * (key_h + gap)
		for key_idx in range(row.size()):
			var key_data = row[key_idx]
			var w_unit = float(key_data.get("w", 1.0)) * row_width_scale
			var btn_w = w_unit * base_w + (w_unit - 1.0) * gap
			var btn = Button.new()
			btn.name = "Key_%d_%d" % [row_idx, key_idx]
			btn.position = Vector2(x, y)
			btn.size = Vector2(btn_w, key_h)
			btn.text = key_data["l"]
			btn.add_theme_font_size_override("font_size", 24)
			btn.add_theme_color_override("font_color", Color(0.85, 0.85, 0.85, 1.0))
			btn.add_theme_color_override("font_hover_color", Color(1, 1, 1, 1))
			btn.add_theme_color_override("font_pressed_color", Color(1, 1, 1, 1))
			var norm = _make_key_style(Color(0.2, 0.2, 0.22, 0.9), Color(0.35, 0.35, 0.38, 1.0))
			btn.add_theme_stylebox_override("normal", norm)
			var hover = _make_key_style(Color(0.3, 0.3, 0.35, 0.95), Color(0.5, 0.5, 0.55, 1.0))
			btn.add_theme_stylebox_override("hover", hover)
			var pressed = _make_key_style(Color(0.45, 0.5, 0.65, 1.0), Color(0.6, 0.65, 0.8, 1.0))
			btn.add_theme_stylebox_override("pressed", pressed)
			_kb_root.add_child(btn)
			_key_data.append({"btn": btn, "key": key_data["k"], "mod": key_data.get("mod", ""), "l": key_data["l"], "s": key_data.get("s", ""), "norm_style": norm, "hover_style": hover, "last_style": norm})
			x += btn_w + gap
	_apply_modifier_visuals()

func _build_trackpad():
	var margin = 26
	var tp_x = _kb_width + margin / 2
	var tp_visual_w = _tp_width - margin / 2 - margin
	var key_start_y = 16
	var key_h = 72
	var key_gap = 6
	var key_rows = _KEY_ROWS.size()
	var keys_height = key_rows * key_h + (key_rows - 1) * key_gap
	var tp_y = key_start_y
	var tp_h = keys_height

	var tp_bg = PanelContainer.new()
	tp_bg.position = Vector2(tp_x, tp_y)
	tp_bg.size = Vector2(tp_visual_w, tp_h)
	var tp_bg_style = StyleBoxFlat.new()
	tp_bg_style.bg_color = Color(0.05, 0.05, 0.1, 0.7)
	tp_bg_style.set_corner_radius_all(20)
	tp_bg_style.set_border_width_all(2)
	tp_bg_style.border_color = Color(0.25, 0.25, 0.35, 0.4)
	tp_bg.add_theme_stylebox_override("panel", tp_bg_style)
	tp_bg.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_kb_root.add_child(tp_bg)

	_tp_border = PanelContainer.new()
	_tp_border.name = "TPBorder"
	_tp_border.position = Vector2(tp_x, tp_y)
	_tp_border.size = Vector2(tp_visual_w, tp_h)
	var border_style = StyleBoxFlat.new()
	border_style.bg_color = Color(0, 0, 0, 0)
	border_style.set_corner_radius_all(20)
	border_style.set_border_width_all(3)
	border_style.border_color = Color(0.25, 0.25, 0.35, 0.4)
	_tp_border.add_theme_stylebox_override("panel", border_style)
	_tp_border.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_kb_root.add_child(_tp_border)

	var cx = tp_x + tp_visual_w / 2.0
	var cy = tp_y + tp_h / 2.0

	var title = Label.new()
	title.text = "TRACKPAD"
	title.position = Vector2(tp_x, tp_y + 8)
	title.size = Vector2(tp_visual_w, 24)
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.add_theme_font_size_override("font_size", 14)
	title.add_theme_color_override("font_color", Color(0.5, 0.5, 0.55, 0.6))
	title.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_kb_root.add_child(title)

	var arrow_color = Color(0.4, 0.4, 0.5, 0.35)
	var arrow_len = 50

	var up_label = Label.new()
	up_label.text = "▲"
	up_label.position = Vector2(cx - 10, cy - arrow_len - 20)
	up_label.size = Vector2(20, 20)
	up_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	up_label.add_theme_font_size_override("font_size", 22)
	up_label.add_theme_color_override("font_color", arrow_color)
	up_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_kb_root.add_child(up_label)

	var down_label = Label.new()
	down_label.text = "▼"
	down_label.position = Vector2(cx - 10, cy + arrow_len)
	down_label.size = Vector2(20, 20)
	down_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	down_label.add_theme_font_size_override("font_size", 22)
	down_label.add_theme_color_override("font_color", arrow_color)
	down_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_kb_root.add_child(down_label)

	var left_label = Label.new()
	left_label.text = "◀"
	left_label.position = Vector2(cx - arrow_len - 20, cy - 10)
	left_label.size = Vector2(20, 20)
	left_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	left_label.add_theme_font_size_override("font_size", 22)
	left_label.add_theme_color_override("font_color", arrow_color)
	left_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_kb_root.add_child(left_label)

	var right_label = Label.new()
	right_label.text = "▶"
	right_label.position = Vector2(cx + arrow_len, cy - 10)
	right_label.size = Vector2(20, 20)
	right_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	right_label.add_theme_font_size_override("font_size", 22)
	right_label.add_theme_color_override("font_color", arrow_color)
	right_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_kb_root.add_child(right_label)

	var hint = Label.new()
	hint.text = "Click trigger\nto activate"
	hint.name = "TPHint"
	hint.position = Vector2(tp_x, cy - 16)
	hint.size = Vector2(tp_visual_w, 40)
	hint.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	hint.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	hint.add_theme_font_size_override("font_size", 12)
	hint.add_theme_color_override("font_color", Color(0.45, 0.45, 0.5, 0.4))
	hint.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_kb_root.add_child(hint)
	_tp_hint_label = hint

func _make_key_style(bg: Color, border: Color) -> StyleBoxFlat:
	var s = StyleBoxFlat.new()
	s.set_bg_color(bg)
	s.set_border_width_all(0)
	s.set_corner_radius_all(6)
	s.set_content_margin_all(4)
	return s

func _build_swipe_controls() -> void:
	var centers := {}
	for key in _key_data:
		if key.key >= KEY_A and key.key <= KEY_Z:
			var rect: Rect2 = key.btn.get_rect()
			_swipe_bounds = rect if centers.is_empty() else _swipe_bounds.merge(rect)
			centers[key.key] = rect.get_center()
	var pitch := Vector2(centers[KEY_Q]).distance_to(centers[KEY_W])
	_swipe_bounds = _swipe_bounds.grow(pitch * 0.16)
	_swipe.setup(centers, pitch)
	_autocorrect.setup(centers, pitch)
	if _autocorrect_task < 0:
		_autocorrect_task = WorkerThreadPool.add_task(_autocorrect.load_lexicon, false, "Keyboard lexicon")
	for code in range(KEY_A, KEY_Z + 1):
		_futo_keys.append(_futo_point(centers[code]))
	if OS.has_feature("android") and Engine.has_singleton("JavaClassWrapper"):
		var app = Engine.get_singleton("JavaClassWrapper").wrap("com.godot.game.GodotApp")
		# JavaClass dispatches through callp; has_method only sees Godot methods.
		if app:
			_futo_app = app
			_futo_app.warmUpFutoSwipe()

	_swipe_trail = Line2D.new()
	_swipe_trail.width = 10
	_swipe_trail.default_color = Color(0.28, 0.79, 1.0, 0.88)
	_swipe_trail.joint_mode = Line2D.LINE_JOINT_ROUND
	_swipe_trail.begin_cap_mode = Line2D.LINE_CAP_ROUND
	_swipe_trail.end_cap_mode = Line2D.LINE_CAP_ROUND
	_swipe_trail.antialiased = true
	_kb_root.add_child(_swipe_trail)

	_swipe_toggle = Button.new()
	_swipe_toggle.position = Vector2(26, 569)
	_swipe_toggle.size = Vector2(188, 43)
	_swipe_toggle.add_theme_font_size_override("font_size", 24)
	_swipe_toggle.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_kb_root.add_child(_swipe_toggle)
	_swipe_hint = Label.new()
	_swipe_hint.position = Vector2(232, 569)
	_swipe_hint.size = Vector2(1335, 43)
	_swipe_hint.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_swipe_hint.add_theme_font_size_override("font_size", 26)
	_swipe_hint.add_theme_color_override("font_color", Color(0.64, 0.83, 0.98))
	_kb_root.add_child(_swipe_hint)
	for i in range(3):
		var button := _swipe_footer_button(Vector2(245 + 373 * i, 569), 346)
		button.hide()
		if i == 0:
			button.add_theme_stylebox_override("normal", _make_key_style(Color(0.19, 0.32, 0.46), Color.TRANSPARENT))
		_swipe_choices.append(button)
	_swipe_reset = _swipe_footer_button(Vector2(1371, 569), 240)
	_swipe_reset.text = tr("Reset swipe learning")
	_load_swipe_learning()
	_update_swipe_hint()
	_swipe_bench = SwipeBench.new()
	_kb_root.add_child(_swipe_bench)
	_swipe_bench.configure(_swipe_bounds, centers, SwipeBench.make_baseline(centers, pitch),
		_bench_decode_futo, true, _bench_cancel_futo, 5.0, true)
	_swipe_bench.active_changed.connect(_bench_mode_changed)
	visibility_changed.connect(_bench_visibility_changed)

func _bench_mode_changed(_active: bool) -> void:
	release_for_focus_loss()
	if trackpad_active:
		_deactivate_trackpad()

func _bench_visibility_changed() -> void:
	if not is_visible_in_tree():
		_swipe_bench.cancel()

func _bench_pointer(owner: int, key: int, pixel: Vector2, press_edge: bool) -> bool:
	if press_edge and _swipe_bench.handle_press(pixel):
		return true
	if not _swipe_bench.is_active():
		return false
	if press_edge and _swipe_owner == 0 and key >= KEY_A and key <= KEY_Z \
			and not _swipe_bench.is_busy() and not _swipe_bench.current_prompt().is_empty():
		_swipe_owner = owner
		_swipe.begin(key, pixel)
	return true

func _bench_decode_futo(path: PackedVector2Array, _start_key: int, done: Callable) -> void:
	_bench_futo_ticket = _submit_futo(path)
	if _bench_futo_ticket <= 0:
		done.call(null)
	else:
		_bench_futo_done = done

func _bench_cancel_futo() -> void:
	_bench_futo_ticket = 0
	_bench_futo_done = Callable()

func _poll_bench_futo() -> void:
	if _bench_futo_ticket <= 0:
		return
	var reply: String = _futo_app.takeFutoSwipe(_bench_futo_ticket)
	if reply == ".":
		return
	var done := _bench_futo_done
	_bench_cancel_futo()
	done.call(reply.split("	", false) if _futo_app.futoSwipeStatus() == 1 else null)

func _swipe_footer_button(at: Vector2, width: int) -> Button:
	var button := Button.new()
	button.position = at
	button.size = Vector2(width, 43)
	button.add_theme_font_size_override("font_size", 24)
	button.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_kb_root.add_child(button)
	return button

func _update_swipe_hint(message := "") -> void:
	if not _swipe_hint:
		return
	_swipe_hint.visible = _replacement.is_empty()
	_swipe_toggle.text = tr("Swipe: On") if _swipe_enabled else tr("Swipe: Off")
	_swipe_hint.text = message if not message.is_empty() else (
		(tr("Hold trigger and trace a word · Powered by FUTO Swipe") if _futo_app else tr("Hold trigger and trace a word · English")) if _swipe_enabled else tr("Tap letters to type · suggestions appear here"))

func _try_swipe_press(owner: int, key_code: int, pixel_pos: Vector2) -> bool:
	_cancel_futo()
	if _swipe_owner != 0:
		return true
	for i in range(_swipe_choices.size()):
		if _swipe_choices[i].visible and _swipe_choices[i].get_rect().has_point(pixel_pos):
			_select_swipe_word(i)
			return true
	invalidate_swipe_replacement()
	if _swipe_reset and _swipe_reset.get_rect().has_point(pixel_pos):
		_reset_swipe_learning()
		_update_swipe_hint(tr("Swipe learning reset"))
		return true
	if _swipe_toggle and _swipe_toggle.get_rect().has_point(pixel_pos):
		_swipe_enabled = not _swipe_enabled
		_update_swipe_hint()
		return true
	if not _swipe_enabled or key_code < KEY_A or key_code > KEY_Z or _ctrl_on or _alt_on \
			or _held_keys.has(KEY_META) or _held_keys_secondary.has(KEY_META):
		return false
	if (_held_keys.keys().any(func(key): return not _modifier_is_latched(key))
			or _held_keys_secondary.keys().any(func(key): return not _modifier_is_latched(key))):
		return false
	var browser := _focused_browser()
	if not (browser and browser.active) and not main.is_streaming:
		return false
	_swipe_owner = owner
	_swipe_browser = browser
	_swipe_streaming = main.is_streaming
	_swipe.begin(key_code, pixel_pos)
	_update_swipe_hint()
	return true

func owns_swipe(owner: int) -> bool:
	return _swipe_owner == owner

func cancel_swipe() -> void:
	if _swipe_owner == 0:
		return
	_swipe_owner = 0
	_swipe_browser = null
	_swipe.clear()
	_swipe_trail.clear_points()
	_update_swipe_hint()

func is_swipe_release_on_letter(pixel_pos: Vector2) -> bool:
	var key := _key_from_pos(pixel_pos)
	return key >= KEY_A and key <= KEY_Z

func update_swipe(owner: int, pixel_pos: Vector2, pressed: bool, controller: XRController3D = null) -> void:
	if not owns_swipe(owner):
		return
	if not visible or (not _swipe_bench.is_active() and
			(_swipe_browser != _focused_browser() or _swipe_streaming != main.is_streaming)):
		cancel_swipe()
		return
	if not _swipe_bounds.has_point(pixel_pos) or (not pressed and not is_swipe_release_on_letter(pixel_pos)):
		# Keep pointer ownership until release, but never type when it ends
		# off the alphabet (including outside the keyboard or over the trackpad).
		if not pressed:
			cancel_swipe()
		return
	_swipe.add_point(pixel_pos, not pressed)
	if pressed:
		if _swipe.moved:
			_swipe_trail.points = _swipe.points
		return
	var start_key := _swipe.start_key
	var was_swipe := _swipe.moved
	if _swipe_bench.intercept_stroke(was_swipe, _swipe.points, start_key):
		cancel_swipe()
		return
	if was_swipe and _futo_app:
		var stroke := _swipe.duplicate_stroke()
		var ticket := _submit_futo(stroke.points)
		if ticket > 0:
			_futo_pending = {"ticket": ticket, "stroke": stroke, "browser": _swipe_browser,
				"streaming": _swipe_streaming, "deadline": Time.get_ticks_msec() + FUTO_DEADLINE_MSEC,
				"controller_id": controller.get_instance_id() if controller else 0}
			cancel_swipe()
			return
	var candidates: Array = _swipe.match_words() if was_swipe else []
	var shape := _swipe.points.duplicate()
	cancel_swipe()
	if not was_swipe:
		_send_key(start_key, 3)
		_send_key(start_key, 4)
		_note_tap_key(start_key, shape[0])
	else:
		_commit_candidates(candidates, shape)

func _futo_point(point: Vector2) -> Array:
	var relative := (point - _swipe_bounds.position) / _swipe_bounds.size
	return [0.03 + 0.94 * relative.x, 0.28 + 0.66 * relative.y]

func _cancel_futo() -> void:
	_futo_pending.clear()

func _submit_futo(path: PackedVector2Array) -> int:
	if not _futo_app or _futo_app.futoSwipeStatus() != 1:
		return 0
	var points: Array = []
	for point in path:
		points.append(_futo_point(point))
	return _futo_app.submitFutoSwipe(JSON.stringify({"points": points, "keys": _futo_keys}))

func _poll_futo() -> void:
	if _futo_pending.is_empty():
		return
	if not visible or _futo_pending.browser != _focused_browser() \
			or _futo_pending.streaming != main.is_streaming or not _target_ready():
		_cancel_futo()
		return
	# The physical controller can change pointer roles once the trigger is up.
	var controller_id: int = _futo_pending.controller_id
	if controller_id != 0 and not XRInteraction.controller_pose_valid(instance_from_id(controller_id) as XRController3D):
		_cancel_futo()
		return
	var reply: String = _futo_app.takeFutoSwipe(_futo_pending.ticket)
	var expired := Time.get_ticks_msec() >= int(_futo_pending.deadline)
	if reply == "." and not expired:
		return
	var stroke: SwipeStroke.Snapshot = _futo_pending.stroke
	_cancel_futo()
	var candidates: Array = [] if expired else Array(reply.split("	", false))
	if candidates.is_empty():
		candidates = _swipe.match_snapshot(stroke)
	_commit_candidates(candidates, stroke.points)

func _valid_swipe_word(word: String) -> bool:
	if word.length() < 2 or word.length() > 18:
		return false
	for i in range(word.length()):
		if word.unicode_at(i) < 97 or word.unicode_at(i) > 122:
			return false
	return true

func _target_ready() -> bool:
	var browser := _focused_browser()
	return (browser != null and browser.active) or (main.is_streaming and not main.input_handler.desktop_input_blocked())

func _commit_candidates(raw: Array, path: PackedVector2Array) -> void:
	invalidate_swipe_replacement()
	_reset_tap_word()
	if not visible or not _target_ready():
		return
	var words: Array[String] = []
	for candidate in raw:
		if candidate is String and _valid_swipe_word(candidate) and not words.has(candidate):
			words.append(candidate)
			if words.size() >= 3:
				break
	if words.is_empty():
		_update_swipe_hint(tr("No match · try again or tap the letters"))
		return
	var shape := _swipe.learning_shape(path)
	var learned := _personal_choice(words, shape)
	if not learned.is_empty():
		words.erase(learned)
		words.push_front(learned)
	_type_swipe_word(words[0])
	if not _shift_on and not _alt_on and not _ctrl_on:
		_replacement = {"words": words, "shape": shape, "browser": _focused_browser(),
			"streaming": main.is_streaming, "expires": Time.get_ticks_msec() + CORRECTION_MSEC}
		for i in range(words.size()):
			_swipe_choices[i].text = words[i]
			_swipe_choices[i].show()
		_update_swipe_hint()
	else:
		_update_swipe_hint(words[0])

func _type_swipe_word(word: String) -> void:
	for i in range(word.length()):
		_tap_swipe_key(KEY_A + word.unicode_at(i) - 97)
	_tap_swipe_key(KEY_SPACE)

func _tap_swipe_key(code: int) -> void:
	_send_key(code, 3)
	_send_key(code, 4)

func _can_replace_swipe() -> bool:
	return not _replacement.is_empty() and visible and _target_ready() and \
		_replacement.browser == _focused_browser() and _replacement.streaming == main.is_streaming and \
		Time.get_ticks_msec() < int(_replacement.expires) and not (_ctrl_on or _alt_on or _shift_on)

func invalidate_swipe_replacement() -> void:
	if _replacement.is_empty():
		return
	_replacement.clear()
	for button in _swipe_choices:
		button.hide()
	_update_swipe_hint()

func cancel_swipe_input() -> void:
	_cancel_futo()
	cancel_swipe()
	invalidate_swipe_replacement()
	_reset_tap_word()

func _exit_tree() -> void:
	if _autocorrect_task >= 0:
		WorkerThreadPool.wait_for_task_completion(_autocorrect_task)
		_autocorrect_task = -1
	if _suggest_task >= 0:
		WorkerThreadPool.wait_for_task_completion(_suggest_task)
		_suggest_task = -1

func _reset_tap_word() -> void:
	_suggest_generation += 1
	_tap_word = ""
	_tap_points.clear()
	_tap_capital = false
	_tap_verbatim = false
	_tap_finished = false
	if _replacement.get("kind", "") == "tap":
		invalidate_swipe_replacement()

## Follow a key the user tapped so the strip can suggest the word it belongs
## to. `at` is where the ray hit, which weighs nearby-key corrections.
func _note_tap_key(code: int, at: Vector2) -> void:
	if code >= KEY_A and code <= KEY_Z and not (_ctrl_on or _alt_on):
		if _tap_finished:
			_reset_tap_word()
		if _tap_word.is_empty():
			_tap_capital = _shift_on and not _caps_on
			_tap_verbatim = _caps_on
		elif _shift_on or _caps_on:
			_tap_verbatim = true
		_tap_word += char(code - KEY_A + 97)
		_tap_points.append(at)
	elif code == KEY_BACKSPACE and not _tap_finished and not _tap_word.is_empty():
		_tap_word = _tap_word.left(-1)
		_tap_points.remove_at(_tap_points.size() - 1)
	elif code == KEY_SPACE and not _tap_word.is_empty() and not _tap_finished:
		_tap_finished = true
	elif code == KEY_SHIFT or code == KEY_CAPSLOCK:
		return
	else:
		_reset_tap_word()
		return
	_show_tap_suggestions()

## Ask for suggestions for the tracked word. Ranking a long misspelling takes
## up to ~25 ms on a Quest 3, more than a frame, so it runs on a worker and the
## strip fills in when it lands. Only one ranking runs at a time; a word that
## changed meanwhile is ranked next, and stale results are dropped.
func _show_tap_suggestions() -> void:
	invalidate_swipe_replacement()
	_suggest_generation += 1
	if _tap_verbatim or _tap_word.length() < 2 or not visible or not _target_ready():
		return
	_suggest_wanted = _suggest_generation
	_start_suggestions()

func _start_suggestions() -> void:
	if _suggest_task >= 0 or _suggest_wanted != _suggest_generation:
		return
	_suggest_wanted = -1
	_suggest_task_generation = _suggest_generation
	_suggest_task = WorkerThreadPool.add_task(_suggest_in_background.bind(
		_suggest_generation, _tap_word, _tap_points.duplicate()), false, "Keyboard suggestions")

func _suggest_in_background(generation: int, word: String, points: PackedVector2Array) -> void:
	var words := _autocorrect.suggest(word, points)
	_suggest_lock.lock()
	_suggest_result = [generation, words]
	_suggest_lock.unlock()
	_take_suggestions.call_deferred(generation)

func _take_suggestions(generation: int) -> void:
	if _suggest_task < 0 or generation != _suggest_task_generation:
		return
	WorkerThreadPool.wait_for_task_completion(_suggest_task)
	_suggest_task = -1
	_suggest_lock.lock()
	var result := _suggest_result
	_suggest_result = []
	_suggest_lock.unlock()
	if not result.is_empty() and result[0] == _suggest_generation:
		_present_tap_suggestions(result[1])
	_start_suggestions()

## Finish rankings still in flight now instead of on a later frame.
func settle_suggestions() -> void:
	while _suggest_task >= 0:
		_take_suggestions(_suggest_task_generation)

func _present_tap_suggestions(words: Array[String]) -> void:
	if _tap_verbatim or not visible or not _target_ready():
		return
	# A finished word only keeps the strip when there is a fix to offer.
	if words.is_empty() or (_tap_finished and words[0] == _tap_word):
		return
	_replacement = {"kind": "tap", "words": words, "browser": _focused_browser(),
		"streaming": main.is_streaming, "expires": Time.get_ticks_msec() + CORRECTION_MSEC}
	for i in range(words.size()):
		_swipe_choices[i].text = _tap_display(words[i])
		_swipe_choices[i].show()
	_update_swipe_hint()

func _tap_display(word: String) -> String:
	return word.substr(0, 1).to_upper() + word.substr(1) if _tap_capital else word

## Replace the tracked word with a suggestion, rewriting only the letters that
## differ, and end it with a space.
func _select_tap_word(index: int) -> void:
	if not _can_replace_swipe() or index < 0 or index >= _replacement.words.size():
		invalidate_swipe_replacement()
		return
	var chosen: String = _replacement.words[index]
	var typed := _tap_word
	var finished := _tap_finished
	var capital := _tap_capital
	invalidate_swipe_replacement()
	var prefix := 0
	while prefix < mini(typed.length(), chosen.length()) and typed[prefix] == chosen[prefix]:
		prefix += 1
	for _step in range(typed.length() - prefix + (1 if finished else 0)):
		_tap_swipe_key(KEY_BACKSPACE)
	for i in range(prefix, chosen.length()):
		var code := KEY_A + chosen.unicode_at(i) - 97
		if i == 0 and capital and not _shift_on and not _caps_on:
			_send_key(KEY_SHIFT, 3)
			_tap_swipe_key(code)
			_send_key(KEY_SHIFT, 4)
		else:
			_tap_swipe_key(code)
	_tap_swipe_key(KEY_SPACE)
	_reset_tap_word()
	_update_swipe_hint(chosen)

func _select_swipe_word(index: int) -> void:
	if _replacement.get("kind", "") == "tap":
		_select_tap_word(index)
		return
	if not _can_replace_swipe() or index < 0 or index >= _replacement.words.size():
		invalidate_swipe_replacement()
		return
	var removed: String = _replacement.words[0]
	var chosen: String = _replacement.words[index]
	var shape: PackedVector2Array = _replacement.shape
	invalidate_swipe_replacement()
	if index > 0:
		for _step in range(removed.length() + 1):
			_tap_swipe_key(KEY_BACKSPACE)
		_type_swipe_word(chosen)
	_remember_swipe(chosen, shape)
	_update_swipe_hint(chosen)

func _personal_choice(words: Array[String], shape: PackedVector2Array) -> String:
	if shape.is_empty():
		return ""
	var best_distance := 0.30 * 0.30
	var best := ""
	for sample in _learned_swipes:
		if not words.has(sample.word) or sample.shape.size() != shape.size():
			continue
		var distance := 0.0
		for i in range(shape.size()):
			var old := Vector2(sample.shape[i][0], sample.shape[i][1])
			distance += old.distance_squared_to(shape[i])
		distance /= shape.size()
		if distance <= best_distance:
			best_distance = distance
			best = sample.word
	return best

func _remember_swipe(word: String, shape: PackedVector2Array) -> void:
	if shape.is_empty():
		return
	var points: Array = []
	for pt in shape:
		points.append([pt.x, pt.y])
	_learned_swipes.append({"word": word, "shape": points})
	if _learned_swipes.size() > LEARN_LIMIT:
		_learned_swipes.pop_front()
	var file := FileAccess.open(_learn_path, FileAccess.WRITE)
	if file:
		file.store_string(JSON.stringify(_learned_swipes))

func _load_swipe_learning() -> void:
	var file := FileAccess.open(_learn_path, FileAccess.READ)
	if not file or file.get_length() > 262144:
		return
	var entries = JSON.parse_string(file.get_as_text())
	if not entries is Array:
		return
	for entry in entries.slice(-LEARN_LIMIT):
		if not entry is Dictionary or not entry.get("word") is String or not entry.get("shape") is Array:
			continue
		if not _valid_swipe_word(entry.word) or entry.shape.size() != SwipeStroke.SAMPLES:
			continue
		if entry.shape.all(func(pt): return pt is Array and pt.size() == 2 and (pt[0] is float or pt[0] is int) and (pt[1] is float or pt[1] is int)):
			_learned_swipes.append(entry)

func _reset_swipe_learning() -> void:
	_learned_swipes.clear()
	if FileAccess.file_exists(_learn_path):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(_learn_path))

func handle_pointer(pixel_pos: Vector2, clicking: bool, was_clicking: bool, hand: XRController3D = null):
	if not visible:
		if _primary_hover_key != -1:
			_primary_hover_key = -1
			_apply_hover_states()
		return

	var new_key = _key_from_pos(pixel_pos)
	if new_key != _primary_hover_key:
		_primary_hover_key = new_key
		_apply_hover_states()

	if owns_swipe(SWIPE_PRIMARY):
		update_swipe(SWIPE_PRIMARY, pixel_pos, clicking, hand)
		return
	if _bench_pointer(SWIPE_PRIMARY, new_key, pixel_pos, clicking and not was_clicking):
		return
	if clicking and not was_clicking and _try_swipe_press(SWIPE_PRIMARY, new_key, pixel_pos):
		return

	if pixel_pos.x >= _kb_width:
		if clicking and not was_clicking and not trackpad_active:
			trackpad_active = true
			_trackpad_hand = hand if hand else main.right_hand
			_last_hand_pos = _trackpad_hand.global_position
			_set_tp_active_visual(true)
			_update_tp_hint()
		return

	var ev_motion = InputEventMouseMotion.new()
	ev_motion.position = pixel_pos
	ev_motion.global_position = pixel_pos
	ev_motion.button_mask = MOUSE_BUTTON_MASK_LEFT if clicking else 0
	viewport.push_input(ev_motion)
	if clicking and not was_clicking:
		var ev = InputEventMouseButton.new()
		ev.position = pixel_pos
		ev.global_position = pixel_pos
		ev.button_index = MOUSE_BUTTON_LEFT
		ev.pressed = true
		viewport.push_input(ev)
		var key_code = _key_from_pos(pixel_pos)
		if key_code != -1:
			_on_key_press(key_code)
			_note_tap_key(key_code, pixel_pos)
	elif not clicking and was_clicking:
		var ev = InputEventMouseButton.new()
		ev.position = pixel_pos
		ev.global_position = pixel_pos
		ev.button_index = MOUSE_BUTTON_LEFT
		ev.pressed = false
		viewport.push_input(ev)
		for kc in _held_keys.keys():
			_on_key_release(kc)
		_held_keys.clear()

func handle_secondary_key(pixel_pos: Vector2, pressed: bool, hand: XRController3D = null):
	if not visible:
		return
	if owns_swipe(SWIPE_SECONDARY):
		update_swipe(SWIPE_SECONDARY, pixel_pos, pressed, hand)
		return
	var key_code = _key_from_pos(pixel_pos)
	if _bench_pointer(SWIPE_SECONDARY, key_code, pixel_pos, pressed):
		return
	if pressed and _try_swipe_press(SWIPE_SECONDARY, key_code, pixel_pos):
		return
	var ev = InputEventMouseButton.new()
	ev.position = pixel_pos
	ev.global_position = pixel_pos
	ev.button_index = MOUSE_BUTTON_LEFT
	ev.pressed = pressed
	viewport.push_input(ev)
	if not pressed:
		for kc in _held_keys_secondary.keys():
			if kc not in [KEY_SHIFT, KEY_CTRL, KEY_ALT, KEY_CAPSLOCK]:
				_send_key(kc, 4)
		_held_keys_secondary.clear()
		return
	if pixel_pos.x >= _kb_width:
		return
	if key_code == -1:
		return
	if SHORTCUT_CHORDS.has(key_code):
		_send_shortcut(key_code)
		_reset_tap_word()
		return
	if key_code in [KEY_SHIFT, KEY_CTRL, KEY_ALT, KEY_CAPSLOCK]:
		_on_key_press(key_code)
		if key_code != KEY_CAPSLOCK:
			_held_keys_secondary[key_code] = true
	else:
		_send_key(key_code, 3)
		_held_keys_secondary[key_code] = true
		_note_tap_key(key_code, pixel_pos)

func handle_secondary_pointer(pixel_pos: Vector2):
	if not visible:
		if _secondary_hover_key != -1:
			_secondary_hover_key = -1
			_apply_hover_states()
		return
	var new_key = _key_from_pos(pixel_pos)
	if new_key != _secondary_hover_key:
		_secondary_hover_key = new_key
		_apply_hover_states()

func _apply_hover_states():
	for kd in _key_data:
		var key_code = kd["key"]
		var hovered = (key_code == _primary_hover_key or key_code == _secondary_hover_key)
		var use_style = kd["hover_style"] if hovered else kd["norm_style"]
		if kd["last_style"] != use_style:
			kd["last_style"] = use_style
			kd["btn"].add_theme_stylebox_override("normal", use_style)

func _set_tp_active_visual(active: bool):
	var base_color = Color(0.25, 0.25, 0.35, 0.4)
	var active_color = Color(0.3, 0.6, 1.0, 0.9)
	_apply_border_active(_tp_border, active, base_color, active_color)
	_update_tp_hint()

func _update_tp_hint():
	if not _tp_hint_label:
		return
	if trackpad_active:
		_tp_hint_label.text = "Click thumbstick\nto exit"
		_tp_hint_label.add_theme_color_override("font_color", Color(0.6, 0.8, 1.0, 0.8))
	else:
		_tp_hint_label.text = "Click trigger\nto activate"
		_tp_hint_label.add_theme_color_override("font_color", Color(0.45, 0.45, 0.5, 0.4))

func _process(_delta):
	_poll_futo()
	_poll_bench_futo()
	if not _replacement.is_empty() and not _can_replace_swipe():
		invalidate_swipe_replacement()
	if not is_visible_in_tree() or not main.is_streaming:
		if trackpad_active:
			_deactivate_trackpad()
		return

	if not trackpad_active:
		return

	var hand := _trackpad_hand
	if not is_instance_valid(hand):
		_deactivate_trackpad()
		return

	var stick_click = hand.is_button_pressed("primary_click")
	if stick_click and not _tp_was_stick_click:
		_deactivate_trackpad()
		thumbstick_exit_flag = true
		_tp_was_stick_click = stick_click
		return
	_tp_was_stick_click = stick_click

	var trigger = hand.get_float("trigger")
	if trigger > 0.5 and not _tp_left_clicking:
		main.stream_backend.send_mouse_button_event(7, 1)
		_tp_left_clicking = true
	elif trigger <= 0.5 and _tp_left_clicking:
		main.stream_backend.send_mouse_button_event(8, 1)
		_tp_left_clicking = false

	var gripping = hand.is_button_pressed("grip_click") or hand.get_float("grip") > 0.5
	if gripping and not _tp_right_clicking:
		main.stream_backend.send_mouse_button_event(7, 3)
		_tp_right_clicking = true
	elif not gripping and _tp_right_clicking:
		main.stream_backend.send_mouse_button_event(8, 3)
		_tp_right_clicking = false

	var stick_y = hand.get_vector2("primary").y
	if absf(stick_y) > 0.4:
		var clicks = int(stick_y * 0.8)
		if clicks != 0:
			main.stream_backend.send_scroll_event(clicks)

	var hand_pos = hand.global_position
	var delta_3d = hand_pos - _last_hand_pos

	if delta_3d.length() < _dead_zone:
		_last_hand_pos = hand_pos
		return

	var cam_right = main.xr_camera.global_transform.basis.x
	var cam_up = main.xr_camera.global_transform.basis.y

	var dx = delta_3d.dot(cam_right) * _sensitivity
	var dy = -delta_3d.dot(cam_up) * _sensitivity

	var idx = int(dx)
	var idy = int(dy)

	if idx != 0 or idy != 0:
		main.stream_backend.send_mouse_move_event(idx, idy)

	_last_hand_pos = hand_pos

func _deactivate_trackpad():
	trackpad_active = false
	_trackpad_hand = null
	_set_tp_active_visual(false)
	if _tp_left_clicking:
		main.stream_backend.send_mouse_button_event(8, 1)
		_tp_left_clicking = false
	if _tp_right_clicking:
		main.stream_backend.send_mouse_button_event(8, 3)
		_tp_right_clicking = false

# Keys sit 6 px (3 mm) apart. A ray that lands in that gap belongs to the
# nearest key rather than typing nothing; the margin stops short of the edges
# of the keyboard and the suggestion strip.
const KEY_GAP_SNAP := 3.5

func _key_from_pos(pixel_pos: Vector2) -> int:
	var nearest := -1
	var nearest_distance := KEY_GAP_SNAP
	for kd in _key_data:
		var btn = kd["btn"]
		var dx := maxf(maxf(btn.position.x - pixel_pos.x, pixel_pos.x - (btn.position.x + btn.size.x)), 0.0)
		var dy := maxf(maxf(btn.position.y - pixel_pos.y, pixel_pos.y - (btn.position.y + btn.size.y)), 0.0)
		if dx == 0.0 and dy == 0.0:
			return kd["key"]
		var distance := Vector2(dx, dy).length()
		if distance <= nearest_distance:
			nearest = kd["key"]
			nearest_distance = distance
	return nearest

func _focused_browser() -> RefCounted:
	var browser: RefCounted = main.get("browser_prototype")
	if main.get("screen_sources") != null:
		browser = main.screen_sources.focused_browser()
	return browser

func _send_key(code: int, action: int) -> void:
	var browser := _focused_browser()
	if browser and browser.active:
		browser.key(code, action)
	else:
		main.input_handler.send_stream_key(code, action)

func release_for_focus_loss() -> void:
	cancel_swipe_input()
	for code in _held_keys:
		if int(code) >= 0: _send_key(code, 4)
	for code in _held_keys_secondary:
		if int(code) >= 0: _send_key(code, 4)
	_held_keys.clear()
	_held_keys_secondary.clear()
	_shift_on = false
	_ctrl_on = false
	_alt_on = false
	_apply_modifier_visuals()

func _on_key_press(key_code: int):
	if SHORTCUT_CHORDS.has(key_code):
		_send_shortcut(key_code)
		return
	if _ctrl_on and key_code in [KEY_C,KEY_V,KEY_X]:
		_send_shortcut({KEY_C:SHORTCUT_COPY,KEY_V:SHORTCUT_PASTE,KEY_X:SHORTCUT_CUT}[key_code])
		return
	if key_code == KEY_SHIFT:
		_shift_on = not _shift_on
		_apply_modifier_visuals()
		_send_key(KEY_SHIFT, 3 if _shift_on else 4)
		if _shift_on:
			_held_keys[key_code] = true
		return
	if key_code == KEY_CTRL:
		_ctrl_on = not _ctrl_on
		_apply_modifier_visuals()
		_send_key(KEY_CTRL, 3 if _ctrl_on else 4)
		if _ctrl_on:
			_held_keys[key_code] = true
		return
	if key_code == KEY_ALT:
		_alt_on = not _alt_on
		_apply_modifier_visuals()
		_send_key(KEY_ALT, 3 if _alt_on else 4)
		if _alt_on:
			_held_keys[key_code] = true
		return
	if key_code == KEY_CAPSLOCK:
		_caps_on = not _caps_on
		_apply_modifier_visuals()
		_send_key(KEY_CAPSLOCK, 3)
		_send_key(KEY_CAPSLOCK, 4)
		return
	_send_key(key_code, 3)
	_held_keys[key_code] = true

func _send_shortcut(shortcut_code: int) -> void:
	var sharing = main.get("clipboard_sharing")
	var operation: String = {SHORTCUT_COPY:"copy",SHORTCUT_CUT:"cut",SHORTCUT_PASTE:"paste"}.get(shortcut_code,"")
	if sharing != null and not operation.is_empty():
		sharing.perform(operation,_send_shortcut_raw.bind(shortcut_code))
	else: _send_shortcut_raw(shortcut_code)

func _send_shortcut_raw(shortcut_code: int) -> void:
	var chord: Array = SHORTCUT_CHORDS.get(shortcut_code, [])
	if chord.is_empty():
		return
	var pressed_here: Array[int] = []
	for key_code in chord:
		if _modifier_is_latched(key_code):
			continue
		_send_key(key_code, 3)
		pressed_here.append(key_code)
	for i in range(pressed_here.size() - 1, -1, -1):
		_send_key(pressed_here[i], 4)

func _modifier_is_latched(key_code: int) -> bool:
	match key_code:
		KEY_SHIFT:
			return _shift_on
		KEY_CTRL:
			return _ctrl_on
		KEY_ALT:
			return _alt_on
	return false

func _on_key_release(key_code: int):
	if key_code == KEY_SHIFT or key_code == KEY_CTRL or key_code == KEY_ALT:
		return
	_send_key(key_code, 4)

func _apply_modifier_visuals():
	for kd in _key_data:
		var btn = kd["btn"]
		var mod = kd["mod"]
		var is_on = false
		if mod == "shift":
			is_on = _shift_on
		elif mod == "ctrl":
			is_on = _ctrl_on
		elif mod == "alt":
			is_on = _alt_on
		elif kd["key"] == KEY_CAPSLOCK:
			is_on = _caps_on
		else:
			continue
		var bg = Color(0.35, 0.45, 0.6, 1.0) if is_on else Color(0.2, 0.2, 0.22, 0.9)
		var border = Color(0.5, 0.6, 0.75, 1.0) if is_on else Color(0.35, 0.35, 0.38, 1.0)
		var style = _make_key_style(bg, border)
		kd["norm_style"] = style
		btn.add_theme_stylebox_override("normal", style)
	var shifted = _shift_on or _caps_on
	for kd in _key_data:
		var shift_label = kd.get("s", "")
		if shift_label == "":
			continue
		var btn = kd["btn"]
		btn.text = shift_label if shifted else kd["l"]

func _place_default():
	var offset = Vector3(0, -0.7, 0.6)
	global_position = main.primary_screen.global_position + main.primary_screen.global_transform.basis * offset
	var cam_pos = main.xr_camera.global_position
	var to_cam = (cam_pos - global_position).normalized()
	rotation.y = atan2(to_cam.x, to_cam.z)
	rotation.x = -PI / 4.0

func _on_hide():
	cancel_swipe_input()
	_save_offset()
	_deactivate_trackpad()
