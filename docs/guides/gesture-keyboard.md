# Swipe typing in Nightfall

Open the floating keyboard and focus a text field on your desktop or in the Nightfall browser. Point at the first letter, hold a controller trigger, trace the letters with the ray, and release on the last letter. For `hello`, trace **H → E → L → O**; the recognizer handles consecutive repeated letters. Release to insert the best match and a space. A short trigger tap still types one letter. Release off the letter area to cancel, or tap **Swipe: On** to return to ordinary key-down typing. Swipe mode starts enabled when the app launches.

Nightfall types its first choice and a space, then shows that word and up to two alternatives. Tap the first word to confirm the swipe without typing anything again, or tap an alternative to replace it. Either action teaches the keyboard. Learning is on by default: Nightfall saves up to 128 explicitly confirmed or corrected gesture shapes on this headset and can prefer a learned word when it appears among the candidates for a similar swipe. Regular typing and unconfirmed swipes do not train it. Use **Reset swipe learning** below the keys to clear the saved corrections.

Alternatives expire after a few seconds or when Nightfall sees a new typing, pointer, or focus action. Don't tap an alternative if somebody moved the cursor or edited the field directly on the PC in the meantime: Nightfall cannot see edits or focus changes made outside the stream. The existing keyboard input path sends the word; the desktop's keyboard layout still applies. Tap letters for names, symbols, and words the recognizer misses.

## Suggestions while tapping

Tapped letters type immediately, as before. Once a word has two letters, the strip below the keys suggests up to three words: spelling fixes such as **teh → the** or **recive → receive**, and completions such as **hel → help**. This works with **Swipe: On** or **Off** and with either controller. Tap a suggestion to rewrite only the letters that differ and add a space. A word you started with Shift keeps its capital. After **Space**, a misspelled word keeps its fix in the strip for a few seconds; a correctly spelled one clears the strip. Words typed in capitals, such as acronyms, are left alone, and nothing is ever changed unless you tap a suggestion.

Suggestions use where the ray actually landed, not just which key registered: a tap on the edge between W and E counts as almost as likely an E. Ranking runs off the render thread, so a long word does not stall the headset view. Like swipe alternatives, suggestions only follow typing done on this keyboard and end on any other key, pointer, or focus change. They come from the same English word list as the swipe recognizer, which has no apostrophes, so contractions such as *don't* still need the apostrophe key. Taps that land in the thin gap between two keys go to the nearer key instead of typing nothing.

In the USB development preview, FUTO Swipe ranks English words on the connected PC via a loopback-only decoder. If it is unavailable, Nightfall uses its built-in recognizer. The personal correction history stays on the headset in either case.

## Run the FUTO USB preview backend on Linux

The standard keyboard works without this helper. This optional preview uses a local decoder and only listens on the PC loopback interface. It does not store or log swipes; the headset keeps its own correction history. Keep the USB debugging connection in place while using it.

From the Nightfall repository root, with `adb`, Git, curl, and a C++17 compiler installed:

```sh
bash tools/swipe-preview/prepare.sh
```

This fetches the pinned, unmodified FUTO Swipe Model separately from the app and builds the pinned upstream beam-search implementation. Read `FUTO-MODEL-LICENSE.md` in the runtime directory before distributing the model. The model and compiled decoder are not in the Nightfall repository or APK.

Run the following from the same directory, using a Python environment with CPU builds of PyTorch and ExecuTorch, plus NumPy. The preview was tested with Python 3.12, ExecuTorch 1.6.0+cpu, PyTorch 2.15.0+cpu, and NumPy 2.5.5:

```sh
python tools/swipe-preview/serve.py \
  --runtime "${NIGHTFALL_SWIPE_RUNTIME:-${XDG_CACHE_HOME:-$HOME/.cache}/nightfall-swipe}" \
  --lexicon src/assets/keyboard_swipe/en_frequency.txt
```

In another terminal, select the Quest shown by `adb devices -l` and run:

```sh
adb -s YOUR_QUEST_SERIAL reverse tcp:47951 tcp:47951
```

Re-establish that mapping if it disappears after a USB reconnection. To stop the preview, stop the Python process and run `adb -s YOUR_QUEST_SERIAL reverse --remove tcp:47951`.

## Recognition and sources

Nightfall uses the keyboard's real key centers to build ordered word paths. It prunes candidates by the beginning and end of the stroke, compares arc-length-resampled paths, and uses word frequency as a small tie-breaker. This is Nightfall code, not a port of an Android input method. [AnySoftKeyboard's gesture detector](https://github.com/AnySoftKeyboard/AnySoftKeyboard/blob/main/ime/app/src/main/java/com/anysoftkeyboard/gesturetyping/GestureTypingDetector.java) provides a public reference for endpoint pruning and geometry. [libswipetype](https://github.com/libswipetype/libswipetype) is a reference for combining resampled geometry and frequency. The visual trail follows the familiar interaction in [FUTO Keyboard](https://github.com/futo-org/android-keyboard) and [HeliBoard](https://github.com/HeliBorg/HeliBoard); Nightfall does not bundle their gesture engines.

The word-frequency file is adapted from [Hermit Dave's FrequencyWords 2018 English 50k](https://github.com/hermitdave/FrequencyWords/blob/525f9b560de45753a5ea01069454e72e9aa541c6/content/2018/en/en_50k.txt), based on OpenSubtitles. The data is [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). The bundled adaptation keeps the first 32,000 lowercase ASCII words of length 2–18, preserving their original counts and order. The provenance and license are also included in the bundled file.
