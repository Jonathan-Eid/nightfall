extends RefCounted
## Match an ordered ray trace against word paths through the actual VR key centers.

const LEXICON := "res://src/assets/keyboard_swipe/en_frequency.txt"
const SAMPLES := 24
const MAX_POINTS := 256
const SAMPLE_SPACING := 0.065
const SWIPE_DISTANCE := 0.62
const NO_POINT := Vector2(-1.0, -1.0)

var points := PackedVector2Array()
var start_key := -1
var moved := false
var _keys: Dictionary = {}
var _pitch := 100.0
var _endpoint_index: Dictionary = {}
var _loaded := false

func setup(key_centers: Dictionary, pitch: float) -> void:
	_pitch = pitch
	for code in key_centers:
		_keys[code] = key_centers[code] / _pitch

func begin(code: int, pixel: Vector2) -> void:
	start_key = code
	points = PackedVector2Array([pixel])
	moved = false

func add_point(pixel: Vector2, force := false) -> void:
	if points.is_empty() or points.size() >= MAX_POINTS:
		return
	var d := pixel.distance_to(points[-1]) / _pitch
	if d < SAMPLE_SPACING and not force:
		return
	if d > 0.001:
		points.append(pixel)
	moved = moved or pixel.distance_to(points[0]) / _pitch >= SWIPE_DISTANCE

func clear() -> void:
	points.clear()
	start_key = -1
	moved = false

func _load_lexicon() -> void:
	if _loaded:
		return
	_loaded = true
	var file := FileAccess.open(LEXICON, FileAccess.READ)
	if file == null:
		return
	while not file.eof_reached():
		var fields := file.get_line().split(" ", false, 1)
		if fields.size() != 2 or fields[0].begins_with("#"):
			continue
		var word := fields[0]
		var pair := word.unicode_at(0) * 128 + word.unicode_at(word.length() - 1)
		if not _endpoint_index.has(pair):
			_endpoint_index[pair] = []
		# Weight frequency mildly so it breaks geometric ties, not clear shapes.
		_endpoint_index[pair].append([word, minf(0.12, maxf(0.0, (17.0 - log(maxf(1, fields[1].to_float()))) * 0.008))])

func match_word() -> String:
	var words := match_words()
	return words[0] if not words.is_empty() else ""

func match_words() -> Array[String]:
	if not moved or points.size() < 2 or not _keys.has(start_key):
		return []
	_load_lexicon()
	var recorded := PackedVector2Array()
	for point in points:
		recorded.append(point / _pitch)
	var ends := PackedFloat32Array()
	var length := _arc_lengths(recorded, ends)
	var swipe := _resample(recorded, ends, length)
	var start_char := start_key - KEY_A + 97
	var words: Array[String] = []
	var scores: Array[float] = []
	var arc := PackedFloat32Array()
	for end_key in _keys:
		var end_distance: float = recorded[-1].distance_to(_keys[end_key])
		if end_distance > 0.91:
			continue
		var end_char: int = end_key - KEY_A + 97
		for entry in _endpoint_index.get(start_char * 128 + end_char, []):
			var word: String = entry[0]
			var ideal := _word_path(word)
			if ideal.size() < 2:
				continue
			var ideal_length := _arc_lengths(ideal, arc)
			# Both overshoot and undershoot happen with controller rays. Very
			# different path lengths still make poor matches.
			var ratio := minf(length, ideal_length) / maxf(length, ideal_length)
			if ratio < 0.47:
				continue
			var template := _resample(ideal, arc, ideal_length)
			var spatial := 0.0
			for i in range(SAMPLES):
				spatial += swipe[i].distance_squared_to(template[i])
			spatial = sqrt(spatial / SAMPLES)
			if spatial > 0.78:
				continue
			var score := spatial + end_distance * 0.19 + (1.0 - ratio) * 0.29 + float(entry[1])
			var index := 0
			while index < scores.size() and scores[index] <= score:
				index += 1
			if index < 3 and not words.has(word):
				words.insert(index, word)
				scores.insert(index, score)
				if words.size() > 3:
					words.pop_back()
					scores.pop_back()
	return words

func _word_path(word: String) -> PackedVector2Array:
	var path := PackedVector2Array()
	var previous := -1
	for i in range(word.length()):
		var code := KEY_A + word.unicode_at(i) - 97
		if code != previous:
			path.append(_keys[code])
			previous = code
	return path

func _arc_lengths(path: PackedVector2Array, arc: PackedFloat32Array) -> float:
	arc.resize(path.size())
	arc[0] = 0.0
	for i in range(1, path.size()):
		arc[i] = arc[i - 1] + path[i - 1].distance_to(path[i])
	return arc[-1]

func _resample(path: PackedVector2Array, arc: PackedFloat32Array, length: float) -> PackedVector2Array:
	var result := PackedVector2Array()
	result.resize(SAMPLES)
	var segment := 1
	for i in range(SAMPLES):
		var distance := length * i / (SAMPLES - 1)
		while segment < arc.size() - 1 and arc[segment] < distance:
			segment += 1
		var weight := (distance - arc[segment - 1]) / maxf(0.0001, arc[segment] - arc[segment - 1])
		result[i] = path[segment - 1].lerp(path[segment], weight)
	return result

class Snapshot extends RefCounted:
	var points: PackedVector2Array
	var start_key: int

func duplicate_stroke() -> Snapshot:
	var stroke := Snapshot.new()
	stroke.points = points.duplicate()
	stroke.start_key = start_key
	return stroke

func match_snapshot(stroke: Snapshot) -> Array[String]:
	points = stroke.points
	start_key = stroke.start_key
	moved = true
	var result := match_words()
	clear()
	return result

func learning_shape(path: PackedVector2Array) -> PackedVector2Array:
	if path.size() < 2:
		return PackedVector2Array()
	var scaled := PackedVector2Array()
	for point in path:
		scaled.append(point / _pitch)
	var arcs := PackedFloat32Array()
	var length := _arc_lengths(scaled, arcs)
	return _resample(scaled, arcs, length) if length > 0.001 else PackedVector2Array()
