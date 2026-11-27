"""Turn a Logitech MX mouse wheel into a trackpad-style scroller.

1. Puts the wheel in ratchet (or free-spin), disables
   SmartShift auto-switching, and diverts hi-res wheel reports to HID++ (so the
   OS never sees native wheel events).
2. Reads the raw HID++ wheel notifications.
3. Posts pixel-precise, phased ("continuous") scroll events, like a trackpad.

The page follows the wheel through a fixed gear ratio. There is no glide: when
the wheel stops, the page stops.

Every usable mouse that is connected is driven at once, so whichever one is
picked up just works. The ratio, the smoothing, its floor, the trail limit and
the direction are general settings, the same for all mice. Each mouse also has
settings of its own: the ratchet force (0 = free-spin), the wheel's resolution
and the pointer's DPI, where the mouse has them. Those are kept in the mouse
itself: they are read from it when it is found, and a change is sent to it.

With --ui a window shows the general settings and live wheel statistics, and a
page for each connected mouse.

The general settings are kept in ~/.config/logi/scroll.json, and a change made
in the window is saved there at once. Settings given on the command line apply to
this run only; they are not saved unless changed in the window.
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
import tempfile
import threading
import time
from collections import deque
from pathlib import Path

from . import (F_SMARTSHIFT, F_SMARTSHIFT_ENH, HIDPP_USAGE_PAGES, LOGITECH_VID, Device,
               HidppError, HidppTimeout, hid, open_shared)

F_HIRES_WHEEL = 0x2121
F_WIRELESS_STATUS = 0x1D4B
F_DPI = 0x2201  # adjustable DPI

# 0x2121 wheel mode bits
MODE_DIVERT, MODE_HIRES, MODE_INVERT = 0x01, 0x02, 0x04
# 0x2110 wheel modes
FREESPIN, RATCHET = 1, 2
SMARTSHIFT_OFF = 0xFF  # auto-disengage threshold meaning "never switch"

TICK = 1 / 120          # emit cadence while scrolling (seconds)
END_TIMEOUT = 0.10      # no wheel input for this long -> gesture ended

SPEED_WINDOW = 0.15     # the wheel's speed is measured over about this long (seconds)
BUNCH = 0.003           # reports closer together than this arrived as one radio packet
SMOOTH_RANGE = (0, 200)  # least and most output smoothing the slider and flag allow (ms)
TRAIL_RANGE = (1, 20)   # likewise for how far the page may trail the wheel (mm)
FLOOR_RANGE = (0, 30)   # and for the least smoothing the trail limit may cut down to (ms)
SMOOTH_RISE = 0.15      # how gradually the smoothing lengthens again as the wheel slows (seconds)
QUICK_WINDOW = 0.04     # a quick reading of the wheel's speed looks back this far (seconds)
QUICK_MARGIN = 1.3      # and is believed over the steady one when it is this many times it
RATIO_RANGE = (0.1, 5.0)  # likewise for the gear ratio
REVERSAL = 3             # wheel counts the other way that make a change of direction
FORCE_PAUSE = 0.03      # a settings command is sent to a mouse at most this often (seconds)
SAVING_SHOWN = 0.5      # the window's "Saving..." note stays up at least this long (seconds)
SCAN_EVERY = 2.0        # how often to look for mice that have turned up (seconds)
RETRY = (3.0, 60.0)     # when to try a device again: one that was silent or lost, and one
                        # that answered but has no wheel this can drive (seconds)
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

    def __init__(self, dev: Device):
        self.dev = dev
        self.force_sent = 0.0  # when the force was last changed
        self.sent = 0.0        # when any setting was last sent
        self.unconfirmed: set[tuple[int, int]] = set()  # settings sent, not yet acknowledged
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
        # High-resolution reports, or one count per notch: as the mouse has it now.
        self.hires = bool(self.saved_mode & MODE_HIRES)
        # The ratchet as the mouse has it now: force in percent, 0 = free-spin. A mouse
        # that can't set its force is at 100 when ratcheted.
        smart = dev.call(self.smart, self.smart_get)
        self.force = 0 if smart[0] == FREESPIN else (smart[2] or 100) if self.tunable else 100
        # The pointer's DPI: the values the sensor allows (none = can't be set), and
        # the one it is at.
        self.dpis: list[int] = []
        self.dpi: int | None = None
        if dev.get_feature(F_DPI):
            self.dpis = dpi_list(dev.call(F_DPI, 1, b"\x00")[1:])
            if self.dpis:
                self.dpi = int.from_bytes(dev.call(F_DPI, 2, b"\x00")[1:3], "big")
        self.dpi_index = dev.get_feature(F_DPI)[0] if self.dpis else None

    def configure(self) -> None:
        """Take the wheel over, with the force, resolution and DPI now set on this object."""
        d = self.dev
        self.set_mode()
        d.call(F_HIRES_WHEEL, 2, bytes([self.wheel_mode()]))
        if self.dpis and self.dpi:
            d.call(F_DPI, 3, b"\x00" + self.dpi.to_bytes(2, "big"))

    def wheel_mode(self) -> int:
        return ((self.saved_mode & MODE_INVERT) | MODE_DIVERT
                | (MODE_HIRES if self.hires else 0))

    def set_hires(self, hires: bool, now: float) -> None:
        """High or low resolution reports. Like set_force, doesn't wait for the reply."""
        self.hires = hires
        self.send(self.hires_index, 2, bytes([self.wheel_mode()]), now)

    def set_dpi(self, dpi: int, now: float) -> None:
        self.dpi = dpi
        self.send(self.dpi_index, 3, b"\x00" + dpi.to_bytes(2, "big"), now)

    def send(self, index: int, fn: int, params: bytes, now: float) -> None:
        """Send a setting without waiting; read() notes the mouse's acknowledgement."""
        self.sent = now
        self.unconfirmed.add((index, self.dev.send(index, fn, params)))

    def saving(self, now: float) -> bool:
        """True while a setting sent to the mouse hasn't been acknowledged."""
        if self.unconfirmed and now - self.sent > 1.0:
            print(f"warning: {self.dev.name} didn't acknowledge a setting", file=sys.stderr)
            self.unconfirmed.clear()
        return bool(self.unconfirmed)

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
        self.send(self.smart_index, self.smart_set,
                  bytes([RATCHET if force else FREESPIN, SMARTSHIFT_OFF,
                         force if self.tunable else 0]), now)

    def describe(self) -> str:
        d = self.dev
        smart, mode = d.call(self.smart, self.smart_get), d.call(F_HIRES_WHEEL, 1)[0]
        return (f"wheel={'free-spin' if smart[0] == FREESPIN else 'RATCHET'} "
                f"smartshift={'off' if smart[1] == SMARTSHIFT_OFF else f'threshold {smart[1]}'} "
                + (f"force={smart[2]}% " if self.tunable else "") +
                f"reports={'HID++ (diverted)' if mode & MODE_DIVERT else 'native HID'} "
                f"resolution={'high' if mode & MODE_HIRES else 'low'}"
                + (f" dpi={self.dpi}" if self.dpi else ""))

    def read(self, timeout_ms: int) -> int | None:
        """Wait for one report; returns wheel counts, or None if it wasn't wheel movement.

        Counts are always high-resolution ones: in low resolution the wheel reports
        whole notches, which are scaled up.
        """
        dev = self.dev
        r = bytes(dev.h.read(64, timeout_ms))
        # The mouse's reply to a setting sent earlier, or its refusal of one.
        if self.unconfirmed and len(r) >= 6 and r[1] == dev.index:
            if (r[2], r[3]) in self.unconfirmed:
                self.unconfirmed.discard((r[2], r[3]))
            elif r[2] == 0xFF and (r[3], r[4]) in self.unconfirmed:
                self.unconfirmed.discard((r[3], r[4]))
                print(f"warning: {dev.name} refused a setting (error {r[5]})", file=sys.stderr)
        # Notifications carry software ID 0 in the low nibble.
        if len(r) >= 7 and r[0] in (0x10, 0x11) and r[1] == dev.index and r[3] & 0x0F == 0:
            feat, event = r[2], r[3] >> 4
            if feat == self.hires_index and event == 0:
                counts = int.from_bytes(r[5:7], "big", signed=True)
                return counts if self.hires else counts * self.multiplier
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

        Everything else is left in the mouse as it was last set here: the ratchet
        and its force, SmartShift, the DPI, and the wheel's resolution.
        """
        self.dev.call(F_HIRES_WHEEL, 2, bytes([self.wheel_mode() & ~MODE_DIVERT]))


def dpi_list(raw: bytes) -> list[int]:
    """The DPI values a sensor allows, from its reply: 16-bit values ending in a 0,
    where one of 0xE000 or more is the step from the value before it to the next."""
    values: list[int] = []
    step = 0
    for at in range(0, len(raw) - 1, 2):
        v = int.from_bytes(raw[at:at + 2], "big")
        if v == 0:
            break
        if v >= 0xE000:
            step = v - 0xE000
        elif step and values:
            values.extend(range(values[-1] + step, v + 1, step))
            step = 0
        else:
            values.append(v)
    return values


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


def open_mouse(h, info: dict) -> tuple[Device | None, bool]:
    """The first mouse on an opened device that this can drive, and whether anything
    there answered at all."""
    answered = False
    # 0xFF = the device itself (Bluetooth/USB); 1..6 = slots behind a receiver.
    for index in (0xFF, 1, 2, 3, 4, 5, 6):
        dev = Device(h, index, info)
        if dev.ping(1.5 if index == 0xFF else 0.4):
            answered = True
            if usable(dev):
                dev.name = dev.read_name()
                return dev, True
            if index == 0xFF:
                break
    return None, answered


CONFIG = Path.home() / ".config" / "logi" / "scroll.json"

# The general settings as they are saved and shown: smooth and floor in ms, trail in
# mm (0 = no limit). These are the values used when nothing is saved.
GENERAL = {"ratio": 1.0, "smooth": 12.0, "trail": 4.0, "floor": 12.0, "invert": False,
           "on_top": True}
LIMITS = {"ratio": RATIO_RANGE, "smooth": SMOOTH_RANGE, "trail": TRAIL_RANGE,
          "floor": FLOOR_RANGE, "force": (0, 100)}


class Store:
    """The settings file: {"general": {...}}. Only the general settings are kept; a
    mouse's own are kept by the mouse. path None = keep nothing (for tests)."""

    def __init__(self, path: Path | None = None):
        self.path = path
        self.lock = threading.Lock()

    def read(self) -> dict:
        try:
            data = json.loads(self.path.read_text())
        except (AttributeError, OSError, ValueError):
            return {}
        return data if isinstance(data, dict) else {}

    def general(self) -> dict:
        """The saved general settings, cleaned up. A file from before there were
        general settings has them under each mouse: the mouse with the most is taken."""
        data = self.read()
        saved = data.get("general")
        if not isinstance(saved, dict):
            mice = [m for m in self.mice(data).values() if isinstance(m, dict)]
            saved = max(mice, key=lambda m: len(GENERAL.keys() & m.keys()), default={})
            saved = {key: saved[key] for key in GENERAL.keys() & saved.keys()}
            if saved:
                self.save(GENERAL | self.clean(saved))
        return self.clean(saved)

    @staticmethod
    def clean(saved: dict) -> dict:
        values = {}
        for key, value in saved.items():
            if key in ("invert", "on_top"):
                values[key] = bool(value)
            elif key in GENERAL and isinstance(value, (int, float)):
                low, high = LIMITS[key]
                if not (key == "trail" and value == 0):  # 0 = no limit
                    value = min(max(value, low), high)
                values[key] = float(value)
        return values

    @staticmethod
    def mice(data: dict) -> dict:
        mice = data.get("mice")
        return mice if isinstance(mice, dict) else {}

    def save(self, changes: dict) -> None:
        """Save changes to the general settings."""
        if self.path is None:
            return
        with self.lock:
            data = self.read()
            if not isinstance(data.get("general"), dict):
                data["general"] = {}
            data["general"].update(changes)
            try:
                self.path.parent.mkdir(parents=True, exist_ok=True)
                fresh = self.path.with_suffix(".tmp")
                fresh.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n")
                os.replace(fresh, self.path)
            except OSError as e:
                print(f"warning: could not save settings to {self.path} ({e})",
                      file=sys.stderr)


