"""HID++ 2.0 explorer for Logitech mice (written for the MX Master 3S).

Subcommands:
  list     print the feature table with flags (optionally enabling hidden features)
  probe    ask the root feature directly for specific feature IDs
  hidden   read / switch feature 0x1E00 (enable hidden features)
  raw      call any function of any feature with raw parameter bytes
  ratchet  read / set SmartShift ratchet control, including the third byte
  scroll   run the wheel -> trackpad-style scroll controller
"""

from __future__ import annotations

import argparse
import ctypes
import sys
import time

import hid

LOGITECH_VID = 0x046D
HIDPP_USAGE_PAGES = (0xFF00, 0xFF43)  # USB/receiver, Bluetooth LE
REPORT_SHORT, REPORT_LONG = 0x10, 0x11
LONG_LEN = 20
SW_ID = 0x0B  # any non-zero nibble; lets us tell replies from notifications

ROOT_INDEX = 0x00
F_FEATURE_SET = 0x0001
F_DEVICE_NAME = 0x0005
F_HIDDEN = 0x1E00
F_SMARTSHIFT = 0x2110
F_SMARTSHIFT_ENH = 0x2111

FLAG_OBSOLETE, FLAG_HIDDEN, FLAG_ENGINEERING = 0x80, 0x40, 0x20
FLAG_MFG_DEACT, FLAG_COMPL_DEACT = 0x10, 0x08

# Firmware update features: never called, no override.
DFU_FEATURES = {0x00C0, 0x00C1, 0x00C2, 0x00C3, 0x00D0, 0x00D1}

# Words in a feature name that suggest it writes persistent / hardware state.
RISKY_WORDS = (
    "dfu", "reset", "manufactur", "gpio", "nvm", "non-volatile", "spi", "i2c",
    "calibrat", "oob", "config", "pairing", "deactivat", "rf test", "power mode",
    "led test", "write", "erase", "password",
)

TEST_RANGES = ((0x1800, 0x18FF), (0x1E00, 0x1EFF), (0x9000, 0x9FFF))

FEATURE_NAMES = {
    0x0000: "Root",
    0x0001: "Feature Set",
    0x0002: "Feature Info",
    0x0003: "Device FW Version",
    0x0005: "Device Name",
    0x0006: "Device Groups",
    0x0007: "Device Friendly Name",
    0x0008: "Keep Alive",
    0x0011: "Property Access",
    0x0020: "Config Change",
    0x0021: "Crypto ID",
    0x0030: "Target Software",
    0x0080: "Wireless Signal Strength",
    0x00C0: "DFU Control Legacy",
    0x00C1: "DFU Control Unsigned",
    0x00C2: "DFU Control Signed",
    0x00C3: "DFU Control Secure",
    0x00D0: "DFU",
    0x00D1: "DFU (extended)",
    0x1000: "Battery Status",
    0x1001: "Battery Voltage",
    0x1004: "Unified Battery",
    0x1010: "Charging Control",
    0x1300: "LED Control",
    0x1500: "Force Pairing",
    0x1602: "Password Authentication",
    0x1800: "Generic Test",
    0x1801: "Manufacturing Mode",
    0x1802: "Device Reset",
    0x1803: "GPIO Access",
    0x1805: "OOB State",
    0x1806: "Configurable Device Properties",
    0x1807: "Configurable Properties",
    0x1814: "Change Host",
    0x1815: "Hosts Info",
    0x1816: "BLE Pro Prepairing",
    0x1817: "Lightspeed Prepairing",
    0x1830: "Power Modes",
    0x1861: "Battery Calibration",
    0x1890: "RF Test",
    0x1891: "RF Test (BLE)",
    0x18A1: "LED Test",
    0x18B0: "Static Monitor Mode",
    0x1982: "Backlight 2",
    0x1990: "Illumination",
    0x1B00: "Reprog Controls",
    0x1B04: "Reprog Controls V4",
    0x1BC0: "Report HID Usage",
    0x1C00: "Persistent Remappable Action",
    0x1D4B: "Wireless Device Status",
    0x1DF0: "Remaining Pairing",
    0x1DF3: "eQuad DJ Debug Info",
    0x1E00: "Enable Hidden Features",
    0x1E01: "Manage Deactivatable Features",
    0x1E02: "Manage Deactivatable Features (Auth)",
    0x1E22: "SPI Direct Access",
    0x1E30: "I2C Direct Access",
    0x1EB0: "TDE Access To NVM",
    0x1F1F: "Firmware Properties",
    0x1F20: "ADC Measurement",
    0x2001: "Swap Left/Right Button",
    0x2005: "Button Swap Cancel",
    0x2006: "Pointer Axis Orientation",
    0x2100: "Vertical Scrolling",
    0x2110: "SmartShift",
    0x2111: "SmartShift Enhanced",
    0x2120: "Hi-Res Scrolling",
    0x2121: "Hi-Res Wheel",
    0x2130: "Low-Res Wheel",
    0x2150: "Thumb Wheel",
    0x2200: "Mouse Pointer",
    0x2201: "Adjustable DPI",
    0x2202: "Extended Adjustable DPI",
    0x2205: "Pointer Motion Scaling",
    0x2250: "Analysis Mode",
    0x2251: "Mouse Wheel Analytics",
    0x2400: "Hybrid Tracking",
    0x40A0: "Fn Inversion",
    0x40A3: "Fn Inversion (multi-host)",
    0x4521: "Disable Keys",
    0x4531: "Multi-Platform",
    0x6501: "Gestures 2",
    0x8060: "Report Rate",
    0x8100: "Onboard Profiles",
    0x9001: "PMW3816/PMW3826 Sensor Test",
    0x9203: "MLX90393 Multi-Sensor Test",
    0x9205: "MLX903xx Sensor Test",
    0x9300: "Force Sensing Button Test",
}

