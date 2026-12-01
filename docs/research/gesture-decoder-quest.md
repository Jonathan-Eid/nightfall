# Quest swipe recognizer verification

## Setup

The Android build embeds the unmodified **FUTO Swipe Model** English encoder, pinned ExecuTorch CPU runtime and the upstream beam search with the same 32,000-word Nightfall vocabulary as the bundled geometry recognizer. This is not a system keyboard or the full FUTO Keyboard pipeline. It does not use personalization or a language model in the comparison. The pinned inputs, original notices and packaging recipe are in `tools/swipe-preview/prepare{,_android}.sh`.

## Synthetic check on Quest 3

`python test/test_futo_quest.py --serial <serial> --paired` uses a temporary development bridge to feed the 16 benchmark prompts as key-center strokes through the floating keyboard input path. Both recognizers see the identical points and start key for each ID. No PC decoder or `adb reverse` is involved. No host text is typed. The synthetic capture uses a separate on-device filename so it does not overwrite the wearer's results.

| Recognizer | Nonempty | Top 1 | Top 3 | Median release-to-result |
| --- | ---: | ---: | ---: | ---: |
| Nightfall geometry | 16/16 | 16/16 | 16/16 | 3.5 ms |
| FUTO encoder + beam | 16/16 | 9/16 | 13/16 | 12.6 ms |

Measured on `0.9.2-ci.swipefix`.

All labels were in the shared vocabulary and all 16 IDs were paired. Release-to-result includes queueing, any lazy setup and, for FUTO, frame polling. The synthetic paths follow the exact key-center geometry the bundled recognizer uses; these are smoke-test results, not a measured prediction of either recognizer's accuracy with a controller.

## Physical test

In the Quest keyboard, **Swipe test** below the trackpad starts the 16-word prompted session. It records only the labeled strokes in that session and measures both recognizers on each same stroke. The end panel shows paired top-1/top-3; the local report holds normalized sample geometry, coverage and timing. No real controller strokes have been measured yet. The scripted trigger-drift regressions validate event handling but not how the compensation feels in-hand.