class Mouse:
    """One connected mouse: its own settings, as read from the mouse when it was
    found, which the window changes and the mouse's thread sends to the mouse; and
    what the mouse can do."""

    def __init__(self, wheel: Wheel, force: int | None):
        self.name = wheel.dev.name
        self.tunable = wheel.tunable  # the force can be set; else the ratchet is on or off
        self.dpis = wheel.dpis        # the DPI values allowed; none = can't be set
        self.force = wheel.force      # percent; 0 = free-spin
        if force is not None:         # from the command line
            self.force = force if self.tunable else 100 if force else 0
        self.hires = wheel.hires      # high-resolution wheel reports
        self.dpi = wheel.dpi
        self.saving = False           # a change is on its way to the mouse


class Settings:
    """What can change while running. The UI writes, the mice's threads read."""

    def __init__(self, store: Store | None = None, given: dict | None = None):
        self.store = store or Store()
        given = dict(given or {})
        self.given_force = given.pop("force", None)  # from the command line, for every mouse
        # ratio: gear ratio from the wheel's rim to the page
        # smooth: output smoothing time constant in seconds; 0 = off
        # trail: most the page may trail the wheel, in mm; None = no limit
        # floor: the trail limit never cuts the smoothing below this (seconds)
        # invert: scroll opposite to the system's natural-scrolling setting
        # on_top: keep the window above others
        self.apply(GENERAL | self.store.general() | given)
        self.lock = threading.Lock()
        self.mice: dict[str, Mouse] = {}  # the mice being driven now, by name
        self.version = 0            # goes up whenever a mouse comes or goes
        self.smooth_now = self.smooth  # the smoothing in effect, written by a mouse's thread for the UI
        self.trailing = 0.0         # how far the page trails the wheel now (mm), likewise
        self.stats = Stats(1)       # figures for the mouse that last scrolled, likewise
        self.active: str | None = None  # and its name

    def apply(self, values: dict) -> None:
        """Take general settings in the units they are saved in (see GENERAL)."""
        self.ratio = values["ratio"]
        self.smooth, self.floor = values["smooth"] / 1000, values["floor"] / 1000
        self.trail = values["trail"] or None
        self.invert, self.on_top = values["invert"], values["on_top"]

    def values(self) -> dict:
        return {"ratio": self.ratio, "smooth": self.smooth * 1000,
                "trail": self.trail or 0, "floor": self.floor * 1000,
                "invert": self.invert, "on_top": self.on_top}

    def attach(self, wheel: Wheel) -> Mouse | None:
        """A mouse has been connected: work out its settings and list it. None if a
        mouse of that name is being driven already."""
        with self.lock:
            name = wheel.dev.name
            if name in self.mice:
                return None
            mouse = self.mice[name] = Mouse(wheel, self.given_force)
            self.version += 1
            return mouse

    def detach(self, mouse: Mouse) -> None:
        with self.lock:
            if self.mice.get(mouse.name) is mouse:
                del self.mice[mouse.name]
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


