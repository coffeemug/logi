"""Turn a Logitech MX mouse wheel into a trackpad-style scroller.

1. Puts the wheel in ratchet (or free-spin), disables
   SmartShift auto-switching, and diverts hi-res wheel reports to HID++ (so the
   OS never sees native wheel events).
2. Reads the raw HID++ wheel notifications.
3. Posts pixel-precise, phased ("continuous") scroll events, like a trackpad.

The page follows the wheel through a fixed gear ratio. There is no glide: when
the wheel stops, the page stops.

The wheel is ratcheted at a set force (--force), or free-spinning at 0.

With --ui a small always-on-top window has a list of the mice to pick from,
sliders for the ratio, the force, the smoothing, the trail limit and its
floor, and shows live wheel statistics.

Each mouse has its own settings, kept in ~/.config/logi/scroll.json. A change
made in the window is saved there at once, and a mouse's settings are loaded
when it is first used and whenever the window switches to it. Settings given
on the command line override the saved ones for the mouse in use at startup
only; they are not saved unless changed in the window.
"""

from __future__ import annotations

import argparse
import ctypes
import ctypes.util
import json
import math
import os
import signal
import subprocess
import sys
import threading
import time
from collections import deque
from pathlib import Path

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
SMOOTH_RANGE = (0, 500)  # least and most output smoothing the slider and flag allow (ms)
TRAIL_RANGE = (1, 20)   # likewise for how far the page may trail the wheel (mm)
FLOOR_RANGE = (0, 30)   # and for the least smoothing the trail limit may cut down to (ms)
SMOOTH_RISE = 0.15      # how gradually the smoothing lengthens again as the wheel slows (seconds)
QUICK_WINDOW = 0.04     # a quick reading of the wheel's speed looks back this far (seconds)
QUICK_MARGIN = 1.3      # and is believed over the steady one when it is this many times it
RATIO_RANGE = (0.1, 5.0)  # likewise for the gear ratio
REVERSAL = 3             # wheel counts the other way that make a change of direction
FORCE_PAUSE = 0.03      # a force command is sent at most this often (seconds)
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

    def __init__(self, poster, screen, mm_per_count: float, settings, sign: int):
        self.poster = poster
        self.screen, self.mm_per_count = screen, mm_per_count
        self.points_per_mm = screen.points_per_mm()
        # mm_per_count is at ratio 1; settings.ratio and settings.smooth can change while running.
        self.settings, self.sign = settings, sign
        self.pending = 0.0     # pixels accepted but not yet emitted
        self.speed = 0.0       # the wheel's speed now, in counts per second; set by the caller
        self.smooth = 0.0      # the smoothing in effect now (seconds); 0 = not yet worked out
        self.against = 0       # wheel counts now running against what is pending
        self.turned = 0.0      # and the pixels they came to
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
        sign = -self.sign if self.settings.invert else self.sign
        pixels = (sign * counts * self.mm_per_count * self.settings.ratio
                  * self.points_per_mm)
        # The wheel has turned round when it has gone a few counts against what the
        # smoothing still owes the page. What is owed is then dropped, so the page turns
        # at once and doesn't first run on the old way. A count or two the wrong way
        # is a wobble of the finger, and must not empty the pool.
        if pixels * self.pending < 0:
            self.against += abs(counts)
            self.turned += pixels
            if self.against >= REVERSAL:
                self.pending, self.carry, pixels = 0.0, 0.0, self.turned
                self.against, self.turned = 0, 0.0
        else:
            self.against, self.turned = 0, 0.0
        self.pending += pixels

    def tick(self, now: float) -> None:
        dt, self.last_tick = min(now - self.last_tick, 0.1), now
        idle = now - self.last_input > END_TIMEOUT
        smooth = self.adapt(dt)
        if smooth <= 0:
            out = self.pending
        elif not idle:
            out = self.pending * (1 - math.exp(-dt / smooth))
        else:
            # The wheel has stopped: what the smoothing still owes the page is dropped.
            # Paying it out now would be a jump, and paying it out gradually would
            # keep the page moving after the wheel.
            out = 0.0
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
            self.pending = self.carry = self.smooth = 0.0
        self.settings.smooth_now = self.smooth or self.settings.smooth
        self.settings.trailing = abs(self.pending) / self.points_per_mm

    def adapt(self, dt: float) -> float:
        """The smoothing to use now (seconds), which is shorter the faster the wheel.

        The page trails the wheel by its speed x the smoothing. Slow, that is a small
        distance and the full smoothing applies. Fast, it would be a long one, which
        shows as the page running on when the wheel stops: so the smoothing is cut to
        keep the trail within the limit (settings.trail).

        The page's speed is pending / smoothing. When the smoothing shortens, pending
        is cut in proportion, so the page's speed carries on as it was: without that,
        what was pending would pour out at the new, faster rate. That distance is
        given up. When the smoothing lengthens, pending is left alone, so the page
        slows at once, as the wheel has; and it lengthens gradually, so a wobble in
        the speed reading doesn't make the page dip.
        """
        s = self.settings
        if s.smooth <= 0:
            self.smooth = 0.0
            return 0.0
        target = s.smooth
        page_speed = self.speed * self.mm_per_count * s.ratio  # mm/s
        if s.trail is not None and page_speed > 0:
            target = min(target, max(s.trail / page_speed, min(s.floor, target)))
        if self.smooth <= 0:  # a movement just beginning
            self.smooth = target
        elif target < self.smooth:
            self.pending *= target / self.smooth
            self.smooth = target
        else:
            self.smooth += (target - self.smooth) * (1 - math.exp(-dt / SMOOTH_RISE))
        return self.smooth


