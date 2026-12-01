# Quest swipe recognizer verification

These paired results are historical. They use the `0.9.2-ci.swipefix` release built from the keyboard implementation in `f10716e`; current builds use FUTO alone and no longer include the old recognizer or **Swipe test**. The standalone `test/test_futo_quest.py --serial <serial>` still exercises the packaged FUTO model.

## Setup

The Android build embeds the unmodified **FUTO Swipe Model** English encoder, pinned ExecuTorch CPU runtime and the upstream beam search with the same 32,000-word Nightfall vocabulary as the bundled geometry recognizer. This is not a system keyboard or the full FUTO Keyboard pipeline. It does not use personalization or a language model in the comparison. The pinned inputs, original notices and packaging recipe are in `tools/swipe-preview/prepare{,_android}.sh`.

## Synthetic check on Quest 3

At `f10716e`, `python test/test_futo_quest.py --serial <serial> --paired` used a temporary development bridge to feed the 16 benchmark prompts as key-center strokes through the floating keyboard input path. Both recognizers saw the identical points and start key for each ID. No PC decoder or `adb reverse` was involved. No host text was typed. The synthetic capture used a separate on-device filename so it did not overwrite the wearer's results.

| Recognizer | Nonempty | Top 1 | Top 3 | Median release-to-result |
| --- | ---: | ---: | ---: | ---: |
| Nightfall geometry | 16/16 | 16/16 | 16/16 | 3.5 ms |
| FUTO encoder + beam | 16/16 | 9/16 | 13/16 | 12.6 ms |

Measured on `0.9.2-ci.swipefix`.

All labels were in the shared vocabulary and all 16 IDs were paired. Release-to-result includes queueing, any lazy setup and, for FUTO, frame polling. The synthetic paths follow the exact key-center geometry the bundled recognizer uses; these are smoke-test results, not a measured prediction of either recognizer's accuracy with a controller.

## Physical test

In that build, **Swipe test** below the trackpad started the 16-word prompted session. It recorded only labeled strokes and scored both recognizers on the same controller input. The end panel showed paired top-1/top-3; the local report held normalized sample geometry, coverage, and timing.

One Quest 3 wearer completed all 16 prompts using a controller on `0.9.2-ci.swipefix` during a Wi-Fi desktop stream. All 16 trace IDs paired, all prompts were in the shared vocabulary, and neither arm reported an error or timeout. Empty results count as misses.

| Recognizer | Nonempty | Top 1 | Top 3 | Median release-to-result |
| --- | ---: | ---: | ---: | ---: |
| Nightfall geometry | 12/16 | 7/16 | 11/16 | 4.0 ms |
| FUTO encoder + beam | 16/16 | 15/16 | 16/16 | 18.4 ms |

FUTO got eight more first choices right and missed first place only on `there` (rank 2). The geometry recognizer was faster at the median, but its first result took 126.6 ms; the slowest FUTO result was 19.2 ms. The physical run reversed the preference from the ideal key-center fixtures. This is one wearer on one prompt set, not an accuracy estimate for all users. Both recognizers saw the same trigger-compensated strokes, so this does not isolate the effect of trigger compensation itself. Raw traces are not included in the repo.