def pump(wheel: Wheel, scroller: Scroller, mouse: Mouse, verbose: bool,
         settings: Settings, stop: threading.Event) -> None:
    """Read wheel notifications and emit scroll events until stopped or the device goes away."""
    stats = Stats(wheel.counts_per_rotation)
    while not stop.is_set():
        counts = wheel.read(4 if scroller.busy else 100)
        now = time.monotonic()
        stats.update(counts, now)
        if counts:
            settings.stats, settings.active = stats, mouse.name  # the window shows this mouse
        # The speed the smoothing goes by: the steady reading, unless the quick one says
        # the wheel is already going much faster (the start of a flick, which the
        # steady reading is slow to see).
        fast = stats.quick if stats.quick > QUICK_MARGIN * stats.speed else stats.speed
        scroller.speed = fast * wheel.counts_per_rotation
        # The window's sliders: pass a new setting on to the mouse, one at a time and
        # not on every pixel of a drag.
        if now - wheel.sent >= FORCE_PAUSE:
            if mouse.force != wheel.force:
                wheel.set_force(mouse.force, now)
            elif mouse.hires != wheel.hires:
                wheel.set_hires(mouse.hires, now)
            elif mouse.dpi != wheel.dpi and mouse.dpi:
                wheel.set_dpi(mouse.dpi, now)
        mouse.saving = wheel.saving(now) or (mouse.force, mouse.hires, mouse.dpi) != (
            wheel.force, wheel.hires, wheel.dpi)
        if counts and verbose:
            print(f"    {now - scroller.t0:9.3f}  {mouse.name}  wheel {counts:+4d}")
        if counts:
            if not scroller.busy:
                scroller.last_tick = now
            scroller.wheel(counts, now)
        if scroller.busy and now - scroller.last_tick >= TICK:
            scroller.tick(now)


