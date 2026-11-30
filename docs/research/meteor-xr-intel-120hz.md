# Meteor XR on Intel Arc: 90 Hz and 120 Hz at full Quest 3 resolution

2026-11-30. Linux host, Intel Arc 140V (Lunar Lake, `renderD128`, iHD VA-API), Monado
null compositor, Quest 3 over USB. HEVC CBR 200 Mbps, 4096x2176 stereo frame (100%
resolution), 20xolovr Stage Viewer as the app. Commits `ff08311`, `c748af5`, `c3dafff`,
`f77a203` on `main`.

## Result

| Stage | Before | 90 Hz (pipelined) | 120 Hz (zero-copy) |
|---|---|---|---|
| App (LOVR main loop) | 76-81 fps | 90.0 | 119.9 |
| Host encoded | ~27 fps | 89.9-90.0 | 119.8 (117-120 per second) |
| Quest decoded | <=27 fps | 89.1-89.5 | 118.3 |
| Submit to encoded packet, p50 | - | 22 ms | 12.6 ms |

Decoded frames from the 120 Hz stream were checked at full resolution: correct
colour, sharp text, no chroma offset, row shifts or block corruption.

## Where the frames went

Each limit was found by measuring every stage separately (see *Method*), fixing the
largest, and re-measuring end to end with the headset.

1. **Serial encoder bridge (main limit).** Per frame: GPU pack, a 35 MB RGBA CPU copy,
   VA VPP RGBA->NV12, then a synchronous HEVC encode: ~36 ms, ~27 fps. Fixed by a
   Vulkan compute RGBA->NV12 pass (BT.709 limited) and an encoder thread with
   `async_depth=2`. Monado's submit returns once the GPU has read the eyes; packets are
   delivered in submit order with their own frame's poses (`meteor_encode_deferred_v1`).
2. **Video engine saturated at default quality.** At 4096x2176 x 90 the media engine
   (`vcs`) was 100% busy. VA quality level 7 gives equal PSNR at 200 Mbps with 30-55%
   headroom; used above 500 Mpix/s (`METEOR_XR_VAAPI_QUALITY` overrides).
3. **Desktop mirror window.** LOVR's mirror swapchain made each headset frame wait on
   the desktop compositor (present stalls up to 27 ms): 76 vs 90 fps. Meteor XR mode
   in 20xolovr now runs `--no-mirror`.
4. **Monado app pacing margin.** With the default 2 ms margin, ordinary GPU contention
   from the desktop compositor made ~10% of frames miss the null compositor's tick
   (`Dropping old missed frame`, encoded 79 vs app 90). The launcher now sets
   `U_PACING_APP_MIN_MARGIN_MS=5` (a host value still wins).
5. **CPU NV12 upload (the 90 Hz ceiling).** Copying the 13 MB NV12 frame into a VA
   surface took 7-9 ms, capping the encoder near 90 fps. Zero-copy removes it: the
   shader writes into a Vulkan buffer exported as DMA-BUF and imported as the encoder's
   VA NV12 surface. Upload p50 dropped from 7 ms to 0.002 ms.

## Wi-Fi: frames in flight

Over Wi-Fi (PC and Quest 3 both on the same 6 GHz channel, Quest link 2.2-2.4
Gbps) the same 90 Hz / 4096x2176 / 200 Mbps session fell to app 86.0, encoded
86.3 and Quest decoded 84.4 fps, with submit-to-packet p90 at 80 ms. The radio
was not the limit. Every frame was delivered stop-and-wait: Monado's bridge waited
for Meteor's acknowledgement, which waited for the headset's. Each frame paid
a full network round trip, about 5 ms over USB but 10 ms (p99 16-57 ms) over Wi-Fi,
against an 11.1 ms frame budget. One frame in five overran it, the two-slot
delivery queue filled (920 backpressure waits in 40 s) and the stall reached
the app.

Meteor's relay now keeps up to two frames in flight to the headset
(`METEOR_XR_VIDEO_WINDOW`, 1 restores stop-and-wait). The producer is released
once its frame is on the wire, a full window stops reading from it, the headset's
acknowledgements are still verified in order, and end of stream still waits for
the headset to drain its decoder. No headset change is needed: its relay client
reads frames sequentially and TCP buffers the next one. Same scene and settings:

