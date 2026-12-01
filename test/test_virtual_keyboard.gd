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

class LocalFuto extends RefCounted:
	var reply := "."
	func futoSwipeStatus() -> int: return 1
	func submitFutoSwipe(_stroke: String) -> int: return 123
	func takeFutoSwipe(ticket: int) -> String: return reply if ticket == 123 else ""

func _init():
	call_deferred("_run")

func _run() -> void:
	if not _test_local_futo() or not _test_swipe_input() or not _test_swipe_correction() or not _test_tap_suggestions():
		quit(1)
		return
	if not await _test_bench_routing():
		quit(1)
		return
	_test_shortcut_row()
	_test_shortcut_chords()
	_test_focus_loss()
	print("All virtual_keyboard tests passed")
	quit()

func _test_bench_routing() -> bool:
	var owner := Owner.new()
	owner.is_streaming = false # The test must not need a text target.
	root.add_child(owner)
	var keyboard := VirtualKeyboard.new(owner)
	owner.add_child(keyboard)
	keyboard.build()
	keyboard.show()
	var toggle := keyboard.find_child("SwipeBenchToggle", true, false) as Button
	if not toggle or not toggle.is_visible_in_tree():
		push_error("The floating keyboard must have a visible opt-in Swipe test button")
		owner.free()
		return false
	var bench = toggle.get_parent()
	bench.set("_capture_path", "user://virtual-keyboard-bench-routing-test.json")
	var bridge := LocalFuto.new()
	bridge.reply = "hello"
	keyboard.set("_futo_app", bridge)
	var centers := {}
	for data in keyboard._key_data:
		centers[data.key] = data.btn.get_rect().get_center()
	keyboard.handle_secondary_key(toggle.get_rect().get_center(), true)
	keyboard.handle_secondary_key(toggle.get_rect().get_center(), false)
	var enabled: bool = bench.is_active()
	keyboard.handle_pointer(centers[KEY_A], true, false)
	keyboard.handle_pointer(centers[KEY_A], false, true)
	keyboard.handle_secondary_key(centers[KEY_SPACE], true)
	keyboard.handle_secondary_key(centers[KEY_SPACE], false)
	var no_tap: bool = bench.current_prompt() == "hello" and not keyboard.trackpad_active
	keyboard.handle_pointer(centers[KEY_H], true, false)
	for key in [KEY_E, KEY_L, KEY_O]:
		keyboard.handle_pointer(centers[key], true, true)
	keyboard.handle_pointer(centers[KEY_O], false, true)
	for frame in range(100):
		if not bench.is_busy(): break
		await create_timer(0.01).timeout
	var summary: Dictionary = bench.report()
	var paired: bool = summary.accepted == 1 and summary.paired == 1 and summary.futo.top1 == 1
	keyboard.hide()
	var cancelled: bool = not bench.is_active()
	var success: bool = enabled and no_tap and paired and cancelled and owner.stream_backend.keys.is_empty()
	if not success:
		push_error("Bench routing failed: enabled=%s tap_suppressed=%s paired=%s hide_cancelled=%s keys=%s" % [enabled, no_tap, paired, cancelled, owner.stream_backend.keys])
	owner.free()
	return success

func _test_local_futo() -> bool:
	var owner := Owner.new()
	root.add_child(owner)
	var keyboard := VirtualKeyboard.new(owner)
	owner.add_child(keyboard)
	keyboard.build()
	keyboard.show()
	var bridge := LocalFuto.new()
	keyboard.set("_futo_app", bridge)
	var centers := {}
	for data in keyboard._key_data:
		centers[data.key] = data.btn.get_rect().get_center()
	var swipe_hello := func():
		keyboard.handle_pointer(centers[KEY_H], true, false)
		for key in [KEY_E, KEY_L, KEY_O]:
			keyboard.handle_pointer(centers[key], true, true)
		keyboard.handle_pointer(centers[KEY_O], false, true)
	swipe_hello.call()
	if not owner.stream_backend.keys.is_empty():
		push_error("Offline swipe must wait for the on-device reply instead of typing the baseline now")
		owner.free()
		return false
	bridge.reply = "help\thello"
	keyboard._process(0)
	var committed: bool = keyboard._swipe_choices[0].text == "help" and owner.stream_backend.keys.size() == 10
	owner.stream_backend.keys.clear()
	bridge.reply = "."
	swipe_hello.call()
	keyboard.cancel_swipe_input()
	bridge.reply = "help"
	keyboard._process(0)
	var cancelled: bool = owner.stream_backend.keys.is_empty()
	bridge.reply = ""
	swipe_hello.call()
	keyboard._process(0)
	var fallback: bool = keyboard._swipe_choices[0].text == "hello" and owner.stream_backend.keys.size() == 12
	owner.stream_backend.keys.clear()
	bridge.reply = "help"
	swipe_hello.call()
	keyboard._futo_pending.deadline = Time.get_ticks_msec()
	keyboard._process(0)
	var expired: bool = owner.stream_backend.keys == _keys([KEY_H, KEY_E, KEY_L, KEY_L, KEY_O, KEY_SPACE])
	if not expired:
		push_error("A ready FUTO reply at the deadline must fall back to HELLO, got %s" % [owner.stream_backend.keys])
	owner.free()
	if not (committed and cancelled and fallback):
		push_error("Incorrect local FUTO commit=%s cancel=%s fallback=%s" % [committed, cancelled, fallback])
	return committed and cancelled and fallback and expired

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

