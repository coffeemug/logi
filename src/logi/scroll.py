"""Turn a Logitech MX mouse wheel into a trackpad-style scroller.

1. Puts the wheel in ratchet (or free-spin), disables
   SmartShift auto-switching, and diverts hi-res wheel reports to HID++ (so the
   OS never sees native wheel events).
2. Reads the raw HID++ wheel notifications.
3. Posts pixel-precise, phased ("continuous") scroll events, like a trackpad.

The page follows the wheel through a fixed gear ratio. There is no glide: when
the wheel stops, the page stops.

The ratchet force follows the wheel's speed in steps (--curve): one force up to
some speed, another above it, and so on. So the wheel can be firmly notched
when slow and nearly free when flicked, or any other arrangement.

With --ui a small always-on-top window shows the steps as a graph whose points
can be dragged, added and removed while scrolling.
"""

from __future__ import annotations

import argparse
import ctypes
import ctypes.util
import math
import signal
import subprocess
import sys
import threading
import time
from collections import deque

from . import (F_SMARTSHIFT, F_SMARTSHIFT_ENH, Device, HidppError, HidppTimeout, find_devices)

F_HIRES_WHEEL = 0x2121
F_WIRELESS_STATUS = 0x1D4B

# 0x2121 wheel mode bits
MODE_DIVERT, MODE_HIRES, MODE_INVERT = 0x01, 0x02, 0x04
# 0x2110 wheel modes
FREESPIN, RATCHET = 1, 2
SMARTSHIFT_OFF = 0xFF  # auto-disengage threshold meaning "never switch"

TICK = 1 / 120          # emit cadence while scrolling (seconds)
END_TIMEOUT = 0.10      # no wheel input for this long -> gesture ended

SPEED_WINDOW = 0.15     # the wheel's speed is measured over about this long (seconds)
BUNCH = 0.003           # reports closer together than this arrived as one radio packet
COOLOFF_RANGE = (30, 1000)  # shortest and longest cooloff the slider and flag allow (ms)
UP_COLOR, DOWN_COLOR = "#1a9850", "#c2185b"  # force-change arrows on the graph
HELD_UP_COLOR, HELD_DOWN_COLOR = "#a9d9b8", "#e6a8c4"  # ones the cooloff held back
PEAK_COLOR = "#6a3fb5"                        # peak-speed marks on the graph
GRAPH_SPEED = 12.0      # fastest wheel speed on the curve graph (rotations/s)
MOVEMENT_GAP = 0.3      # silence this long separates one wheel movement from the next (seconds)
MOVEMENT_MIN = 0.05     # a movement shorter than this many rotations isn't worth showing


# ---------------------------------------------------------------- event output

class ScrollPoster:
    """Posts trackpad-like scroll events through CoreGraphics."""

    UNIT_PIXEL = 0
    HID_EVENT_TAP = 0
    COMBINED_SESSION_STATE = 0
    FIELD_SCROLL_PHASE = 99
    FIELD_MOMENTUM_PHASE = 123
    PHASE_BEGAN, PHASE_CHANGED, PHASE_ENDED = 1, 2, 4

    def __init__(self):
        cg = ctypes.CDLL(ctypes.util.find_library("ApplicationServices"))
        cf = ctypes.CDLL(ctypes.util.find_library("CoreFoundation"))
        vp, i32, u32, i64, u64 = (ctypes.c_void_p, ctypes.c_int32, ctypes.c_uint32,
                                  ctypes.c_int64, ctypes.c_uint64)
        cg.CGEventCreateScrollWheelEvent2.restype = vp
        cg.CGEventCreateScrollWheelEvent2.argtypes = [vp, u32, u32, i32, i32, i32]
        cg.CGEventSetIntegerValueField.argtypes = [vp, u32, i64]
        cg.CGEventSourceFlagsState.restype = u64
        cg.CGEventSourceFlagsState.argtypes = [i32]
        cg.CGEventSetFlags.argtypes = [vp, u64]
        cg.CGEventPost.argtypes = [u32, vp]
        cg.CGPreflightPostEventAccess.restype = ctypes.c_bool
        cg.CGRequestPostEventAccess.restype = ctypes.c_bool
        cf.CFRelease.argtypes = [vp]
        self.cg, self.cf = cg, cf

    def allowed(self) -> bool:
        """True if this process may post events (Accessibility permission)."""
        return self.cg.CGPreflightPostEventAccess() or self.cg.CGRequestPostEventAccess()

    def post(self, pixels: int, phase: int) -> None:
        cg = self.cg
        ev = cg.CGEventCreateScrollWheelEvent2(None, self.UNIT_PIXEL, 1, pixels, 0, 0)
        if not ev:
            return
        cg.CGEventSetIntegerValueField(ev, self.FIELD_SCROLL_PHASE, phase)
        cg.CGEventSetIntegerValueField(ev, self.FIELD_MOMENTUM_PHASE, 0)
        # Carry held modifiers so cmd/ctrl/shift + scroll keep working.
        cg.CGEventSetFlags(ev, cg.CGEventSourceFlagsState(self.COMBINED_SESSION_STATE))
        cg.CGEventPost(self.HID_EVENT_TAP, ev)
        self.cf.CFRelease(ev)


class CGPoint(ctypes.Structure):
    _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]


class CGSize(ctypes.Structure):
    _fields_ = [("width", ctypes.c_double), ("height", ctypes.c_double)]