def drive(path: bytes, info: dict, poster, screen, sign: int, verbose: bool,
          settings: Settings, stop: threading.Event, retry: dict) -> None:
    """One device's thread: if it is a mouse this can drive, drive it until stopped or
    it goes away."""
    h = hid.device()
    try:
        h.open_path(path)
    except OSError:
        return
    mouse = None
    try:
        dev, answered = open_mouse(h, info)
        if dev is None:
            if answered:
                retry[path] = time.monotonic() + RETRY[1]  # not a mouse for this
            return
        wheel = Wheel(dev)
        mouse = settings.attach(wheel)
        if mouse is None:
            retry[path] = time.monotonic() + RETRY[1]  # that mouse is being driven already
            return
        wheel.force, wheel.hires, wheel.dpi = mouse.force, mouse.hires, mouse.dpi
        wheel.configure()
        print(f"# {dev.name}: {wheel.describe()}"
              + ("" if wheel.tunable else "; this mouse's ratchet is only on or off"))
        print(f"# {dev.name}: {wheel.multiplier} counts/notch x {wheel.ratchets} notches = "
              f"{wheel.counts_per_rotation} counts/rotation; wheel {wheel.diameter_mm} mm "
              f"across, {wheel.circumference_mm:.1f} mm around")
        scroller = Scroller(poster, screen, wheel.circumference_mm / wheel.counts_per_rotation,
                            settings, sign)
        pump(wheel, scroller, mouse, verbose, settings, stop)
        release(wheel)  # stopped: hand the wheel back
    except (OSError, ValueError, HidppTimeout, HidppError) as e:
        if mouse is not None:
            print(f"lost {mouse.name} ({e})")
    finally:
        if mouse is not None:
            settings.detach(mouse)
        try:
            h.close()
        except (OSError, ValueError):
            pass


