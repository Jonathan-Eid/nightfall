extends Control
## Opt-in, local-only prompted evaluation for the floating keyboard.

signal active_changed(active: bool)

const PROMPTS := ["hello", "world", "there", "their", "quick", "brown", "jump", "keyboard",
	"quest", "swipe", "tracking", "window", "better", "receive", "through", "night"]
const SwipeStroke = preload("res://src/keyboard_swipe.gd")
const DEFAULT_CAPTURE_PATH := "user://nightfall-swipe-bench-v1.json"
const ARMS := [&"baseline", &"futo"]
const MAX_POINTS := 256
# Keys end at y=556, the trackpad spans x=1653–2041, and the grab bar starts at y=621.
const TOGGLE_RECT := Rect2(1653, 569, 388, 43)
const PROMPT_RECT := Rect2(232, 569, 1379, 43)

var _active := false
var _toggle: Button
var _prompt: Label
var _bounds := Rect2()
var _centers: Dictionary = {}
var _runners: Dictionary = {}
var _futo_async := true
var _futo_cancel: Callable
var _futo_timeout_usec := 5_000_000
var _futo_in_flight := false
var _shared_bundled_vocabulary := false
var _generation := 0
var _release_usec := 0
var _pending: Dictionary = {}
var _traces: Array[Dictionary] = []
var _jobs: Dictionary = {}
var _save_job: CaptureJob
var _capture_path := DEFAULT_CAPTURE_PATH
var _save_failed := false

class BenchJob extends RefCounted:
	var task := -1
	var generation: int

	func collect() -> bool:
		if not WorkerThreadPool.is_task_completed(task):
			return false
		WorkerThreadPool.wait_for_task_completion(task)
		return true

	func reap_later(tree: SceneTree) -> void:
		if not collect() and tree:
			var retained := self
			tree.create_timer(0.1).timeout.connect(func(): retained.reap_later(tree))

class DecodeJob extends BenchJob:
	var trace_id: int
	var result: Variant
	var finished_usec: int
	var _owner: RefCounted # A Callable alone does not keep RefCounted decoders alive.

	func _init(runner: Callable, points: PackedVector2Array, key: int, session: int, id: int) -> void:
		generation = session
		trace_id = id
		_owner = runner.get_object() as RefCounted
		task = WorkerThreadPool.add_task(_run.bind(runner, points, key), false, "Swipe test decode")

	func _run(runner: Callable, points: PackedVector2Array, key: int) -> void:
		if runner.is_valid():
			result = runner.call(points, key)
		finished_usec = Time.get_ticks_usec()

class CaptureJob extends BenchJob:
	var saved := false

	func _init(path: String, payload: Dictionary, session: int) -> void:
		generation = session
		task = WorkerThreadPool.add_task(_run.bind(path, payload), false, "Save swipe test")

	func _run(path: String, payload: Dictionary) -> void:
		var temporary := "%s.tmp-%d" % [path, get_instance_id()]
		var file := FileAccess.open(temporary, FileAccess.WRITE)
		if file == null:
			return
		var ok := file.store_string(JSON.stringify(payload, "", true, true))
		file.close()
		saved = ok and DirAccess.rename_absolute(temporary, path) == OK
		if not saved:
			DirAccess.remove_absolute(temporary)

## Creates an isolated instance of the real bundled decoder for benchmark workers.
static func make_baseline(key_centers: Dictionary, pitch: float) -> Callable:
	var decoder := SwipeStroke.new()
	decoder.setup(key_centers, pitch)
	return func(points: PackedVector2Array, start_key: int) -> Array[String]:
		var stroke := SwipeStroke.Snapshot.new()
		stroke.points = points
		stroke.start_key = start_key
		return decoder.match_snapshot(stroke)

func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	var background := Panel.new()
	background.position = PROMPT_RECT.position
	background.size = PROMPT_RECT.size
	background.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.07, 0.13, 0.23)
	style.set_corner_radius_all(8)
	background.add_theme_stylebox_override("panel", style)
	add_child(background)
	_prompt = Label.new()
	_prompt.name = "SwipeBenchPrompt"
	_prompt.position = Vector2(12, 0)
	_prompt.size = PROMPT_RECT.size - Vector2(24, 0)
	_prompt.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_prompt.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_prompt.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	_prompt.add_theme_font_size_override("font_size", 27)
	background.add_child(_prompt)
	_toggle = Button.new()
	_toggle.name = "SwipeBenchToggle"
	_toggle.position = TOGGLE_RECT.position
	_toggle.size = TOGGLE_RECT.size
	_toggle.add_theme_font_size_override("font_size", 24)
	# XR routes clicks manually; the visible button never receives a second event.
	_toggle.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_toggle.focus_mode = Control.FOCUS_NONE
	add_child(_toggle)
	set_process(false)
	_refresh_ui()

