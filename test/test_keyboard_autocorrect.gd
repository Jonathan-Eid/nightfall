extends SceneTree
## Tap-typing suggestions: spatially aware corrections and completions over
## the keyboard's real key centers.

const Autocorrect = preload("res://src/keyboard_autocorrect.gd")

# Key centers laid out like the VR keyboard's letter rows (pitch 100).
const ROWS := ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
const ROW_OFFSET := [0.0, 25.0, 75.0]

var centers := {}

func _init():
	for row in range(ROWS.size()):
		for i in range(ROWS[row].length()):
			centers[KEY_A + ROWS[row].unicode_at(i) - 97] = Vector2(ROW_OFFSET[row] + i * 100.0, row * 100.0)
	var ac := Autocorrect.new()
	ac.setup(centers, 100.0)

	# Exact taps on a real word keep it first.
	assert(ac.suggest("the", _taps("the"))[0] == "the")
	# A transposition is corrected.
	assert("the" in ac.suggest("teh", _taps("teh")))
	assert(ac.suggest("teh", _taps("teh"))[0] == "the")
	# A tap that lands on a neighbouring key near the intended one: W tapped at
	# its edge toward E reads as "hello", not the literal letters.
	var taps := _taps("hwllo")
	taps[1] = centers[KEY_W].lerp(centers[KEY_E], 0.45)
	assert(ac.suggest("hwllo", taps)[0] == "hello")
	# A missed double letter.
	assert(ac.suggest("helo", _taps("helo"))[0] == "hello")
	# A dropped letter.
	assert("receive" in ac.suggest("recive", _taps("recive")))
	# Completions while a word is still being typed.
	var partial := ac.suggest("hel", _taps("hel"))
	assert(partial.size() == 3)
	assert(partial.any(func(word): return word.begins_with("hel") and word.length() > 3))
	# Nothing to offer for a single letter or non-letters.
	assert(ac.suggest("h", _taps("h")).is_empty())
	assert(ac.suggest("", PackedVector2Array()).is_empty())
	# Unique, at most three.
	var words := ac.suggest("thw", _taps("thw"))
	assert(words.size() <= 3)
	for word in words:
		assert(words.count(word) == 1)

	# Fast enough to run on every keystroke (first call loads the lexicon).
	var started := Time.get_ticks_usec()
	for word in ["thw", "recive", "keybaord", "suggestoin", "helo", "wierd"]:
		ac.suggest(word, _taps(word))
	var per_call_ms := (Time.get_ticks_usec() - started) / 6000.0
	print("autocorrect: %.1f ms per suggestion" % per_call_ms)
	assert(per_call_ms < 25.0)
	print("All keyboard_autocorrect tests passed")
	quit()

func _taps(word: String) -> PackedVector2Array:
	var taps := PackedVector2Array()
	for i in range(word.length()):
		taps.append(centers[KEY_A + word.unicode_at(i) - 97])
	return taps
