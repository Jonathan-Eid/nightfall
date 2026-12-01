extends SceneTree

class Stream extends RefCounted:
	var keys: Array = []
	func send_keyboard_event(code: int, action: int, _modifiers: int) -> void:
		keys.append([code, action])

class Sources extends RefCounted:
	func begin_pointer_frame() -> void: pass
	func cancel_browser_pointers_except(_screen = null) -> void: pass
	func placement_active() -> bool: return false
	func focused_browser(): return null

class Pointers extends RefCounted:
	func hide_primary() -> void: pass
	func hide_secondary() -> void: pass
	func has_secondary() -> bool: return false

class Composition extends RefCounted:
	var in_use := false

class HandPreference extends RefCounted:
	var primary := ControllerMapper.PrimaryHand.RIGHT
	func effective_primary_hand() -> int: return primary
	func check_toggle() -> void: pass
	func is_active() -> bool: return false

class LocalFuto extends RefCounted:
	var reply := "."
	var submissions := 0
	func futoSwipeStatus() -> int: return 1
	func submitFutoSwipe(_stroke: String) -> int:
		submissions += 1
		return 123
	func takeFutoSwipe(ticket: int) -> String: return reply if ticket == 123 else ""

class ObservedKeyboard extends VirtualKeyboard:
	var samples: Array = []
	func update_swipe(swipe_owner: int, pixel_pos: Vector2, pressed: bool, controller: XRController3D = null) -> void:
		if owns_swipe(swipe_owner):
			samples.append([pixel_pos, pressed])
		super(swipe_owner, pixel_pos, pressed, controller)

class Owner extends Node3D:
	var is_xr_active := true
	var is_streaming := true
	var _is_using_hands := false
	var settings := AppSettings.new()
	var input_handler := InputHandler.new(self)
	var browser_prototype = null
	var stream_backend := Stream.new()
	var screen_sources := Sources.new()
	var screen_shortcuts = null
	var composition_pointers := Pointers.new()
	var controller_mapper := HandPreference.new()
	var screens: Array = []
	var virtual_keyboard: ObservedKeyboard
	var right_hand: XRController3D
	var left_hand: XRController3D
	var hand_raycast: RayCast3D
	var left_hand_raycast: RayCast3D
	var contact_dot = null
	var left_contact_dot = null
	var left_comp_cursor = null
	var pointer_cursor = null
	var grabbed_node: Node3D
	var grabbed_corner_idx := -1
	var ui_panel_3d: Node3D
	var ui_viewport: SubViewport
	var ui_controller = null
	var ui_visible := false
	var was_clicking := false
	var was_right_clicking := false
	var mouse_captured_by_stream := false
	var comp := Composition.new()
	var pcvr_handover = null
	var pointer_blocked := false
	func pad_hides_pointer() -> bool: return pointer_blocked
	func screen_cursor_mode(_screen: VRScreen) -> int: return 0
	func set_comp_grab_bar_color(_viewport: SubViewport, _color: Color) -> void: pass
	func _log(_message: String) -> void: pass

var owner: Owner
var interaction: XRInteraction
var trackers: Array[XRControllerTracker] = []
var centers: Dictionary = {}

func _initialize() -> void:
	_run.call_deferred()

func _run() -> void:
	owner = Owner.new()
	root.add_child(owner)
	var laser := Node3D.new()
	laser.name = &"Laser"
	owner.add_child(laser)
	laser.owner = owner
	laser.unique_name_in_owner = true
	owner.virtual_keyboard = ObservedKeyboard.new(owner)
	owner.add_child(owner.virtual_keyboard)
	owner.virtual_keyboard.build()
	owner.virtual_keyboard.show()
	owner.virtual_keyboard._set_collision_active(true)
	for data in owner.virtual_keyboard._key_data:
		centers[data.key] = data.btn.get_rect().get_center()
	owner.right_hand = _make_controller("right")
	owner.left_hand = _make_controller("left")
	owner.hand_raycast = _make_ray()
	owner.left_hand_raycast = _make_ray()
	interaction = XRInteraction.new(owner)
	for _i in range(3): await physics_frame
	var passed := _test_tap_uses_pre_squeeze_aim(0, "primary")
	passed = _test_tap_uses_pre_squeeze_aim(1, "secondary") and passed
	passed = _test_swipe_release_ignores_relaxing_trigger_drift(0, "primary") and passed
	passed = _test_swipe_release_ignores_relaxing_trigger_drift(1, "secondary") and passed
	passed = _test_held_squeeze_drift_is_still_a_tap(0, "primary") and passed
	passed = _test_held_squeeze_drift_is_still_a_tap(1, "secondary") and passed
	passed = _test_interruption_discards_idle_aim(0, "primary") and passed
	passed = _test_interruption_discards_idle_aim(1, "secondary") and passed
	passed = _test_capture_survives_a_ray_miss(0, "primary") and passed
	passed = _test_capture_survives_a_ray_miss(1, "secondary") and passed
	passed = _test_off_alphabet_release_cancels(0, "primary") and passed
	passed = _test_off_alphabet_release_cancels(1, "secondary") and passed
	for side in [0, 1]:
		passed = _test_pending_swipe_respects_tracking(side, side, false) and passed
		passed = _test_pending_swipe_respects_tracking(side, side, true) and passed
		passed = _test_pending_swipe_respects_tracking(side, 1 - side, true) and passed
	for tracker in trackers: XRServer.remove_tracker(tracker)
	owner.free()
	if passed: print("All XR keyboard trigger drift tests passed")
	quit(0 if passed else 1)