# ---------------------------------------------------------------- device setup

class Wheel:
    """Owns the mouse's wheel configuration for the lifetime of a connection."""

    def __init__(self, dev: Device, force: int = 0):
        self.dev = dev
        self.force = force  # ratchet force in percent; 0 = free-spin
        self.force_sent = 0.0  # when the force was last changed
        self.hires_index = dev.get_feature(F_HIRES_WHEEL)[0]
        # The MX Master 3S has SmartShift, with get = fn 0 and set = fn 1 and no force
        # setting. The MX Master 4 and MX Anywhere 3S have SmartShift Enhanced, where
        # fn 0 is capabilities and get/set move up one.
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
        """Hand the wheel's reports back to the OS so it keeps working after we exit.

        The ratchet, its force and SmartShift are left as they were last set here.
        """
        d = self.dev
        # If it was already diverted when we started (Options+, or a crashed run),
        # restoring that would leave a dead wheel: fall back to plain native reports.
        mode = self.saved_mode
        if mode & MODE_DIVERT:
            mode &= MODE_INVERT
        d.call(F_HIRES_WHEEL, 2, bytes([mode]))


def options_plus_running() -> bool:
    # Match the agent binary itself: the updater daemon lives inside the agent's
    # .app bundle, so a looser pattern matches its path too.
    return subprocess.run(["pgrep", "-q", "-f", "MacOS/logioptionsplus_agent"]).returncode == 0


def system_natural_scrolling() -> bool:
    r = subprocess.run(["defaults", "read", "-g", "com.apple.swipescrolldirection"],
                       capture_output=True, text=True)
    return r.stdout.strip() != "0"  # unset means natural (the macOS default)


def usable(dev: Device) -> bool:
    """True for a mouse this can drive: a hi-res wheel whose ratchet can be switched."""
    try:
        return bool(dev.get_feature(F_HIRES_WHEEL)
                    and (dev.get_feature(F_SMARTSHIFT) or dev.get_feature(F_SMARTSHIFT_ENH)))
    except (OSError, ValueError, HidppTimeout, HidppError):
        return False


def connect(wanted: str | None, match: str) -> tuple[Device | None, list[str]]:
    """Look for mice. Returns the one to use, opened, and the names of all usable ones.

    wanted: the name picked in the window, if any; only that mouse will do then.
    match: otherwise a mouse whose name contains this is preferred (--device), and
    failing that the first one found.
    """
    devices = find_devices()
    mice = [d for d in devices if usable(d)]
    if wanted is not None:
        chosen = next((d for d in mice if d.name == wanted), None)
    else:
        chosen = next((d for d in mice if match.lower() in d.name.lower()),
                      mice[0] if mice else None)
    for d in devices:  # devices behind one receiver share a handle
        if chosen is None or d.h is not chosen.h:
            try:
                d.h.close()
            except (OSError, ValueError):
                pass
    return chosen, sorted({d.name for d in mice})


# ---------------------------------------------------------------- main loop