def release(wheel: Wheel) -> None:
    """Hand the wheel's reports back to the OS."""
    try:
        wheel.restore()
        print(f"# {wheel.dev.name} handed back: {wheel.describe()}")
    except (OSError, ValueError, HidppTimeout, HidppError) as e:
        print(f"warning: could not hand back {wheel.dev.name}'s wheel ({e}). Power-cycle "
              f"the mouse if the wheel is unresponsive.", file=sys.stderr)


def warn_options_plus() -> None:
    if options_plus_running():
        print("warning: Logi Options+ is running. It also receives the diverted wheel reports "
              "and posts its own scroll events (double scrolling), and may reset the wheel "
              "mode. Quit it while this runs.", file=sys.stderr)


def on_term(signum, frame):
    raise KeyboardInterrupt


def cmd_scroll(args) -> None:
    given = {key: getattr(args, key) for key in LIMITS if getattr(args, key) is not None}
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
    settings = Settings(Store(CONFIG), given)
    print(f"# settings are kept in {CONFIG}")
    stop = threading.Event()
    if args.ui:
        run_with_ui(args, poster, settings, stop)
    else:
        signal.signal(signal.SIGTERM, on_term)
        control(args, poster, settings, stop)


def control(args, poster, settings: Settings, stop: threading.Event) -> None:
    """Drive every usable mouse, as they come and go, until stop is set; the wheels are
    handed back on the way out."""
    screen = Screen()
    natural = system_natural_scrolling()  # settings.invert turns it round
    sign = -1 if natural else 1
    print(f"# system scrolling is {'natural' if natural else 'traditional'}; ctrl-c to stop")
    threads: dict[bytes, threading.Thread] = {}  # by device path
    retry: dict[bytes, float] = {}  # by device path: not to be tried again before this time
    open_shared()
    try:
        while not stop.is_set():
            now = time.monotonic()
            for info in hid.enumerate(LOGITECH_VID, 0):
                path = info["path"]
                if info["usage_page"] not in HIDPP_USAGE_PAGES or retry.get(path, 0) > now:
                    continue
                if path in threads and threads[path].is_alive():
                    continue
                retry[path] = now + RETRY[0]
                threads[path] = threading.Thread(
                    target=drive, args=(path, info, poster, screen, sign, args.verbose,
                                        settings, stop, retry))
                threads[path].start()
            stop.wait(SCAN_EVERY)
    except KeyboardInterrupt:
        pass
    finally:
        stop.set()
        for thread in threads.values():
            thread.join(5)


# ---------------------------------------------------------------- ui

def gear() -> str:
    points = []
    for tooth in range(8):  # each tooth: up its flank, across its top, down, along the rim
        for turn, radius in ((-0.21, 7.0), (-0.12, 9.6), (0.12, 9.6), (0.21, 7.0)):
            angle = (tooth + turn) * math.pi / 4
            points.append(f"{12 + radius * math.cos(angle):.2f} {12 + radius * math.sin(angle):.2f}")
    return f'<path d="M{" L".join(points)} Z"/><circle cx="12" cy="12" r="3.2"/>'


# The icons of the window's pages, as the insides of 24 x 24 SVG drawings: a gear, and
# mice as seen from above (the MX Vertical from the side). Outlines only; the bolder
# stroke of class "w" is the wheel.
ICONS = {
    "general": gear(),
    # Tall, with the thumb rest sweeping out to the left and the thumb wheel on it.
    "master": '<path d="M10 2.5 H15.5 C18.5 2.5 20 4.5 20 8 V15.5 C20 19 18 21.5 15 21.5 H11 '
              'C9 21.5 7.8 20.8 7 19.5 C4 19 2.5 17.5 2.5 15 C2.5 12.8 4.2 11.6 6.8 11.2 '
              'V7 C6.8 4.2 8 2.5 10 2.5 Z"/><path class="w" d="M13.4 5.6 V9.2"/>'
              '<path d="M4.7 14.9 L6.6 14.2"/>',
    # Small and symmetrical.
    "anywhere": '<rect x="7" y="4.5" width="10" height="15.5" rx="5"/>'
                '<path class="w" d="M12 7.4 V10.6"/>',
    # From the side: a tall slanted grip on a flat base.
    "vertical": '<path d="M8.5 3 C11.5 2 14.5 3.5 16.5 7.5 C18.5 11.5 20 15 20 18 '
                'C20 19.6 19 20.5 17.5 20.5 H6 C4.6 20.5 4 19.6 4 18.5 C4 16 6 14.5 6.2 11 '
                'C6.4 7.5 6.5 4 8.5 3 Z"/><path class="w" d="M14.4 7.4 L15.9 10.6"/>',
    "mouse": '<rect x="6" y="2.5" width="12" height="19" rx="6"/>'
             '<path class="w" d="M12 5.8 V9.4"/>',
}