func _make_controller(side: String) -> XRController3D:
	var tracker := XRControllerTracker.new()
	tracker.name = StringName("/test/xr_keyboard_drift/" + side)
	tracker.set_pose("default", Transform3D.IDENTITY, Vector3.ZERO, Vector3.ZERO, XRPose.XR_TRACKING_CONFIDENCE_HIGH)
	tracker.set_input("trigger", 0.0)
	XRServer.add_tracker(tracker)
	trackers.append(tracker)
	var controller := XRController3D.new()
	controller.tracker = tracker.name
	owner.add_child(controller)
	return controller

func _make_ray() -> RayCast3D:
	var ray := RayCast3D.new()
	ray.position = Vector3(2.0, 0.0, 1.0)
	ray.target_position = Vector3(0.0, 0.0, -2.0)
	ray.collision_mask = 2
	ray.collide_with_areas = true
	owner.add_child(ray)
	return ray

func _aim(ray: RayCast3D, pixel: Vector2) -> void:
	var local := (pixel / Vector2(owner.virtual_keyboard.viewport_size) - Vector2(0.5, 0.5)) * owner.virtual_keyboard.mesh_size
	ray.position = Vector3(local.x, -local.y, 1.0)
	ray.force_raycast_update()

func _step(side: int, pixel: Vector2, trigger: float) -> void:
	_aim(owner.hand_raycast if side == 0 else owner.left_hand_raycast, pixel)
	trackers[side].set_input("trigger", trigger)
	interaction.process_pointer_frame(0.013)

func _test_tap_uses_pre_squeeze_aim(side: int, role: String) -> bool:
	owner.stream_backend.keys.clear()
	var boundary := (Vector2(centers[KEY_H]) + Vector2(centers[KEY_J])) * 0.5
	var target := boundary - Vector2(9.0, 0.0)
	var drifted := boundary + Vector2(9.0, 0.0)
	_step(side, target, 0.0)
	_step(side, drifted, 0.30)
	_step(side, drifted, 0.85)
	_step(side, target, 0.0)
	var expected := [[KEY_H, 3], [KEY_H, 4]]
	return _check(owner.stream_backend.keys == expected,
		"%s tap must type the pre-squeeze H, got %s" % [role, owner.stream_backend.keys])

func _test_swipe_release_ignores_relaxing_trigger_drift(side: int, role: String) -> bool:
	var keyboard := owner.virtual_keyboard
	keyboard.samples.clear()
	_step(side, centers[KEY_H], 0.0)
	_step(side, centers[KEY_H], 0.88)
	for key in [KEY_E, KEY_L, KEY_O]:
		_step(side, centers[key], 0.88)
	var path: PackedVector2Array = keyboard._swipe.points.duplicate()
	var raw_turns := path.size() == 4 and path[1].is_equal_approx(centers[KEY_E]) \
		and path[2].is_equal_approx(centers[KEY_L]) and path[3].is_equal_approx(centers[KEY_O])
	_step(side, centers[KEY_I], 0.62) # Thumb movement as the trigger starts to relax.
	var no_release_tail: bool = keyboard._swipe.points == path
	_step(side, centers[KEY_U], 0.2)
	var release: Array = keyboard.samples.back() if not keyboard.samples.is_empty() else []
	var stable_release: bool = release.size() == 2 and release[1] == false \
		and Vector2(release[0]).is_equal_approx(centers[KEY_O])
	return _check(raw_turns and no_release_tail and stable_release,
		"%s swipe must keep raw held turns but end at O before release drift (turns=%s tail=%s release=%s)" % [role, raw_turns, no_release_tail, release])

func _test_held_squeeze_drift_is_still_a_tap(side: int, role: String) -> bool:
	owner.stream_backend.keys.clear()
	_step(side, centers[KEY_H], 0.0)
	_step(side, centers[KEY_J], 0.30)
	_step(side, centers[KEY_J], 0.75)
	_step(side, centers[KEY_J] + Vector2(3.0, 0.0), 0.95)
	_step(side, centers[KEY_J], 0.2)
	return _check(owner.stream_backend.keys == [[KEY_H, 3], [KEY_H, 4]],
		"%s stationary squeeze drift must not turn H into a swipe, got %s" % [role, owner.stream_backend.keys])

