#!/usr/bin/env python3
"""End-to-end Meteor XR frame-rate measurement with a USB-connected Quest.

Launches a LOVR scene (20xolovr Stage Viewer by default) through the managed
launch flow, then reports each stage separately so a shortfall can be placed:

  app_fps           LOVR main-loop rate (game --frame-stats FRAME_STATS lines)
  encoded_fps       frames the host encoder emitted (session monado-stereo.jsonl)
  quest_decoded_fps NightfallPCVR "Meteor decoded frame" rate (adb logcat)
  host timings      GPU_PACK, NV12 upload, encode call, submit-to-packet latency
  gpu_engine_use    per-process DRM fdinfo busy % (rcs render, vcs video, ...)

The headset must be connected to this host and watching for XR launches, with
the wanted refresh rate selected in PCVR settings. Monado frame IDs count
compositor ticks, not app frames, so they are not used as the app rate.

  test/measure_xr_stageviewer.py LABEL [-- game args, e.g. --no-mirror --stage road]
  test/measure_xr_stageviewer.py --analyze SESSION_DIR [--serial SERIAL]

Software counters do not measure display scanout or motion-to-photon latency.
"""
import argparse
import glob
import json
import os
from pathlib import Path
import re
import statistics
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
SESSIONS = Path.home() / '.local/share/nightfall-meteor/xr/.build-cache/meteor-xr/lan-sessions'
UNIT = 'nightfall-xr-measure'


def run(*command, timeout=30):
    return subprocess.run(command, capture_output=True, text=True, timeout=timeout)


def adb(serial, *command):
    return run('adb', *(['-s', serial] if serial else []), *command, timeout=30).stdout


def gpu_snapshot():
    """Per-process DRM engine cycle counters from /proc/*/fdinfo."""
    result = {}
    for pid in os.listdir('/proc'):
        if not pid.isdigit():
            continue
        try:
            fds = os.listdir(f'/proc/{pid}/fdinfo')
            name = Path(f'/proc/{pid}/comm').read_text().strip()
        except OSError:
            continue
        seen, totals = set(), {}
        for fd in fds:
            try:
                text = Path(f'/proc/{pid}/fdinfo/{fd}').read_text()
            except OSError:
                continue
            client = re.search(r'drm-client-id:\s*(\d+)', text)
            if not client or client.group(1) in seen:
                continue
            seen.add(client.group(1))
            for engine, cycles, total in re.findall(r'drm-cycles-(\w+):\s*(\d+)\s*\ndrm-total-cycles-\1:\s*(\d+)', text):
                entry = totals.setdefault(engine, [0, 0])
                entry[0] += int(cycles)
                entry[1] = int(total)
        if totals:
            result[pid] = (name, totals)
    return result


def gpu_use(seconds=3.0):
    before = gpu_snapshot()
    time.sleep(seconds)
    after = gpu_snapshot()
    usage = {}
    for pid, (name, totals) in after.items():
        if pid not in before:
            continue
        old = before[pid][1]
        busy = {engine: round((totals[engine][0] - old[engine][0]) / max(1, totals[engine][1] - old[engine][1]) * 100)
                for engine in totals if engine in old}
        busy = {engine: value for engine, value in busy.items() if value >= 1}
        if busy:
            usage[name] = busy
    return usage


def percentile(values, fraction):
    values = sorted(values)
    return round(values[int((len(values) - 1) * fraction)], 3) if values else None


