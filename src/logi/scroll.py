"""Turn a Logitech MX mouse wheel into a trackpad-style scroller.

1. Puts the wheel in free-spin (or ratchet, at a chosen force), disables
   SmartShift auto-switching, and diverts hi-res wheel reports to HID++ (so the
   OS never sees native wheel events).
2. Reads the raw HID++ wheel notifications.
3. Posts pixel-precise, phased ("continuous") scroll events, like a trackpad.

The page follows the wheel through a fixed gear ratio. There is no glide: when
the wheel stops, the page stops.

With --ui a small always-on-top window controls the ratchet force live.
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

SPEED_WINDOW = 0.1      # wheel speed shown in the window is measured over this long (seconds)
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

    def set_force(self, force: int) -> None:
        """0 = free-spin; 1 to 100 = ratchet on at that force."""
        self.force = force
        self.set_mode()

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
            if feat == self.hires_index and event == 1 and bool(r[4] & 1) != self.ratchet:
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

class Settings:
    """What can change while running. The UI writes, the controller reads."""

    def __init__(self, force: int, settle: bool = True):
        self.force = force    # ratchet force in percent; 0 = free-spin
        self.settle = settle  # absorb the wheel rocking into a notch when it stops
        self.stats = Stats(1)  # written by the controller for the UI to show


class Stats:
    """Figures about the wheel's movement, for the window. Speeds in rotations/s."""

    def __init__(self, counts_per_rotation: int):
        self.counts_per_rotation = counts_per_rotation
        self.recent: deque[tuple[float, int]] = deque()  # (time, counts) within the window
        self.speed = 0.0      # now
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
        while self.recent and self.recent[0][0] <= now - SPEED_WINDOW:
            self.recent.popleft()
        self.speed = (abs(sum(c for _, c in self.recent)) / SPEED_WINDOW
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
    while not stop.is_set():
        if settings.force != wheel.force:
            wheel.set_force(settings.force)
        counts = raw = wheel.read(4 if scroller.busy else 100)
        now = time.monotonic()
        stats.update(raw, now)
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
    if not 0 <= args.force <= 100:
        sys.exit("--force must be 0 (free-spin) or 1 to 100 (ratchet force).")
    poster = PrintPoster() if args.dry_run else ScrollPoster()
    if not poster.allowed():
        sys.exit("Not allowed to post input events. Grant your terminal app Accessibility in "
                 "System Settings > Privacy & Security, restart it, and retry.")
    warn_options_plus()
    settings, stop = Settings(args.force, not args.no_settle), threading.Event()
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
                wheel = Wheel(dev, settings.force)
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
    """A small always-on-top window with the ratchet force and the settle filter."""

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
        self.force = tk.DoubleVar(value=settings.force)
        self.force_text = tk.StringVar()
        ttk.Label(frame, text="Force").grid(row=0, column=0, sticky="w", pady=4)
        ttk.Scale(frame, variable=self.force, from_=0, to=100, length=240,
                  command=self.changed).grid(row=0, column=1, padx=10)
        ttk.Label(frame, textvariable=self.force_text, width=9).grid(row=0, column=2, sticky="w")
        self.settle = tk.BooleanVar(value=settings.settle)
        ttk.Checkbutton(frame, text="Absorb the wheel settling into a notch",
                        variable=self.settle, command=self.changed).grid(
            row=1, column=0, columnspan=3, sticky="w", pady=(8, 0))
        self.stats = tk.StringVar()
        ttk.Label(frame, textvariable=self.stats, foreground="gray", justify="left",
                  font="TkFixedFont").grid(row=2, column=0, columnspan=3, sticky="w",
                                           pady=(10, 0))
        self.changed()
        self.poll()

    def changed(self, _=None) -> None:
        s = self.settings
        s.settle = self.settle.get()
        s.force = round(self.force.get())
        self.force_text.set(f"{s.force}%" if s.force else "free-spin")

    def poll(self) -> None:
        # Also gives Python a chance to run signal handlers while Tk owns the main thread.
        if self.stop.is_set():
            self.root.destroy()
            return
        st = self.settings.stats
        self.stats.set(f"wheel speed    {st.speed:5.1f} rot/s\n"
                       f"last movement  {st.peak:5.1f} rot/s peak\n"
                       f"               {st.rotations:5.2f} rotations in {st.seconds:.1f} s")
        self.root.after(100, self.poll)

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
    print(f"# last settings: --force {settings.force}" + ("" if settings.settle else " --no-settle"))


def add_parser(sub) -> None:
    s = sub.add_parser("scroll", help="run the wheel -> trackpad-style scroll controller",
                       description=__doc__,
                       formatter_class=argparse.RawDescriptionHelpFormatter)

    g = s.add_argument_group("scrolling feel")
    g.add_argument("--ratio", type=float, default=1.0,
                   help="gear ratio: mm scrolled on screen per mm of travel at the wheel's "
                        "rim; 1 = a full rotation scrolls one wheel circumference "
                        "(default %(default)s)")
    g.add_argument("--force", type=int, default=0, metavar="PERCENT",
                   help="0 leaves the wheel free-spinning; 1 (lightest) to 100 (strongest) "
                        "keeps it ratcheted at that notch force, still read at full "
                        "resolution (default %(default)s)")
    g.add_argument("--invert", action="store_true",
                   help="scroll opposite to the system's natural-scrolling setting")
    g.add_argument("--ui", action="store_true",
                   help="show a small always-on-top window with a slider for --force and a "
                        "checkbox for the settle filter, applied live, plus live wheel statistics")

    g = s.add_argument_group("system tuning and debugging")
    g.add_argument("--no-settle", action="store_true",
                   help="with --force above 0, a stopping wheel rocks into a notch, and that "
                        "rocking is normally absorbed so the page doesn't twitch; this "
                        "passes it through")
    g.add_argument("--smooth", type=float, default=12.0,
                   help="output smoothing time constant in ms; 0 = off (default %(default)s)")
    g.add_argument("--dry-run", action="store_true",
                   help="print the scroll events instead of posting them")
    g.add_argument("--verbose", action="store_true",
                   help="print each raw wheel report")

    s.set_defaults(func=None, run=cmd_scroll)