func _test_interruption_discards_idle_aim(side: int, role: String) -> bool:
	owner.stream_backend.keys.clear()
	_step(side, centers[KEY_H], 0.0)
	if side == 0:
		owner.pointer_blocked = true
		_step(side, centers[KEY_H], 0.3)
		owner.pointer_blocked = false
	else:
		trackers[side].invalidate_pose("default")
		_step(side, centers[KEY_H], 0.3)
		trackers[side].set_pose("default", Transform3D.IDENTITY, Vector3.ZERO, Vector3.ZERO, XRPose.XR_TRACKING_CONFIDENCE_HIGH)
	_step(side, centers[KEY_J], 0.9)
	_step(side, centers[KEY_J], 0.0)
	return _check(owner.stream_backend.keys == [[KEY_J, 3], [KEY_J, 4]],
		"%s tap must not reuse H aim across an interruption, got %s" % [role, owner.stream_backend.keys])

func _test_capture_survives_a_ray_miss(side: int, role: String) -> bool:
	var keyboard := owner.virtual_keyboard
	var swipe_owner := VirtualKeyboard.SWIPE_PRIMARY if side == 0 else VirtualKeyboard.SWIPE_SECONDARY
	_step(side, centers[KEY_H], 0.0)
	_step(side, centers[KEY_H], 0.9)
	_step(side, centers[KEY_E], 0.9)
	_step(side, Vector2(-100, -100), 0.9)
	var still_captured := keyboard.owns_swipe(swipe_owner)
	_step(side, centers[KEY_L], 0.9)
	var resumed := keyboard._swipe.points.size() == 3 and keyboard._swipe.points[-1].is_equal_approx(centers[KEY_L])
	_step(side, centers[KEY_SEMICOLON], 0.9)
	var sampled_punctuation := keyboard._swipe.points[-1].is_equal_approx(centers[KEY_SEMICOLON])
	_step(side, centers[KEY_O], 0.9)
	_step(side, centers[KEY_O], 0.0)
	return _check(still_captured and resumed and sampled_punctuation and not keyboard.owns_swipe(swipe_owner),
		"%s capture must skip a ray miss and continue sampling within the swipe bounds until release" % role)

func _test_off_alphabet_release_cancels(side: int, role: String) -> bool:
	var keyboard := owner.virtual_keyboard
	var swipe_owner := VirtualKeyboard.SWIPE_PRIMARY if side == 0 else VirtualKeyboard.SWIPE_SECONDARY
	var passed := true
	for outside in [Vector2(-100, -100), Vector2(1840, 400), Vector2(300, 155),
			centers[KEY_SEMICOLON], centers[KEY_COMMA], centers[KEY_PERIOD]]:
		owner.stream_backend.keys.clear()
		_step(side, centers[KEY_H], 0.0)
		_step(side, centers[KEY_H], 0.9)
		for key in [KEY_E, KEY_L, KEY_O]:
			_step(side, centers[key], 0.9)
		_step(side, outside, 0.2)
		passed = _check(not keyboard.owns_swipe(swipe_owner) and owner.stream_backend.keys.is_empty(),
			"%s raw release at %s must not commit a swipe or tap" % [role, outside]) and passed
	return passed

func _test_pending_swipe_respects_tracking(side: int, lost_side: int, swap_roles: bool) -> bool:
	var keyboard := owner.virtual_keyboard
	var bridge := LocalFuto.new()
	keyboard._futo_app = bridge
	owner.stream_backend.keys.clear()
	for tracker in trackers: tracker.set_input("trigger", 0.0)
	_step(side, centers[KEY_H], 0.0)
	_step(side, centers[KEY_H], 0.9)
	for key in [KEY_E, KEY_L, KEY_O]:
		_step(side, centers[key], 0.9)
	_step(side, centers[KEY_O], 0.0)
	var submitted: bool = bridge.submissions == 1 and owner.stream_backend.keys.is_empty()
	if swap_roles:
		owner.controller_mapper.primary = ControllerMapper.PrimaryHand.LEFT
	trackers[lost_side].invalidate_pose("default")
	interaction.process_pointer_frame(0.013)
	bridge.reply = "help"
	keyboard._process(0)
	var expected := []
	if side != lost_side:
		for key in [KEY_H, KEY_E, KEY_L, KEY_P, KEY_SPACE]:
			expected.append_array([[key, 3], [key, 4]])
	var role_changed := interaction._active_hand == ("left" if swap_roles else "right")
	var matches := owner.stream_backend.keys == expected
	trackers[lost_side].set_pose("default", Transform3D.IDENTITY, Vector3.ZERO, Vector3.ZERO, XRPose.XR_TRACKING_CONFIDENCE_HIGH)
	owner.controller_mapper.primary = ControllerMapper.PrimaryHand.RIGHT
	keyboard._futo_app = null
	return _check(submitted and role_changed and matches,
		"FUTO from physical controller %d with loss on %d (role swap=%s; submitted=%s; correct role=%s) expected %s, got %s"
		% [side, lost_side, swap_roles, submitted, role_changed, expected, owner.stream_backend.keys])

func _check(passed: bool, message: String) -> bool:
	if not passed: push_error(message)
	return passed
