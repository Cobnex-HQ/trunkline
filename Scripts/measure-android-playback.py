"""Sample SurfaceFlinger presentation timestamps while a Trunkline stream is visible."""
import argparse
import shlex
import subprocess
import time
from statistics import median


def measure(serial, seconds):
    def shell(command):
        return subprocess.check_output(["adb", "-s", serial, "shell", command], text=True, timeout=10)

    layers = [line for line in shell("dumpsys SurfaceFlinger --list").splitlines()
              if "SurfaceView[com.trunkline.android/" in line and "BLAST" in line]
    if len(layers) != 1:
        raise SystemExit("Expected one visible Trunkline video layer. Start a native stream first.")
    command = "dumpsys SurfaceFlinger --latency " + shlex.quote(layers[0])

    def sample():
        rows = [line.split() for line in shell(command).splitlines()[1:]]
        return {int(row[1]) for row in rows if len(row) == 3 and 0 < int(row[1]) < 2**62}

    previous = sample()
    if not previous:
        raise SystemExit("No presentation timestamps. Check device support and stream activity.")
    frames = set()
    start = time.monotonic()
    for _ in range(seconds):
        time.sleep(1)
        current = sample()
        if not current:
            raise SystemExit("Presentation timestamps unavailable. Did the layer change?")
        if current.isdisjoint(previous):
            print("Warning: timestamp history rolled over. Treat the FPS estimate as a lower bound.")
        frames.update(current - previous)
        previous = current
    elapsed = time.monotonic() - start
    ordered = sorted(frames)
    gaps = sorted((b - a) / 1e6 for a, b in zip(ordered, ordered[1:]))
    if not gaps:
        raise SystemExit("Fewer than two new frames were presented.")
    print(f"{len(frames)} frames in {elapsed:.3f} s, {len(frames)/elapsed:.2f} FPS")
    print(f"Intervals in ms, median {median(gaps):.2f}, p95 {gaps[int(.95*len(gaps))]:.2f}, max {max(gaps):.2f}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("serial", help="adb device serial")
    parser.add_argument("--seconds", type=int, default=20, help="one-second sampling rounds")
    args = parser.parse_args()
    if args.seconds < 1:
        parser.error("Choose at least one sampling round")
    measure(args.serial, args.seconds)
