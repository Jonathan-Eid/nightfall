extends RefCounted
## Word suggestions for tapped letters on the VR keyboard.
##
## Each tap keeps where the ray actually hit, so a substitution costs less the
## closer that point was to the other key: a tap on the edge between W and E
## is almost as likely an E. Ranking is a weighted Damerau-Levenshtein distance
## over the real key centers (substitution by tap distance, cheap doubled-letter
## and transposition fixes) plus a word-frequency prior. The lexicon is a trie,
## so words sharing a prefix share their distance rows, and a branch is dropped
## once it cannot beat the suggestions already found. The same pass scores
## prefixes, so a partly typed word also gets completions.

const LEXICON := "res://src/assets/keyboard_swipe/en_frequency.txt"
const MAX_LENGTH := 18
const MAX_COST := 1.7
# Reading a tap as another letter costs SUB_SCALE * d² (d in key pitches),
# capped at 1: a tap on the shared edge (d ≈ 0.5) is cheap, a centred hit on
# the key above or below (d ≈ 0.75) costs more than a skipped double letter.
const SUB_SCALE := 0.9
const INSERT_COST := 0.9      # the user hit an extra key
const DELETE_COST := 0.9      # the user skipped a letter of the word
const DOUBLE_COST := 0.4      # ...that repeats the previous letter
const SWAP_COST := 0.6        # two letters typed in the wrong order
const COMPLETION_COST := 0.35 # the word continues past what was typed
const COMPLETION_PER_CHAR := 0.03
const FREQUENCY_WEIGHT := 0.07
const FREQUENCY_TOP := 17.2   # ln of the most frequent count in the lexicon

var _keys: Dictionary = {}    # letter index 0-25 -> key center in key pitches
var _pitch := 100.0
var _loaded := false
# Trie over the lexicon. Node 0 is the root; node k's child for letter c is
# _next[k * 26 + c] (-1 when absent).
var _next := PackedInt32Array()
var _word := PackedInt32Array()          # node -> index into _words, or -1
var _prior := PackedFloat32Array()       # node -> frequency cost of its word
var _best_below := PackedFloat32Array()  # node -> lowest prior in its subtree
var _words: Array[String] = []

func setup(key_centers: Dictionary, pitch: float) -> void:
	_pitch = pitch
	_keys.clear()
	for code in key_centers:
		if code >= KEY_A and code <= KEY_Z:
			_keys[code - KEY_A] = key_centers[code] / _pitch

var _load_lock := Mutex.new()

func is_loaded() -> bool:
	return _loaded

## Build the trie (~0.1 s on a PC). Safe to call from a worker thread at
## keyboard build; a concurrent caller waits for it instead of loading twice.
func load_lexicon() -> void:
	if _loaded:
		return
	_load_lock.lock()
	if not _loaded:
		_build_trie()
		_loaded = true
	_load_lock.unlock()

func _build_trie() -> void:
	_add_node(INF)
	var file := FileAccess.open(LEXICON, FileAccess.READ)
	if file == null:
		return
	while not file.eof_reached():
		var fields := file.get_line().split(" ", false, 1)
		if fields.size() != 2 or fields[0].begins_with("#"):
			continue
		var prior := clampf((FREQUENCY_TOP - log(maxf(1.0, fields[1].to_float()))) * FREQUENCY_WEIGHT, 0.0, 0.9)
		_insert(fields[0], prior)

func _add_node(prior: float) -> int:
	var node := _word.size()
	_word.append(-1)
	_prior.append(INF)
	_best_below.append(prior)
	var children := PackedInt32Array()
	children.resize(26)
	children.fill(-1)
	_next.append_array(children)
	return node