HIDPP2_ERRORS = {
    1: "Unknown", 2: "InvalidArgument", 3: "OutOfRange", 4: "HWError",
    5: "LogitechInternal", 6: "InvalidFeatureIndex", 7: "InvalidFunctionID",
    8: "Busy", 9: "Unsupported",
}


class HidppError(Exception):
    def __init__(self, code: int, proto: int):
        self.code, self.proto = code, proto
        name = HIDPP2_ERRORS.get(code, "?") if proto == 2 else "HID++ 1.0 error"
        super().__init__(f"device returned error 0x{code:02X} ({name})")


class HidppTimeout(Exception):
    pass


def hexs(data) -> str:
    return " ".join(f"{b:02X}" for b in data)


def in_test_range(fid: int) -> bool:
    return any(lo <= fid <= hi for lo, hi in TEST_RANGES)


def feature_name(fid: int) -> str:
    return FEATURE_NAMES.get(fid, "?")


def is_risky(fid: int) -> bool:
    name = FEATURE_NAMES.get(fid, "").lower()
    return in_test_range(fid) and any(w in name for w in RISKY_WORDS)


class Device:
    def __init__(self, handle, index: int, info: dict):
        self.h, self.index, self.info = handle, index, info
        self.name = info.get("product_string") or "?"
        self._cache: dict[int, tuple[int, int, int]] = {}

    def send(self, feat_index: int, fn: int, params: bytes = b"") -> int:
        """Send one long HID++ 2.0 request without waiting for the reply.

        Returns the function byte the reply will carry.
        """
        fn_byte = ((fn & 0x0F) << 4) | SW_ID
        msg = bytes([REPORT_LONG, self.index, feat_index, fn_byte]) + bytes(params)
        self.h.write(msg.ljust(LONG_LEN, b"\x00"))
        return fn_byte

    def request(self, feat_index: int, fn: int, params: bytes = b"", timeout: float = 2.0) -> bytes:
        """Send one long HID++ 2.0 request, return the 16 reply parameter bytes."""
        if len(params) > 16:
            raise ValueError("at most 16 parameter bytes fit in a long report")
        fn_byte = self.send(feat_index, fn, params)
        deadline = time.monotonic() + timeout
        while (left := deadline - time.monotonic()) > 0:
            r = bytes(self.h.read(64, max(1, int(left * 1000))))
            if len(r) < 6 or r[0] not in (REPORT_SHORT, REPORT_LONG) or r[1] != self.index:
                continue
            if r[2] == feat_index and r[3] == fn_byte:
                return r[4:]
            if r[2] in (0xFF, 0x8F) and r[3] == feat_index and r[4] == fn_byte:
                raise HidppError(r[5], 2 if r[2] == 0xFF else 1)
        raise HidppTimeout("no reply (is the mouse awake? move it and retry)")

    def ping(self, timeout: float) -> tuple[int, int] | None:
        try:
            r = self.request(ROOT_INDEX, 1, bytes([0, 0, 0xA5]), timeout)
        except (HidppError, HidppTimeout):
            return None
        return (r[0], r[1]) if r[2] == 0xA5 else None

    def get_feature(self, fid: int) -> tuple[int, int, int] | None:
        """Root.getFeature -> (index, flags, version), or None if absent."""
        if fid == 0:
            return (0, 0, 0)
        if fid not in self._cache:
            r = self.request(ROOT_INDEX, 0, bytes([fid >> 8, fid & 0xFF]))
            if r[0] == 0:
                return None
            self._cache[fid] = (r[0], r[1], r[2])
        return self._cache[fid]

    def call(self, fid: int, fn: int, params: bytes = b"") -> bytes:
        if fid in DFU_FEATURES:
            raise PermissionError(f"0x{fid:04X} is a firmware-update feature; refusing to call it")
        feat = self.get_feature(fid)
        if feat is None:
            raise LookupError(f"feature 0x{fid:04X} is not present on this device")
        return self.request(feat[0], fn, params)

    def read_name(self) -> str:
        try:
            n = self.call(F_DEVICE_NAME, 0)[0]
            out = b""
            while len(out) < n:
                out += self.call(F_DEVICE_NAME, 1, bytes([len(out)]))[: n - len(out)]
            return out.decode("utf-8", "replace")
        except (HidppError, HidppTimeout, LookupError):
            return self.name


