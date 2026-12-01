# Swipe typing in Nightfall

Open the floating keyboard and focus a text field on your desktop or in the Nightfall browser. Point at the first letter, hold a controller trigger, trace the letters with the ray, and release on the last letter. For `hello`, trace **H → E → L → O**; the recognizer handles consecutive repeated letters. Release to insert the best match and a space. A short trigger tap still types one letter. Release off the letter area to cancel, or tap **Swipe: On** to return to ordinary key-down typing. Swipe mode starts enabled when the app launches.

Nightfall types its first choice and a space, then shows that word and up to two alternatives. Tap the first word to confirm the swipe without typing anything again, or tap an alternative to replace it. Either action teaches the keyboard. Learning is on by default: Nightfall saves up to 128 explicitly confirmed or corrected gesture shapes on this headset and can prefer a learned word when it appears among the candidates for a similar swipe. Regular typing and unconfirmed swipes do not train it. Use **Reset swipe learning** below the keys to clear the saved corrections.

Alternatives expire after a few seconds or when Nightfall sees a new typing, pointer, or focus action. Don't tap an alternative if somebody moved the cursor or edited the field directly on the PC in the meantime: Nightfall cannot see edits or focus changes made outside the stream. The existing keyboard input path sends the word; the desktop's keyboard layout still applies. Tap letters for names, symbols, and words the recognizer misses.

## Suggestions while tapping

Tapped letters type immediately, as before. Once a word has two letters, the strip below the keys suggests up to three words: spelling fixes such as **teh → the** or **recive → receive**, and completions such as **hel → help**. This works with **Swipe: On** or **Off** and with either controller. Tap a suggestion to rewrite only the letters that differ and add a space. A word you started with Shift keeps its capital. After **Space**, a misspelled word keeps its fix in the strip for a few seconds; a correctly spelled one clears the strip. Words typed in capitals, such as acronyms, are left alone, and nothing is ever changed unless you tap a suggestion.

Suggestions use where the ray actually landed, not just which key registered: a tap on the edge between W and E counts as almost as likely an E. Ranking runs off the render thread, so a long word does not stall the headset view. Like swipe alternatives, suggestions only follow typing done on this keyboard and end on any other key, pointer, or focus change. They come from the same English word list as the swipe recognizer, which has no apostrophes, so contractions such as *don't* still need the apostrophe key. Taps that land in the thin gap between two keys go to the nearer key instead of typing nothing.

## On-headset recognition

**Powered by FUTO Swipe.** The Android APK runs the FUTO Swipe Model encoder and upstream beam ranker on the Quest CPU with Nightfall's English vocabulary. FUTO is the only swipe recognizer. It does not use the Android system keyboard, a PC decoder, USB debugging, or a network request. If FUTO is unavailable, times out, or returns no match, that swipe inserts nothing; tap typing and its suggestions still work. Learning stays on the headset.

The Android build fetches and checks the pinned model and CPU ExecuTorch runtime, builds the upstream ranker, and packages them with their notices. They are not checked into the Nightfall repository. See `tools/swipe-preview/prepare_android.sh` for the pinned build inputs. `tools/swipe-preview/serve.py` remains available for replay on a Linux development machine; the headset APK does not contact it.

Both controllers use recent pre-squeeze aim to help steady key presses and swipe starts. A swipe that ends on the letters uses the last stable held aim if the release dips. Releasing off the letters still cancels.

## Recognition and sources

The [Quest recognizer comparison](../research/gesture-decoder-quest.md) documents the results that led to removing Nightfall's old geometry recognizer and the dual-decoder test.

The word-frequency file is adapted from [Hermit Dave's FrequencyWords 2018 English 50k](https://github.com/hermitdave/FrequencyWords/blob/525f9b560de45753a5ea01069454e72e9aa541c6/content/2018/en/en_50k.txt), based on OpenSubtitles. The data is [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). The bundled adaptation keeps the first 32,000 lowercase ASCII words of length 2–18, preserving their original counts and order. The provenance and license are also included in the bundled file.