CONFIG = Path.home() / ".config" / "logi" / "scroll.json"

# A mouse's settings as they are saved and shown: smooth and floor in ms, trail in mm
# (0 = no limit). These are the values a mouse with nothing saved starts from.
DEFAULTS = {"ratio": 1.0, "force": 20, "smooth": 12.0, "trail": 4.0, "floor": 12.0,
            "settle": True, "invert": False}
LIMITS = {"ratio": RATIO_RANGE, "force": (0, 100), "smooth": SMOOTH_RANGE,
          "trail": TRAIL_RANGE, "floor": FLOOR_RANGE}


class Profiles:
    """Each mouse's settings, in a file. path None = keep nothing (for tests)."""

    def __init__(self, path: Path | None = None, overrides: dict | None = None):
        self.path = path
        self.overrides = overrides or {}  # from the command line; used by the first load only

    def read(self) -> dict:
        try:
            mice = json.loads(self.path.read_text())["mice"]
            return mice if isinstance(mice, dict) else {}
        except (AttributeError, OSError, ValueError, KeyError, TypeError):
            return {}

    def load(self, mouse: str) -> dict:
        """The settings to use for this mouse: the defaults, then what is saved for it,
        then (the first time only) what the command line gave."""
        values = dict(DEFAULTS)
        saved = self.read().get(mouse)
        for key, value in (saved.items() if isinstance(saved, dict) else ()):
            if key in ("settle", "invert"):
                values[key] = bool(value)
            elif key in LIMITS and isinstance(value, (int, float)):
                low, high = LIMITS[key]
                if not (key == "trail" and value == 0):  # 0 = no limit
                    value = min(max(value, low), high)
                values[key] = int(value) if key == "force" else float(value)
        values.update(self.overrides)
        self.overrides = {}
        return values

    def save(self, mouse: str, changes: dict) -> None:
        if self.path is None:
            return
        mice = self.read()
        if not isinstance(mice.get(mouse), dict):
            mice[mouse] = {}
        mice[mouse].update(changes)
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            fresh = self.path.with_suffix(".tmp")
            fresh.write_text(json.dumps({"mice": mice}, indent=2, sort_keys=True) + "\n")
            os.replace(fresh, self.path)
        except OSError as e:
            print(f"warning: could not save settings to {self.path} ({e})", file=sys.stderr)