def open_shared() -> None:
    """macOS: hidapi seizes devices by default, which would freeze the pointer."""
    if sys.platform == "darwin":
        try:
            ctypes.CDLL(hid.__file__).hid_darwin_set_open_exclusive(0)
        except (OSError, AttributeError):
            pass


def find_devices() -> list[Device]:
    open_shared()
    paths: dict[bytes, dict] = {}
    for info in hid.enumerate(LOGITECH_VID, 0):
        if info["usage_page"] in HIDPP_USAGE_PAGES:
            paths.setdefault(info["path"], info)
    found = []
    for path, info in paths.items():
        h = hid.device()
        try:
            h.open_path(path)
        except OSError as e:
            print(f"warning: cannot open {info['product_string']}: {h.error() or e}",
                  file=sys.stderr)
            continue
        # 0xFF = the device itself (Bluetooth/USB); 1..6 = slots behind a receiver.
        for index in (0xFF, 1, 2, 3, 4, 5, 6):
            dev = Device(h, index, info)
            proto = dev.ping(1.5 if index == 0xFF else 0.4)
            if proto:
                dev.name = dev.read_name()
                dev.proto = proto
                found.append(dev)
                if index == 0xFF:
                    break
    return found


def open_device(match: str) -> Device:
    devs = find_devices()
    if not devs:
        sys.exit("No HID++ 2.0 device answered. If the open failed with 'not permitted', grant "
                 "your terminal app Input Monitoring in System Settings > Privacy & Security "
                 "and restart it. Otherwise wake the mouse (move it) and retry.")
    hits = [d for d in devs if match.lower() in d.name.lower()]
    if len(hits) != 1:
        print(f"Devices found (wanted exactly one matching {match!r}):", file=sys.stderr)
        for d in devs:
            print(f"  {d.name}  (device index 0x{d.index:02X})", file=sys.stderr)
        sys.exit(1)
    d = hits[0]
    print(f"# {d.name}  pid=0x{d.info['product_id']:04X}  index=0x{d.index:02X}  "
          f"HID++ {d.proto[0]}.{d.proto[1]}")
    return d


# ---------------------------------------------------------------- commands

def flag_names(flags: int) -> list[str]:
    names = []
    for bit, n in ((FLAG_OBSOLETE, "OBSOLETE"), (FLAG_HIDDEN, "HIDDEN"),
                   (FLAG_ENGINEERING, "ENGINEERING"), (FLAG_MFG_DEACT, "mfg-deact"),
                   (FLAG_COMPL_DEACT, "compl-deact")):
        if flags & bit:
            names.append(n)
    if flags & 0x07:
        names.append(f"reserved=0x{flags & 0x07:X}")
    return names


def set_hidden(dev: Device, enable: bool) -> bool:
    """Returns False if the device has no 0x1E00."""
    if dev.get_feature(F_HIDDEN) is None:
        return False
    dev.call(F_HIDDEN, 1, bytes([1 if enable else 0]))
    return True