def icon_svg(page: str, colour: str) -> str:
    """The SVG for a page's icon, going by the page's name."""
    kind = page.lower()
    kind = "general" if page == "General" else next(
        (k for k in ("master", "anywhere", "vertical") if k in kind), "mouse")
    return ('<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24">'
            f'<g fill="none" stroke="{colour}" stroke-width="1.5" stroke-linejoin="round" '
            f'stroke-linecap="round"><style>.w{{stroke-width:2.2}}</style>{ICONS[kind]}</g></svg>')


class Panel:
    """The settings window: a list of pages down the left (General, then one for each
    connected mouse), and the page picked on the right."""

    SELECTED = "systemSelectedContentBackgroundColor"

    def __init__(self, settings: Settings, stop: threading.Event):
        import tkinter as tk
        from tkinter import ttk

        self.tk, self.ttk = tk, ttk
        self.settings, self.stop = settings, stop
        root = self.root = tk.Tk()
        root.title("logi scroll")
        root.resizable(False, False)
        root.protocol("WM_DELETE_WINDOW", stop.set)
        self.side = ttk.Frame(root, padding=(10, 12))
        self.side.grid(row=0, column=0, sticky="ns")
        ttk.Separator(root, orient="vertical").grid(row=0, column=1, sticky="ns")
        self.body = ttk.Frame(root, padding=(18, 14))
        self.body.grid(row=0, column=2, sticky="nsew")
        self.items: dict[str, tk.Frame] = {}   # the list down the left, by page name
        self.parts: dict = {}                  # each one's icon and label
        self.icons: dict[str, str] = {}        # icon images made so far, by their SVG
        self.icon_dir = tempfile.TemporaryDirectory()  # where the system reads them from
        self.pages: dict[str, ttk.Frame] = {}  # and the pages
        self.picked = "General"
        self.notes: dict = {}  # by mouse: shows or clears its page's "Saving..." note
        self.version = -1  # the list of mice the window shows

        page = self.add_page("General")
        v = settings.values()
        self.ratio = tk.DoubleVar(value=v["ratio"])
        self.smooth = tk.DoubleVar(value=v["smooth"])
        self.floor = tk.DoubleVar(value=v["floor"])
        # The trail slider's last step past the range means no limit.
        self.trail = tk.DoubleVar(value=v["trail"] or TRAIL_RANGE[1] + 1)
        self.texts = {name: tk.StringVar() for name in ("ratio", "smooth", "floor", "trail")}
        rows = ttk.Frame(page)
        rows.grid(row=0, column=0, sticky="w")
        sliders = (("Ratio", self.ratio, RATIO_RANGE, "ratio"),
                   ("Smoothing", self.smooth, SMOOTH_RANGE, "smooth"),
                   ("Smoothing floor", self.floor, FLOOR_RANGE, "floor"),
                   ("Trail", self.trail, (TRAIL_RANGE[0], TRAIL_RANGE[1] + 1), "trail"))
        for at, (name, var, span, text) in enumerate(sliders):
            self.slider(rows, at, name, var, span, self.texts[text], self.changed)
        self.invert = tk.BooleanVar(value=v["invert"])
        ttk.Checkbutton(page, text="Invert direction", variable=self.invert,
                        command=self.changed).grid(row=1, column=0, sticky="w", pady=(8, 0))
        self.on_top = tk.BooleanVar(value=v["on_top"])
        ttk.Checkbutton(page, text="Keep this window on top", variable=self.on_top,
                        command=self.changed).grid(row=2, column=0, sticky="w")
        self.stats = tk.StringVar()
        ttk.Label(page, textvariable=self.stats, foreground="gray", justify="left",
                  font="TkFixedFont").grid(row=3, column=0, sticky="w", pady=(12, 0))
        self.last = self.apply()  # the values last shown; what differs later gets saved
        self.poll()
        # Every page is as big as the General one, so the window keeps its size.
        root.update_idletasks()
        self.body.columnconfigure(0, minsize=page.winfo_reqwidth())
        self.body.rowconfigure(0, minsize=page.winfo_reqheight())
        self.side.columnconfigure(0, minsize=170)

    def slider(self, rows, at: int, name: str, var, span, text, command) -> None:
        ttk = self.ttk
        ttk.Label(rows, text=name).grid(row=at, column=0, sticky="w", pady=3)
        ttk.Scale(rows, variable=var, from_=span[0], to=span[1], length=210,
                  command=lambda _: command()).grid(row=at, column=1, padx=10)
        ttk.Label(rows, textvariable=text, width=9).grid(row=at, column=2, sticky="w")

    # ---- the list of pages

    def add_page(self, name: str):
        tk = self.tk
        item = tk.Frame(self.side, padx=8, pady=4)
        icon = tk.Label(item)
        icon.pack(side="left")
        label = tk.Label(item, text=name, anchor="w", padx=7)
        label.pack(side="left", fill="x", expand=True)
        for widget in (item, icon, label):
            widget.bind("<Button-1>", lambda _: self.pick(name))
        self.items[name] = item
        self.parts[name] = (icon, label)
        self.plain = (label.cget("background"), label.cget("foreground"))
        page = self.pages[name] = self.ttk.Frame(self.body)
        self.arrange()
        return page

    def icon(self, page: str, colour: str) -> str:
        """The image of a page's icon in a colour; "" if it can't be made.

        Drawn from SVG by the system (an "nsimage"), so it is sharp on any display,
        which a Tk drawing isn't.
        """
        red, green, blue = (c >> 8 for c in self.root.winfo_rgb(colour))
        svg = icon_svg(page, f"#{red:02x}{green:02x}{blue:02x}")
        if svg not in self.icons:
            path = Path(self.icon_dir.name) / f"{len(self.icons)}.svg"
            path.write_text(svg)
            try:
                self.icons[svg] = self.root.tk.call(
                    "image", "create", "nsimage", "-source", str(path), "-as", "file",
                    "-width", 22, "-height", 22)
            except self.tk.TclError:
                self.icons[svg] = ""
        return self.icons[svg]

    def remove_page(self, name: str) -> None:
        self.items.pop(name).destroy()
        self.parts.pop(name)
        self.notes.pop(name, None)
        self.pages.pop(name).destroy()
        self.arrange()

    def arrange(self) -> None:
        """Lay the list out: General, a gap, then the mice in name order."""
        names = ["General"] + sorted(name for name in self.items if name != "General")
        if self.picked not in self.items:
            self.picked = "General"
        for at, name in enumerate(names):
            self.items[name].grid(row=at, column=0, sticky="ew", pady=(14 if at == 1 else 1, 1))
        self.pick(self.picked)

    def pick(self, name: str) -> None:
        self.picked = name
        for other, item in self.items.items():
            on = other == name
            icon, label = self.parts[other]
            back = self.SELECTED if on else self.plain[0]
            front = "white" if on else self.plain[1]
            for widget in (item, icon, label):
                widget.configure(background=back)
            label.configure(foreground=front)
            icon.configure(image=self.icon(other, front))
            if on:
                self.pages[other].grid(row=0, column=0, sticky="nsew")
            else:
                self.pages[other].grid_remove()

    # ---- the General page

    def apply(self) -> dict:
        """Pass what the General page says on to the settings; returns it."""
        trail = round(self.trail.get() * 2) / 2  # steps of half a millimetre
        v = {"ratio": round(round(self.ratio.get() / 0.05) * 0.05, 2),
             "smooth": float(round(self.smooth.get())),
             "trail": trail if trail <= TRAIL_RANGE[1] else 0,  # the last step: no limit
             "floor": float(round(self.floor.get())),
             "invert": self.invert.get(),
             "on_top": self.on_top.get()}
        self.settings.apply(v)
        self.texts["ratio"].set(f"\u00d7{v['ratio']:.2f}")
        self.texts["smooth"].set(f"{v['smooth']:.0f} ms" if v["smooth"] else "off")
        self.texts["trail"].set(f"{v['trail']:g} mm" if v["trail"] else "no limit")
        self.texts["floor"].set(f"{v['floor']:.0f} ms" if v["floor"] else "none")
        self.root.attributes("-topmost", v["on_top"])
        return v

    def changed(self) -> None:
        """Something on the General page was changed: apply it, and save it."""
        v = self.apply()
        changes = {key: v[key] for key in v if v[key] != self.last[key]}
        self.last = v
        if changes:
            self.settings.store.save(changes)

    # ---- a mouse's page

    def mouse_page(self, mouse: Mouse) -> None:
        """A page for a mouse, with what that mouse has: the force, the wheel's
        resolution, the pointer's DPI."""
        tk, ttk = self.tk, self.ttk
        page = self.add_page(mouse.name)
        note = tk.StringVar()
        ttk.Label(page, textvariable=note, foreground="gray").grid(
            row=1, column=0, sticky="sw", pady=(12, 0))
        page.rowconfigure(1, weight=1)  # the note sits at the bottom of the page
        shown_until = [0.0]

        def save(key: str, value) -> None:
            if getattr(mouse, key) != value:
                setattr(mouse, key, value)  # the mouse's thread sends it to the mouse
                mouse.saving = True
                shown_until[0] = time.monotonic() + SAVING_SHOWN

        def saving() -> None:
            note.set("Saving\u2026" if mouse.saving or time.monotonic() < shown_until[0] else "")

        self.notes[mouse.name] = saving

        rows = ttk.Frame(page)
        rows.grid(row=0, column=0, sticky="w")
        force, force_text = tk.DoubleVar(value=mouse.force), tk.StringVar()

        def force_changed() -> None:
            if not mouse.tunable:
                # The ratchet is only on or off: the slider has just its two ends.
                force.set(100 if force.get() >= 50 else 0)
            value = round(force.get())
            force_text.set("free-spin" if not value else
                           f"{value}%" if mouse.tunable else "ratchet")
            save("force", value)

        self.slider(rows, 0, "Force", force, (0, 100), force_text, force_changed)
        force_changed()

        ttk.Label(rows, text="Scroll resolution").grid(row=1, column=0, sticky="w", pady=3)
        hires = tk.BooleanVar(value=mouse.hires)
        choice = ttk.Frame(rows)
        choice.grid(row=1, column=1, columnspan=2, sticky="w", padx=10)
        for text, value in (("Low", False), ("High", True)):
            ttk.Radiobutton(choice, text=text, variable=hires, value=value,
                            command=lambda: save("hires", hires.get())).pack(
                side="left", padx=(0, 14))

        if mouse.dpis:
            at = tk.DoubleVar(value=mouse.dpis.index(mouse.dpi) if mouse.dpi in mouse.dpis else 0)
            dpi_text = tk.StringVar()

            def dpi_changed() -> None:
                value = mouse.dpis[min(max(round(at.get()), 0), len(mouse.dpis) - 1)]
                dpi_text.set(str(value))
                save("dpi", value)

            self.slider(rows, 2, "DPI", at, (0, len(mouse.dpis) - 1), dpi_text, dpi_changed)
            dpi_text.set(str(mouse.dpi))

    # ---- keeping up with the controller

    def poll(self) -> None:
        # Also gives Python a chance to run signal handlers while Tk owns the main thread.
        if self.stop.is_set():
            self.root.destroy()
            return
        s, st = self.settings, self.settings.stats
        if s.version != self.version:  # a mouse has come or gone
            with s.lock:
                self.version, mice = s.version, dict(s.mice)
            for name in [name for name in self.items if name != "General"]:
                if mice.get(name) is not self.shown.get(name):
                    self.remove_page(name)
            for name, mouse in mice.items():
                if name not in self.items:
                    self.mouse_page(mouse)
            self.shown = mice
        for saving in self.notes.values():
            saving()
        self.stats.set(f"{s.active or 'no mouse has scrolled yet'}\n"
                       f"wheel speed    {st.speed:5.1f} rot/s\n"
                       f"smoothing      {s.smooth_now * 1000:5.0f} ms now\n"
                       f"page trails by {s.trailing:5.1f} mm\n"
                       f"last movement  {st.peak:5.1f} rot/s peak\n"
                       f"               {st.rotations:5.2f} rotations in {st.seconds:.1f} s")
        self.root.after(33, self.poll)

    shown: dict = {}  # the mice the window has pages for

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