## Use a separate baseline decoder, never the interactive keyboard's mutable decoder.
## Sync runners take (pixel_points, start_key) and run on workers. Async FUTO takes
## (pixel_points, start_key, done), must return immediately, and calls done(result) on main.
## Result: ranked String Array/PackedStringArray or {words: ...}; null means unavailable.
## Set shared_bundled_vocabulary only if both decoders use the bundled Nightfall English lexicon.
func configure(bounds: Rect2, key_centers: Dictionary, baseline: Callable, futo: Callable,
		futo_async := true, futo_cancel := Callable(), timeout_seconds := 5.0,
		shared_bundled_vocabulary := false) -> void:
	cancel()
	_bounds = bounds
	_centers = key_centers.duplicate()
	_runners = {&"baseline": baseline, &"futo": futo}
	_futo_async = futo_async
	_futo_cancel = futo_cancel
	_futo_timeout_usec = int(clampf(timeout_seconds, 0.02, 60.0) * 1_000_000)
	_shared_bundled_vocabulary = shared_bundled_vocabulary

func is_active() -> bool:
	return _active

func is_busy() -> bool:
	return not _pending.is_empty() or not _jobs.is_empty() or _save_job != null

func current_prompt() -> String:
	return PROMPTS[_traces.size()] if _active and _traces.size() < PROMPTS.size() else ""

func capture_path() -> String:
	return _capture_path

func report() -> Dictionary:
	# All-input rankings count unavailable/timeouts as misses; paired rankings use
	# only identical trace IDs where both arms returned a result (including abstentions).
	var summary := {"accepted": _traces.size(), "prompt_count": PROMPTS.size(), "paired": 0,
		"both_nonempty": 0, "pending": not _pending.is_empty(), "save_failed": _save_failed,
		"paired_scores": {"baseline": {"top1": 0, "top3": 0}, "futo": {"top1": 0, "top3": 0}},
		"latency_scope": "release_to_result_includes_queue_and_cold_start; excludes failures and timeouts"}
	# With the bundled vocabulary, all fixed prompts are in-vocab, not just paired rows.
	summary.shared_vocab_count = summary.accepted if _shared_bundled_vocabulary else null
	summary.shared_vocab_scores = {} if _shared_bundled_vocabulary else null
	for arm in ARMS:
		var totals := {"nonempty": 0, "top1": 0, "top3": 0, "statuses": {}}
		var latency: Array[float] = []
		for row in _traces:
			var outcome: Dictionary = row[arm]
			var status: String = outcome.status
			totals.statuses[status] = totals.statuses.get(status, 0) + 1
			if status == "ok":
				totals.nonempty += 1
			if outcome.rank == 1:
				totals.top1 += 1
			if outcome.rank > 0:
				totals.top3 += 1
			if status == "ok" or status == "empty":
				latency.append(outcome.release_ms)
		latency.sort()
		totals.latency_ms = {"count": latency.size(),
			"mean": float(latency.reduce(func(sum, value): return sum + value, 0.0)) / latency.size() if not latency.is_empty() else null,
			"p50": _percentile(latency, 0.50), "p95": _percentile(latency, 0.95)}
		summary[arm] = totals
		if _shared_bundled_vocabulary:
			summary.shared_vocab_scores[arm] = {"top1": totals.top1, "top3": totals.top3}
	for row in _traces:
		if row.baseline.status in ["ok", "empty"] and row.futo.status in ["ok", "empty"]:
			summary.paired += 1
			for arm in ARMS:
				summary.paired_scores[arm].top1 += int(row[arm].rank == 1)
				summary.paired_scores[arm].top3 += int(row[arm].rank > 0)
			if row.baseline.status == "ok" and row.futo.status == "ok":
				summary.both_nonempty += 1
	return summary

func _percentile(sorted: Array[float], fraction: float) -> Variant:
	return sorted[ceili(sorted.size() * fraction) - 1] if not sorted.is_empty() else null

## Feed keyboard-root pixel coordinates, on a press edge only.
func handle_press(pixel_pos: Vector2) -> bool:
	if not _toggle or not _toggle.is_visible_in_tree() or not _toggle.get_rect().has_point(pixel_pos):
		return false
	if _active:
		cancel()
	else:
		_generation += 1
		_traces.clear()
		_save_failed = false
		_active = true
		_refresh_ui()
		active_changed.emit(true)
	return true

func cancel() -> void:
	if not _active:
		return
	_active = false
	_pending.clear()
	_stop_futo()
	_refresh_ui()
	active_changed.emit(false)

## When active, consume taps and strokes before decode, host input or learning.
func intercept_stroke(moved: bool, points: PackedVector2Array, start_key: int) -> bool:
	if not _active:
		return false
	var released := Time.get_ticks_usec()
	var label := current_prompt()
	if not moved or label.is_empty() or is_busy() or not _bounds.has_area() \
			or start_key < KEY_A or start_key > KEY_Z or points.size() < 2 or points.size() > MAX_POINTS:
		return true
	var shape: Array = []
	for point in points:
		if not point.is_finite():
			return true
		var relative := (point - _bounds.position) / _bounds.size
		shape.append([relative.x, relative.y])
	var id := _traces.size() + 1
	_release_usec = released
	_pending = {"id": id, "label": label, "start_key": start_key, "shape": shape}
	for arm in ARMS:
		var runner: Callable = _runners.get(arm, Callable())
		if not runner.is_valid():
			_record(arm, _generation, id, null, _release_usec)
		elif arm == &"futo" and _futo_async:
			_futo_in_flight = true
			runner.call(points.duplicate(), start_key, _finish_futo.bind(_generation, id))
		else:
			_jobs[arm] = DecodeJob.new(runner, points.duplicate(), start_key, _generation, id)
	set_process(is_busy())
	_refresh_ui()
	return true

