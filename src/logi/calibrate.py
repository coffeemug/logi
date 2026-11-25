"""Wheel calibration: learn how this wheel behaves so flicks can be recognized.

Measured separately for each direction, because a finger flicks forward and
backward at different speeds:

  slow scrolling  -> how fast "controlled" scrolling gets
  free flicks     -> how fast a flick is, and how the wheel slows down when
                     nothing touches it (its friction curve)

From those the controller derives, per direction: the speed above which a
movement counts as a flick, the friction model used to tell "coasting freely"
from "a finger is pushing or braking", and how noisy the speed readings are.
"""

from __future__ import annotations

import json
import math
import time
from dataclasses import asdict, dataclass, field
from pathlib import Path

PATH = Path.home() / ".config" / "logi" / "calibration.json"

WINDOW = 0.06        # seconds; speed is compared across two consecutive windows
BUNCH = 0.003        # reports closer together than this arrived as one radio packet
STOP_SILENCE = 0.4   # calibration: no reports for this long = wheel has stopped
SLOW_SECONDS = 5.0
FLICKS = 5
MIN_COAST = 0.7      # a valid free flick spins at least this long after its peak
FIT_BIN = 0.1        # seconds; bin width for fitting the friction curve
FIT_MIN_SPEED = 60   # counts/s; below this the reports are too sparse to fit


def speed_between(samples, t0: float, t1: float) -> float:
    """Mean signed wheel speed (counts/s) over roughly (t0, t1].

    samples: (time, counts) pairs, oldest first.

    The radio delivers reports in packets: often two or three reports land at the
    same instant, then nothing for 15-30 ms. So reports are first merged into
    packets, and the window's edges are snapped to packet times: the speed is the
    counts delivered after the packet at the start edge, up to the packet at the
    end edge, divided by the time between those two packets. Each packet's counts
    cover exactly the time since the previous packet, so this is exact however
    the reports were bunched.
    """
    groups: list[list] = []
    for t, c in samples:
        if t > t1:
            break
        if t <= t0 - 0.1:
            continue  # too old to anchor the start edge
        if groups and t - groups[-1][0] < BUNCH:
            groups[-1][1] += c
        else:
            groups.append([t, c])
    # Start edge: the last packet at or before t0, else the first one after it.
    a = 0
    for i, g in enumerate(groups):
        if g[0] <= t0:
            a = i
    b = len(groups) - 1
    if b > a:
        start, end = groups[a][0], groups[b][0]
        # Packets stop when the wheel does: count a long trailing silence as time.
        if t1 - end > 2 * (end - start) / (b - a) + 0.01:
            end = t1
        if end - start >= 0.012:
            return sum(g[1] for g in groups[a + 1:]) / (end - start)
    return sum(g[1] for g in groups if g[0] > t0) / (t1 - t0)


def steady_speed(samples, t0: float, t1: float) -> float:
    """Signed wheel speed over (t0, t1] that shrugs off radio hiccups.

    The radio sometimes holds reports back for ~50 ms, then delivers the backlog
    at once: for a moment the count of movement received lags behind the wheel,
    then jumps to catch up, while the wheel's real speed never changed.

    Plot movement received against time: packets delivered on time lie on a
    straight line whose slope is the wheel's speed, and held-back ones sit below
    it. The median of the slopes between pairs of packets ignores that minority
    of stragglers, yet still moves within about half the window when the wheel
    really speeds up or slows down.
    """
    packets: list[list] = []
    for t, c in samples:
        if t > t1:
            break
        if t <= t0 - 0.03:
            continue
        if packets and t - packets[-1][0] < BUNCH:
            packets[-1][1] += c
        else:
            packets.append([t, c])
    total = 0
    points = []
    for t, c in packets:
        total += c
        points.append((t, total))
    slopes = sorted((cj - ci) / (tj - ti)
                    for i, (ti, ci) in enumerate(points)
                    for tj, cj in points[i + 1:] if tj - ti >= 0.03)
    if len(slopes) < 3:
        return speed_between(samples, t0, t1)  # too few packets for a median
    mid = len(slopes) // 2
    return slopes[mid] if len(slopes) % 2 else (slopes[mid - 1] + slopes[mid]) / 2