class Settings:
    """What can change while running. The UI writes, the controller reads."""

    def __init__(self, profiles: Profiles | None = None):
        self.profiles = profiles or Profiles()
        # The controller loads a mouse's settings, the UI changes them: under this lock,
        # so a change made for one mouse can't land on the next.
        self.lock = threading.RLock()
        self.profile: str | None = None  # the mouse whose settings these are
        self.version = 0            # goes up each time a mouse's settings are loaded
        # ratio: gear ratio from the wheel's rim to the page
        # force: ratchet force in percent; 0 = free-spin
        # smooth: output smoothing time constant in seconds; 0 = off
        # trail: most the page may trail the wheel, in mm; None = no limit
        # floor: the trail limit never cuts the smoothing below this (seconds)
        # settle: absorb the wheel rocking into a notch when it stops
        # invert: scroll opposite to the system's natural-scrolling setting
        self.apply(DEFAULTS | self.profiles.overrides)
        self.smooth_now = self.smooth  # the smoothing in effect, written by the controller for the UI
        self.trailing = 0.0         # how far the page trails the wheel now (mm), likewise
        self.stats = Stats(1)       # written by the controller for the UI to show
        self.device: str | None = None  # name of the mouse to use; the UI's pick, else the controller's
        self.mice: list[str] = []   # names of the usable mice found at the last scan
        self.rescan = False         # set by the UI to have the controller look for mice again
        self.status = "looking for mice..."  # what the controller is doing, for the UI
        self.tunable = True         # whether the mouse in use can set its ratchet force, likewise

    def apply(self, values: dict) -> None:
        """Take settings in the units they are saved in (see DEFAULTS)."""
        self.ratio, self.force = values["ratio"], values["force"]
        self.smooth, self.floor = values["smooth"] / 1000, values["floor"] / 1000
        self.trail = values["trail"] or None
        self.settle, self.invert = values["settle"], values["invert"]

    def values(self) -> dict:
        return {"ratio": self.ratio, "force": self.force, "smooth": self.smooth * 1000,
                "trail": self.trail or 0, "floor": self.floor * 1000, "settle": self.settle,
                "invert": self.invert}

    def use(self, mouse: str, tunable: bool) -> None:
        """A mouse has been connected. If it is another one than before, its settings
        are loaded; the same one coming back keeps what is set."""
        with self.lock:
            self.tunable = tunable
            if mouse != self.profile:
                self.apply(self.profiles.load(mouse))
                self.profile = mouse
            self.version += 1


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

    def __init__(self, counts_per_rotation: int):
        self.counts_per_rotation = counts_per_rotation
        self.recent: deque[tuple[float, int]] = deque()  # (time, counts) of the last half second
        self.speed = 0.0      # now
        self.quick = 0.0      # now, read over a much shorter time: prompt but jumpy
        # The movement on show: its fastest speed, distance and duration.
        self.peak = self.rotations = self.seconds = 0.0
        # The movement under way. It goes on show only once it is long enough: a
        # resting wheel now and then reports a count or two (settling, a nudge of
        # the mouse), and that shouldn't wipe the figures of the last real movement.
        self.now_peak = self.now_rotations = 0.0
        self.began = self.last = 0.0

    def update(self, counts: int | None, now: float) -> None:
        if counts:
            if now - self.last > MOVEMENT_GAP:  # a new movement
                self.began, self.now_peak, self.now_rotations = now, 0.0, 0.0
            self.last = now
            self.now_rotations += abs(counts) / self.counts_per_rotation
            self.recent.append((now, counts))
        while self.recent and self.recent[0][0] <= now - 0.5:
            self.recent.popleft()
        self.speed = (abs(speed_between(self.recent, now - SPEED_WINDOW, now))
                      / self.counts_per_rotation)
        self.quick = (abs(speed_between(self.recent, now - QUICK_WINDOW, now))
                      / self.counts_per_rotation)
        if now - self.last <= MOVEMENT_GAP:
            self.now_peak = max(self.now_peak, self.speed)
            if self.now_rotations >= MOVEMENT_MIN:
                self.peak, self.rotations = self.now_peak, self.now_rotations
                self.seconds = self.last - self.began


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
    stats = settings.stats = Stats(wheel.counts_per_rotation)
    # Until stopped, or the window asks for another mouse or a fresh look for mice.
    while not (stop.is_set() or settings.rescan or settings.device != wheel.dev.name):
        counts = raw = wheel.read(4 if scroller.busy else 100)
        now = time.monotonic()
        stats.update(raw, now)
        # The speed the smoothing goes by: the steady reading, unless the quick one says
        # the wheel is already going much faster (the start of a flick, which the
        # steady reading is slow to see).
        fast = stats.quick if stats.quick > QUICK_MARGIN * stats.speed else stats.speed
        scroller.speed = fast * wheel.counts_per_rotation
        # The force slider: pass a new force on to the mouse, but not on every pixel
        # of a drag.
        if settings.force != wheel.force and now - wheel.force_sent >= FORCE_PAUSE:
            wheel.set_force(settings.force, now)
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
        print(f"\n# wheel handed back: {wheel.describe()}")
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
    given = {key: getattr(args, key) for key in LIMITS if getattr(args, key) is not None}
    if args.no_settle:
        given["settle"] = False
    if args.invert:
        given["invert"] = True
    for key, (low, high) in LIMITS.items():
        if key in given and not (low <= given[key] <= high or key == "trail" and given[key] == 0):
            sys.exit(f"--{key} must be between {low:g} and {high:g}"
                     + (", or 0." if key == "trail" else "."))
    poster = PrintPoster() if args.dry_run else ScrollPoster()
    if not poster.allowed():
        sys.exit("Not allowed to post input events. Grant your terminal app Accessibility in "
                 "System Settings > Privacy & Security, restart it, and retry.")
    warn_options_plus()
    settings = Settings(Profiles(CONFIG, given))
    print(f"# settings are kept per mouse in {CONFIG}")
    stop = threading.Event()
    if args.ui:
        run_with_ui(args, poster, settings, stop)
    else:
        signal.signal(signal.SIGTERM, on_term)
        control(args, poster, settings, stop)


