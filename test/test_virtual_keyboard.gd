extends SceneTree

class Stream extends RefCounted:
	var keys: Array = []
	var buttons: Array = []
	func send_keyboard_event(code: int, action: int, _modifiers: int) -> void: keys.append([code, action])
	func send_mouse_button_event(action: int, button: int) -> void: buttons.append([action, button])

class Owner extends Node3D:
	var is_streaming := true
	var browser_prototype = null
	var screen_sources = null
	var stream_backend := Stream.new()
	var input_handler: InputHandler
	var pcvr_handover = null
	func _init() -> void: input_handler = InputHandler.new(self)

class Handover extends RefCounted:
	func blocks_workspace() -> bool: return true

func _init():
	call_deferred("_run")

func _run() -> void:
	if not _test_swipe_input() or not _test_swipe_correction():
		quit(1)
		return
	_test_shortcut_row()
	_test_shortcut_chords()
	_test_focus_loss()
	print("All virtual_keyboard tests passed")
	quit()

func _test_swipe_input() -> bool:
	var owner := Owner.new()
	root.add_child(owner)
	var keyboard := VirtualKeyboard.new(owner)
	owner.add_child(keyboard)
	keyboard.build()
	keyboard.show()
	var centers := {}
	for data in keyboard._key_data:
		centers[data.key] = data.btn.get_rect().get_center()
	# Draw H → E → L → O. Double letters share the same point in a swipe.
	keyboard.handle_pointer(centers[KEY_H], true, false)
	var nothing_on_press := owner.stream_backend.keys.is_empty()
	for key in [KEY_E, KEY_L, KEY_O]:
		keyboard.handle_pointer(centers[key], true, true)
	keyboard.handle_pointer(centers[KEY_O], false, true)
	var expected: Array = []
	for key in [KEY_H, KEY_E, KEY_L, KEY_L, KEY_O, KEY_SPACE]:
		expected.append_array([[key, 3], [key, 4]])
	var swipe_works := owner.stream_backend.keys == expected
	owner.stream_backend.keys.clear()
	keyboard.handle_pointer(centers[KEY_A], true, false)
	keyboard.handle_pointer(centers[KEY_A] + Vector2(8, -6), false, true)
	var tap_works := owner.stream_backend.keys == [[KEY_A, 3], [KEY_A, 4]]
	owner.stream_backend.keys.clear()
	# The second controller uses the same recognizer, even after drifting off
	# the panel mid-stroke and coming back before release.
	keyboard.handle_secondary_key(centers[KEY_H], true)
	keyboard.update_swipe(VirtualKeyboard.SWIPE_SECONDARY, centers[KEY_E], true)
	keyboard.update_swipe(VirtualKeyboard.SWIPE_SECONDARY, Vector2(-1, -1), true)
	keyboard.update_swipe(VirtualKeyboard.SWIPE_SECONDARY, centers[KEY_L], true)
	keyboard.handle_secondary_key(centers[KEY_O], false)
	var secondary_works := owner.stream_backend.keys == expected
	owner.stream_backend.keys.clear()
	keyboard.handle_pointer(centers[KEY_H], true, false)
	keyboard.handle_pointer(centers[KEY_E], true, true)
	keyboard.handle_pointer(Vector2(-1, -1), false, true)
	keyboard.handle_pointer(centers[KEY_H], true, false)
	keyboard.release_for_focus_loss()
	keyboard.handle_pointer(centers[KEY_H], false, true)
	var cancelled := owner.stream_backend.keys.is_empty()
	var toggle_pos := keyboard._swipe_toggle.get_rect().get_center()
	keyboard.handle_pointer(toggle_pos, true, false)
	keyboard.handle_pointer(toggle_pos, false, true)
	keyboard.handle_pointer(centers[KEY_H], true, false)
	var swipe_disabled := owner.stream_backend.keys == [[KEY_H, 3]]
	keyboard.handle_pointer(centers[KEY_H], false, true)
	var passed := nothing_on_press and swipe_works and tap_works and secondary_works and cancelled and swipe_disabled
	if not passed:
		push_error("Unexpected swipe behavior: deferred=%s decoded=%s tap=%s second hand=%s cancelled=%s toggle=%s" % [nothing_on_press, swipe_works, tap_works, secondary_works, cancelled, swipe_disabled])
	owner.free()
	return passed

