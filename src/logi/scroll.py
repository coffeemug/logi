"""Turn the MX Master 3S wheel into a trackpad-style scroller.

1. Puts the wheel in free-spin, disables SmartShift auto-switching, and diverts
   hi-res wheel reports to HID++ (so the OS never sees native wheel events).
2. Reads the raw HID++ wheel notifications.
3. Posts pixel-precise, phased ("continuous") scroll events, like a trackpad.

A free-spinning wheel keeps turning long after a flick. Once calibrated
(--calibrate), the controller recognizes the moment you let go and replaces
the wheel's long spin with a glide (momentum events): the page carries on at
the speed it had, slowed by simulated friction and drag until it stops. The
wheel is ignored until you touch it again.
"""

from __future__ import annotations

import argparse
import json
import ctypes
import ctypes.util
import math
import signal
import subprocess
import sys
import time
from collections import deque

from . import calibrate
from .calibrate import WINDOW, speed_between, steady_speed
from . import (F_SMARTSHIFT, Device, HidppError, HidppTimeout, find_devices, hexs)

F_HIRES_WHEEL = 0x2121
F_WIRELESS_STATUS = 0x1D4B

# 0x2121 wheel mode bits
MODE_DIVERT, MODE_HIRES, MODE_INVERT = 0x01, 0x02, 0x04
# 0x2110 wheel modes
FREESPIN, RATCHET = 1, 2
SMARTSHIFT_OFF = 0xFF  # auto-disengage threshold meaning "never switch"

TICK = 1 / 120          # emit cadence while scrolling (seconds)
END_TIMEOUT = 0.10      # no wheel input for this long -> gesture ended

# Flick handling (speeds in counts/s)
DIRECT, GLIDE, MUTED = "direct", "glide", "muted"
MARGIN = 40             # absolute slack on every speed comparison
WATCH = 0.1             # window for measuring the speed of a coasting wheel
PUSH_TOL = 0.2          # a coasting wheel this much above its reference was pushed
BRAKE_TOL = 0.4         # ...and this much below it is being braked by a finger
REF_TAU = 0.1           # how quickly the coasting reference follows the measured speed
BRAKE_MIN = 150         # below this expected speed, braking can't be told from stopping
WHEEL_STOPPED = 0.15    # no reports for this long while coasting = wheel has stopped
WAKE_COUNTS = 3         # counts needed to treat motion of a stopped/coasting wheel as input
GLIDE_STOP = 20         # points/s at which the glide ends
BRAKE_MAX = 1.5         # never hold the brake longer than this


# ---------------------------------------------------------------- event output

class ScrollPoster:
    """Posts trackpad-like scroll events through CoreGraphics."""

    UNIT_PIXEL = 0
    HID_EVENT_TAP = 0
    COMBINED_SESSION_STATE = 0
    FIELD_SCROLL_PHASE = 99
    FIELD_MOMENTUM_PHASE = 123
    PHASE_BEGAN, PHASE_CHANGED, PHASE_ENDED = 1, 2, 4
    MOMENTUM_BEGIN, MOMENTUM_CONTINUE, MOMENTUM_END = 1, 2, 3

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

    def post(self, pixels: int, phase: int, momentum: int = 0) -> None:
        cg = self.cg
        ev = cg.CGEventCreateScrollWheelEvent2(None, self.UNIT_PIXEL, 1, pixels, 0, 0)
        if not ev:
            return
        cg.CGEventSetIntegerValueField(ev, self.FIELD_SCROLL_PHASE, phase)
        cg.CGEventSetIntegerValueField(ev, self.FIELD_MOMENTUM_PHASE, momentum)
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
    MOMENTUM = {1: "glide begin", 2: "glide", 3: "glide end"}

    def allowed(self) -> bool:
        return True

    def post(self, pixels: int, phase: int, momentum: int = 0) -> None:
        print(f"  scroll {pixels:+5d} px  {self.MOMENTUM[momentum] if momentum else self.NAMES[phase]}")