| Wi-Fi, 90 Hz | Stop-and-wait | 2 in flight |
|---|---|---|
| App | 86.0 fps, 2 skipped/s | 90.0 fps, 0 skipped |
| Encoded | 86.3 | 90.0 |
| Quest decoded | 84.4 | 89.6 |
| Late app frames dropped by Monado (40 s) | 29 | 2 |
| Submit to packet p50 / p90 | 18.4 / 79.8 ms | 15.3 / 16.2 ms |
| Delivery backpressure waits | 920 | 1 |

At 120 Hz over the same Wi-Fi with two frames in flight: app 119.9, encoded 119.9
(118-120 every second), 1 late app frame in 40 s, submit-to-packet p50/p90
11.7/13.9 ms, no delivery backpressure, and all 4,793 frames acknowledged by
the headset. The headset displayed 114.4 fps (USB: 118.3). Its receiver runs in
buffered mode (decoded frames in order) and drops any frame that has waited
more than two frame periods since receipt (16.7 ms at 120 Hz) to bound
latency. Wi-Fi delivers frames in bursts, so 4.6% hit that limit (219 single
frames in 40 s) against ~1.4% over USB. Raising the age limit trades those skips
for up to one more frame of latency (Quest native change,
`pcvr_meteor_receiver.cpp` `age_limit_us`).

## Zero-copy traps on Arc 140V

Both produce encodes that look plausible but contain wrong pixels.

- **Memory type.** A plain `DEVICE_LOCAL` export reads back correctly in Vulkan, yet VA
  encodes garbage from it (likely compression metadata the media engine does not
  see). Use `HOST_VISIBLE | HOST_COHERENT` memory (uncached preferred).
- **Pitch.** Unpadded linear NV12 at widths such as 3552 misencodes. Pad the pitch to
  256 bytes and pass it as the DRM PRIME layer pitch; the shader writes with
  `pitch_words`/`uv_offset_words`.

Other requirements: release the buffer to `VK_QUEUE_FAMILY_EXTERNAL` after the
shader, re-acquire before reuse, and return a slot only from FFmpeg's frame release
callback (`av_buffer_create`). Four slots cover `async_depth=2` plus the frame being
drained. `METEOR_XR_VAAPI_ZERO_COPY=0`, or any export/import failure, falls back to the
copy path. Validate pixels, not packet counts: `test/meteor_vaapi_zero_copy_bench.cpp`
encodes a GPU-written pattern both ways and the outputs must be byte-identical
(it also reproduces both traps). On this machine it runs at ~189 fps zero-copy vs
~89 fps with the copy at 4096x2176. That is the encoder alone, not an app frame rate.

## Next limits

At 120 Hz the video engine is ~95% busy (`monado-service` vcs). Heavier scenes than
Stage Viewer, more resolution, or higher refresh rates will hit encoder throughput
before the copy or the app. The desktop compositor's own GPU work (Halley ~17-31% rcs)
competes with the app and is why the pacing margin matters. Latency p50 is 12.6 ms
submit-to-packet at 120 Hz plus the 5 ms pacing margin; network and decode are not
included. The AMD VA-API path is unchanged and was not re-measured.

## Method

`test/measure_xr_stageviewer.py LABEL -- --no-mirror --stage road` launches the scene
through the managed flow and reports, per stage:

- App: 20xolovr `--frame-stats` (`FRAME_STATS` fps, skipped display frames, wait/present).
  Monado frame IDs count compositor ticks, not app frames.
- Monado delivery: `XRT_APP_FRAME_LAG_LOG_AS_LEVEL=warn` (launcher default) logs late
  app frames as `Dropping old missed frame`.
- Encoder: `GPU_PACK`, `METEOR_VAAPI_TIMING` (`vpp_us` is the NV12 upload),
  `METEOR_DEFERRED_PACKET latency_us`, `METEOR_RAW_DRAIN replaced=`.
- Quest: `NightfallPCVR` "Meteor decoded frame" timestamps over adb logcat.
- GPU engines: per-process DRM `/proc/*/fdinfo` `drm-cycles-{rcs,vcs,vecs}`.

Keep the headset awake on the desk while measuring (`vrpowermanager.prox_close`,
`svc power stayon usb`); restore with `vrpowermanager.automation_disable`. To inspect
what was actually encoded, the installed launcher's `METEOR_XR_DISCARD_VIDEO` symlink
must be disabled temporarily; `monado-stereo.h264` then grows ~25 MB/s.