func _process(_delta: float) -> void:
	if _save_job and _save_job.collect():
		if _save_job.generation == _generation:
			_save_failed = not _save_job.saved
		_save_job = null
		_refresh_ui()
	for arm in _jobs.keys():
		var job: DecodeJob = _jobs[arm]
		if job.collect():
			_jobs.erase(arm)
			_record(arm, job.generation, job.trace_id, job.result, job.finished_usec)
			if _pending.is_empty():
				_refresh_ui()
	var now := Time.get_ticks_usec()
	if _futo_in_flight and now - _release_usec >= _futo_timeout_usec:
		_stop_futo()
		_record(&"futo", _generation, _pending.get("id", -1), {"status": "timeout"}, now)
	set_process(is_busy())

func _exit_tree() -> void:
	_pending.clear()
	_stop_futo()
	for job in _jobs.values():
		job.reap_later(get_tree())
	_jobs.clear()
	if _save_job:
		_save_job.reap_later(get_tree())
		_save_job = null

func _finish_futo(result: Variant, generation: int, id: int) -> void:
	if not _futo_in_flight or generation != _generation or _pending.get("id", -1) != id:
		return
	_futo_in_flight = false
	var now := Time.get_ticks_usec()
	_record(&"futo", generation, id, result if now - _release_usec < _futo_timeout_usec else {"status": "timeout"}, now)

func _stop_futo() -> void:
	if not _futo_in_flight:
		return
	_futo_in_flight = false
	if _futo_cancel.is_valid():
		_futo_cancel.call()

func _record(arm: StringName, generation: int, id: int, result: Variant, finished_usec: int) -> void:
	if generation != _generation or _pending.get("id", -1) != id or _pending.has(arm):
		return
	var ranked: Variant = result.get("words") if result is Dictionary else result
	var status := "unavailable" if result == null else "error"
	var rank := 0
	if result is Dictionary and result.get("status") in ["unavailable", "error", "timeout"]:
		status = result.status
	elif ranked is Array or ranked is PackedStringArray:
		status = "empty" if ranked.is_empty() else "ok"
		for i in range(mini(ranked.size(), 3)):
			if not ranked[i] is String or ranked[i].is_empty():
				status = "error"
				rank = 0
				break
			if rank == 0 and ranked[i].to_lower() == _pending.label:
				rank = i + 1
	_pending[arm] = {"status": status, "rank": rank, "release_ms": (finished_usec - _release_usec) / 1000.0}
	if _pending.has(&"baseline") and _pending.has(&"futo"):
		_traces.append(_pending)
		_pending = {}
		_save_failed = false
		_save_job = CaptureJob.new(capture_path(), _capture_payload(), _generation)
		_refresh_ui()

func _capture_payload() -> Dictionary:
	var centers := {}
	for key in _centers:
		var point: Vector2 = (_centers[key] - _bounds.position) / _bounds.size
		centers[str(key)] = [point.x, point.y]
	# Rows are append-only; the copy gives the save worker a stable snapshot even after reset.
	return {"schema": 1, "geometry": {
		"space": "normalized_swipe_bounds", "bounds_px": [_bounds.position.x, _bounds.position.y, _bounds.size.x, _bounds.size.y],
		"key_centers": centers}, "report": report(), "traces": _traces.duplicate()}

func _refresh_ui() -> void:
	_prompt.get_parent().visible = _active
	_prompt.visible = _active
	if not _pending.is_empty():
		_prompt.text = tr("Comparing %s…") % current_prompt()
	elif is_busy():
		_prompt.text = tr("Finishing local swipe test…")
	elif not current_prompt().is_empty():
		_prompt.text = tr("%d/%d  Swipe %s · Saved on this device · No typing") % [
			_traces.size() + 1, PROMPTS.size(), current_prompt()]
	else:
		var summary := report()
		_prompt.text = tr("Test complete · %d/%d paired · Nightfall/FUTO: Top 1 %d/%d · Top 3 %d/%d") % [
			summary.paired, summary.accepted, summary.paired_scores.baseline.top1, summary.paired_scores.futo.top1,
			summary.paired_scores.baseline.top3, summary.paired_scores.futo.top3]
	if _save_failed:
		_prompt.text += tr(" · Save failed")
	_toggle.text = (tr("Exit test") if current_prompt().is_empty() else tr("Stop test")) if _active else tr("Swipe test")