class Screen:
    """Physical density of the display under the pointer."""

    FALLBACK = 5.0  # points per mm (~127 pt/inch) when a display reports no size

    def __init__(self):
        cg = ctypes.CDLL(ctypes.util.find_library("ApplicationServices"))
        cf = ctypes.CDLL(ctypes.util.find_library("CoreFoundation"))
        vp, u32 = ctypes.c_void_p, ctypes.c_uint32
        cg.CGEventCreate.restype = vp
        cg.CGEventCreate.argtypes = [vp]
        cg.CGEventGetLocation.restype = CGPoint
        cg.CGEventGetLocation.argtypes = [vp]
        cg.CGGetDisplaysWithPoint.argtypes = [CGPoint, u32, ctypes.POINTER(u32),
                                              ctypes.POINTER(u32)]
        cg.CGMainDisplayID.restype = u32
        cg.CGDisplayScreenSize.restype = CGSize
        cg.CGDisplayScreenSize.argtypes = [u32]
        cg.CGDisplayPixelsWide.restype = ctypes.c_size_t
        cg.CGDisplayPixelsWide.argtypes = [u32]
        cf.CFRelease.argtypes = [vp]
        self.cg, self.cf = cg, cf

    def points_per_mm(self) -> float:
        """Scroll events are measured in points, so this is points (not raw pixels)."""
        cg = self.cg
        display = cg.CGMainDisplayID()
        ev = cg.CGEventCreate(None)
        if ev:
            found, n = ctypes.c_uint32(), ctypes.c_uint32()
            if cg.CGGetDisplaysWithPoint(cg.CGEventGetLocation(ev), 1, found, n) == 0 and n.value:
                display = found.value
            self.cf.CFRelease(ev)
        width_mm = cg.CGDisplayScreenSize(display).width
        if width_mm <= 0:
            return self.FALLBACK
        return cg.CGDisplayPixelsWide(display) / width_mm


class PrintPoster:
    """--dry-run stand-in: prints what would be posted."""

    NAMES = {1: "began", 2: "changed", 4: "ended"}

    def allowed(self) -> bool:
        return True

    def post(self, pixels: int, phase: int) -> None:
        print(f"  scroll {pixels:+5d} px  {self.NAMES[phase]}")


# ---------------------------------------------------------------- wheel -> pixels

class Scroller:
    """Converts wheel counts into phased pixel scroll events, through the gear."""

    def __init__(self, poster, screen, mm_per_count: float, smooth: float, sign: int):
        self.poster = poster
        self.screen, self.mm_per_count = screen, mm_per_count
        self.points_per_mm = screen.points_per_mm()
        self.smooth, self.sign = smooth, sign
        self.pending = 0.0     # pixels accepted but not yet emitted
        self.carry = 0.0       # sub-pixel remainder
        self.active = False    # inside a began..ended gesture
        self.last_input = 0.0
        self.last_tick = 0.0
        self.t0 = time.monotonic()

    @property
    def busy(self) -> bool:
        return self.active or self.pending != 0.0

    def wheel(self, counts: int, now: float) -> None:
        self.last_input = now
        if not self.busy:
            # New gesture: the pointer may have moved to a display of another density.
            self.points_per_mm = self.screen.points_per_mm()
        self.pending += self.sign * counts * self.mm_per_count * self.points_per_mm

    def tick(self, now: float) -> None:
        dt, self.last_tick = min(now - self.last_tick, 0.1), now
        idle = now - self.last_input > END_TIMEOUT
        if self.smooth > 0 and not idle:
            out = self.pending * (1 - math.exp(-dt / self.smooth))
        else:
            out = self.pending  # no smoothing, or flushing the tail before "ended"
        self.pending -= out
        self.carry += out
        pixels = int(self.carry)
        self.carry -= pixels
        if pixels:
            P = ScrollPoster
            self.poster.post(pixels, P.PHASE_CHANGED if self.active else P.PHASE_BEGAN)
            self.active = True
        if idle:
            if self.active:
                self.poster.post(0, ScrollPoster.PHASE_ENDED)
            self.active = False
            self.pending = self.carry = 0.0


# ---------------------------------------------------------------- device setup