def get_hidden(dev: Device) -> int | None:
    if dev.get_feature(F_HIDDEN) is None:
        return None
    return dev.call(F_HIDDEN, 0)[0]


def cmd_list(dev: Device, args) -> None:
    if args.hidden:
        if set_hidden(dev, True):
            print(f"# 0x1E00 present: hidden features enabled (state now {get_hidden(dev)})")
        else:
            print("# 0x1E00 not present: cannot enable hidden features")
    count = dev.call(F_FEATURE_SET, 0)[0]
    print(f"# {count} features (+ root)\n")
    print(f"{'idx':>4}  {'id':<6}  {'ver':>3}  {'flags':<5} {'name':<38} notes")
    interesting = []
    for i in range(count + 1):
        r = dev.call(F_FEATURE_SET, 1, bytes([i]))
        fid, flags, ver = (r[0] << 8) | r[1], r[2], r[3]
        known = fid in FEATURE_NAMES
        notes = flag_names(flags)
        if in_test_range(fid):
            notes.append("test/mfg-range" if known else "UNKNOWN-ID-IN-TEST/MFG-RANGE")
        if fid in DFU_FEATURES:
            notes.append("firmware-update(blocked)")
        elif is_risky(fid):
            notes.append("risky(blocked without --force)")
        mark = bool(flags & (FLAG_HIDDEN | FLAG_ENGINEERING)) or (in_test_range(fid) and not known)
        if mark:
            interesting.append(fid)
        print(f"{i:>4}  0x{fid:04X}  {ver:>3}  0x{flags:02X}  {feature_name(fid):<38} "
              f"{', '.join(notes)}{'   <<<' if mark else ''}")
    print(f"\n# {len(interesting)} hidden/engineering/unknown-test entries"
          + (": " + ", ".join(f"0x{f:04X}" for f in interesting) if interesting else ""))


def cmd_probe(dev: Device, args) -> None:
    for fid in args.features:
        feat = dev.get_feature(fid)
        if feat is None:
            print(f"0x{fid:04X}  ABSENT   ({feature_name(fid)})")
        else:
            idx, flags, ver = feat
            print(f"0x{fid:04X}  PRESENT  index={idx} version={ver} flags=0x{flags:02X} "
                  f"[{', '.join(flag_names(flags)) or '-'}]  ({feature_name(fid)})")


def cmd_hidden(dev: Device, args) -> None:
    state = get_hidden(dev)
    if state is None:
        print("0x1E00 (Enable Hidden Features) is not present")
        return
    print(f"hidden features state: {state}")
    if args.state != "status":
        set_hidden(dev, args.state == "on")
        print(f"hidden features state now: {get_hidden(dev)}")


def check_raw_allowed(args) -> None:
    fid = args.feature
    if fid in DFU_FEATURES:
        sys.exit(f"refused: 0x{fid:04X} ({feature_name(fid)}) is a firmware-update feature")
    if is_risky(fid) and not args.force:
        sys.exit(f"refused: 0x{fid:04X} ({feature_name(fid)}) looks like a test feature that "
                 f"writes device state. Pass --force if you really mean it.")


def cmd_raw(dev: Device, args) -> None:
    fid = args.feature
    check_raw_allowed(args)
    if in_test_range(fid) and fid not in FEATURE_NAMES:
        print(f"warning: 0x{fid:04X} is an unknown feature in a test/manufacturing range",
              file=sys.stderr)
    params = parse_hex_bytes(args.params)
    print(f"-> 0x{fid:04X} fn {args.function}  params [{hexs(params)}]")
    print(f"<- {hexs(dev.call(fid, args.function, params))}")