# ---------------------------------------------------------------- glide physics

def glide_step(speed: float, dt: float, friction: float, drag: float) -> tuple[float, float]:
    """Advance a gliding page by dt seconds. Returns (new speed, distance moved).

    The page is a sliding mass: deceleration = friction + drag * speed.
    Friction (constant) brings it to a definite stop and makes light flicks
    short; drag (proportional to speed) takes the excess off hard flicks.
    Solved exactly, so the result doesn't depend on how often it is called.
    Speed and friction share any one length unit; speed is not negative.
    """
    if drag <= 0:
        if friction * dt >= speed:
            return 0.0, (speed * speed / (2 * friction) if friction > 0 else speed * dt)
        return speed - friction * dt, speed * dt - friction * dt * dt / 2
    floor = friction / drag  # the speed at which friction and drag are equal
    if friction > 0:
        stop = math.log((speed + floor) / floor) / drag
        dt = min(dt, stop)
    decay = math.exp(-drag * dt)
    moved = (speed + floor) * (1 - decay) / drag - floor * dt
    return max(0.0, (speed + floor) * decay - floor), moved


def glide_forecast(speed: float, friction: float, drag: float) -> tuple[float, float]:
    """(distance, duration) of a whole glide from the given speed, to its end."""
    end = GLIDE_STOP / 5.0  # the cutoff, in mm/s on a typical display
    if speed <= end:
        return 0.0, 0.0
    if drag <= 0:
        return (speed * speed - end * end) / (2 * friction), (speed - end) / friction
    floor = friction / drag
    duration = math.log((speed + floor) / (end + floor)) / drag
    return (speed - end) / drag - floor * duration, duration


# ---------------------------------------------------------------- wheel -> pixels