class Wheel:
    """Owns the mouse's wheel configuration for the lifetime of a connection."""

    def __init__(self, dev: Device, force: int = 0):
        self.dev = dev
        self.force = force  # ratchet force in percent; 0 = free-spin
        self.force_sent = 0.0  # when the force was last changed
        self.hires_index = dev.get_feature(F_HIRES_WHEEL)[0]
        # Older mice (MX Master 3S) have SmartShift, with get = fn 0 and set = fn 1. Newer
        # ones (MX Master 4, MX Anywhere 3S) have SmartShift Enhanced, where fn 0 is
        # capabilities and get/set move up one.
        if dev.get_feature(F_SMARTSHIFT):
            self.smart, self.smart_get, self.smart_set = F_SMARTSHIFT, 0, 1
        elif dev.get_feature(F_SMARTSHIFT_ENH):
            self.smart, self.smart_get, self.smart_set = F_SMARTSHIFT_ENH, 1, 2
        else:
            raise SystemExit(f"{dev.name}: no SmartShift feature; can't control the ratchet")
        self.smart_index = dev.get_feature(self.smart)[0]
        # Only SmartShift Enhanced can set the ratchet force, and only if the mouse says so.
        self.tunable = self.smart == F_SMARTSHIFT_ENH and bool(dev.call(self.smart, 0)[0] & 1)
        wireless = dev.get_feature(F_WIRELESS_STATUS)
        self.wireless_index = wireless[0] if wireless else None
        caps = dev.call(F_HIRES_WHEEL, 0)
        self.multiplier, self.ratchets = caps[0], caps[2]
        self.counts_per_rotation = self.multiplier * self.ratchets
        self.diameter_mm = caps[3] or 24  # 0 = not reported; 24 is the MX Master 3S wheel
        self.circumference_mm = math.pi * self.diameter_mm
        self.saved_mode = dev.call(F_HIRES_WHEEL, 1)[0]
        self.saved_smart = bytes(dev.call(self.smart, self.smart_get)[:3])

    def configure(self) -> None:
        d = self.dev
        self.set_mode()
        d.call(F_HIRES_WHEEL, 2, bytes([(self.saved_mode & MODE_INVERT) | MODE_DIVERT | MODE_HIRES]))

    @property
    def ratchet(self) -> bool:
        return self.force > 0

    def set_mode(self) -> None:
        # The third byte is the force where the mouse can set it; 0 leaves it alone.
        self.dev.call(self.smart, self.smart_set,
                      bytes([RATCHET if self.ratchet else FREESPIN, SMARTSHIFT_OFF,
                             self.force if self.tunable else 0]))

    def set_force(self, force: int, now: float) -> None:
        """0 = free-spin; 1 to 100 = ratchet on at that force.

        Doesn't wait for the mouse's reply: waiting would mean reading reports
        until the reply turns up and throwing away any wheel movement that
        arrives first. read() ignores the reply.
        """
        self.force, self.force_sent = force, now
        self.dev.send(self.smart_index, self.smart_set,
                      bytes([RATCHET if force else FREESPIN, SMARTSHIFT_OFF,
                             force if self.tunable else 0]))

    def describe(self) -> str:
        d = self.dev
        smart, mode = d.call(self.smart, self.smart_get), d.call(F_HIRES_WHEEL, 1)[0]
        return (f"wheel={'free-spin' if smart[0] == FREESPIN else 'RATCHET'} "
                f"smartshift={'off' if smart[1] == SMARTSHIFT_OFF else f'threshold {smart[1]}'} "
                + (f"force={smart[2]}% " if self.tunable else "") +
                f"reports={'HID++ (diverted)' if mode & MODE_DIVERT else 'native HID'} "
                f"resolution={'high' if mode & MODE_HIRES else 'low'}")

    def read(self, timeout_ms: int) -> int | None:
        """Wait for one report; returns wheel counts, or None if it wasn't wheel movement."""
        dev = self.dev
        r = bytes(dev.h.read(64, timeout_ms))
        # Notifications carry software ID 0 in the low nibble.
        if len(r) >= 7 and r[0] in (0x10, 0x11) and r[1] == dev.index and r[3] & 0x0F == 0:
            feat, event = r[2], r[3] >> 4
            if feat == self.hires_index and event == 0:
                return int.from_bytes(r[5:7], "big", signed=True)
            if (feat == self.hires_index and event == 1 and bool(r[4] & 1) != self.ratchet
                    and time.monotonic() - self.force_sent > 0.5):  # not our own change
                print("wheel mode changed (mode button?); switching back to "
                      + ("ratchet" if self.ratchet else "free-spin"))
                self.configure()
            elif feat == self.wireless_index:
                print("mouse reconnected; re-applying wheel configuration")
                self.configure()
        return None

    def restore(self) -> None:
        """Hand the wheel back to the OS so it keeps working after we exit."""
        d = self.dev
        # If it was already diverted when we started (Options+, or a crashed run),
        # restoring that would leave a dead wheel: fall back to plain native reports.
        mode = self.saved_mode
        if mode & MODE_DIVERT:
            mode &= MODE_INVERT
        d.call(F_HIRES_WHEEL, 2, bytes([mode]))
        d.call(self.smart, self.smart_set, bytes([self.saved_smart[0], self.saved_smart[1],
                                                  self.saved_smart[2] if self.tunable else 0]))


def options_plus_running() -> bool:
    # Match the agent binary itself: the updater daemon lives inside the agent's
    # .app bundle, so a looser pattern matches its path too.
    return subprocess.run(["pgrep", "-q", "-f", "MacOS/logioptionsplus_agent"]).returncode == 0


def system_natural_scrolling() -> bool:
    r = subprocess.run(["defaults", "read", "-g", "com.apple.swipescrolldirection"],
                       capture_output=True, text=True)
    return r.stdout.strip() != "0"  # unset means natural (the macOS default)


def connect(match: str) -> Device | None:
    hits = [d for d in find_devices() if match.lower() in d.name.lower()]
    for d in hits[1:]:
        d.h.close()
    return hits[0] if hits else None


# ---------------------------------------------------------------- main loop

def parse_curve(text: str) -> list[tuple[float, float]]:
    """'0:60,2:20,4:5' -> [(0, 60), (2, 20), (4, 5)]: force percent from each wheel speed up."""
    try:
        points = sorted((float(a), float(b)) for a, b in
                        (item.split(":") for item in text.split(",")))
    except ValueError:
        raise argparse.ArgumentTypeError(
            "expected SPEED:FORCE pairs, for example 0:60,2:20,4:5") from None
    if any(x < 0 or not 0 <= y <= 100 for x, y in points):
        raise argparse.ArgumentTypeError("speeds can't be negative and forces go from 0 to 100")
    if any(b[0] - a[0] < 0.05 for a, b in zip(points, points[1:])):
        raise argparse.ArgumentTypeError("two points are at the same speed")
    return points