func _keys(codes: Array) -> Array:
	var events: Array = []
	for key in codes:
		events.append_array([[key, 3], [key, 4]])
	return events

func _tap(keyboard, at: Vector2) -> void:
	keyboard.handle_pointer(at, true, false)
	keyboard.handle_pointer(at, false, true)
	keyboard.settle_suggestions()

func _test_tap_suggestions() -> bool:
	var owner := Owner.new()
	root.add_child(owner)
	var keyboard := VirtualKeyboard.new(owner)
	owner.add_child(keyboard)
	keyboard.build()
	keyboard.show()
	keyboard._autocorrect.load_lexicon()
	var centers := {}
	for data in keyboard._key_data:
		centers[data.key] = data.btn.get_rect().get_center()
	var choice: Vector2 = keyboard._swipe_choices[0].get_rect().get_center()
	var failures: Array[String] = []

	# A tap in the gap between keys goes to the nearer key instead of nowhere,
	# but the snap does not reach past the gap.
	var q: Rect2 = keyboard._key_data.filter(func(d): return d.key == KEY_Q)[0].btn.get_rect()
	var w: Rect2 = keyboard._key_data.filter(func(d): return d.key == KEY_W)[0].btn.get_rect()
	var gap_y := q.get_center().y
	if keyboard._key_from_pos(Vector2(q.end.x + 1.0, gap_y)) != KEY_Q \
			or keyboard._key_from_pos(Vector2(w.position.x - 1.0, gap_y)) != KEY_W:
		failures.append("a tap in the gap between Q and W must reach the nearer key")
	var left_edge: float = keyboard._key_data.map(func(d): return d.btn.position.x).min()
	if keyboard._key_from_pos(Vector2(left_edge - 10.0, gap_y)) != -1:
		failures.append("the gap snap must not reach well outside the keys")
	var below_q := Vector2(q.get_center().x, q.end.y + 2.0)
	if keyboard._key_from_pos(below_q) == -1:
		failures.append("a tap between rows must reach a key")

	# Rankings on the real key layout, for misspellings typed dead-centre.
	var expected := {"helo": "hello", "teh": "the", "adn": "and", "wierd": "weird",
		"recive": "receive", "thier": "their", "goign": "going", "jist": "just",
		"definately": "definitely", "keybaord": "keyboard", "pleasw": "please"}
	for word in expected:
		var taps := PackedVector2Array()
		for i in range(word.length()):
			taps.append(centers[KEY_A + word.unicode_at(i) - 97])
		var top: Array[String] = keyboard._autocorrect.suggest(word, taps)
		if top.is_empty() or top[0] != expected[word]:
			failures.append("'%s' must rank '%s' first, got %s" % [word, expected[word], top])

	# Rankings run on a worker. Taps that land before a ranking finishes only
	# ever show suggestions for the latest word.
	var fast := [KEY_K, KEY_E, KEY_Y, KEY_B, KEY_A, KEY_O, KEY_R, KEY_D]
	for key in fast + [KEY_ENTER]:
		keyboard.handle_pointer(centers[key], true, false)
		keyboard.handle_pointer(centers[key], false, true)
	if keyboard._suggest_task < 0:
		failures.append("a ranking must still be in flight when Enter lands")
	keyboard.settle_suggestions()
	if keyboard._swipe_choices[0].visible:
		failures.append("a ranking that lands after the word ended must be dropped")
	for key in fast:
		keyboard.handle_pointer(centers[key], true, false)
		keyboard.handle_pointer(centers[key], false, true)
	keyboard.settle_suggestions()
	if keyboard._swipe_choices[0].text != "keyboard" or keyboard._tap_word != "keybaord":
		failures.append("fast taps must settle on the latest word, got %s" % keyboard._swipe_choices[0].text)
	_tap(keyboard, centers[KEY_ENTER])
	owner.stream_backend.keys.clear()

	# Tapped letters type immediately and the strip offers a correction.
	for key in [KEY_T, KEY_E, KEY_H]:
		_tap(keyboard, centers[key])
	if owner.stream_backend.keys != _keys([KEY_T, KEY_E, KEY_H]):
		failures.append("taps must type their letters unchanged")
	if not (keyboard._swipe_choices[0].visible and keyboard._swipe_choices[0].text == "the"):
		failures.append("'teh' must offer 'the' first, got %s" % keyboard._swipe_choices[0].text)
	# Choosing it rewrites only what differs, then adds a space.
	owner.stream_backend.keys.clear()
	_tap(keyboard, choice)
	if owner.stream_backend.keys != _keys([KEY_BACKSPACE, KEY_BACKSPACE, KEY_H, KEY_E, KEY_SPACE]):
		failures.append("choosing 'the' over 'teh' sent %s" % [owner.stream_backend.keys])
	# The choice is spent: pressing the strip again sends nothing.
	owner.stream_backend.keys.clear()
	_tap(keyboard, choice)
	if not owner.stream_backend.keys.is_empty():
		failures.append("a used suggestion must not type again")

	# After Space, a misspelled word can still be fixed, including its space.
	owner.stream_backend.keys.clear()
	for key in [KEY_T, KEY_E, KEY_H, KEY_SPACE]:
		_tap(keyboard, centers[key])
	if not (keyboard._swipe_choices[0].visible and keyboard._swipe_choices[0].text == "the"):
		failures.append("a finished 'teh' must still offer 'the'")
	owner.stream_backend.keys.clear()
	_tap(keyboard, choice)
	if owner.stream_backend.keys != _keys([KEY_BACKSPACE, KEY_BACKSPACE, KEY_BACKSPACE, KEY_H, KEY_E, KEY_SPACE]):
		failures.append("fixing a finished word sent %s" % [owner.stream_backend.keys])

	# A correctly spelled finished word needs no strip.
	for key in [KEY_T, KEY_H, KEY_E, KEY_SPACE]:
		_tap(keyboard, centers[key])
	if keyboard._swipe_choices[0].visible:
		failures.append("a correct word must not keep suggestions after Space")

	# Backspace edits the tracked word; other keys end it.
	for key in [KEY_H, KEY_E, KEY_L, KEY_P, KEY_BACKSPACE]:
		_tap(keyboard, centers[key])
	if keyboard._tap_word != "hel":
		failures.append("backspace must remove the last tracked letter, got %s" % keyboard._tap_word)
	_tap(keyboard, centers[KEY_ENTER])
	if keyboard._tap_word != "" or keyboard._swipe_choices[0].visible:
		failures.append("Enter must end the tracked word and hide suggestions")

	# A word typed with Shift keeps its capital when corrected.
	owner.stream_backend.keys.clear()
	_tap(keyboard, centers[KEY_SHIFT])
	_tap(keyboard, centers[KEY_W])
	_tap(keyboard, centers[KEY_SHIFT])
	for key in [KEY_I, KEY_E, KEY_R, KEY_D]:
		_tap(keyboard, centers[key])
	owner.stream_backend.keys.clear()
	if keyboard._swipe_choices[0].text == "Weird":
		_tap(keyboard, choice)
		# Only "ierd" is rewritten; the capital W stays as typed.
		if owner.stream_backend.keys != _keys([KEY_BACKSPACE, KEY_BACKSPACE, KEY_BACKSPACE, KEY_BACKSPACE, KEY_E, KEY_I, KEY_R, KEY_D, KEY_SPACE]):
			failures.append("keeping the capital W sent %s" % [owner.stream_backend.keys])
	else:
		failures.append("'Wierd' must offer 'Weird', got %s" % keyboard._swipe_choices[0].text)
	# Words typed in caps (acronyms) are left alone.
	_tap(keyboard, centers[KEY_SHIFT])
	for key in [KEY_N, KEY_A, KEY_S, KEY_A]:
		_tap(keyboard, centers[key])
	_tap(keyboard, centers[KEY_SHIFT])
	if keyboard._swipe_choices[0].visible:
		failures.append("an all-caps word must not get suggestions")
	_tap(keyboard, centers[KEY_SPACE])

	# Suggestions also follow typing with swipe turned off, and pointer or focus
	# changes outside the keyboard drop the tracked word.
	var toggle: Vector2 = keyboard._swipe_toggle.get_rect().get_center()
	_tap(keyboard, toggle)
	for key in [KEY_T, KEY_E, KEY_H]:
		_tap(keyboard, centers[key])
	if not (keyboard._swipe_choices[0].visible and keyboard._swipe_choices[0].text == "the"):
		failures.append("tap suggestions must work with swipe off")
	keyboard.cancel_swipe_input()
	if keyboard._tap_word != "" or keyboard._swipe_choices[0].visible:
		failures.append("cancelling input must drop the tracked word")
	_tap(keyboard, toggle)

	for failure in failures:
		push_error(failure)
	owner.free()
	return failures.is_empty()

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