def cmd_ratchet(dev: Device, args) -> None:
    fid = args.feature
    if fid is None:
        fid = next((f for f in (F_SMARTSHIFT_ENH, F_SMARTSHIFT) if dev.get_feature(f)), None)
        if fid is None:
            sys.exit("neither 0x2111 nor 0x2110 is present")
    # (get function, set function, meaning of 3rd byte)
    get_fn, set_fn, third = {
        F_SMARTSHIFT_ENH: (1, 2, "tunable torque"),
        F_SMARTSHIFT: (0, 1, "auto-disengage default"),
    }[fid]
    print(f"using 0x{fid:04X} {feature_name(fid)} (3rd byte documented as: {third})")
    if fid == F_SMARTSHIFT_ENH:
        c = dev.call(fid, 0)
        print(f"capabilities: {hexs(c[:4])}  (caps=0x{c[0]:02X} tunable-torque={bool(c[0] & 1)} "
              f"autoDisengageDefault={c[1]} defaultTorque={c[2]} maxForce={c[3]})")

    def show(label: str) -> None:
        r = dev.call(fid, get_fn)
        print(f"{label}: {hexs(r[:3])}  (wheelMode={r[0]} autoDisengage={r[1]} third={r[2]})")

    show("current")
    if args.third is None:
        return
    params = bytes([args.mode, args.auto, args.third])
    print(f"set -> [{hexs(params)}]")
    print(f"reply: {hexs(dev.call(fid, set_fn, params)[:3])}")
    show("now    ")


# ---------------------------------------------------------------- cli

def hex_id(s: str) -> int:
    v = int(s, 16)
    if not 0 <= v <= 0xFFFF:
        raise argparse.ArgumentTypeError("feature ID must be 0x0000-0xFFFF")
    return v


def byte_val(s: str) -> int:
    v = int(s, 0)
    if not 0 <= v <= 0xFF:
        raise argparse.ArgumentTypeError("must be 0-255")
    return v


def fn_num(s: str) -> int:
    v = int(s, 0)
    if not 0 <= v <= 15:
        raise argparse.ArgumentTypeError("function number must be 0-15")
    return v


def parse_hex_bytes(tokens: list[str]) -> bytes:
    out = b""
    for t in tokens:
        t = t.lower().removeprefix("0x").replace(",", "")
        out += bytes.fromhex(t if len(t) % 2 == 0 else "0" + t)
    return out


def main() -> None:
    p = argparse.ArgumentParser(prog="logi", description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--device", default="MX Master",
                   help="substring of the device name to use (default: %(default)r)")
    sub = p.add_subparsers(dest="cmd", required=True)

    s = sub.add_parser("list", help="print the feature table with flags")
    s.add_argument("--hidden", action="store_true",
                   help="enable hidden features via 0x1E00 first, if present")
    s.set_defaults(func=cmd_list)

    s = sub.add_parser("probe", help="ask the root feature for specific feature IDs")
    s.add_argument("features", nargs="+", type=hex_id, metavar="ID", help="hex, e.g. 0x2111")
    s.set_defaults(func=cmd_probe)

    s = sub.add_parser("hidden", help="read or switch 0x1E00 (enable hidden features)")
    s.add_argument("state", nargs="?", choices=("on", "off", "status"), default="status")
    s.set_defaults(func=cmd_hidden)

    s = sub.add_parser("raw", help="raw call: FEATURE(hex) FUNCTION [hex param bytes...]")
    s.add_argument("feature", type=hex_id)
    s.add_argument("function", type=fn_num)
    s.add_argument("params", nargs="*", help="hex bytes, e.g. 02 00 1e  or  02001e")
    s.add_argument("--force", action="store_true",
                   help="allow risky test features (never firmware update)")
    s.set_defaults(func=cmd_raw)

    s = sub.add_parser("ratchet", help="read ratchet control; set it when THIRD is given")
    s.add_argument("third", nargs="?", type=byte_val, help="value for the third byte (0-255)")
    s.add_argument("--mode", type=byte_val, default=2,
                   help="wheel mode byte: 1=freespin 2=ratchet 0=unchanged (default 2)")
    s.add_argument("--auto", type=byte_val, default=0,
                   help="auto-disengage byte, 0=unchanged (default 0)")
    s.add_argument("--feature", type=hex_id, choices=(F_SMARTSHIFT, F_SMARTSHIFT_ENH),
                   help="force 0x2110 or 0x2111 (default: 0x2111 if present)")
    s.set_defaults(func=cmd_ratchet)

    from . import scroll
    scroll.add_parser(sub)

    args = p.parse_args()
    if args.cmd == "scroll":
        args.run(args)  # long-running; manages its own connection
        return
    if args.cmd == "raw":
        check_raw_allowed(args)  # refuse before touching the device
    dev = open_device(args.device)
    try:
        args.func(dev, args)
    except (HidppError, HidppTimeout, LookupError, PermissionError) as e:
        sys.exit(f"error: {e}")
    finally:
        dev.h.close()
