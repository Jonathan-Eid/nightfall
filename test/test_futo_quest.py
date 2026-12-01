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


if __name__ == "__main__":
    main()