def format_curve(points) -> str:
    return ",".join(f"{x:.2f}".rstrip("0").rstrip(".") + f":{y:.0f}" for x, y in points)


def curve_force(points, speed: float) -> float:
    """Force (percent) at a wheel speed: a step function through the points.

    Each point sets the force from its own speed up to the next point's speed.
    Below the first point the force is the first point's.
    """
    force = points[0][1]
    for start, level in points:
        if speed < start:
            break
        force = level
    return force


class Settings:
    """What can change while running. The UI writes, the controller reads."""

    def __init__(self, curve, cooloff: float = 0.2, settle: bool = True):
        self.curve = list(curve)    # [(rotations/s, force %)], sorted; replaced whole, never edited
        self.cooloff = cooloff      # seconds after a force command before one the other way
        self.settle = settle        # absorb the wheel rocking into a notch when it stops
        self.peaks: list[float] = []  # peak speed of every movement since starting
        self.stats = Stats(1)       # written by the controller for the UI to show
        self.force = 0              # force now applied, likewise

    def limit(self, force: float) -> int:
        """A force from the curve as the mouse can take it; 0 = free-spin."""
        return max(0, min(100, round(force)))


def speed_between(samples, t0: float, t1: float) -> float:
    """Mean signed wheel speed (counts/s) over roughly (t0, t1].

    samples: (time, counts) pairs, oldest first.

    The radio delivers reports in packets: often two or three reports land at the
    same instant, then nothing for 15-30 ms. A fixed window catches a varying
    number of packets, so its count jumps about even when the wheel is steady.
    So reports are first merged into packets, and the window's edges are snapped
    to packet times: the speed is the counts delivered after the packet at the
    start edge, up to the packet at the end edge, divided by the time between
    those two packets. Each packet's counts cover exactly the time since the
    previous packet, so this is exact however the reports were bunched.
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


class Stats:
    """Figures about the wheel's movement, for the window. Speeds in rotations/s."""

    def __init__(self, counts_per_rotation: int, peaks: list | None = None):
        self.counts_per_rotation = counts_per_rotation
        # Fastest speed of every finished movement so far. The list is the caller's,
        # so it outlives this object (a new one is made each time the mouse reconnects).
        self.peaks = peaks if peaks is not None else []
        self.peak_logged = True  # whether the movement on show has been added to it
        self.recent: deque[tuple[float, int]] = deque()  # (time, counts) of the last half second
        self.speed = 0.0      # now
        # The movement on show: its fastest speed, distance and duration.
        self.peak = self.rotations = self.seconds = 0.0
        # The movement under way. It goes on show only once it is long enough: a
        # resting wheel now and then reports a count or two (settling, a nudge of
        # the mouse), and that shouldn't wipe the figures of the last real movement.
        self.now_peak = self.now_rotations = 0.0
        self.began = self.last = 0.0
        # Force changes, as (speed then, force before, force wanted, sent?): sent is False
        # for one the cooloff held back. Those of the movement under way, and those of
        # the movement on show.
        self.now_changes: list[tuple[float, int, int, bool]] = []
        self.changes = self.now_changes
        self.now_id = self.shown_id = 0  # which movement each of those is

    def force_changed(self, before: int, after: int, sent: bool = True) -> None:
        self.now_changes.append((self.speed, before, after, sent))

    def update(self, counts: int | None, now: float) -> None:
        if counts:
            if now - self.last > MOVEMENT_GAP:  # a new movement
                self.began, self.now_peak, self.now_rotations = now, 0.0, 0.0
                self.now_changes, self.now_id = [], self.now_id + 1
            self.last = now
            self.now_rotations += abs(counts) / self.counts_per_rotation
            self.recent.append((now, counts))
        while self.recent and self.recent[0][0] <= now - 0.5:
            self.recent.popleft()
        self.speed = (abs(speed_between(self.recent, now - SPEED_WINDOW, now))
                      / self.counts_per_rotation)
        if now - self.last <= MOVEMENT_GAP:
            self.now_peak = max(self.now_peak, self.speed)
            if self.now_rotations >= MOVEMENT_MIN:
                self.peak, self.rotations = self.now_peak, self.now_rotations
                self.seconds = self.last - self.began
                self.changes, self.shown_id = self.now_changes, self.now_id
                self.peak_logged = False
        elif not self.peak_logged:  # the movement on show has just ended
            self.peaks.append(self.peak)
            self.peak_logged = True


class Settle:
    """Swallows the wheel rocking into a notch when it stops.

    A ratcheted wheel doesn't stop where it's left: the magnet pulls it into the
    nearest notch, often backwards, and it can rock once or twice on the way. That
    is real movement, and passed on it makes the page twitch back and forth.

    This works like slack in a gear train: after the wheel reverses, movement is
    absorbed until it has gone `slack` counts the new way, and movement back in
    the original direction first takes up whatever slack was used. Rocking within
    half a notch therefore moves nothing, while a real reversal loses only that
    half notch once.
    """

    def __init__(self, slack: int):
        self.slack = slack  # counts of reversal that are absorbed
        self.heading = 0    # direction the wheel was last really going
        self.back = 0       # counts the wheel now sits behind its furthest point

    def feed(self, counts: int) -> int:
        direction = 1 if counts > 0 else -1
        if self.heading == 0:
            self.heading = direction
        if direction == self.heading:
            taken = min(self.back, abs(counts))
            self.back -= taken
            return direction * (abs(counts) - taken)
        self.back += abs(counts)
        if self.back <= self.slack:
            return 0
        moved = self.back - self.slack  # a real reversal: pass on what's beyond the slack
        self.heading, self.back = direction, 0
        return direction * moved


