extends RefCounted
## Capture an ordered ray trace and resample it for correction learning.
## Word recognition is handled exclusively by FUTO.
const SAMPLES := 24
const MAX_POINTS := 256
const SAMPLE_SPACING := 0.065
const SWIPE_DISTANCE := 0.62
const NO_POINT := Vector2(-1.0, -1.0)

var points := PackedVector2Array()
var start_key := -1
var moved := false
var _pitch := 100.0

func setup(pitch: float) -> void:
	_pitch = pitch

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

func learning_shape(path: PackedVector2Array) -> PackedVector2Array:
	if path.size() < 2:
		return PackedVector2Array()
	var scaled := PackedVector2Array()
	for point in path:
		scaled.append(point / _pitch)
	var arcs := PackedFloat32Array()
	var length := _arc_lengths(scaled, arcs)
	return _resample(scaled, arcs, length) if length > 0.001 else PackedVector2Array()