def add_parser(sub) -> None:
    s = sub.add_parser("scroll", help="run the wheel -> trackpad-style scroll controller",
                       description=__doc__,
                       formatter_class=argparse.RawDescriptionHelpFormatter)

    g = s.add_argument_group("scrolling feel (saved values are used where a flag isn't given)")
    g.add_argument("--ratio", type=float, default=None,
                   help="gear ratio: mm scrolled on screen per mm of travel at the wheel's "
                        "rim; 1 = a full rotation scrolls one wheel circumference "
                        f"({RATIO_RANGE[0]:g} to {RATIO_RANGE[1]:g}, default 1)")
    g.add_argument("--force", type=int, default=None,
                   help="ratchet force in percent for every mouse, 1 to 100; 0 = free-spin. "
                        "On a mouse whose ratchet is only on or off (MX Master 3S) any "
                        "value above 0 is on (default: as each mouse has it)")
    g.add_argument("--invert", action="store_true",
                   help="scroll opposite to the system's natural-scrolling setting")
    g.add_argument("--smooth", type=float, default=None,
                   help="output smoothing time constant in ms; 0 = off "
                        f"({SMOOTH_RANGE[0]} to {SMOOTH_RANGE[1]}, default 12)")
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

    g = s.add_argument_group("running and debugging")
    g.add_argument("--ui", action="store_true",
                   help="show the settings window: the general settings and live wheel "
                        "statistics, and a page for each connected mouse")
    g.add_argument("--dry-run", action="store_true",
                   help="print the scroll events instead of posting them")
    g.add_argument("--verbose", action="store_true",
                   help="print each raw wheel report")

    s.set_defaults(func=None, run=cmd_scroll)