def control(args, poster, settings: Settings, stop: threading.Event) -> None:
    """Run the controller until stop is set; restores the wheel on the way out."""
    screen = Screen()
    natural = system_natural_scrolling()  # settings.invert turns it round, per mouse
    sign = -1 if natural else 1

    wheel = None
    waiting = False  # whether "waiting" has been said since a mouse was last connected
    try:
        while not stop.is_set():
            settings.rescan = False
            dev, settings.mice = connect(settings.device, args.device)
            if dev is None:
                settings.status = "waiting for " + (settings.device or "a mouse") + "..."
                if not waiting:
                    print(f"{settings.status} (move it to wake it)")
                waiting = True
                # A second is long enough not to hammer the mice, and the window's
                # choice of another mouse shouldn't have to wait longer.
                stop.wait(1.0)
                continue
            waiting = False
            settings.device = dev.name
            try:
                wheel = Wheel(dev)
                settings.use(dev.name, wheel.tunable)  # this mouse's own settings
                wheel.force = settings.force
                wheel.configure()
                settings.status = "connected"
                print(f"# {dev.name}: {wheel.describe()}"
                      + ("" if wheel.tunable else "; this mouse's ratchet is only on or off"))
                print(f"# {wheel.multiplier} counts/notch x {wheel.ratchets} notches = "
                      f"{wheel.counts_per_rotation} counts/rotation; "
                      f"direction={'natural' if natural != settings.invert else 'traditional'}; "
                      f"ctrl-c to stop")
                travel = wheel.circumference_mm * settings.ratio
                density = screen.points_per_mm()
                print(f"# wheel {wheel.diameter_mm} mm across, {wheel.circumference_mm:.1f} mm "
                      f"around; ratio {settings.ratio:g} -> one rotation scrolls "
                      f"{travel:.1f} mm ({travel * density:.0f} points on this display, "
                      f"{density:.2f} points/mm)")
                scroller = Scroller(poster, screen,
                                    wheel.circumference_mm / wheel.counts_per_rotation,
                                    settings, sign)
                pump(wheel, scroller, args.verbose, settings, stop)
                # Stopped, or off to another mouse or a fresh look: hand this one back.
                settings.status = "looking for mice..."
                release(wheel)
                wheel = None
            except (OSError, ValueError, HidppTimeout, HidppError) as e:
                print(f"lost the mouse ({e}); reconnecting...")
                settings.status, wheel = "reconnecting...", None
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
    """A small always-on-top window: sliders for the ratio, force and smoothing, plus stats."""

    def __init__(self, settings: Settings, stop: threading.Event):
        import tkinter as tk
        from tkinter import ttk

        self.settings, self.stop = settings, stop
        root = self.root = tk.Tk()
        root.title("logi scroll")
        root.attributes("-topmost", True)
        root.resizable(False, False)
        root.protocol("WM_DELETE_WINDOW", stop.set)
        frame = ttk.Frame(root, padding=12)
        frame.grid()
        top = ttk.Frame(frame)
        top.grid(row=0, column=0, sticky="w", pady=(0, 8))
        ttk.Label(top, text="Mouse").pack(side="left")
        self.mouse = tk.StringVar()
        self.mice = ttk.Combobox(top, textvariable=self.mouse, state="readonly", width=24)
        self.mice.pack(side="left", padx=10)
        self.mice.bind("<<ComboboxSelected>>", lambda _: self.picked())
        ttk.Button(top, text="Rescan", command=self.rescan).pack(side="left")
        self.shown = None  # the (mice, device) the box was last filled from
        row = ttk.Frame(frame)
        row.grid(row=1, column=0, sticky="w")
        self.ratio = tk.DoubleVar(value=settings.ratio)
        self.force = tk.DoubleVar(value=settings.force)
        self.smooth = tk.DoubleVar(value=settings.smooth * 1000)
        self.force_text, self.smooth_text = tk.StringVar(), tk.StringVar()
        # The trail slider's last step past the range means no limit.
        self.trail = tk.DoubleVar(value=settings.trail or TRAIL_RANGE[1] + 1)
        self.trail_text = tk.StringVar()
        self.floor = tk.DoubleVar(value=settings.floor * 1000)
        self.floor_text = tk.StringVar()
        self.ratio_text = tk.StringVar()
        sliders = (("Ratio", self.ratio, RATIO_RANGE, self.ratio_text),
                   ("Force", self.force, (0, 100), self.force_text),
                   ("Smoothing", self.smooth, SMOOTH_RANGE, self.smooth_text),
                   ("Trail", self.trail, (TRAIL_RANGE[0], TRAIL_RANGE[1] + 1), self.trail_text),
                   ("Floor", self.floor, FLOOR_RANGE, self.floor_text))
        for at, (name, var, (low, high), text) in enumerate(sliders):
            ttk.Label(row, text=name).grid(row=at, column=0, sticky="w", pady=2)
            ttk.Scale(row, variable=var, from_=low, to=high, length=210,
                      command=lambda _: self.changed()).grid(row=at, column=1, padx=10)
            ttk.Label(row, textvariable=text, width=9).grid(row=at, column=2, sticky="w")
        self.tunable = True  # whether the force slider sets a force, or just ratchet on/off
        self.version = settings.version  # the load of settings the sliders show
        self.settle = tk.BooleanVar(value=settings.settle)
        ttk.Checkbutton(frame, text="Absorb the wheel settling into a notch",
                        variable=self.settle, command=self.changed).grid(
            row=2, column=0, sticky="w", pady=(8, 0))
        self.invert = tk.BooleanVar(value=settings.invert)
        ttk.Checkbutton(frame, text="Invert the scroll direction",
                        variable=self.invert, command=self.changed).grid(
            row=3, column=0, sticky="w")
        self.on_top = tk.BooleanVar(value=True)
        ttk.Checkbutton(frame, text="Keep this window on top",
                        variable=self.on_top, command=self.changed).grid(
            row=4, column=0, sticky="w")
        self.stats = tk.StringVar()
        ttk.Label(frame, textvariable=self.stats, foreground="gray", justify="left",
                  font="TkFixedFont").grid(row=5, column=0, sticky="w", pady=(10, 0))
        self.last = self.apply()  # the values last shown; what differs later gets saved
        self.poll()

    def apply(self) -> dict:
        """Pass what the sliders and boxes say on to the settings; returns it."""
        if not self.tunable:
            # A mouse whose ratchet is only on or off: the slider has just its two ends.
            self.force.set(100 if self.force.get() >= 50 else 0)
        trail = round(self.trail.get() * 2) / 2  # steps of half a millimetre
        v = {"ratio": round(round(self.ratio.get() / 0.05) * 0.05, 2),
             "force": round(self.force.get()),
             "smooth": float(round(self.smooth.get())),
             "trail": trail if trail <= TRAIL_RANGE[1] else 0,  # the last step: no limit
             "floor": float(round(self.floor.get())),
             "settle": self.settle.get(),
             "invert": self.invert.get()}
        self.settings.apply(v)
        self.ratio_text.set(f"\u00d7{v['ratio']:.2f}")
        self.force_text.set("free-spin" if not v["force"] else
                            f"{v['force']}%" if self.tunable else "ratchet")
        self.smooth_text.set(f"{v['smooth']:.0f} ms" if v["smooth"] else "off")
        self.trail_text.set(f"{v['trail']:g} mm" if v["trail"] else "no limit")
        self.floor_text.set(f"{v['floor']:.0f} ms" if v["floor"] else "none")
        return v

    def changed(self) -> None:
        """Something in the window was changed: apply it, and save it for this mouse."""
        self.root.attributes("-topmost", self.on_top.get())
        s = self.settings
        with s.lock:
            if s.version != self.version:
                return  # another mouse's settings have just been loaded; poll() shows them
            v = self.apply()
            changes = {key: v[key] for key in v if v[key] != self.last[key]}
            self.last = v
            if changes and s.profile:
                s.profiles.save(s.profile, changes)

    def show(self) -> None:
        """Set the sliders and boxes from settings the controller has loaded."""
        s = self.settings
        with s.lock:
            self.version, self.tunable = s.version, s.tunable
            v = s.values()
            self.ratio.set(v["ratio"])
            # A mouse whose ratchet is only on or off: any force at all means on.
            self.force.set(v["force"] if s.tunable else 100 if v["force"] else 0)
            self.smooth.set(v["smooth"])
            self.trail.set(v["trail"] or TRAIL_RANGE[1] + 1)
            self.floor.set(v["floor"])
            self.settle.set(v["settle"])
            self.invert.set(v["invert"])
            self.last = self.apply()

    def picked(self) -> None:
        self.settings.device = self.mouse.get()  # the controller switches to it
        self.mice.selection_clear()

    def rescan(self) -> None:
        self.settings.rescan = True  # the controller lets go of the mouse and looks again

    def poll(self) -> None:
        # Also gives Python a chance to run signal handlers while Tk owns the main thread.
        if self.stop.is_set():
            self.root.destroy()
            return
        s, st = self.settings, self.settings.stats
        # The controller finds the mice; show what it found and which one it is using.
        if (s.mice, s.device) != self.shown:
            self.shown = (s.mice, s.device)
            names = list(s.mice)
            if s.device and s.device not in names:
                names.append(s.device)  # picked, but asleep or away: still on the list
            self.mice.configure(values=names)
            self.mouse.set(s.device or "")
        if s.version != self.version:
            self.show()
        self.stats.set(f"{s.status}\n"
                       f"wheel speed    {st.speed:5.1f} rot/s\n"
                       f"smoothing      {s.smooth_now * 1000:5.0f} ms now\n"
                       f"page trails by {s.trailing:5.1f} mm\n"
                       f"last movement  {st.peak:5.1f} rot/s peak\n"
                       f"               {st.rotations:5.2f} rotations in {st.seconds:.1f} s")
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
    print(f"# last settings: --ratio {settings.ratio:g} --force {settings.force} --smooth {settings.smooth * 1000:g}"
          + f" --trail {settings.trail or 0:g} --floor {settings.floor * 1000:g}"
          + ("" if settings.settle else " --no-settle")
          + (" --invert" if settings.invert else ""))