def pump(wheel: Wheel, scroller: Scroller, verbose: bool, settings: Settings,
         stop: threading.Event) -> None:
    """Read wheel notifications and emit scroll events until stopped or the device goes away."""
    settle = Settle(wheel.multiplier // 2)  # half a notch
    stats = settings.stats = Stats(wheel.counts_per_rotation, settings.peaks)
    heading = 0  # direction of the last force command: +1 raised, -1 lowered, 0 none yet
    held = None  # the force the cooloff is holding back right now, if any
    while not stop.is_set():
        counts = raw = wheel.read(4 if scroller.busy else 100)
        now = time.monotonic()
        stats.update(raw, now)
        # The ratchet force follows the wheel's speed along the curve.
        # A change in the same direction as the last one goes out at once, so the
        # force can climb or fall through several steps quickly. A change the other
        # way has to wait until the cooloff since the last command is over, so a speed
        # reading wobbling around a step can't flip the force back and forth; then,
        # if the force still isn't what the curve says for the speed the wheel has
        # by then, the command goes out.
        want = settings.limit(curve_force(settings.curve, stats.speed))
        direction = (want > wheel.force) - (want < wheel.force)
        reversal = direction and heading and direction != heading
        if not direction:
            held = None
        elif now - wheel.force_sent >= (settings.cooloff if reversal
                                        else COOLOFF_RANGE[0] / 1000):
            stats.force_changed(wheel.force, want)
            wheel.set_force(want, now)
            heading, held = direction, None
        elif reversal and want != held:
            held = want  # note each change the cooloff holds back, once
            stats.force_changed(wheel.force, want, sent=False)
        settings.force = wheel.force
        if not settings.settle:
            settle.heading = settle.back = 0  # switched off: start afresh when it's back on
        elif raw and wheel.force > 0:  # ratcheted: the wheel settles into a notch when it stops
            counts = settle.feed(raw)
        if raw and verbose:
            print(f"    {now - scroller.t0:9.3f}  wheel {raw:+4d}"
                  + ("" if counts == raw else f"  (passed on {counts:+d})"))
        if counts:
            if not scroller.busy:
                scroller.last_tick = now
            scroller.wheel(counts, now)
        if scroller.busy and now - scroller.last_tick >= TICK:
            scroller.tick(now)


def release(wheel: Wheel | None) -> None:
    """Restore the mouse's own wheel settings and close it."""
    if wheel is None:
        return
    try:
        wheel.restore()
        print(f"\n# restored: {wheel.describe()}")
    except (OSError, ValueError, HidppTimeout, HidppError) as e:
        print(f"\nwarning: could not restore the wheel ({e}). Power-cycle the mouse "
              f"if the wheel is unresponsive.", file=sys.stderr)
    wheel.dev.h.close()


def warn_options_plus() -> None:
    if options_plus_running():
        print("warning: Logi Options+ is running. It also receives the diverted wheel reports "
              "and posts its own scroll events (double scrolling), and may reset the wheel "
              "mode. Quit it while this runs.", file=sys.stderr)


def on_term(signum, frame):
    raise KeyboardInterrupt


def cmd_scroll(args) -> None:
    if args.ratio <= 0:
        sys.exit("--ratio must be above zero.")
    if not COOLOFF_RANGE[0] <= args.cooloff <= COOLOFF_RANGE[1]:
        sys.exit(f"--cooloff must be between {COOLOFF_RANGE[0]} and {COOLOFF_RANGE[1]}.")
    poster = PrintPoster() if args.dry_run else ScrollPoster()
    if not poster.allowed():
        sys.exit("Not allowed to post input events. Grant your terminal app Accessibility in "
                 "System Settings > Privacy & Security, restart it, and retry.")
    warn_options_plus()
    settings = Settings(args.curve, args.cooloff / 1000, not args.no_settle)
    stop = threading.Event()
    if args.ui:
        run_with_ui(args, poster, settings, stop)
    else:
        signal.signal(signal.SIGTERM, on_term)
        control(args, poster, settings, stop)


def control(args, poster, settings: Settings, stop: threading.Event) -> None:
    """Run the controller until stop is set; restores the wheel on the way out."""
    screen = Screen()
    natural = system_natural_scrolling() != args.invert
    sign = -1 if natural else 1

    wheel = None
    try:
        while not stop.is_set():
            dev = connect(args.device)
            if dev is None:
                if wheel is None:
                    print("waiting for the mouse (move it to wake it)...")
                wheel = None
                stop.wait(1.0)
                continue
            try:
                wheel = Wheel(dev, settings.limit(settings.curve[0][1]))
                wheel.configure()
                print(f"# {dev.name}: {wheel.describe()}")
                print(f"# {wheel.multiplier} counts/notch x {wheel.ratchets} notches = "
                      f"{wheel.counts_per_rotation} counts/rotation; "
                      f"direction={'natural' if natural else 'traditional'}; ctrl-c to stop")
                travel = wheel.circumference_mm * args.ratio
                density = screen.points_per_mm()
                print(f"# wheel {wheel.diameter_mm} mm across, {wheel.circumference_mm:.1f} mm "
                      f"around; ratio {args.ratio:g} -> one rotation scrolls "
                      f"{travel:.1f} mm ({travel * density:.0f} points on this display, "
                      f"{density:.2f} points/mm)")
                scroller = Scroller(poster, screen, travel / wheel.counts_per_rotation,
                                    args.smooth / 1000, sign)
                pump(wheel, scroller, args.verbose, settings, stop)
            except (OSError, ValueError, HidppTimeout, HidppError) as e:
                print(f"lost the mouse ({e}); reconnecting...")
                try:
                    dev.h.close()
                except (OSError, ValueError):
                    pass
                stop.wait(1.0)
    except KeyboardInterrupt:
        pass
    finally:
        release(wheel)


# ---------------------------------------------------------------- ui

class Panel:
    """A small always-on-top window: the force steps as an editable graph, plus stats."""

    W, H = 380, 210                 # canvas size
    L, R, T, B = 40, 12, 12, 26     # margins around the plot
    GRAB = 10                       # how near a click must be to a point to grab it (pixels)

    def __init__(self, settings: Settings, stop: threading.Event):
        import tkinter as tk
        from tkinter import ttk

        self.settings, self.stop = settings, stop
        self.points = [list(p) for p in settings.curve]
        self.cursor = ""   # cursor now shown over the graph
        self.held = None   # what is being dragged: ("point" | "level" | "edge", point index)
        self.trail = []    # (speed, force) the wheel has been through in this movement
        self.shown_id = 0  # the movement the trail belongs to
        root = self.root = tk.Tk()
        root.title("logi scroll")
        root.attributes("-topmost", True)
        root.resizable(False, False)
        root.protocol("WM_DELETE_WINDOW", stop.set)
        frame = ttk.Frame(root, padding=12)
        frame.grid()
        c = self.canvas = tk.Canvas(frame, width=self.W, height=self.H, background="white",
                                    highlightthickness=1, highlightbackground="#bbb")
        c.grid(row=0, column=0, sticky="w")
        c.bind("<Button-1>", self.press)
        c.bind("<B1-Motion>", self.drag)
        c.bind("<ButtonRelease-1>", self.let_go)
        c.bind("<Motion>", self.hover)
        for remove in ("<Button-2>", "<Button-3>", "<Control-Button-1>"):
            c.bind(remove, self.remove)
        self.hint = tk.StringVar(value="drag points or lines; click to add a point; right-click to remove")
        self.legend(ttk, frame)
        ttk.Label(frame, textvariable=self.hint, foreground="gray").grid(
            row=1, column=0, sticky="w")
        row = ttk.Frame(frame)
        row.grid(row=2, column=0, sticky="w", pady=(8, 0))
        self.cooloff = tk.DoubleVar(value=settings.cooloff * 1000)
        self.cooloff_text = tk.StringVar()
        ttk.Label(row, text="Cooloff").pack(side="left")
        ttk.Scale(row, variable=self.cooloff, from_=COOLOFF_RANGE[0], to=COOLOFF_RANGE[1],
                  length=210, command=lambda _: self.changed()).pack(side="left", padx=10)
        ttk.Label(row, textvariable=self.cooloff_text, width=8).pack(side="left")
        self.settle = tk.BooleanVar(value=settings.settle)
        ttk.Checkbutton(frame, text="Absorb the wheel settling into a notch",
                        variable=self.settle, command=self.changed).grid(
            row=3, column=0, sticky="w", pady=(8, 0))
        self.on_top = tk.BooleanVar(value=True)
        ttk.Checkbutton(frame, text="Keep this window on top",
                        variable=self.on_top, command=self.changed).grid(
            row=4, column=0, sticky="w")
        self.stats = tk.StringVar()
        ttk.Label(frame, textvariable=self.stats, foreground="gray", justify="left",
                  font="TkFixedFont").grid(row=5, column=0, sticky="w", pady=(10, 0))
        self.changed()
        self.poll()

    def legend(self, ttk, frame) -> None:
        import tkinter as tk
        row = ttk.Frame(frame)
        row.grid(row=6, column=0, sticky="w", pady=(6, 0))
        for mark, color, text in (("\u25b2", UP_COLOR, "up"), ("\u25bc", DOWN_COLOR, "down"),
                                  ("\u25b3", HELD_UP_COLOR, ""),
                                  ("\u25bd", HELD_DOWN_COLOR, "held back"),
                                  ("\u25cf", "#f0a030", "snapshots"),
                                  ("\u25c6", PEAK_COLOR, "peaks")):
            tk.Label(row, text=mark, foreground=color).pack(side="left")
            if text:
                ttk.Label(row, text=text, foreground="gray").pack(side="left", padx=(0, 8))

    # -------------------------------------------------------- graph geometry

    def x(self, speed: float) -> float:
        return self.L + (self.W - self.L - self.R) * min(speed, GRAPH_SPEED) / GRAPH_SPEED

    def y(self, force: float) -> float:
        return self.H - self.B - (self.H - self.T - self.B) * force / 100

    def at(self, event) -> tuple[float, float]:
        """(speed, force) under the pointer, kept inside the graph."""
        speed = (event.x - self.L) / (self.W - self.L - self.R) * GRAPH_SPEED
        force = (self.H - self.B - event.y) / (self.H - self.T - self.B) * 100
        return min(max(speed, 0.0), GRAPH_SPEED), min(max(force, 0.0), 100.0)

    def nearest(self, event):
        """Index of the point under the pointer, or None."""
        best = min(range(len(self.points)), key=lambda i: math.hypot(
            self.x(self.points[i][0]) - event.x, self.y(self.points[i][1]) - event.y))
        px, py = self.points[best]
        near = math.hypot(self.x(px) - event.x, self.y(py) - event.y) <= self.GRAB
        return best if near else None

    def grabbed(self, event):
        """What is under the pointer: a point, a line, or None.

        ("point", i)  point i: moves freely
        ("edge", i)   the vertical line at point i's speed: moves left and right only
        ("level", i)  the horizontal line at point i's force: moves up and down only
        """
        i = self.nearest(event)
        if i is not None:
            return "point", i
        points, reach = self.points, self.GRAB / 2
        for i in range(1, len(points)):
            ends = sorted((self.y(points[i - 1][1]), self.y(points[i][1])))
            if (abs(event.x - self.x(points[i][0])) <= reach
                    and ends[0] - reach <= event.y <= ends[1] + reach):
                return "edge", i
        for i, (speed, force) in enumerate(points):
            left = self.x(0) if i == 0 else self.x(speed)  # the first level runs back to zero
            right = self.x(points[i + 1][0]) if i + 1 < len(points) else self.x(GRAPH_SPEED)
            if left <= event.x <= right and abs(event.y - self.y(force)) <= reach:
                return "level", i
        return None

    # -------------------------------------------------------- editing

    def hover(self, event) -> None:
        kind = (self.held or self.grabbed(event) or ("", 0))[0]
        # macOS has its own resize cursors; elsewhere Tk's scrollbar arrows do the job.
        mac = sys.platform == "darwin"
        cursor = {"point": "pointinghand" if mac else "hand2",
                  "edge": "resizeleftright" if mac else "sb_h_double_arrow",
                  "level": "resizeupdown" if mac else "sb_v_double_arrow"}.get(kind, "")
        if cursor != self.cursor:
            self.cursor = cursor
            self.canvas.configure(cursor=cursor)

    def let_go(self, event) -> None:
        self.held = None
        self.hover(event)

    def press(self, event) -> None:
        self.held = self.grabbed(event)
        if self.held is None:  # empty space: a new point there
            speed, force = self.at(event)
            if any(abs(speed - p[0]) < 0.1 for p in self.points):
                return  # directly above or below a point: there can be one force per speed
            self.points.append([speed, force])
            self.points.sort()
            self.held = "point", self.points.index([speed, force])
        self.drag(event)

    def drag(self, event) -> None:
        if self.held is None:
            return
        (kind, i), (speed, force) = self.held, self.at(event)
        if kind == "level":
            speed = self.points[i][0]  # a horizontal line only moves up and down
        elif kind == "edge":
            force = self.points[i][1]  # a vertical line only moves left and right
        # A point can't pass its neighbours.
        low = self.points[i - 1][0] + 0.1 if i > 0 else 0.0
        high = self.points[i + 1][0] - 0.1 if i < len(self.points) - 1 else GRAPH_SPEED
        self.points[i] = [round(min(max(speed, low), high), 2), float(round(force))]
        self.hint.set(f"{self.points[i][0]:.1f} rot/s  \u2192  {self.points[i][1]:.0f}%")
        self.changed()

    def remove(self, event) -> None:
        i = self.nearest(event)
        if i is not None and len(self.points) > 1:
            del self.points[i]
            self.changed()

    def changed(self) -> None:
        s = self.settings
        s.curve = [tuple(p) for p in self.points]
        s.settle = self.settle.get()
        s.cooloff = round(self.cooloff.get(), -1) / 1000  # steps of 10 ms
        self.cooloff_text.set(f"{s.cooloff * 1000:.0f} ms")
        self.root.attributes("-topmost", self.on_top.get())
        self.draw()

    # -------------------------------------------------------- drawing

    def draw(self) -> None:
        c = self.canvas
        c.delete("all")
        for force in (0, 25, 50, 75, 100):
            c.create_line(self.L, self.y(force), self.W - self.R, self.y(force), fill="#eee")
            c.create_text(self.L - 6, self.y(force), text=f"{force}%", anchor="e", fill="#888",
                          font=("TkDefaultFont", 9))
        for speed in range(0, int(GRAPH_SPEED) + 1, 2):
            c.create_line(self.x(speed), self.T, self.x(speed), self.H - self.B, fill="#eee")
            last = speed == int(GRAPH_SPEED)
            c.create_text(self.x(speed) + (8 if last else 0), self.H - self.B + 10,
                          text=f"{speed} rot/s" if last else str(speed),
                          anchor="e" if last else "center", fill="#888",
                          font=("TkDefaultFont", 9))
        # Steps: level from each point to the next one's speed, then straight up or down.
        points = self.settings.curve
        line = [self.x(0), self.y(points[0][1])]
        for (speed, force), after in zip(points, points[1:] + [(GRAPH_SPEED, None)]):
            line += [self.x(speed), self.y(force), self.x(after[0]), self.y(force)]
        c.create_line(*line, fill="#2a6fdb", width=2)
        # Peak speed of every movement since starting: a tick on the speed axis each, so
        # they pile up where flicks usually land. The movement on show gets a diamond.
        base = self.H - self.B
        for peak in list(self.settings.peaks):
            c.create_line(self.x(peak), base, self.x(peak), base - 9, fill=PEAK_COLOR)
        latest = self.settings.stats.peak
        if latest > 0:
            px = self.x(latest)
            c.create_polygon(px, base - 16, px + 5, base - 10, px, base - 4, px - 5, base - 10,
                             fill=PEAK_COLOR, outline="white")
        # The trail: snapshots of (speed, force in effect) through the movement on show.
        for speed, force in self.trail:
            c.create_oval(self.x(speed) - 2, self.y(force) - 2, self.x(speed) + 2,
                          self.y(force) + 2, fill="#f0a030", outline="")
        for speed, force in self.points:
            c.create_oval(self.x(speed) - 5, self.y(force) - 5, self.x(speed) + 5,
                          self.y(force) + 5, fill="white", outline="#2a6fdb", width=2)
        # Every force command sent in that movement: an arrow from the force before to
        # the force asked for, at the speed the wheel had then.
        # Ones the cooloff held back are dashed and pale, and drawn underneath.
        changes = list(self.settings.stats.changes)
        for speed, before, after, sent in sorted(changes, key=lambda change: change[3]):
            color = ((UP_COLOR if sent else HELD_UP_COLOR) if after > before
                     else (DOWN_COLOR if sent else HELD_DOWN_COLOR))
            c.create_line(self.x(speed), self.y(before), self.x(speed), self.y(after),
                          fill=color, width=2, arrow="last", arrowshape=(9, 11, 5),
                          dash=() if sent else (4, 3))
        st, force = self.settings.stats, self.settings.force
        c.create_oval(self.x(st.speed) - 4, self.y(force) - 4, self.x(st.speed) + 4,
                      self.y(force) + 4, fill="#e8502a", outline="", tags="live")

    def poll(self) -> None:
        # Also gives Python a chance to run signal handlers while Tk owns the main thread.
        if self.stop.is_set():
            self.root.destroy()
            return
        st, force = self.settings.stats, self.settings.force
        # The trail is where the wheel has been in this movement: speed against force.
        if st.shown_id != self.shown_id:  # a new movement is on show
            self.shown_id, self.trail = st.shown_id, []
        if st.speed > 0:
            self.trail.append((st.speed, force))
        self.draw()
        changes = [change for change in st.changes if change[3]]
        held = len(st.changes) - len(changes)
        ups = sum(1 for _, before, after, _ in changes if after > before)
        self.stats.set(f"wheel speed    {st.speed:5.1f} rot/s   force {force:3d}%\n"
                       f"last movement  {st.peak:5.1f} rot/s peak\n"
                       f"               {st.rotations:5.2f} rotations in {st.seconds:.1f} s\n"
                       f"               {len(changes)} force changes "
                       f"({ups} up, {len(changes) - ups} down)\n"
                       f"               {held} held back by the cooloff")
        self.root.after(33, self.poll)

    def run(self) -> None:
        self.root.mainloop()


def run_with_ui(args, poster, settings: Settings, stop: threading.Event) -> None:
    def work() -> None:
        try:
            control(args, poster, settings, stop)
        except SystemExit as e:
            print(e, file=sys.stderr)
        finally:
            stop.set()  # the controller is gone: close the window too

    panel = Panel(settings, stop)
    # After the window exists: creating it replaces the process's signal handlers.
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, lambda signum, frame: stop.set())
    worker = threading.Thread(target=work)
    worker.start()
    try:
        panel.run()
    finally:
        stop.set()
        worker.join()
    print(f"# last settings: --curve {format_curve(settings.curve)}"
          + f" --cooloff {settings.cooloff * 1000:g}"
          + ("" if settings.settle else " --no-settle"))


