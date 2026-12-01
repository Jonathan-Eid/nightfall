extends SceneTree

const BENCH := "res://src/keyboard_swipe_bench.gd"
const BOUNDS := Rect2(160, 244, 1290, 244)
const CENTERS := {KEY_H: Vector2(790, 360), KEY_E: Vector2(380, 285)}
var stroke := PackedVector2Array([Vector2(790, 360), Vector2(380, 285)])

func _initialize() -> void:
	_run.call_deferred()

func _run() -> void:
	var keyboard := Control.new()
	keyboard.size = Vector2(2080, 700)
	root.add_child(keyboard)
	# Build the old keyboard shell as a fallback so RED checks visible behavior,
	# not a parse failure from a preload of a not-yet-existing feature.
	var bench = load(BENCH).new() if ResourceLoader.exists(BENCH) else Control.new()
	keyboard.add_child(bench)
	if bench.has_method("configure"):
		bench.configure(BOUNDS, CENTERS, Callable(), Callable())
	var toggle := keyboard.find_child("SwipeBenchToggle", true, false) as Button
	assert(toggle != null, "Missing visible opt-in Swipe test button")
	assert(Rect2(1653, 565, 388, 56).encloses(toggle.get_global_rect()), "Toggle must fit below trackpad and clear the grab bar")
	var label := keyboard.find_child("SwipeBenchPrompt", true, false) as Label
	assert(not bench.is_active() and not label.visible)
	assert(not bench.intercept_stroke(true, stroke, KEY_H), "Ordinary swipes must pass through when off")
	assert(bench.handle_press(toggle.get_global_rect().get_center()), "Quest pointer must activate the visible button")
	assert(bench.is_active() and label.visible and not bench.current_prompt().is_empty())
	var first_prompt: String = bench.current_prompt()
	assert(label.text.contains(first_prompt))
	assert(bench.intercept_stroke(false, PackedVector2Array([stroke[0]]), KEY_H))
	assert(bench.current_prompt() == first_prompt, "Ordinary taps must neither type nor advance the prompt")
	assert(bench.report().accepted == 0, "Ordinary taps must not be captured")
	assert(not FileAccess.file_exists(bench.capture_path()), "Opt-in and taps alone must not write a capture")
	assert(bench.handle_press(toggle.get_global_rect().get_center()))
	assert(not bench.is_active() and not label.visible)
	await _test_completed_pair(bench, toggle)
	await _test_async_cancel_and_timeout(bench, toggle)
	await _test_bundled_decoder(bench, toggle, label)
	keyboard.free()
	print("Swipe benchmark tests passed")
	quit()

class FixtureDecoder extends RefCounted:
	var received: PackedVector2Array
	var start_key: int
	var was_on_worker := false
	var response: Array

	func _init(words: Array) -> void:
		response = words

	func decode(points: PackedVector2Array, key: int) -> Array:
		received = points
		start_key = key
		was_on_worker = OS.get_thread_caller_id() != OS.get_main_thread_id()
		OS.delay_msec(10)
		return response

func _test_completed_pair(bench, toggle: Button) -> void:
	var baseline := FixtureDecoder.new(["other", "hello", "third", "fourth"])
	var futo := FixtureDecoder.new(["hello"])
	assert(bench.has_method("configure"), "Benchmark must accept two independent decoders")
	bench.configure(BOUNDS, CENTERS, baseline.decode, futo.decode, false)
	assert(bench.handle_press(toggle.get_global_rect().get_center()))
	var first_prompt: String = bench.current_prompt()
	assert(bench.intercept_stroke(true, stroke, KEY_H))
	assert(bench.intercept_stroke(true, stroke, KEY_H), "Second release while busy must be consumed without pairing")
	for frame in range(100):
		if not bench.is_busy():
			break
		await create_timer(0.01).timeout
	assert(baseline.was_on_worker and futo.was_on_worker, "Sync decoders must not run on the Godot frame thread")
	assert(baseline.received == stroke and futo.received == stroke)
	assert(baseline.start_key == KEY_H and futo.start_key == KEY_H)
	var summary: Dictionary = bench.report()
	assert(summary.accepted == 1 and summary.paired == 1 and summary.both_nonempty == 1)
	assert(summary.baseline.nonempty == 1 and summary.baseline.top1 == 0 and summary.baseline.top3 == 1)
	assert(summary.futo.nonempty == 1 and summary.futo.top1 == 1 and summary.futo.top3 == 1)
	assert(summary.shared_vocab_count == null and summary.shared_vocab_scores == null)
	assert(summary.baseline.latency_ms.count == 1 and summary.baseline.latency_ms.mean >= 10.0)
	assert(bench.current_prompt() != first_prompt)
	var persisted = JSON.parse_string(FileAccess.get_file_as_string(bench.capture_path()))
	assert(persisted is Dictionary and persisted.traces.size() == 1)
	var row: Dictionary = persisted.traces[0]
	assert(row.id == 1 and row.label == first_prompt and row.start_key == KEY_H)
	assert(row.shape.size() == stroke.size())
	for i in range(stroke.size()):
		var reconstructed := Vector2(row.shape[i][0], row.shape[i][1]) * BOUNDS.size + BOUNDS.position
		assert(reconstructed.is_equal_approx(stroke[i]))
	assert(row.baseline.rank == 2 and row.futo.rank == 1)
	assert(not persisted.has("typed_text") and not row.baseline.has("words") and not row.futo.has("words"))
	bench.cancel()