@dataclass
class DirCal:
    """Calibration for one wheel direction. Speeds are in counts/s."""
    label: str
    threshold: float     # at or above this speed, steady motion is a released flick
    a: float             # friction: deceleration = a + b * speed  (counts/s^2)
    b: float
    tol: float           # relative speed deviation still consistent with coasting
    slow_p95: float = 0.0
    flick_peaks: list[float] = field(default_factory=list)

    def decel(self, speed: float) -> float:
        return self.a + self.b * speed


def load(counts_per_rotation: int | None = None) -> dict[int, DirCal] | None:
    """Returns {+1: DirCal, -1: DirCal} keyed by the sign of raw wheel counts.

    counts_per_rotation: the connected wheel's, to reject a calibration made for
    a different wheel; None skips that check.
    """
    try:
        data = json.loads(PATH.read_text())
    except (OSError, ValueError):
        return None
    if data.get("window") != WINDOW:
        return None
    if counts_per_rotation is not None and data.get("counts_per_rotation") != counts_per_rotation:
        return None
    try:
        return {int(k): DirCal(**v) for k, v in data["directions"].items()}
    except (KeyError, TypeError, ValueError):
        return None


def save(cal: dict[int, DirCal], device: str, counts_per_rotation: int) -> None:
    PATH.parent.mkdir(parents=True, exist_ok=True)
    PATH.write_text(json.dumps({
        "device": device,
        "counts_per_rotation": counts_per_rotation,
        "window": WINDOW,
        "created": time.strftime("%Y-%m-%d %H:%M:%S"),
        "directions": {str(k): asdict(v) for k, v in cal.items()},
    }, indent=2) + "\n")


def forward_direction(cal: dict[int, DirCal]) -> int:
    return next((d for d, c in cal.items() if c.label == "forward"), 1)


def estimated_balance(cal: dict[int, DirCal]) -> float | None:
    """How many times faster backward flicks were than forward ones in calibration."""
    if len(cal) != 2 or not all(c.flick_peaks for c in cal.values()):
        return None
    forward = forward_direction(cal)
    return (percentile(cal[-forward].flick_peaks, 0.5)
            / percentile(cal[forward].flick_peaks, 0.5))


def balance(cal: dict[int, DirCal], factor: float | None = None
            ) -> dict[int, tuple[float, float]]:
    """Compensation for the direction that is flicked more weakly.

    Returns {direction: (speed gain, threshold to judge flick strength by)} for
    the one direction that gets boosted; empty if no compensation applies.

    factor: how much faster backward flicks are than forward ones. Above 1 boosts
    forward flicks by that much; below 1 boosts backward flicks by 1/factor.
    None estimates it from the calibration flicks (ratio of the typical peaks).
    """
    forward = forward_direction(cal)
    if factor is None:
        factor = estimated_balance(cal)
        if factor is None:
            return {}
    if factor > 1.0:
        return {forward: (factor, cal[-forward].threshold)}
    if 0 < factor < 1.0:
        return {-forward: (1 / factor, cal[forward].threshold)}
    return {}


# ---------------------------------------------------------------- analysis

def packet_times(trace) -> list[float]:
    """Time of the last report in each radio packet (bunch of reports)."""
    return [t for i, (t, _) in enumerate(trace)
            if i + 1 == len(trace) or trace[i + 1][0] - t >= BUNCH]


def report_speeds(trace) -> list[tuple[float, float]]:
    """(time, speed) after each packet, speed measured over the preceding window."""
    out = []
    for t in packet_times(trace)[2:]:
        # Only nearby samples matter; slicing keeps long traces fast.
        near = [s for s in trace if t - 0.3 < s[0] <= t]
        out.append((t, speed_between(near, t - WINDOW, t)))
    return out


def percentile(values, p: float) -> float:
    values = sorted(values)
    return values[min(len(values) - 1, int(p * len(values)))]