def analyze(session, label, logcat='', gpu=None, warmup_s=6.0):
    session = Path(session)
    service = (session / 'service.log').read_text(errors='replace').splitlines()
    app_log = session / 'application-live.log'
    stats = [match for line in (app_log.read_text(errors='replace').splitlines() if app_log.exists() else [])
             for match in [re.match(r'FRAME_STATS .*?fps=([\d.]+).*?skipped=(\d+)', line)] if match][5:]
    app_fps = [float(match.group(1)) for match in stats]
    skipped = [int(match.group(2)) for match in stats]

    def phase(name):
        found = [re.search(name + r'=([\d.]+)/([\d.]+)', match.string) for match in stats]
        found = [match for match in found if match]
        if not found:
            return None
        return [round(statistics.mean(float(m.group(1)) for m in found), 2), round(max(float(m.group(2)) for m in found), 1)]

    frames = [json.loads(line) for line in (session / 'monado-stereo.jsonl').read_text().splitlines()]
    start = frames[0]['source_time_ns']
    steady = [frame for frame in frames if frame['source_time_ns'] - start > warmup_s * 1e9]
    duration = (steady[-1]['source_time_ns'] - steady[0]['source_time_ns']) / 1e9 if len(steady) > 1 else 0

    def series(pattern):
        return [int(match.group(1)) / 1000 for line in service for match in [re.match(pattern, line)] if match]

    decoded = [float(m.group(1)) for line in logcat.splitlines() for m in [re.match(r'\s*([\d.]+)\s.*Meteor decoded frame=', line)] if m]
    decoded = [t for t in decoded if t - decoded[0] > warmup_s] if decoded else []
    pack, upload = series(r'^GPU_PACK frame=\d+ us=(\d+)'), series(r'^METEOR_VAAPI_TIMING encode_us=\d+ vpp_us=(\d+)')
    encode, latency = series(r'^METEOR_VAAPI_TIMING encode_us=(\d+)'), series(r'^METEOR_DEFERRED_PACKET frame=\d+ latency_us=(\d+)')
    result = {
        'label': label,
        'session': session.name,
        'config': [line for line in service if line.startswith(('VA encoder configuration', 'Using pipelined', 'Using VA-owned', 'METEOR_ENCODER_DEFERRED'))],
        'resolution': f"{frames[0]['width']}x{frames[0]['height']}",
        'app_fps': round(statistics.mean(app_fps), 1) if app_fps else None,
        'app_skipped_per_s': round(statistics.mean(skipped), 1) if skipped else None,
        'app_wait_ms_mean_max': phase('wait'),
        'app_present_ms_mean_max': phase('present'),
        'encoded_fps': round((len(steady) - 1) / duration, 1) if duration else None,
        'quest_decoded_fps': round((len(decoded) - 1) / (decoded[-1] - decoded[0]), 1) if len(decoded) > 2 else None,
        'monado_dropped_late_frames': sum('Dropping old missed' in line for line in service),
        'gpu_pack_ms_p50_p90': [percentile(pack, .5), percentile(pack, .9)],
        'nv12_upload_ms_p50': percentile(upload, .5),
        'encode_call_ms_p50': percentile(encode, .5),
        'submit_to_packet_ms_p50_p90': [percentile(latency, .5), percentile(latency, .9)],
        'gpu_engine_use_pct': gpu or {},
    }
    print(json.dumps(result, indent=1))
    return result


def measure(args):
    serial = args.serial
    run('systemctl', '--user', 'stop', UNIT)
    # Headset on the desk: keep it awake for the whole run.
    adb(serial, 'shell', 'am', 'broadcast', '-a', 'com.oculus.vrpowermanager.prox_close')
    adb(serial, 'shell', 'svc', 'power', 'stayon', 'usb')
    adb(serial, 'shell', 'input', 'keyevent', 'KEYCODE_WAKEUP')
    adb(serial, 'logcat', '-c')
    game = Path(args.game).resolve()
    argv = [str(game / 'build/lovr-linux/bin/lovr'), '--console', str(game / 'game'), '--scene', args.scene,
            '--frame-stats', *args.game_args]
    before = set(glob.glob(str(SESSIONS / '*')))
    started = run('systemd-run', '--user', f'--unit={UNIT}', '--collect', '--setenv=DISABLE_XR_APILAYER_VIVE_HAND_TRACKING_1=1',
                  sys.executable, str(ROOT / 'tools/meteor_xr.py'), 'steam-run', '--app-id', args.app_id, '--wait', '120', '--', *argv)
    if started.returncode != 0:
        raise SystemExit(started.stderr.strip() or 'systemd-run failed')
    session = None
    try:
        for _ in range(60):
            new = set(glob.glob(str(SESSIONS / '*'))) - before
            if new:
                session = max(new, key=os.path.getmtime)
                break
            time.sleep(1)
        if not session:
            raise SystemExit('No XR session started: is the headset connected and watching for XR launches?')
        time.sleep(args.seconds / 2)
        gpu = gpu_use()
        time.sleep(max(1.0, args.seconds / 2 - 3))
        logcat = adb(serial, 'logcat', '-d', '-v', 'monotonic', '-s', 'NightfallPCVR:I')
    finally:
        run('systemctl', '--user', 'stop', UNIT)
    time.sleep(4)
    return analyze(session, args.label, logcat, gpu)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('label', nargs='?', default='run')
    parser.add_argument('--analyze', metavar='SESSION_DIR', help='Re-analyse a finished session (no launch)')
    parser.add_argument('--serial', default=os.environ.get('ANDROID_SERIAL'))
    parser.add_argument('--game', default=str(Path.home() / 'fun/20xolovr'), help='20xolovr checkout with a built LOVR')
    parser.add_argument('--scene', default='stageviewer')
    parser.add_argument('--app-id', default='250820', help='Steam app id recorded for the managed launch')
    parser.add_argument('--seconds', type=float, default=34)
    parser.add_argument('--output', help='Append the JSON result to this file')
    argv = list(sys.argv[1:] if argv is None else argv)
    # Game arguments only after "--", so a misplaced option never launches a run.
    split = argv.index('--') if '--' in argv else len(argv)
    args = parser.parse_args(argv[:split])
    args.game_args = argv[split + 1:]
    if args.analyze:
        logcat = adb(args.serial, 'logcat', '-d', '-v', 'monotonic', '-s', 'NightfallPCVR:I') if args.serial else ''
        result = analyze(args.analyze, args.label, logcat)
    else:
        result = measure(args)
    if args.output:
        with open(args.output, 'a') as out:
            out.write(json.dumps(result) + '\n')


if __name__ == '__main__':
    main()