class FixtureAsync extends RefCounted:
	var callbacks: Array[Callable] = []
	var was_on_main := false
	var cancel_count := 0

	func decode(_points: PackedVector2Array, _key: int, done: Callable) -> void:
		was_on_main = OS.get_thread_caller_id() == OS.get_main_thread_id()
		callbacks.append(done)

	func cancel() -> void:
		cancel_count += 1

func _test_async_cancel_and_timeout(bench, toggle: Button) -> void:
	var futo := FixtureAsync.new()
	var toggle_pos := toggle.get_global_rect().get_center()
	bench.configure(BOUNDS, CENTERS, Callable(), futo.decode, true, futo.cancel, 0.12, true)
	assert(bench.handle_press(toggle_pos))
	assert(bench.intercept_stroke(true, stroke, KEY_H))
	assert(futo.was_on_main and futo.callbacks.size() == 1, "Async FUTO must receive an on-main completion callback")
	assert(bench.is_busy() and bench.report().accepted == 0)
	assert(bench.handle_press(toggle_pos))
	assert(not bench.is_active() and not bench.is_busy() and futo.cancel_count == 1)
	assert(bench.handle_press(toggle_pos))
	assert(bench.intercept_stroke(true, stroke, KEY_H))
	futo.callbacks[0].call(["hello"])
	assert(bench.report().accepted == 0, "A stale response must not complete a new session's identical trace ID")
	futo.callbacks[1].call(PackedStringArray(["hello"]))
	assert(bench.report().accepted == 1 and bench.report().futo.top1 == 1)
	assert(bench.is_busy(), "The file must be persisted on a separate, polled task")
	futo.callbacks[1].call([])
	assert(bench.report().accepted == 1, "Duplicate replies must not add a row")
	for frame in range(70):
		if not bench.is_busy():
			break
		await create_timer(0.01).timeout
	assert(not bench.is_busy() and not bench.report().save_failed)
	assert(bench.intercept_stroke(true, stroke, KEY_H))
	for frame in range(70):
		if not bench.is_busy():
			break
		await create_timer(0.01).timeout
	var summary: Dictionary = bench.report()
	assert(summary.accepted == 2 and summary.paired == 0 and summary.futo.statuses.timeout == 1)
	assert(summary.futo.latency_ms.count == 1 and futo.cancel_count == 2)
	assert(summary.has("paired_scores") and summary.paired_scores.futo.top1 == 0,
		"An unpaired success must not enter the paired comparison")
	assert(summary.shared_vocab_count == 2 and summary.shared_vocab_scores == {
		"baseline": {"top1": 0, "top3": 0}, "futo": {"top1": 1, "top3": 1}},
		"Shared vocabulary must score every in-vocabulary row, even when one arm is unavailable")
	futo.callbacks[2].call(["world"])
	assert(bench.report().futo.top1 == 1, "A timed-out trace must not change if its response eventually arrives")
	bench.cancel()

func _test_bundled_decoder(bench, toggle: Button, label: Label) -> void:
	var centers := {}
	for line in [["qwertyuiop", 0.0], ["asdfghjkl", 0.25], ["zxcvbnm", 0.75]]:
		for column in range(line[0].length()):
			centers[KEY_A + line[0].unicode_at(column) - 97] = Vector2(180 + (column + line[1]) * 100, 275 + line[1] * 160)
	assert(bench.has_method("make_baseline"), "Needs a worker-safe adapter for the actual bundled decoder")
	var lexicon := FileAccess.get_file_as_string("res://src/assets/keyboard_swipe/en_frequency.txt")
	for word in bench.PROMPTS:
		assert(lexicon.contains("\n" + word + " "), "Bundled-vocabulary metadata must match the real lexicon")
	var baseline: Callable = bench.make_baseline(centers, 100.0)
	var futo := FixtureDecoder.new(["hello"])
	bench.configure(BOUNDS, centers, baseline, futo.decode, false, Callable(), 5.0, true)
	assert(bench.handle_press(toggle.get_global_rect().get_center()))
	for i in range(bench.PROMPTS.size()):
		var prompt: String = bench.current_prompt()
		assert(prompt == bench.PROMPTS[i])
		var points := PackedVector2Array()
		for ch in prompt:
			var key: int = KEY_A + ch.unicode_at(0) - 97
			if points.is_empty() or points[-1] != centers[key]:
				points.append(centers[key])
		assert(bench.intercept_stroke(true, points, KEY_A + prompt.unicode_at(0) - 97))
		for frame in range(150):
			if not bench.is_busy():
				break
			await create_timer(0.01).timeout
		assert(bench.report().accepted == i + 1)
	var summary: Dictionary = bench.report()
	assert(summary.accepted == bench.PROMPTS.size() and summary.paired == summary.accepted)
	assert(summary.baseline.top1 > 0 and summary.baseline.top3 >= summary.baseline.top1)
	assert(summary.shared_vocab_count == summary.accepted and summary.shared_vocab_scores == summary.paired_scores)
	assert(bench.current_prompt().is_empty() and bench.is_active(), "Finishing must not re-enable typing before an explicit exit")
	assert(label.text.contains("complete") and toggle.text == "Exit test")
	assert(bench.intercept_stroke(true, stroke, KEY_H))
	assert(bench.report().accepted == summary.accepted)
	assert(bench.handle_press(toggle.get_global_rect().get_center()))
	assert(not bench.is_active())