def flick_peak(trace) -> tuple[float, float]:
    """(peak speed, time of peak) of a one-direction trace with positive counts."""
    speeds = report_speeds(trace)
    if not speeds:
        return 0.0, trace[0][0]
    t, v = max(speeds, key=lambda s: s[1])
    return v, t


def coast_points(trace, t_peak: float) -> list[tuple[float, float]]:
    """(speed, deceleration) samples from the free-spinning part of a flick."""
    start, end = t_peak + 0.1, trace[-1][0]
    bins = [0.0] * max(0, int((end - start) / FIT_BIN))
    for t, c in trace:
        i = int((t - start) / FIT_BIN)
        if t > start and i < len(bins):
            bins[i] += c
    v = [n / FIT_BIN for n in bins]
    return [((v[i] + v[i + 1]) / 2, (v[i] - v[i + 1]) / FIT_BIN)
            for i in range(len(v) - 1) if min(v[i], v[i + 1]) >= FIT_MIN_SPEED]


def fit_line(points) -> tuple[float, float]:
    """Least-squares decel = a + b * speed, with both terms kept non-negative."""
    n = len(points)
    sx = sum(p[0] for p in points)
    sy = sum(p[1] for p in points)
    sxx = sum(p[0] ** 2 for p in points)
    sxy = sum(p[0] * p[1] for p in points)
    det = n * sxx - sx * sx
    b = (n * sxy - sx * sy) / det if det > 1e-9 else 0.0
    a = (sy - b * sx) / n
    if b < 0:
        a, b = max(sy / n, 0.0), 0.0
    elif a < 0:
        a, b = 0.0, max(sxy / sxx, 0.0)
    return a, b


def fit_friction(points) -> tuple[float, float]:
    a, b = fit_line(points)
    # One pass of outlier rejection (a hand on the wheel shows up as huge deceleration).
    res = [abs(d - (a + b * v)) for v, d in points]
    cutoff = 4 * percentile(res, 0.5) + 1e-9
    kept = [p for p, r in zip(points, res) if r <= cutoff]
    return fit_line(kept) if len(kept) >= 4 else (a, b)


def coast_noise(traces_peaks, a: float, b: float) -> float:
    """Std of the relative error of the release test's prediction while coasting."""
    errs = []
    for trace, t_peak in traces_peaks:
        for t in packet_times(trace):
            if t < t_peak + 0.1 + 2 * WINDOW:
                continue
            near = [s for s in trace if t - 0.4 < s[0] <= t]
            v1 = speed_between(near, t - 2 * WINDOW, t - WINDOW)
            v2 = speed_between(near, t - WINDOW, t)
            if v1 >= 150:
                errs.append((v2 - (v1 - (a + b * v1) * WINDOW)) / v1)
    if len(errs) < 10:
        return 0.05
    mean = sum(errs) / len(errs)
    return math.sqrt(sum((e - mean) ** 2 for e in errs) / len(errs))


def analyze(label: str, slow, flicks) -> DirCal:
    """slow: one trace; flicks: list of traces. Counts positive in all of them."""
    slow_p95 = percentile([v for _, v in report_speeds(slow)], 0.95)
    peaks = [flick_peak(f) for f in flicks]
    points = [p for f, (_, t_peak) in zip(flicks, peaks) for p in coast_points(f, t_peak)]
    a, b = fit_friction(points)
    noise = coast_noise([(f, t) for f, (_, t) in zip(flicks, peaks)], a, b)
    weakest = min(v for v, _ in peaks)
    # A flick is anything clearly faster than controlled scrolling and no faster
    # than the weakest calibrated flick: split the gap geometrically.
    threshold = (math.sqrt(slow_p95 * weakest) if weakest > 1.5 * slow_p95
                 else 0.75 * weakest)
    return DirCal(label=label, threshold=round(threshold, 1), a=round(a, 2), b=round(b, 4),
                  tol=round(min(0.35, max(0.08, 4 * noise)), 3),
                  slow_p95=round(slow_p95, 1), flick_peaks=[round(v) for v, _ in peaks])


# ---------------------------------------------------------------- interactive flow

