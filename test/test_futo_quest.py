#!/usr/bin/env python3
"""Verify baked-in FUTO inference on a Quest with a local dev bridge, no host keystrokes.

These are synthetic key-center paths, not controller accuracy measurements.
ADB forward is diagnostic only; there must be no decoder reverse port.
"""
import argparse
import json
from pathlib import Path
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.nf import forward, request


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--serial", required=True)
    parser.add_argument("--port", type=int, default=47950)
    parser.add_argument("--paired", action="store_true", help="also replay the complete prompted test with synthetic strokes")
    args = parser.parse_args()
    reverse = subprocess.check_output(["adb", "-s", args.serial, "reverse", "--list"], text=True)
    if "tcp:47951" in reverse:
        parser.error("remove the FUTO PC preview reverse mapping before this test")

    def evaluate(expr):
        reply = request({"cmd": "eval", "expr": expr}, port=args.port, timeout=3)
        if not reply.get("ok"):
            raise RuntimeError(reply)
        return reply["value"]

    forward(args.port, args.serial)
    kb = "virtual_keyboard"
    status = 0
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        status = evaluate(f"{kb}._futo_app.futoSwipeStatus() if {kb}._futo_app else -2")
        if status != 0:
            break
        time.sleep(.05)
    if status != 1:
        raise RuntimeError(f"FUTO not ready: {status}; inspect NightfallFutoSwipe logcat")
    keys = evaluate(f"{kb}._futo_keys")
    assert len(keys) == 26
    fixtures = ("hello", "night", "swipe", "typing", "world")
    rows = []
    for word in fixtures:
        points = [keys[ord(letter) - ord("a")] for letter in word]
        packet = json.dumps({"points": points, "keys": keys}, separators=(",", ":"))
        start = time.monotonic()
        ticket = evaluate(f"{kb}._futo_app.submitFutoSwipe({json.dumps(packet)})")
        assert ticket > 0, f"fixture not submitted: {word}"
        result = "."
        while time.monotonic() - start < 2:
            result = evaluate(f"{kb}._futo_app.takeFutoSwipe({ticket})")
            if result != ".":
                break
            time.sleep(.005)
        words = result.split() if result != "." else []
        assert 0 < len(words) <= 3 and all(w.isascii() and w.isalpha() for w in words), (word, result)
        rows.append({"label": word, "words": words, "round_trip_ms": round(1000*(time.monotonic()-start), 2)})
    matched = sum(row["label"] in row["words"] for row in rows)
    print(json.dumps({"synthetic": True, "top3": matched, "total": len(fixtures), "rows": rows}, indent=2))
    assert matched >= 3, "encoder did not recognize enough known synthetic paths"
    if args.paired:
        compare(evaluate, kb)


def compare(evaluate, kb):
    bench = f"{kb}._swipe_bench"
    assert not evaluate(f"{kb}.main.is_streaming"), "stop the stream for this synthetic test"
    assert not evaluate(f"{bench}.is_active()"), "a user swipe test is already running"
    visible = evaluate(f"{kb}.visible")
    original_path = evaluate(f"{bench}.capture_path()")
    toggle = f"{bench}._toggle.get_rect().get_center()"
    try:
        evaluate(f'{bench}.set("_capture_path", "user://nightfall-swipe-bench-synthetic.json")')
        evaluate(f"{kb}.show()")
        evaluate(f"{kb}.handle_secondary_key({toggle}, true)")
        assert evaluate(f"{bench}.is_active()")
        geometry = evaluate(f"{bench}._capture_payload().geometry")
        sx, sy, w, h = geometry["bounds_px"]
        centers = geometry["key_centers"]
        # KEY_A is an ASCII-valued letter key in this QWERTY layout.
        def point(letter):
            x, y = centers[str(ord(letter.upper()))]
            return f"Vector2({sx + x*w}, {sy + y*h})"
        count = evaluate(f"{bench}.report().prompt_count")
        for i in range(count):
            word = evaluate(f"{bench}.current_prompt()")
            assert word
            points = [point(letter) for letter in word]
            calls = [f"{kb}.handle_pointer({points[0]}, true, false)"]
            calls += [f"{kb}.handle_pointer({p}, true, true)" for p in points[1:]]
            calls.append(f"{kb}.handle_pointer({points[-1]}, false, true)")
            evaluate("[" + ",".join(calls) + "]")
            deadline = time.monotonic() + 7
            while evaluate(f"{bench}.is_busy()") and time.monotonic() < deadline:
                time.sleep(.01)
            assert evaluate(f"{bench}.report().accepted") == i + 1, word
        capture = evaluate(f"{bench}._capture_payload()")
        summary = capture["report"]
        assert summary["paired"] == count and not summary["save_failed"], summary
        assert [int(row["id"]) for row in capture["traces"]] == list(range(1, count+1))
        print(json.dumps({"synthetic_paired": summary, "traces": capture["traces"]}, indent=2))
    finally:
        evaluate(f"{bench}.cancel()")
        evaluate(f'{bench}.set("_capture_path", {json.dumps(original_path)})')
        if not visible:
            evaluate(f"{kb}.hide()")


if __name__ == "__main__":
    main()