class Scroller:
    """Converts wheel counts into phased pixel scroll events.

    Modes:
      direct  wheel counts scroll the screen (a finger is driving the wheel)
      glide   a flick was released: a decaying software glide scrolls the screen,
              the coasting wheel is only watched for new input
      muted   the glide is over (or was braked) but the wheel is still spinning
    """

    def __init__(self, poster, screen, mm_per_count: float,
                 smooth: float, sign: int, verbose: bool = False,
                 cal: dict | None = None, friction: float = 600.0, drag: float = 1.5,
                 brake=None, brake_buffer: float = 0.35, balance: dict | None = None):
        self.poster, self.verbose = poster, verbose
        self.screen, self.mm_per_count = screen, mm_per_count
        self.points_per_mm = screen.points_per_mm()
        self.smooth, self.sign = smooth, sign
        self.cal = cal
        self.friction = friction       # mm/s^2: constant deceleration of the glide
        self.drag = drag               # 1/s: extra deceleration per unit of speed
        self.pending = 0.0     # pixels accepted but not yet emitted
        self.carry = 0.0       # sub-pixel remainder
        self.active = False    # inside a began..ended gesture
        self.last_input = 0.0
        self.last_tick = 0.0
        self.mode = DIRECT
        self.samples: deque[tuple[float, int]] = deque()
        self.gesture_start = 0.0
        self.dir = 1               # raw count sign of the released flick
        self.v_exp = 0.0           # reference speed of the coasting wheel (follows it)
        self.wheel_stopped = False
        self.glide_v = 0.0         # points/s, signed
        self.glide_begun = False
        self.brake = brake         # callable(bool): engage/release the ratchet as a brake
        self.braking = False
        self.brake_since = 0.0
        self.brake_buffer = brake_buffer
        self.balance = balance or {}   # {direction: (speed gain, threshold to judge by)}
        self.record = None             # callable(dict): --record sink for decisions
        self.watch_from = 0.0          # coasting speed is never measured before this
        self.unjudged = False          # wheel reports have arrived since the last judge()
        self.last_judged = 0.0
        self.ignore_until = 0.0    # wheel input is dropped before this time
        self.braked_counts = 0     # counts discarded while the brake was on
        self.t0 = time.monotonic()

    @property
    def busy(self) -> bool:
        return self.active or self.pending != 0.0 or self.mode != DIRECT

    def log(self, msg: str) -> None:
        if self.record:
            self.record({"t": time.monotonic(), "log": msg})
        if self.verbose:
            print(f"--- {time.monotonic() - self.t0:9.3f}  {msg}")

    # ------------------------------------------------------------ wheel input

    def wheel(self, counts: int, now: float) -> None:
        if self.braking or now < self.ignore_until:
            # From brake-on until a little after brake-off, whatever the wheel
            # reports is the brake's doing, not a finger's: drop it.
            self.braked_counts += counts
            self.last_input = now
            return
        self.samples.append((now, counts))
        while self.samples[0][0] < now - 0.5:
            self.samples.popleft()
        self.last_input = now
        self.unjudged = True
        if self.mode != DIRECT:
            return  # gliding or muted: the wheel is only watched (see judge)
        if not self.active and self.pending == 0.0:
            # New gesture: the pointer may have moved to a display of another density.
            self.points_per_mm = self.screen.points_per_mm()
            self.gesture_start = now
        # A finger on the wheel is a plain gear: exactly the ratio, at any speed.
        self.pending += self.sign * counts * self.mm_per_count * self.points_per_mm

    def judge(self, now: float) -> None:
        """Decide what the wheel is doing. Called once a radio packet is complete.

        Reports arrive in bunches; judging on the first report of a bunch would
        see only part of the packet's movement and misread the speed.
        """
        if not self.unjudged or not self.cal:
            return
        self.unjudged = False
        if self.mode == DIRECT:
            self.check_release(now)
        elif self.is_new_input(now):
            self.to_direct(now)
        self.last_judged = now

    def check_release(self, now: float) -> None:
        """A flick has been released once the wheel is fast and merely coasting."""
        if now - self.gesture_start < 2 * WINDOW:
            return
        v1 = speed_between(self.samples, now - 2 * WINDOW, now - WINDOW)
        v2 = speed_between(self.samples, now - WINDOW, now)
        if v1 * v2 <= 0:
            return
        c = self.cal[1 if v2 > 0 else -1]
        a1, a2 = abs(v1), abs(v2)
        if a2 < c.threshold:
            return
        coasting = a1 - c.decel(a1) * WINDOW
        if abs(a2 - coasting) <= c.tol * a1 + MARGIN:
            self.start_glide(v2, now)

    def is_new_input(self, now: float) -> bool:
        """While gliding/muted: is a finger moving the wheel, or is it just coasting?"""
        if self.wheel_stopped:
            if abs(sum(n for t, n in self.samples if t > now - 0.1)) < WAKE_COUNTS:
                return False
            self.log("stopped wheel moved")
            return True
        if -self.dir * sum(n for t, n in self.samples if t > now - WINDOW) >= WAKE_COUNTS:
            self.log("wheel reversed")
            return True
        # No window reaches back before the release, where the wheel was still
        # being pushed up to speed.
        if now - self.watch_from < WATCH:
            return False
        v = self.dir * steady_speed(self.samples, now - WATCH, now)
        # A free wheel only ever slows down. The reference follows the measured
        # speed, so only a finger can put the wheel clearly above it.
        if v > self.v_exp * (1 + PUSH_TOL) + MARGIN:
            self.log(f"wheel pushed ({self.v_exp:.0f} -> {v:.0f} counts/s)")
            return True
        if self.v_exp > BRAKE_MIN and v < self.v_exp * (1 - BRAKE_TOL) - MARGIN:
            if self.mode == GLIDE:
                self.log(f"braked ({self.v_exp:.0f} -> {v:.0f} counts/s)")
            self.end_glide()
            self.v_exp = max(v, 0.0)
        else:
            # Follow the wheel down promptly, but barely up: if the reference rose
            # with the wheel, a push would drag it along and never stand out.
            tau = REF_TAU if v < self.v_exp else 10 * REF_TAU
            dt = min(now - self.last_judged, 0.1)
            self.v_exp += (v - self.v_exp) * (1 - math.exp(-dt / tau))
        return False

    # ------------------------------------------------------------ mode changes

    def start_glide(self, v: float, now: float) -> None:
        if self.active:
            self.poster.post(0, ScrollPoster.PHASE_ENDED)
        self.active = False
        # The smoothing buffer holds the distance the output lags behind the wheel.
        # The glide already continues at the wheel's full speed, so adding that
        # backlog on top would be a visible jump: drop it.
        self.pending = self.carry = 0.0
        self.dir = 1 if v > 0 else -1
        self.v_exp = abs(v)
        self.watch_from = now - WINDOW
        self.wheel_stopped = False
        # Balance: in the direction the finger flicks more weakly, the release
        # speed is scaled up so a typical flick glides equally far either way.
        gain, _ = self.balance.get(self.dir, (1.0, None))
        self.glide_v = self.sign * v * gain * self.mm_per_count * self.points_per_mm
        self.glide_begun = False
        self.mode = GLIDE
        start = abs(self.glide_v) / self.points_per_mm
        distance, duration = glide_forecast(start, self.friction, self.drag)
        self.log(f"released at {abs(v):.0f} counts/s: glide starts at {start:.0f} mm/s, "
                 f"will travel {distance:.0f} mm in {duration:.2f} s"
                 + (f" (balance x{gain:.2f})" if gain != 1.0 else ""))

    def end_glide(self) -> None:
        if self.mode != GLIDE:
            return
        if self.glide_begun:
            self.poster.post(0, 0, ScrollPoster.MOMENTUM_END)
        self.mode = MUTED
        self.pending = self.carry = 0.0
        self.log("glide ended")

    def set_brake(self, on: bool, now: float) -> None:
        if self.brake and self.braking != on:
            self.braking = on
            self.log("brake on (ratchet engaged)" if on else "brake off (free-spin)")
            self.brake(on)
            # The call to the mouse takes a while and drops wheel reports meanwhile,
            # so restart every clock from when it returned.
            done = time.monotonic()
            self.log(f"  (mouse took {(done - now) * 1000:.0f} ms to switch)")
            self.last_input = self.last_tick = done
            if on:
                self.brake_since = done
                self.braked_counts = 0
            else:
                self.log(f"  (dropped {self.braked_counts:+d} counts while braking)")
                self.ignore_until = done + self.brake_buffer
                self.samples.clear()

    def to_direct(self, now: float) -> None:
        self.end_glide()
        self.mode = DIRECT
        self.active = False
        self.wheel_stopped = False
        self.pending = self.carry = 0.0

    # ------------------------------------------------------------ output

    def tick(self, now: float) -> None:
        dt, self.last_tick = min(now - self.last_tick, 0.1), now
        if self.mode == DIRECT:
            self.tick_direct(now, dt)
            return
        silence = now - self.last_input
        if silence > WHEEL_STOPPED:
            self.wheel_stopped, self.v_exp = True, 0.0
        elif self.mode == GLIDE and silence > 0.08 and self.v_exp > BRAKE_MIN:
            self.log("wheel stopped dead")
            self.end_glide()
        if self.mode == GLIDE:
            speed, moved = glide_step(abs(self.glide_v), dt,
                                      self.friction * self.points_per_mm, self.drag)
            self.carry += math.copysign(moved, self.glide_v)
            self.glide_v = math.copysign(speed, self.glide_v)
            pixels = int(self.carry)
            self.carry -= pixels
            if abs(self.glide_v) < GLIDE_STOP:
                self.end_glide()
                if not self.wheel_stopped:
                    self.set_brake(True, now)  # the glide is over but the wheel still spins
            elif pixels or not self.glide_begun:
                P = ScrollPoster
                self.poster.post(pixels, 0, P.MOMENTUM_CONTINUE if self.glide_begun
                                 else P.MOMENTUM_BEGIN)
                self.glide_begun = True
        if self.mode == MUTED and self.wheel_stopped:
            self.mode = DIRECT
            self.log("wheel at rest")
            self.set_brake(False, now)
        elif self.braking and now - self.brake_since > BRAKE_MAX:
            self.log("brake timed out")
            self.set_brake(False, now)

    def tick_direct(self, now: float, dt: float) -> None:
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

    def __init__(self, dev: Device, ratchet: bool = False):
        self.dev = dev
        self.ratchet = ratchet  # keep the wheel ratcheted instead of free-spinning
        self.hires_index = dev.get_feature(F_HIRES_WHEEL)[0]
        self.smart_index = dev.get_feature(F_SMARTSHIFT)[0]
        wireless = dev.get_feature(F_WIRELESS_STATUS)
        self.wireless_index = wireless[0] if wireless else None
        caps = dev.call(F_HIRES_WHEEL, 0)
        self.multiplier, self.ratchets = caps[0], caps[2]
        self.counts_per_rotation = self.multiplier * self.ratchets
        self.diameter_mm = caps[3] or 24  # 0 = not reported; 24 is the MX Master 3S wheel
        self.circumference_mm = math.pi * self.diameter_mm
        self.saved_mode = dev.call(F_HIRES_WHEEL, 1)[0]
        self.saved_smart = bytes(dev.call(F_SMARTSHIFT, 0)[:2])
        self.braking = False

    def configure(self) -> None:
        d = self.dev
        self.braking = False
        d.call(F_SMARTSHIFT, 1, bytes([RATCHET if self.ratchet else FREESPIN,
                                       SMARTSHIFT_OFF, 0]))
        d.call(F_HIRES_WHEEL, 2, bytes([(self.saved_mode & MODE_INVERT) | MODE_DIVERT | MODE_HIRES]))

    def brake(self, on: bool) -> None:
        """Engage the ratchet to stop a spinning wheel, or go back to free-spin."""
        self.braking = on
        self.dev.call(F_SMARTSHIFT, 1, bytes([RATCHET if on else FREESPIN, SMARTSHIFT_OFF, 0]))

    def describe(self) -> str:
        d = self.dev
        smart, mode = d.call(F_SMARTSHIFT, 0), d.call(F_HIRES_WHEEL, 1)[0]
        return (f"wheel={'free-spin' if smart[0] == FREESPIN else 'RATCHET'} "
                f"smartshift={'off' if smart[1] == SMARTSHIFT_OFF else f'threshold {smart[1]}'} "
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
            if (feat == self.hires_index and event == 1 and not self.braking
                    and bool(r[4] & 1) != self.ratchet):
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
        d.call(F_SMARTSHIFT, 1, bytes([self.saved_smart[0], self.saved_smart[1], 0]))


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

def pump(wheel: Wheel, scroller: Scroller, verbose: bool) -> None:
    """Read wheel notifications and emit scroll events until the device goes away."""
    while True:
        counts = wheel.read(4 if scroller.busy else 500)
        now = time.monotonic()
        if counts:
            if scroller.record:
                scroller.record({"t": now, "c": counts})
            if verbose:
                print(f"    {now - scroller.t0:9.3f}  wheel {counts:+4d}  [{scroller.mode}"
                      f"{', braking' if scroller.braking else ''}]")
            if not scroller.busy:
                scroller.last_tick = now
            scroller.wheel(counts, now)
        else:
            scroller.judge(now)  # nothing more waiting: the last packet is complete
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


def cmd_calibrate(args) -> None:
    warn_options_plus()
    signal.signal(signal.SIGTERM, on_term)
    wheel = None
    try:
        dev = connect(args.device)
        if dev is None:
            sys.exit("Mouse not found. Move it to wake it, then retry.")
        wheel = Wheel(dev)
        wheel.configure()
        print(f"# {dev.name}: {wheel.describe()}")
        calibrate.run(wheel, dev.name)
    except KeyboardInterrupt:
        print("\ncalibration aborted; nothing saved")
    except (OSError, ValueError, HidppTimeout, HidppError) as e:
        print(f"\nlost the mouse ({e}); calibration aborted, nothing saved", file=sys.stderr)
    finally:
        release(wheel)


def cmd_scroll(args) -> None:
    if args.calibrate:
        cmd_calibrate(args)
        return
    if args.friction < 0 or args.drag < 0 or args.friction + args.drag == 0:
        sys.exit("--friction and --drag can't be negative, and at least one must be above "
                 "zero, or a glide would never stop.")
    poster = PrintPoster() if args.dry_run else ScrollPoster()
    if not poster.allowed():
        sys.exit("Not allowed to post input events. Grant your terminal app Accessibility in "
                 "System Settings > Privacy & Security, restart it, and retry.")
    warn_options_plus()
    screen = Screen()
    natural = system_natural_scrolling() != args.invert
    sign = -1 if natural else 1
    signal.signal(signal.SIGTERM, on_term)

    recording = open(args.record, "a") if args.record else None

    def record(entry: dict) -> None:
        recording.write(json.dumps(entry) + "\n")

    wheel = None
    try:
        while True:
            dev = connect(args.device)
            if dev is None:
                if wheel is None:
                    print("waiting for the mouse (move it to wake it)...")
                wheel = None
                time.sleep(1.0)
                continue
            try:
                wheel = Wheel(dev, args.ratchet)
                wheel.configure()
                print(f"# {dev.name}: {wheel.describe()}")
                print(f"# {wheel.multiplier} counts/notch x {wheel.ratchets} notches = "
                      f"{wheel.counts_per_rotation} counts/rotation; "
                      f"direction={'natural' if natural else 'traditional'}; ctrl-c to stop")
                travel = wheel.circumference_mm * args.ratio
                density = screen.points_per_mm()
                print(f"# wheel {wheel.diameter_mm} mm across, {wheel.circumference_mm:.1f} mm "
                      f"around; ratio {args.ratio:g} -> one slow rotation scrolls "
                      f"{travel:.1f} mm ({travel * density:.0f} points on this display, "
                      f"{density:.2f} points/mm)")
                cal = None if args.no_glide else calibrate.load(wheel.counts_per_rotation)
                if args.no_glide:
                    print("# flick glide off (--no-glide): the page follows the wheel only")
                elif cal:
                    print("# flick glide on (" + ", ".join(
                        f"{c.label} flicks above {c.threshold:.0f} counts/s"
                        for c in cal.values())
                          + f"); friction {args.friction:g} mm/s^2, drag {args.drag:g} /s")
                else:
                    print("# flick glide OFF: not calibrated, so the wheel's own spin scrolls "
                          "the screen. Run `logi scroll --calibrate` once to enable it.")
                balance = calibrate.balance(cal, args.balance) if cal else {}
                for d, (gain, _) in balance.items():
                    print(f"# balance: {cal[d].label} flicks glide {gain:.2f}x faster, to match "
                          f"{cal[-d].label} ones ("
                          + ("set by --balance" if args.balance is not None
                             else "estimated from calibration") + ")")
                if cal and not balance:
                    print("# balance: off")
                braking = bool(args.brake and cal and not args.ratchet)
                if args.brake:
                    print("# wheel brake on: the ratchet engages when a glide ends, until the "
                          "wheel stops" if braking else
                          "# wheel brake OFF: it needs the flick glide (see above)")
                scroller = Scroller(poster, screen, travel / wheel.counts_per_rotation,
                                    args.smooth / 1000, sign,
                                    args.verbose, cal, args.friction, args.drag,
                                    wheel.brake if braking else None,
                                    args.brake_buffer / 1000, balance)
                if recording:
                    record({"start": time.monotonic(), "args": vars(args) | {"run": None},
                            "sign": sign, "mm_per_count": travel / wheel.counts_per_rotation,
                            "calibration": cal and {d: vars(c) for d, c in cal.items()}})
                    scroller.record = record
                pump(wheel, scroller, args.verbose)
            except (OSError, ValueError, HidppTimeout, HidppError) as e:
                print(f"lost the mouse ({e}); reconnecting...")
                try:
                    dev.h.close()
                except (OSError, ValueError):
                    pass
                time.sleep(1.0)
    except KeyboardInterrupt:
        pass
    finally:
        release(wheel)
        if recording:
            recording.close()
            print(f"# recording saved to {args.record}")


def add_parser(sub) -> None:
    s = sub.add_parser("scroll", help="run the wheel -> trackpad-style scroll controller",
                       description=__doc__,
                       formatter_class=argparse.RawDescriptionHelpFormatter)
    s.add_argument("--calibrate", action="store_true",
                   help="measure your slow scrolling and flicks in each direction, save "
                        "the result, and exit; needed once for the flick glide")

    saved = calibrate.load()
    factor = saved and calibrate.estimated_balance(saved)
    estimate = f", currently {factor:.2f}" if factor else "; not calibrated yet"

    g = s.add_argument_group("scrolling feel")
    g.add_argument("--ratio", type=float, default=1.0,
                   help="gear ratio: mm scrolled on screen per mm of travel at the wheel's "
                        "rim; 1 = a full rotation scrolls one wheel circumference "
                        "(default %(default)s)")
    g.add_argument("--friction", type=float, default=600.0,
                   help="glide friction in mm/s^2: after a flick the page loses this much "
                        "speed every second, whatever its speed, until it stops. Higher = "
                        "shorter glides and a more abrupt stop (default %(default)s)")
    g.add_argument("--drag", type=float, default=1.5,
                   help="glide drag per second: extra slowing in proportion to speed "
                        "(deceleration = FRICTION + DRAG x speed), which shortens hard "
                        "flicks more than light ones; 0 = none (default %(default)s)")
    g.add_argument("--brake", action="store_true",
                   help="when a glide ends and the wheel is still spinning, engage the "
                        "ratchet to stop it, then return to free-spin")
    g.add_argument("--balance", type=float, metavar="FACTOR",
                   help="evens out flicking harder in one direction: how many times "
                        "faster your backward (toward you) flicks are than your forward "
                        "ones. Forward glides are sped up by FACTOR; below 1 speeds up "
                        "backward glides instead; 1 = off (default: estimated from "
                        "calibration" + estimate + ")")
    g.add_argument("--invert", action="store_true",
                   help="scroll opposite to the system's natural-scrolling setting")

    g = s.add_argument_group("system tuning and debugging")
    g.add_argument("--no-glide", action="store_true",
                   help="experiment: no flick glide at all; the page only ever follows "
                        "the wheel, at the gear ratio")
    g.add_argument("--ratchet", action="store_true",
                   help="experiment: keep the wheel ratcheted (notched) instead of "
                        "free-spinning; still read at full resolution")
    g.add_argument("--smooth", type=float, default=12.0,
                   help="output smoothing time constant in ms; 0 = off (default %(default)s)")
    g.add_argument("--brake-buffer", type=float, default=350.0,
                   help="with --brake: keep ignoring the wheel for this many ms after the "
                        "brake releases (default %(default)s)")
    g.add_argument("--dry-run", action="store_true",
                   help="print the scroll events instead of posting them")
    g.add_argument("--record", metavar="FILE",
                   help="append every raw wheel report and decision, with timestamps, to "
                        "FILE, so a misbehaving scroll can be replayed and analysed later")
    g.add_argument("--verbose", action="store_true",
                   help="print raw wheel reports and every decision (release, glide, "
                        "brake, new input)")

    s.set_defaults(func=None, run=cmd_scroll)