def wait_still(wheel) -> None:
    """Block until the wheel has been silent for a moment."""
    last, warned = time.monotonic(), False
    while time.monotonic() - last < 0.6:
        if wheel.read(100) is not None:
            last = time.monotonic()
            if not warned:
                print("  (waiting for the wheel to stop...)")
                warned = True


def record(wheel, duration: float | None) -> list[tuple[float, int]]:
    """Record from the first wheel movement: for `duration` seconds, or until it stops."""
    trace: list[tuple[float, int]] = []
    while True:
        counts = wheel.read(50)
        now = time.monotonic()
        if counts:
            trace.append((now, counts))
        if not trace:
            continue
        if duration is not None and now - trace[0][0] >= duration:
            return trace
        if duration is None and (now - trace[-1][0] >= STOP_SILENCE or now - trace[0][0] > 60):
            return trace


def direction_of(trace) -> int:
    return 1 if sum(c for _, c in trace) > 0 else -1


def oriented(trace, sign: int):
    return [(t, c * sign) for t, c in trace]


def calibrate_direction(wheel, label: str, hint: str, sign: int | None, step: int,
                        steps: int) -> tuple[int, DirCal]:
    cpr = wheel.counts_per_rotation
    while True:
        wait_still(wheel)
        print(f"\n[{step}/{steps}] Scroll {label.upper()} ({hint}) slowly, the way you would "
              f"while reading.\n      Keep going for {SLOW_SECONDS:.0f} seconds. "
              f"Recording starts when the wheel moves.")
        slow = record(wheel, SLOW_SECONDS)
        got = direction_of(slow)
        if sign is not None and got != sign:
            print("  That was the other direction. Let's try again.")
            continue
        sign = got
        slow = oriented(slow, sign)
        p95 = percentile([v for _, v in report_speeds(slow)], 0.95)
        print(f"  recorded: top controlled speed {p95:.0f} counts/s ({p95 / cpr:.2f} rotations/s)")
        break

    print(f"\n[{step + 1}/{steps}] Flick the wheel {label.upper()} the way you would for a "
          f"long scroll, then take your finger off\n      and let it spin until it stops by "
          f"itself. Do this {FLICKS} times, the same natural strength each time.")
    flicks = []
    while len(flicks) < FLICKS:
        wait_still(wheel)
        print(f"  flick {len(flicks) + 1}/{FLICKS}: go")
        raw = record(wheel, None)
        if direction_of(raw) != sign:
            print("    that was the other direction; not counted")
            continue
        trace = oriented(raw, sign)
        peak, t_peak = flick_peak(trace)
        spin = trace[-1][0] - t_peak
        if peak < 1.5 * p95:
            print(f"    peak {peak:.0f} counts/s is too close to your slow scrolling; "
                  f"flick harder. Not counted")
            continue
        if spin < MIN_COAST or len(coast_points(trace, t_peak)) < 3:
            print(f"    the wheel stopped after {spin:.1f} s; let it spin freely. Not counted")
            continue
        flicks.append(trace)
        print(f"    peak {peak:.0f} counts/s ({peak / cpr:.1f} rotations/s), spun for {spin:.1f} s")
    return sign, analyze(label, slow, flicks)


def run(wheel, device_name: str) -> None:
    print("\nCalibration. Nothing scrolls on screen while this runs; ctrl-c aborts without "
          "saving.")
    sign, forward = calibrate_direction(wheel, "forward", "away from you", None, 1, 4)
    _, backward = calibrate_direction(wheel, "backward", "toward you", -sign, 3, 4)
    cal = {sign: forward, -sign: backward}
    save(cal, device_name, wheel.counts_per_rotation)
    print("\nResults:")
    for c in (forward, backward):
        print(f"  {c.label:<8}  flick threshold {c.threshold:.0f} counts/s  "
              f"(slow scrolling up to {c.slow_p95:.0f}, flicks peaked at "
              f"{min(c.flick_peaks)}-{max(c.flick_peaks)})")
        print(f"            friction: loses {c.decel(1000):.0f} counts/s per second at 1000 "
              f"counts/s; speed noise tolerance {c.tol:.0%}")
    print(f"\nSaved to {PATH}. Run `logi scroll` normally to use it.")