func _test_swipe_correction() -> bool:
	var owner := Owner.new()
	root.add_child(owner)
	var keyboard := VirtualKeyboard.new(owner)
	owner.add_child(keyboard)
	keyboard.build()
	keyboard.show()
	if not keyboard.has_method("_commit_candidates"):
		push_error("Swipe corrections are not yet available")
		owner.free()
		return false
	keyboard._learn_path = "user://test-swipe-learning.json"
	keyboard._reset_swipe_learning()
	var shape := PackedVector2Array([Vector2(200, 330), Vector2(500, 270), Vector2(680, 400)])
	keyboard._commit_candidates(["car", "cat", "can"], shape)
	var shown_first: bool = keyboard._swipe_choices[0].visible and keyboard._swipe_choices[0].text == "car"
	if not shown_first:
		push_error("The first suggestion must show the word already typed")
		owner.free()
		return false
	var first: Vector2 = keyboard._swipe_choices[0].get_rect().get_center()
	var before_confirm: Array = owner.stream_backend.keys.duplicate()
	keyboard.handle_pointer(first, true, false)
	var confirmed: bool = owner.stream_backend.keys == before_confirm and keyboard._learned_swipes.size() == 1 and keyboard._learned_swipes[0].word == "car"
	keyboard._reset_swipe_learning()
	owner.stream_backend.keys.clear()
	keyboard._commit_candidates(["car", "cat", "can"], shape)
	var option: Vector2 = keyboard._swipe_choices[1].get_rect().get_center()
	keyboard.handle_pointer(option, true, false)
	var correction: Array = owner.stream_backend.keys.duplicate()
	var expected: Array = []
	for key in [KEY_C, KEY_A, KEY_R, KEY_SPACE, KEY_BACKSPACE, KEY_BACKSPACE, KEY_BACKSPACE, KEY_BACKSPACE, KEY_C, KEY_A, KEY_T, KEY_SPACE]:
		expected.append_array([[key, 3], [key, 4]])
	var correct := correction == expected
	# Reload from disk and use a similar trace: the correction wins next time.
	keyboard._learned_swipes.clear()
	keyboard._load_swipe_learning()
	owner.stream_backend.keys.clear()
	shape[1] += Vector2(5, -3)
	keyboard._commit_candidates(["car", "cat", "can"], shape)
	var learned := owner.stream_backend.keys == expected.slice(-8)
	keyboard.invalidate_swipe_replacement()
	owner.stream_backend.keys.clear()
	keyboard.handle_pointer(option, true, false)
	var stale := owner.stream_backend.keys.is_empty()
	keyboard._reset_swipe_learning()
	if not (confirmed and correct and learned and stale):
		push_error("Swipe correction test failed: replace=%s persisted=%s expired=%s" % [correct, learned, stale])
	owner.free()
	return confirmed and correct and learned and stale

func _test_focus_loss() -> void:
	var owner := Owner.new()
	var keyboard := VirtualKeyboard.new(owner)
	keyboard._on_key_press(KEY_SHIFT)
	keyboard._on_key_press(KEY_A)
	owner.input_handler.send_stream_key(KEY_B, 3)
	owner.input_handler.send_stream_mouse_button(7, 1)
	owner.pcvr_handover = Handover.new()
	var count := owner.stream_backend.keys.size()
	owner.input_handler.send_stream_key(KEY_C, 3)
	assert(owner.stream_backend.keys.size() == count)
	owner.input_handler.send_stream_mouse_button(7, 2)
	assert(owner.stream_backend.buttons == [[7, 1]])
	owner.input_handler.release_host_inputs()
	keyboard.release_for_focus_loss()
	assert([KEY_A, 4] in owner.stream_backend.keys)
	assert([KEY_B, 4] in owner.stream_backend.keys)
	assert([KEY_SHIFT, 4] in owner.stream_backend.keys)
	assert([8, 1] in owner.stream_backend.buttons)
	assert(owner.input_handler._forwarded_keys.is_empty())
	assert(owner.input_handler._forwarded_mouse_buttons.is_empty())
	assert(keyboard._held_keys.is_empty() and not keyboard._shift_on)
	owner.free()
	keyboard.free()

func _test_shortcut_row() -> void:
	var keyboard := VirtualKeyboard.new(Node3D.new())
	var shortcut_row: Array = keyboard._KEY_ROWS[0]
	assert(shortcut_row.size() == 11)
	assert(shortcut_row[0]["k"] == VirtualKeyboard.SHORTCUT_COPY)
	assert(shortcut_row[4]["k"] == VirtualKeyboard.SHORTCUT_INSERT)
	assert(shortcut_row[4]["l"] == "Ins")
	assert(shortcut_row[-1]["k"] == VirtualKeyboard.SHORTCUT_SECURITY)
	var shortcut_units := 0.0
	for key_data in shortcut_row:
		shortcut_units += float(key_data.get("w", 1.0))
	# The build-time scale widens this shorter row to the same 15-unit span as
	# every conventional keyboard row, aligning both outer edges.
	assert(shortcut_units < VirtualKeyboard.KEY_ROW_UNITS)
	assert(VirtualKeyboard.KEY_ROW_UNITS / shortcut_units > 1.08)
	# The existing function-key row remains directly below the shortcuts.
	assert(keyboard._KEY_ROWS[1][1]["k"] == KEY_F1)
	assert(keyboard._KEY_ROWS[1][12]["k"] == KEY_F12)
	keyboard.main.free()
	keyboard.free()

func _test_shortcut_chords() -> void:
	assert(VirtualKeyboard.SHORTCUT_CHORDS[VirtualKeyboard.SHORTCUT_COPY] == [KEY_CTRL, KEY_C])
	assert(VirtualKeyboard.SHORTCUT_CHORDS[VirtualKeyboard.SHORTCUT_INSERT] == [KEY_INSERT])
	assert(VirtualKeyboard.SHORTCUT_CHORDS[VirtualKeyboard.SHORTCUT_ALT_TAB] == [KEY_ALT, KEY_TAB])
	assert(VirtualKeyboard.SHORTCUT_CHORDS[VirtualKeyboard.SHORTCUT_CLOSE_WINDOW] == [KEY_ALT, KEY_F4])
	assert(VirtualKeyboard.SHORTCUT_CHORDS[VirtualKeyboard.SHORTCUT_SECURITY] == [KEY_CTRL, KEY_ALT, KEY_DELETE])