func _insert(text: String, prior: float) -> void:
	var node := 0
	var letters := text.to_ascii_buffer()
	for letter in letters:
		var c := letter - 97
		if c < 0 or c > 25:
			return
		var child := _next[node * 26 + c]
		if child < 0:
			child = _add_node(prior)
			_next[node * 26 + c] = child
		elif prior < _best_below[child]:
			_best_below[child] = prior
		node = child
	if _word[node] < 0 or prior < _prior[node]:
		_word[node] = _words.size()
		_words.append(text)
		_prior[node] = prior

## Up to `limit` distinct words for the letters typed so far. `taps` holds the
## keyboard pixel each letter was tapped at (same space as the key centers).
func suggest(typed: String, taps: PackedVector2Array, limit := 3) -> Array[String]:
	var result: Array[String] = []
	var n := typed.length()
	if n < 2 or n > MAX_LENGTH or taps.size() != n or _keys.size() != 26:
		return result
	var typed_letters := PackedInt32Array()
	for i in range(n):
		var c := typed.unicode_at(i) - 97
		if c < 0 or c > 25:
			return result
		typed_letters.append(c)
	if not _loaded:
		# Still loading in the background: no suggestions yet, but never stall
		# the keystroke that asked.
		if not _load_lock.try_lock():
			return result
		_load_lock.unlock()
		load_lexicon()
	# sub[i * 26 + c]: cost of reading typed letter i as letter c.
	var sub := PackedFloat32Array()
	sub.resize(n * 26)
	for i in range(n):
		var at: Vector2 = taps[i] / _pitch
		for c in range(26):
			var d: float = at.distance_to(_keys[c])
			sub[i * 26 + c] = 0.0 if c == typed_letters[i] else minf(1.0, SUB_SCALE * d * d)
	var scores: Array[float] = []
	var root_row := PackedFloat32Array()
	root_row.resize(n + 1)
	for i in range(n + 1):
		root_row[i] = i * INSERT_COST
	# Depth-first over the trie; each frame is a node with its distance row.
	var stack: Array = [[0, -1, root_row, PackedFloat32Array(), INF]]
	while not stack.is_empty():
		var frame: Array = stack.pop_back()
		var node: int = frame[0]
		var parent_letter: int = frame[1]
		var row: PackedFloat32Array = frame[2]
		var parent_row: PackedFloat32Array = frame[3]
		var carry: float = frame[4]
		for c in range(26):
			var child := _next[node * 26 + c]
			if child < 0:
				continue
			if scores.size() >= limit and _best_below[child] >= scores[-1]:
				continue
			var skip := DOUBLE_COST if c == parent_letter else DELETE_COST
			var next_row := PackedFloat32Array()
			next_row.resize(n + 1)
			next_row[0] = row[0] + skip
			var row_min := next_row[0]
			for i in range(1, n + 1):
				var best: float = row[i - 1] + sub[(i - 1) * 26 + c]
				best = minf(best, row[i] + skip)
				best = minf(best, next_row[i - 1] + INSERT_COST)
				if i > 1 and not parent_row.is_empty() and c == typed_letters[i - 2] \
						and parent_letter == typed_letters[i - 1]:
					best = minf(best, parent_row[i - 2] + SWAP_COST)
				next_row[i] = best
				row_min = minf(row_min, best)
			# Completion: everything typed was consumed at this prefix or above.
			var child_carry := minf(carry + COMPLETION_PER_CHAR, next_row[n] + COMPLETION_COST)
			var word := _word[child]
			if word >= 0:
				var cost := minf(next_row[n], carry + COMPLETION_PER_CHAR)
				if cost <= MAX_COST:
					var score := cost + _prior[child]
					var index := 0
					while index < scores.size() and scores[index] <= score:
						index += 1
					if index < limit:
						result.insert(index, _words[word])
						scores.insert(index, score)
						if result.size() > limit:
							result.pop_back()
							scores.pop_back()
			var bound := minf(row_min, child_carry)
			if bound > MAX_COST:
				continue
			if scores.size() >= limit and bound + _best_below[child] >= scores[-1]:
				continue
			stack.append([child, c, next_row, row, child_carry])
	return result