def add_parser(sub) -> None:
    s = sub.add_parser("scroll", help="run the wheel -> trackpad-style scroll controller",
                       description=__doc__,
                       formatter_class=argparse.RawDescriptionHelpFormatter)

    g = s.add_argument_group("scrolling feel")
    g.add_argument("--ratio", type=float, default=None,
                   help="gear ratio: mm scrolled on screen per mm of travel at the wheel's "
                        "rim; 1 = a full rotation scrolls one wheel circumference "
                        f"({RATIO_RANGE[0]:g} to {RATIO_RANGE[1]:g}, default 1)")
    g.add_argument("--force", type=int, default=None,
                   help="ratchet force in percent, 1 to 100; 0 = free-spin. On a mouse "
                        "whose ratchet is only on or off (MX Master 3S) any value above 0 "
                        "is on (default 20)")
    g.add_argument("--invert", action="store_true",
                   help="scroll opposite to the system's natural-scrolling setting")
    g.add_argument("--ui", action="store_true",
                   help="show a small always-on-top window with a list of the mice to pick "
                        "from, sliders for the ratio, the force, the smoothing, the trail "
                        "limit and its floor, checkboxes for the other settings, and live "
                        "wheel statistics")

    g = s.add_argument_group("system tuning and debugging")
    g.add_argument("--no-settle", action="store_true",
                   help="a stopping ratcheted wheel rocks into a notch, and that "
                        "rocking is normally absorbed so the page doesn't twitch; this "
                        "passes it through")
    g.add_argument("--trail", type=float, default=None, metavar="MM",
                   help="the most the page may trail the wheel, in mm. The page trails by "
                        "its speed x the smoothing, so when the wheel is fast the smoothing "
                        "is cut to keep within this: slow scrolling gets all of --smooth, "
                        "a flick little of it. 0 = no limit, the same smoothing at every "
                        f"speed ({TRAIL_RANGE[0]} to {TRAIL_RANGE[1]}, default 4)")
    g.add_argument("--floor", type=float, default=None, metavar="MS",
                   help="the least smoothing --trail may cut down to, in ms. Some is "
                        "needed to blur the bursts the mouse's radio delivers movement "
                        "in; but while it holds, a fast wheel's page trails by more than "
                        f"--trail. 0 = none ({FLOOR_RANGE[0]} to {FLOOR_RANGE[1]}, default "
                        "12)")
    g.add_argument("--smooth", type=float, default=None,
                   help="output smoothing time constant in ms; 0 = off "
                        f"({SMOOTH_RANGE[0]} to {SMOOTH_RANGE[1]}, default 12)")
    g.add_argument("--dry-run", action="store_true",
                   help="print the scroll events instead of posting them")
    g.add_argument("--verbose", action="store_true",
                   help="print each raw wheel report")

    s.set_defaults(func=None, run=cmd_scroll)