def add_parser(sub) -> None:
    s = sub.add_parser("scroll", help="run the wheel -> trackpad-style scroll controller",
                       description=__doc__,
                       formatter_class=argparse.RawDescriptionHelpFormatter)

    g = s.add_argument_group("scrolling feel")
    g.add_argument("--ratio", type=float, default=1.0,
                   help="gear ratio: mm scrolled on screen per mm of travel at the wheel's "
                        "rim; 1 = a full rotation scrolls one wheel circumference "
                        "(default %(default)s)")
    g.add_argument("--curve", type=parse_curve, default="0:20", metavar="SPEED:FORCE,...",
                   help="ratchet force by wheel speed, in steps: pairs of rotations per "
                        "second and force percent, each force applying from its speed up "
                        "to the next pair's. 0:60,2:20,4:5 is 60%% below 2 rot/s, 20%% from "
                        "2 to 4, and 5%% above. 0%% is free-spin. One pair is a constant "
                        "force "
                        "(default %(default)s)")
    g.add_argument("--cooloff", type=float, default=200.0, metavar="MS",
                   help="after the force is raised it can't be lowered for this many ms, "
                        "and after it is lowered it can't be raised, so a speed reading "
                        "wobbling around a step can't flip the force back and forth. "
                        "Changes in the same direction aren't delayed. When the wait is "
                        "over, the force is brought into line with the wheel's speed by "
                        f"then ({COOLOFF_RANGE[0]} to {COOLOFF_RANGE[1]}, default "
                        "%(default)s)")
    g.add_argument("--invert", action="store_true",
                   help="scroll opposite to the system's natural-scrolling setting")
    g.add_argument("--ui", action="store_true",
                   help="show a small always-on-top window with the curve as an editable "
                        "graph, checkboxes for the other settings, and live wheel statistics")

    g = s.add_argument_group("system tuning and debugging")
    g.add_argument("--no-settle", action="store_true",
                   help="a stopping ratcheted wheel rocks into a notch, and that "
                        "rocking is normally absorbed so the page doesn't twitch; this "
                        "passes it through")
    g.add_argument("--smooth", type=float, default=12.0,
                   help="output smoothing time constant in ms; 0 = off (default %(default)s)")
    g.add_argument("--dry-run", action="store_true",
                   help="print the scroll events instead of posting them")
    g.add_argument("--verbose", action="store_true",
                   help="print each raw wheel report")

    s.set_defaults(func=None, run=cmd_scroll)
