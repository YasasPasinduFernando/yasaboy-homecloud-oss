#!/usr/bin/env python3
"""
Yasaboy HomeCloud — Physical LCD Backlight & Safe Conditional Wake Daemon

Root Cause Solved:
  X11 DPMS off wakes immediately on any XTestFakeInput remote event from `voxl`,
  even when callers ignore Virtual core XTEST in xinput watchers. This daemon
  controls hardware backlight illumination directly via sysfs
  (`/sys/class/backlight/intel_backlight/brightness`), keeping CRTC `eDP-1` and
  X11 MIT-SHM streaming at full 60 FPS across HD/FHD switches without waking on
  remote input.

Modes & Policies:
  - on         : LCD backlight restored to saved positive brightness; zero evdev grabs.
  - auto_off   : LCD off after physical inactivity while HomeCloud viewer active;
                 ordinary physical input or deliberate wake restores ON.
  - locked_off : Explicit Privacy Lock (`Turn Display OFF Now`) or post-disconnect
                 lock; ordinary Host keyboard/touchpad events do NOT wake LCD.
                 Wakes on UI Display ON, Power button short press, Brightness Up /
                 Display Toggle, or Ctrl+Alt+W / Ctrl+Alt+F1..F6. On final remote
                 viewer disconnect (> 5s grace), turns OFF if ON or keeps OFF.

Privileged Access & Recovery:
  - Exposes a fixed-verb Unix domain socket (`/run/homecloud-display/control.sock`,
    mode 0660 root:homecloud) so `NoNewPrivileges=true` services (`voxl`) never touch
    sysfs paths or evdev nodes directly.
  - `--emergency-restore` (run by systemd `ExecStopPost`) unconditionally restores
    `bl_power=0`, positive saved brightness, and releases any kernel evdev grabs.
"""

from __future__ import annotations

import argparse
import ctypes
import fcntl
import glob
import json
import os
import pwd
import select
import signal
import socket
import struct
import subprocess
import sys
import time
from pathlib import Path
from typing import Dict, Optional, Set, Tuple

# Kernel ioctl & evdev constants (x86_64 Linux)
EV_SYN = 0x00
EV_KEY = 0x01
EV_REL = 0x02
EV_ABS = 0x03

KEY_W = 17
KEY_LEFTCTRL = 29
KEY_LEFTALT = 56
KEY_F1 = 59
KEY_F6 = 64
KEY_RIGHTCTRL = 97
KEY_RIGHTALT = 100
KEY_POWER = 116
KEY_BRIGHTNESSUP = 225
KEY_SWITCHVIDEOMODE = 227
KEY_DISPLAYTOGGLE = 0x1AF
KEY_A = 30
KEY_ENTER = 28

REL_X = 0x00
REL_Y = 0x01
REL_WHEEL = 0x08
REL_HWHEEL = 0x06

ABS_X = 0x00
ABS_Y = 0x01
ABS_MT_POSITION_X = 0x35
ABS_MT_POSITION_Y = 0x36
ABS_MT_TRACKING_ID = 0x39
BTN_MOUSE = 0x110
BTN_TOUCH = 0x14A

# _IOC(_IOC_READ=2, 'E', 0x06, 255) = 0x80ff4506
EVIOCGNAME_255 = 0x80FF4506
# _IOW('E', 0x90, int) = 0x40044590
EVIOCGRAB = 0x40044590
INPUT_EVENT_FMT = "qqHHi"
INPUT_EVENT_SIZE = struct.calcsize(INPUT_EVENT_FMT)

NETLINK_KOBJECT_UEVENT = 15

POWER_BTN_PATHS = (
    "/dev/input/by-path/platform-LNXPWRBN:00-event",
    "/dev/input/by-path/platform-PNP0C0C:00-event",
)


def eviocgbit(ev_type: int, nbytes: int) -> int:
    """Compute Linux EVIOCGBIT(ev, len) ioctl number."""
    return (2 << 30) | (nbytes << 16) | (ord("E") << 8) | (0x20 + ev_type)


def bit_is_set(buf: bytes, bit: int) -> bool:
    """Return True if bit index `bit` is set in an ioctl capability bitmap."""
    idx = bit // 8
    return idx < len(buf) and bool(buf[idx] & (1 << (bit % 8)))


def read_int(path: Path, default: Optional[int] = None) -> Optional[int]:
    """Read an integer from a sysfs or state file safely."""
    try:
        return int(path.read_text(encoding="utf-8").strip())
    except Exception:
        return default


def write_text_safe(path: Path, content: str) -> bool:
    """Write text to a sysfs or small state file, returning success."""
    try:
        path.write_text(content, encoding="utf-8")
        return True
    except Exception as exc:
        sys.stderr.write(f"[display-power] write failed ({path}): {exc}\n")
        return False


def write_atomic(path: Path, content: str, mode: int = 0o644) -> None:
    """Atomically persist a state or config file via temp rename."""
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    tmp.write_text(content, encoding="utf-8")
    os.chmod(tmp, mode)
    tmp.replace(path)


def sd_notify(msg: str) -> None:
    """Send READY=1 / WATCHDOG=1 notifications to systemd when NOTIFY_SOCKET is set."""
    sock_path = os.environ.get("NOTIFY_SOCKET")
    if not sock_path:
        return
    addr = ("\0" + sock_path[1:]) if sock_path.startswith("@") else sock_path
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as s:
            s.sendto(msg.encode("utf-8"), addr)
    except Exception:
        pass


def inspect_evdev_caps(fd: int) -> Tuple[str, bytes, bytes]:
    """Read evdev device name, EV_TYPE bits, and EV_KEY bits."""
    name_buf = bytearray(256)
    fcntl.ioctl(fd, EVIOCGNAME_255, name_buf)
    name = name_buf.split(b"\x00", 1)[0].decode("utf-8", errors="replace")
    ev_bits = bytearray(4)
    fcntl.ioctl(fd, eviocgbit(0, len(ev_bits)), ev_bits)
    key_bits = bytearray(96)
    if bit_is_set(ev_bits, EV_KEY):
        fcntl.ioctl(fd, eviocgbit(EV_KEY, len(key_bits)), key_bits)
    return name, bytes(ev_bits), bytes(key_bits)


def is_safe_power_button(path: str, name: str, key_bits: bytes) -> bool:
    """Strict whitelist ensuring only dedicated ACPI Power Button nodes are grabbable."""
    base = os.path.basename(path)
    if base not in ("platform-LNXPWRBN:00-event", "platform-PNP0C0C:00-event"):
        return False
    if name != "Power Button":
        return False
    return (
        bit_is_set(key_bits, KEY_POWER)
        and not bit_is_set(key_bits, KEY_W)
        and not bit_is_set(key_bits, KEY_A)
    )


def classify_passive_device(fd: int, name: str, ev_bits: bytes, key_bits: bytes) -> Optional[str]:
    """Classify an evdev device for read-only physical input or hotkey monitoring."""
    lname = name.lower()
    if any(skip in lname for skip in ("power button", "sleep button", "lid switch", "hda intel")):
        return None
    has_kbd = (
        bit_is_set(key_bits, KEY_W)
        and bit_is_set(key_bits, KEY_A)
        and bit_is_set(key_bits, KEY_ENTER)
    )
    has_ptr = bit_is_set(ev_bits, EV_REL) or bit_is_set(ev_bits, EV_ABS) or bit_is_set(key_bits, BTN_MOUSE)
    has_wake_hotkey = (
        bit_is_set(key_bits, KEY_BRIGHTNESSUP)
        or bit_is_set(key_bits, KEY_SWITCHVIDEOMODE)
        or bit_is_set(key_bits, KEY_DISPLAYTOGGLE)
    )
    if has_kbd:
        return "kbd"
    if has_ptr:
        return "ptr"
    if has_wake_hotkey:
        return "hotkey"
    return None


def release_grab_fds(grab_fds: Dict[int, str]) -> None:
    """Unconditionally release EVIOCGRAB and close all grabbed power-button fds."""
    for fd in list(grab_fds.keys()):
        try:
            fcntl.ioctl(fd, EVIOCGRAB, 0)
        except Exception:
            pass
        try:
            os.close(fd)
        except Exception:
            pass
    grab_fds.clear()


def run_inhibit_bridge() -> int:
    """Run as desktop user to hold/release GNOME/Cinnamon SessionManager idle inhibit."""
    uid = 1000
    gid = 1000
    try:
        pw = pwd.getpwnam("homecloud")
        uid, gid = pw.pw_uid, pw.pw_gid
    except KeyError:
        pass
    if os.geteuid() == 0:
        os.setgid(gid)
        os.setuid(uid)
    os.environ["XDG_RUNTIME_DIR"] = f"/run/user/{uid}"
    os.environ.setdefault("DBUS_SESSION_BUS_ADDRESS", f"unix:path=/run/user/{uid}/bus")

    bus = None
    proxy = None
    cookie: Optional[int] = None

    def ensure_proxy():
        nonlocal bus, proxy
        if proxy is not None:
            return proxy
        from gi.repository import Gio, GLib  # type: ignore

        bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
        proxy = Gio.DBusProxy.new_sync(
            bus,
            Gio.DBusProxyFlags.NONE,
            None,
            "org.gnome.SessionManager",
            "/org/gnome/SessionManager",
            "org.gnome.SessionManager",
            None,
        )
        return proxy

    def uninhibit():
        nonlocal cookie
        if cookie is None:
            return
        try:
            from gi.repository import GLib  # type: ignore

            ensure_proxy().call_sync(
                "Uninhibit", GLib.Variant("(u)", (cookie,)), 0, 2000, None
            )
        except Exception:
            pass
        cookie = None

    try:
        for raw in sys.stdin:
            cmd = raw.strip()
            if cmd == "1":
                if cookie is None:
                    try:
                        from gi.repository import GLib  # type: ignore

                        res = ensure_proxy().call_sync(
                            "Inhibit",
                            GLib.Variant(
                                "(susu)",
                                (
                                    "homecloud-display-power",
                                    0,
                                    "HomeCloud physical LCD backlight OFF",
                                    8,
                                ),
                            ),
                            0,
                            2000,
                            None,
                        )
                        cookie = int(res.unpack()[0])
                    except Exception:
                        cookie = None
            elif cmd == "0":
                uninhibit()
    finally:
        uninhibit()
    return 0


class InhibitClient:
    """Manages the idle-inhibit bridge subprocess while display power is OFF."""

    def __init__(self, enabled: bool = True) -> None:
        self.enabled = enabled
        self.proc: Optional[subprocess.Popen[str]] = None
        self.active = False

    def set_inhibit(self, want: bool) -> None:
        """Enable or disable desktop idle DPMS inhibit across active Display OFF periods."""
        if not self.enabled:
            self.active = want
            return
        if want == self.active and (not want or (self.proc and self.proc.poll() is None)):
            return
        if want:
            if not Path("/run/user/1000/bus").exists():
                return
            if self.proc is None or self.proc.poll() is not None:
                try:
                    self.proc = subprocess.Popen(
                        [sys.executable, os.path.abspath(__file__), "--inhibit-bridge"],
                        stdin=subprocess.PIPE,
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        text=True,
                        bufsize=1,
                    )
                except Exception:
                    self.proc = None
                    return
            if self.proc and self.proc.stdin:
                try:
                    self.proc.stdin.write("1\n")
                    self.proc.stdin.flush()
                    self.active = True
                except Exception:
                    self.close()
        else:
            if self.proc and self.proc.poll() is None and self.proc.stdin:
                try:
                    self.proc.stdin.write("0\n")
                    self.proc.stdin.flush()
                except Exception:
                    self.close()
            self.active = False

    def close(self) -> None:
        """Terminate bridge cleanly, letting Cinnamon drop any inhibitor."""
        if self.proc is not None:
            try:
                if self.proc.stdin:
                    self.proc.stdin.close()
                self.proc.wait(timeout=1.5)
            except Exception:
                try:
                    self.proc.kill()
                except Exception:
                    pass
            self.proc = None
        self.active = False


class DisplayPowerDaemon:
    """Event-driven physical Host LCD power controller and wake manager."""

    def __init__(
        self,
        backlight_dir: Optional[Path] = None,
        state_dir: Optional[Path] = None,
        persist_dir: Optional[Path] = None,
        socket_path: Optional[Path] = None,
        config_file: Optional[Path] = None,
        daemon_conf: Optional[Path] = None,
        viewer_files: Optional[Tuple[Path, ...]] = None,
        enable_evdev: Optional[bool] = None,
        enable_inhibit: Optional[bool] = None,
        enable_netlink: Optional[bool] = None,
        dry_run: Optional[bool] = None,
    ) -> None:
        self.backlight_dir = backlight_dir or Path(
            os.environ.get("HOMECLOUD_BACKLIGHT_DIR", "/sys/class/backlight/intel_backlight")
        )
        self.state_dir = state_dir or Path(
            os.environ.get("HOMECLOUD_STATE_DIR", "/run/homecloud-display")
        )
        self.persist_dir = persist_dir or Path(
            os.environ.get("HOMECLOUD_PERSIST_DIR", "/var/lib/homecloud")
        )
        self.socket_path = socket_path or Path(
            os.environ.get("HOMECLOUD_SOCKET_PATH", "/run/homecloud-display/control.sock")
        )
        self.config_file = config_file or Path(
            os.environ.get("HOMECLOUD_CONFIG_FILE", "${HOMECLOUD_CONFIG_DIR:-/etc/homecloud}/screen-off.conf")
        )
        self.daemon_conf = daemon_conf or Path(
            os.environ.get("HOMECLOUD_DAEMON_CONF", "/etc/homecloud/display-power.conf")
        )
        self.viewer_files = viewer_files or (
            Path(os.environ.get("HOMECLOUD_VIEWERS_0_FILE", "/run/user/1000/homecloud-viewers-0")),
            Path(os.environ.get("HOMECLOUD_VIEWERS_92_FILE", "/run/user/1000/homecloud-viewers-92")),
            Path(os.environ.get("HOMECLOUD_VIEWERS_LEGACY_FILE", "/run/user/1000/homecloud-viewers")),
        )
        self.enable_evdev = (
            enable_evdev
            if enable_evdev is not None
            else os.environ.get("HOMECLOUD_DISABLE_EVDEV", "0") != "1"
        )
        self.enable_inhibit = (
            enable_inhibit
            if enable_inhibit is not None
            else os.environ.get("HOMECLOUD_DISABLE_INHIBIT", "0") != "1"
        )
        self.enable_netlink = (
            enable_netlink
            if enable_netlink is not None
            else os.environ.get("HOMECLOUD_DISABLE_NETLINK", "0") != "1"
        )
        self.dry_run = (
            dry_run
            if dry_run is not None
            else os.environ.get("HOMECLOUD_SYSFS_DRY_RUN", "0") == "1"
        )

        self.bri_path = self.backlight_dir / "brightness"
        self.actual_bri_path = self.backlight_dir / "actual_brightness"
        self.max_bri_path = self.backlight_dir / "max_brightness"
        self.bl_power_path = self.backlight_dir / "bl_power"
        self.saved_run_file = self.state_dir / "saved_brightness"
        self.saved_persist_file = self.persist_dir / "last_brightness"
        self.policy_state_file = self.state_dir / "policy.json"

        self.max_brightness = max(1, read_int(self.max_bri_path, 7500) or 7500)
        self.saved_brightness = self._load_initial_saved_brightness()
        self.policy = "on"  # "on" | "auto_off" | "locked_off"
        self.auto_enabled = True
        self.inactivity_seconds = 120
        self.disconnect_grace_seconds = 5.0
        self.power_button_wake = True

        self.last_physical_event = time.time()
        self.zero_viewers_since: Optional[float] = None
        self.disconnect_off_armed = False
        self.override_until = 0.0
        self.power_release_deadline: Optional[float] = None
        self.reassert_timestamps: list[float] = []
        self._conf_mtimes: Tuple[Optional[float], Optional[float]] = (None, None)
        self.running = True

        self.passive_fds: Dict[int, Tuple[str, str]] = {}  # fd -> (realpath, role)
        self.mod_state: Dict[int, Set[int]] = {}
        self.power_grab_fds: Dict[int, str] = {}

        self.inhibit_client = InhibitClient(enabled=self.enable_inhibit)
        self.srv_sock: Optional[socket.socket] = None
        self.nl_sock: Optional[socket.socket] = None

        self.load_configs()

    def _load_initial_saved_brightness(self) -> int:
        curr = read_int(self.bri_path, 0) or 0
        if curr > 0:
            self._persist_saved_brightness(curr)
            return curr
        for candidate in (self.saved_run_file, self.saved_persist_file):
            val = read_int(candidate, 0) or 0
            if 0 < val <= self.max_brightness:
                return val
        return max(1, self.max_brightness // 2)

    def _persist_saved_brightness(self, value: int) -> None:
        val = max(1, min(value, self.max_brightness))
        self.saved_brightness = val
        try:
            write_atomic(self.saved_run_file, f"{val}\n", mode=0o644)
            write_atomic(self.saved_persist_file, f"{val}\n", mode=0o644)
        except Exception as exc:
            sys.stderr.write(f"[display-power] failed persisting saved_brightness: {exc}\n")

    def _write_policy_snapshot(self) -> None:
        try:
            payload = {
                "policy": self.policy,
                "saved_brightness": self.saved_brightness,
                "updated": int(time.time()),
            }
            write_atomic(self.policy_state_file, json.dumps(payload) + "\n", mode=0o644)
        except Exception:
            pass

    def load_configs(self) -> None:
        """Load user power-saving timeout config and optional daemon config when changed."""
        c_mtime = self.config_file.stat().st_mtime if self.config_file.exists() else None
        d_mtime = self.daemon_conf.stat().st_mtime if self.daemon_conf.exists() else None
        if (c_mtime, d_mtime) == self._conf_mtimes and c_mtime is not None:
            return
        self._conf_mtimes = (c_mtime, d_mtime)

        enabled = True
        timeout = 120
        if self.config_file.exists():
            try:
                for line in self.config_file.read_text(encoding="utf-8").splitlines():
                    s = line.strip()
                    if not s or s.startswith("#") or "=" not in s:
                        continue
                    k, v = s.split("=", 1)
                    k, v = k.strip().upper(), v.strip().lower()
                    if k == "ENABLED":
                        enabled = v in ("1", "true", "yes", "on")
                    elif k in ("INACTIVITY_SECONDS", "TIMEOUT_SECONDS", "TIMEOUT"):
                        timeout = max(0, int(v))
            except Exception as exc:
                sys.stderr.write(f"[display-power] config read error: {exc}\n")
        else:
            self._save_user_config(enabled, timeout)

        self.auto_enabled = enabled
        self.inactivity_seconds = timeout

        power_wake = True
        if self.daemon_conf.exists():
            try:
                for line in self.daemon_conf.read_text(encoding="utf-8").splitlines():
                    s = line.strip()
                    if not s or s.startswith("#") or "=" not in s:
                        continue
                    k, v = s.split("=", 1)
                    if k.strip().upper() == "POWER_BUTTON_WAKE":
                        power_wake = v.strip().lower() in ("1", "true", "yes", "on")
            except Exception:
                pass
        self.power_button_wake = power_wake
        if not power_wake and self.power_grab_fds:
            self.release_power_grab()

    def _save_user_config(self, enabled: bool, timeout: int) -> None:
        try:
            self.config_file.parent.mkdir(parents=True, exist_ok=True)
            content = f"ENABLED={'true' if enabled else 'false'}\nINACTIVITY_SECONDS={max(0, timeout)}\n"
            write_atomic(self.config_file, content, mode=0o664)
            try:
                pw = pwd.getpwnam("homecloud")
                os.chown(self.config_file.parent, pw.pw_uid, pw.pw_gid)
                os.chown(self.config_file, pw.pw_uid, pw.pw_gid)
            except KeyError:
                pass
        except Exception as exc:
            sys.stderr.write(f"[display-power] config save failed: {exc}\n")

    def read_brightness(self) -> int:
        return read_int(self.bri_path, 0) or 0

    def read_actual_brightness(self) -> int:
        return read_int(self.actual_bri_path, self.read_brightness()) or 0

    def read_bl_power(self) -> int:
        return read_int(self.bl_power_path, 0) or 0

    def _hardware_off(self) -> bool:
        curr = self.read_brightness()
        if curr > 0:
            self._persist_saved_brightness(curr)
        if self.dry_run:
            return True
        ok = write_text_safe(self.bri_path, "0\n")
        return ok

    def _hardware_on(self) -> bool:
        target = self.saved_brightness
        if target <= 0:
            target = max(1, self.max_brightness // 2)
        target = max(1, min(target, self.max_brightness))
        if self.dry_run:
            return True
        if self.bl_power_path.exists():
            write_text_safe(self.bl_power_path, "0\n")
        return write_text_safe(self.bri_path, f"{target}\n")

    def acquire_power_grab(self) -> None:
        """Grab dedicated ACPI Power Button evdev nodes exclusively while panel is OFF."""
        if not self.enable_evdev or not self.power_button_wake:
            return
        for link in POWER_BTN_PATHS:
            if not os.path.exists(link):
                continue
            real = os.path.realpath(link)
            if real in self.power_grab_fds.values():
                continue
            try:
                fd = os.open(link, os.O_RDONLY | os.O_NONBLOCK)
            except Exception as exc:
                sys.stderr.write(f"[display-power] cannot open {link}: {exc}\n")
                continue
            try:
                name, _, key_bits = inspect_evdev_caps(fd)
                if not is_safe_power_button(link, name, key_bits):
                    os.close(fd)
                    continue
                fcntl.ioctl(fd, EVIOCGRAB, 1)
                self.power_grab_fds[fd] = real
            except Exception as exc:
                sys.stderr.write(f"[display-power] power button grab failed on {link}: {exc}\n")
                try:
                    os.close(fd)
                except Exception:
                    pass
                release_grab_fds(self.power_grab_fds)
                return

    def release_power_grab(self) -> None:
        """Release any held power-button evdev grabs immediately."""
        self.power_release_deadline = None
        release_grab_fds(self.power_grab_fds)

    def refresh_passive_evdev(self) -> None:
        """Discover physical keyboards, pointers, and hotkey nodes without grabbing."""
        if not self.enable_evdev:
            return
        seen_real: Set[str] = {rp for _, (rp, _) in self.passive_fds.items()}
        for dev in sorted(glob.glob("/dev/input/event*")):
            real = os.path.realpath(dev)
            if real in seen_real:
                continue
            try:
                fd = os.open(real, os.O_RDONLY | os.O_NONBLOCK)
            except Exception:
                continue
            try:
                name, ev_bits, key_bits = inspect_evdev_caps(fd)
                role = classify_passive_device(fd, name, ev_bits, key_bits)
                if role is None:
                    os.close(fd)
                    continue
                self.passive_fds[fd] = (real, role)
                self.mod_state[fd] = set()
                seen_real.add(real)
            except Exception:
                try:
                    os.close(fd)
                except Exception:
                    pass

    def close_passive_evdev(self) -> None:
        for fd in list(self.passive_fds.keys()):
            try:
                os.close(fd)
            except Exception:
                pass
        self.passive_fds.clear()
        self.mod_state.clear()

    def get_total_viewers(self) -> int:
        """Sum active sessions across physical (:0), XFCE (:92), legacy file, and VNC sockets."""
        c0 = read_int(self.viewer_files[0], None)
        c92 = read_int(self.viewer_files[1], None)
        if c0 is not None or c92 is not None:
            total = max(0, c0 or 0) + max(0, c92 or 0)
        else:
            total = max(0, read_int(self.viewer_files[2], 0) or 0)
        if total == 0:
            try:
                out = subprocess.check_output(
                    ["ss", "-Htn", "state", "established", "( sport = :5900 or sport = :6083 )"],
                    text=True,
                    stderr=subprocess.DEVNULL,
                    timeout=1.5,
                )
                lines = [ln for ln in out.splitlines() if ln.strip()]
                total += len(lines)
            except Exception:
                pass
        return total

    def turn_off(self, policy_mode: str, reason: str) -> bool:
        """Transition panel hardware backlight OFF with specified policy (`locked_off` or `auto_off`)."""
        assert policy_mode in ("locked_off", "auto_off")
        if policy_mode == "locked_off":
            self.override_until = 0.0
        self.zero_viewers_since = None
        if self.policy == policy_mode and self.read_brightness() == 0:
            return True

        # Upgrade auto_off -> locked_off without glitching hardware
        prev_policy = self.policy
        self.policy = policy_mode
        if not self._hardware_off():
            self.policy = prev_policy
            return False

        self.inhibit_client.set_inhibit(True)
        self.acquire_power_grab()
        self._write_policy_snapshot()
        sys.stderr.write(
            f"[display-power] LCD backlight OFF (policy={self.policy}, saved={self.saved_brightness}): {reason}\n"
        )
        return True

    def turn_on(self, reason: str, override_sec: int = 0, keep_power_grab_until_release: bool = False) -> bool:
        """Restore saved LCD backlight brightness ON cleanly."""
        was_off = self.policy != "on" or self.read_brightness() == 0 or self.read_bl_power() != 0
        self.policy = "on"
        if not keep_power_grab_until_release:
            self.release_power_grab()
        self.inhibit_client.set_inhibit(False)
        ok = self._hardware_on() if was_off else True
        now = time.time()
        self.last_physical_event = now
        if override_sec > 0:
            self.override_until = now + override_sec
        self._write_policy_snapshot()
        if was_off:
            sys.stderr.write(
                f"[display-power] LCD backlight ON (target={self.saved_brightness}, override={override_sec}s): {reason}\n"
            )
        return ok

    def reassert_if_off(self) -> None:
        """Re-enforce brightness=0 cleanly when OFF and external reset occurred."""
        if self.policy == "on":
            curr = self.read_brightness()
            if curr > 0:
                self._persist_saved_brightness(curr)
            return
        if self.read_brightness() > 0:
            now = time.monotonic()
            self.reassert_timestamps = [t for t in self.reassert_timestamps if now - t < 2.0]
            if len(self.reassert_timestamps) >= 5:
                sys.stderr.write("[display-power] rate-limit reassert_if_off; ignoring burst\n")
                return
            self.reassert_timestamps.append(now)
            sys.stderr.write("[display-power] external brightness change detected while OFF; re-asserting 0\n")
            write_text_safe(self.bri_path, "0\n")

    def process_input_event(self, fd: int, role: str, ev_type: int, code: int, value: int, now: float) -> None:
        """Handle one decoded Linux input_event on a passive device."""
        if ev_type == EV_KEY:
            mods = self.mod_state.setdefault(fd, set())
            if code in (KEY_LEFTCTRL, KEY_RIGHTCTRL, KEY_LEFTALT, KEY_RIGHTALT):
                if value in (1, 2):
                    mods.add(code)
                elif value == 0:
                    mods.discard(code)

            if value in (1, 2):
                self.last_physical_event = now
                ctrl = KEY_LEFTCTRL in mods or KEY_RIGHTCTRL in mods
                alt = KEY_LEFTALT in mods or KEY_RIGHTALT in mods

                if code in (KEY_BRIGHTNESSUP, KEY_SWITCHVIDEOMODE, KEY_DISPLAYTOGGLE):
                    if self.policy != "on":
                        self.turn_on(f"Deliberate hardware wake key ({code})", override_sec=300)
                    return

                if value == 1 and ctrl and alt and code == KEY_W:
                    if self.policy != "on":
                        self.turn_on("Physical wake shortcut (Ctrl+Alt+W)", override_sec=300)
                    return

                if value == 1 and ctrl and alt and KEY_F1 <= code <= KEY_F6:
                    if self.policy != "on":
                        self.turn_on("Physical VT switch (Ctrl+Alt+Fn)", override_sec=300)
                    return

                if self.policy == "auto_off":
                    self.turn_on("Physical keyboard/button activity during auto-off", override_sec=0)

        elif ev_type == EV_REL and code in (REL_X, REL_Y, REL_WHEEL, REL_HWHEEL) and value != 0:
            self.last_physical_event = now
            if self.policy == "auto_off":
                self.turn_on("Physical pointer motion during auto-off", override_sec=0)

        elif ev_type == EV_ABS and code in (ABS_X, ABS_Y, ABS_MT_POSITION_X, ABS_MT_POSITION_Y, ABS_MT_TRACKING_ID):
            if code == ABS_MT_TRACKING_ID and value == -1:
                return
            self.last_physical_event = now
            if self.policy == "auto_off":
                self.turn_on("Physical touchpad contact during auto-off", override_sec=0)

    def process_power_button_event(self, ev_type: int, code: int, value: int, now_mono: float) -> None:
        """Handle KEY_POWER on grabbed ACPI Power Button while display is OFF."""
        if ev_type != EV_KEY or code != KEY_POWER:
            return
        if value == 1:
            if self.policy != "on":
                self.turn_on(
                    "Physical Power Button first-press wake",
                    override_sec=0,
                    keep_power_grab_until_release=True,
                )
            self.power_release_deadline = now_mono + 1.2
        elif value == 0:
            if self.power_release_deadline is not None or self.policy == "on":
                self.release_power_grab()

    def status_dict(self) -> dict:
        now = time.time()
        rem_override = max(0, int(round(self.override_until - now))) if self.override_until > now else 0
        bri = self.read_brightness()
        actual = self.read_actual_brightness()
        bl_pow = self.read_bl_power()
        display_power = "off" if (self.policy != "on" or bri == 0 or bl_pow != 0) else "on"
        return {
            "enabled": self.auto_enabled,
            "inactivity_seconds": self.inactivity_seconds,
            "display_power": display_power,
            "policy": self.policy,
            "active_viewers": self.get_total_viewers(),
            "override_active": rem_override > 0,
            "override_remaining_sec": rem_override,
            "brightness": bri,
            "actual_brightness": actual,
            "bl_power": bl_pow,
            "saved_brightness": self.saved_brightness,
            "power_btn_grabbed": bool(self.power_grab_fds),
            "power_button_wake": self.power_button_wake,
            "hardware_mode": "brightness_zero",
            "wake_shortcuts": ["Power Button (short press)", "Ctrl+Alt+W", "Brightness Up"],
        }

    def handle_command(self, line: str) -> dict:
        """Dispatch a fixed-verb control command cleanly."""
        parts = line.strip().split()
        if not parts:
            return {"ok": False, "error": "empty_command"}
        verb = parts[0].upper()

        if verb == "STATUS" and len(parts) == 1:
            data = self.status_dict()
            data["ok"] = True
            return data

        if verb == "DISPLAY_OFF" and len(parts) == 1:
            ok = self.turn_off("locked_off", "Explicit HomeCloud Display OFF request")
            data = self.status_dict()
            data["ok"] = ok
            return data

        if verb == "DISPLAY_ON" and len(parts) <= 2:
            sec = 300
            if len(parts) == 2:
                try:
                    sec = max(0, min(86400, int(parts[1])))
                except ValueError:
                    return {"ok": False, "error": "invalid_override_seconds"}
            ok = self.turn_on("Explicit HomeCloud Display ON request", override_sec=sec)
            data = self.status_dict()
            data["ok"] = ok
            return data

        if verb == "CLEAR_OVERRIDE" and len(parts) == 1:
            self.override_until = 0.0
            self.last_physical_event = time.time()
            data = self.status_dict()
            data["ok"] = True
            return data

        if verb == "SET_AUTO" and len(parts) == 3:
            en = parts[1].lower() in ("true", "1", "yes", "on")
            try:
                timeout = max(0, min(86400, int(parts[2])))
            except ValueError:
                return {"ok": False, "error": "invalid_timeout"}
            self.auto_enabled = en
            self.inactivity_seconds = timeout
            self._save_user_config(en, timeout)
            if (not en or timeout == 0) and self.policy == "auto_off":
                self.turn_on("Automatic display-off disabled", override_sec=0)
            data = self.status_dict()
            data["ok"] = True
            return data

        if verb == "REASSERT_IF_OFF" and len(parts) == 1:
            self.reassert_if_off()
            data = self.status_dict()
            data["ok"] = True
            return data

        return {"ok": False, "error": "unknown_or_invalid_command"}

    def tick_policy(self, now: Optional[float] = None, now_mono: Optional[float] = None) -> None:
        """Run periodic timer evaluations (disconnect grace, auto-off, grab deadline, brightness track)."""
        now = time.time() if now is None else now
        now_mono = time.monotonic() if now_mono is None else now_mono

        if self.power_release_deadline is not None and now_mono >= self.power_release_deadline:
            self.release_power_grab()

        # Keep cached brightness synced whenever screen is cleanly ON
        if self.policy == "on":
            curr = self.read_brightness()
            if curr > 0 and curr != self.saved_brightness:
                self._persist_saved_brightness(curr)

        viewers = self.get_total_viewers()
        if viewers == 0:
            if self.disconnect_off_armed:
                if self.zero_viewers_since is None:
                    self.zero_viewers_since = now
                elif now - self.zero_viewers_since >= self.disconnect_grace_seconds:
                    # Final HomeCloud viewer disconnected -> turn Host LCD OFF after grace, one-shot.
                    self.disconnect_off_armed = False
                    if self.policy == "on":
                        self.turn_off(
                            "locked_off",
                            "Final HomeCloud viewer disconnected (grace expired)",
                        )
                    elif self.policy == "auto_off":
                        self.policy = "locked_off"
                        self._write_policy_snapshot()
        else:
            self.zero_viewers_since = None
            self.disconnect_off_armed = True

        if (
            self.policy == "on"
            and self.auto_enabled
            and self.inactivity_seconds > 0
            and now >= self.override_until
            and (now - self.last_physical_event) >= self.inactivity_seconds
        ):
            self.turn_off(
                "auto_off",
                f"Physical inactivity >= {self.inactivity_seconds}s with {viewers} viewer(s)",
            )

    def _setup_sockets(self) -> None:
        self.socket_path.parent.mkdir(parents=True, exist_ok=True)
        try:
            self.socket_path.unlink()
        except FileNotFoundError:
            pass
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        srv.bind(str(self.socket_path))
        if os.geteuid() == 0:
            try:
                pw = pwd.getpwnam("homecloud")
                os.chown(self.socket_path, 0, pw.pw_gid)
            except KeyError:
                pass
        os.chmod(self.socket_path, 0o660)
        srv.listen(16)
        srv.setblocking(False)
        self.srv_sock = srv

        if self.enable_netlink:
            try:
                nl = socket.socket(socket.AF_NETLINK, socket.SOCK_DGRAM, NETLINK_KOBJECT_UEVENT)
                nl.bind((os.getpid(), 1))
                nl.setblocking(False)
                self.nl_sock = nl
            except Exception as exc:
                sys.stderr.write(f"[display-power] netlink unavailable: {exc}\n")

    def _handle_client_conn(self, conn: socket.socket) -> None:
        try:
            conn.settimeout(1.0)
            chunks = []
            while True:
                data = conn.recv(4096)
                if not data:
                    break
                chunks.append(data)
                if b"\n" in data or sum(len(c) for c in chunks) > 8192:
                    break
            raw = b"".join(chunks).decode("utf-8", errors="replace")
            line = raw.splitlines()[0] if raw else ""
            resp = self.handle_command(line)
            conn.sendall((json.dumps(resp) + "\n").encode("utf-8"))
        except Exception as exc:
            try:
                conn.sendall((json.dumps({"ok": False, "error": str(exc)}) + "\n").encode("utf-8"))
            except Exception:
                pass
        finally:
            conn.close()

    def _drain_fd_events(self, fd: int) -> Optional[list[Tuple[int, int, int]]]:
        out = []
        try:
            while True:
                buf = os.read(fd, INPUT_EVENT_SIZE * 16)
                if not buf:
                    return out
                for off in range(0, len(buf) - INPUT_EVENT_SIZE + 1, INPUT_EVENT_SIZE):
                    _, _, ev_type, code, value = struct.unpack_from(INPUT_EVENT_FMT, buf, off)
                    if ev_type != EV_SYN:
                        out.append((ev_type, code, value))
        except BlockingIOError:
            return out
        except OSError:
            return None

    def run_forever(self) -> int:
        self._setup_sockets()
        self.refresh_passive_evdev()
        self._write_policy_snapshot()
        sd_notify("READY=1")
        sys.stderr.write(
            f"[display-power] Started (max_bri={self.max_brightness}, saved={self.saved_brightness}, "
            f"auto={self.auto_enabled}, timeout={self.inactivity_seconds}s, power_wake={self.power_button_wake})\n"
        )

        last_tick = 0.0
        last_scan = 0.0
        last_wd = 0.0
        try:
            while self.running:
                poll = select.poll()
                if self.srv_sock is not None:
                    poll.register(self.srv_sock.fileno(), select.POLLIN)
                if self.nl_sock is not None:
                    poll.register(self.nl_sock.fileno(), select.POLLIN)
                for fd in list(self.passive_fds.keys()):
                    poll.register(fd, select.POLLIN)
                for fd in list(self.power_grab_fds.keys()):
                    poll.register(fd, select.POLLIN)

                events = poll.poll(500)
                now = time.time()
                now_mono = time.monotonic()

                for fd, mask in events:
                    if self.srv_sock is not None and fd == self.srv_sock.fileno():
                        try:
                            conn, _ = self.srv_sock.accept()
                            self._handle_client_conn(conn)
                        except BlockingIOError:
                            pass
                        continue

                    if self.nl_sock is not None and fd == self.nl_sock.fileno():
                        try:
                            raw = self.nl_sock.recv(8192)
                            if b"intel_backlight" in raw and b"ACTION=change" in raw:
                                self.reassert_if_off()
                            elif b"SUBSYSTEM=input" in raw and (b"ACTION=add" in raw or b"ACTION=remove" in raw):
                                self.refresh_passive_evdev()
                        except Exception:
                            pass
                        continue

                    if fd in self.power_grab_fds:
                        if mask & (select.POLLERR | select.POLLHUP | select.POLLNVAL):
                            self.release_power_grab()
                            continue
                        ev_list = self._drain_fd_events(fd)
                        if ev_list is None:
                            self.release_power_grab()
                        else:
                            for ev_type, code, value in ev_list:
                                self.process_power_button_event(ev_type, code, value, now_mono)
                        continue

                    if fd in self.passive_fds:
                        if mask & (select.POLLERR | select.POLLHUP | select.POLLNVAL):
                            try:
                                os.close(fd)
                            except Exception:
                                pass
                            self.passive_fds.pop(fd, None)
                            self.mod_state.pop(fd, None)
                            continue
                        _, role = self.passive_fds[fd]
                        ev_list = self._drain_fd_events(fd)
                        if ev_list is None:
                            try:
                                os.close(fd)
                            except Exception:
                                pass
                            self.passive_fds.pop(fd, None)
                            self.mod_state.pop(fd, None)
                        else:
                            for ev_type, code, value in ev_list:
                                self.process_input_event(fd, role, ev_type, code, value, now)

                if now_mono - last_tick >= 0.5:
                    self.load_configs()
                    self.tick_policy(now=now, now_mono=now_mono)
                    last_tick = now_mono

                if now_mono - last_scan >= 5.0:
                    self.refresh_passive_evdev()
                    last_scan = now_mono

                if now_mono - last_wd >= 5.0:
                    sd_notify("WATCHDOG=1")
                    last_wd = now_mono
        finally:
            self.turn_on("Daemon shutdown cleanup", override_sec=0)
            self.close_passive_evdev()
            self.inhibit_client.close()
            if self.srv_sock is not None:
                try:
                    self.srv_sock.close()
                except Exception:
                    pass
                try:
                    self.socket_path.unlink()
                except Exception:
                    pass
            if self.nl_sock is not None:
                try:
                    self.nl_sock.close()
                except Exception:
                    pass
        return 0


def emergency_restore_cli(backlight_dir: Path, state_dir: Path, persist_dir: Path) -> int:
    """Failsafe restore executable on crashes, ExecStopPost, or SSH recovery."""
    bl_power = backlight_dir / "bl_power"
    bri_path = backlight_dir / "brightness"
    max_path = backlight_dir / "max_brightness"
    max_bri = max(1, read_int(max_path, 7500) or 7500)

    if bl_power.exists():
        write_text_safe(bl_power, "0\n")

    curr = read_int(bri_path, 0) or 0
    if curr <= 0:
        target = None
        for p in (state_dir / "saved_brightness", persist_dir / "last_brightness", Path("/run/homecloud-backlight.saved")):
            val = read_int(p, 0) or 0
            if 0 < val <= max_bri:
                target = val
                break
        if target is None:
            target = max(1, max_bri // 2)
        write_text_safe(bri_path, f"{target}\n")
        curr = target

    try:
        write_atomic(state_dir / "policy.json", json.dumps({"policy": "on", "saved_brightness": curr, "updated": int(time.time())}) + "\n")
    except Exception:
        pass
    print(f"[display-power] Emergency restore complete (brightness={curr}, bl_power=0).")
    return 0


def ctl_cli(socket_path: Path, args: list[str]) -> int:
    """Send one fixed-verb command to the daemon over Unix socket."""
    if not args:
        sys.stderr.write("Usage: --ctl <STATUS|DISPLAY_OFF|DISPLAY_ON [sec]|CLEAR_OVERRIDE|SET_AUTO en sec|REASSERT_IF_OFF>\n")
        return 2
    cmd = " ".join(args)
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.settimeout(3.0)
            s.connect(str(socket_path))
            s.sendall((cmd + "\n").encode("utf-8"))
            resp = s.recv(8192).decode("utf-8", errors="replace").strip()
            print(resp)
            data = json.loads(resp)
            return 0 if data.get("ok") else 1
    except Exception as exc:
        sys.stderr.write(f"[display-power-ctl] failed ({socket_path}): {exc}\n")
        return 1


def main() -> int:
    parser = argparse.ArgumentParser(description="Yasaboy HomeCloud Display Power Manager")
    parser.add_argument("--emergency-restore", action="store_true", help="Restore bl_power=0 & saved brightness safely")
    parser.add_argument("--inhibit-bridge", action="store_true", help="Internal UID-1000 SessionManager idle inhibit bridge")
    parser.add_argument("--ctl", nargs="+", help="Send fixed command over control socket")
    args = parser.parse_args()

    bl_dir = Path(os.environ.get("HOMECLOUD_BACKLIGHT_DIR", "/sys/class/backlight/intel_backlight"))
    st_dir = Path(os.environ.get("HOMECLOUD_STATE_DIR", "/run/homecloud-display"))
    ps_dir = Path(os.environ.get("HOMECLOUD_PERSIST_DIR", "/var/lib/homecloud"))
    sock_path = Path(os.environ.get("HOMECLOUD_SOCKET_PATH", "/run/homecloud-display/control.sock"))

    if args.inhibit_bridge:
        return run_inhibit_bridge()
    if args.emergency_restore:
        return emergency_restore_cli(bl_dir, st_dir, ps_dir)
    if args.ctl is not None:
        return ctl_cli(sock_path, args.ctl)

    daemon = DisplayPowerDaemon(backlight_dir=bl_dir, state_dir=st_dir, persist_dir=ps_dir, socket_path=sock_path)

    def _stop(_signum: int, _frame: object) -> None:
        daemon.running = False

    signal.signal(signal.SIGINT, _stop)
    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGHUP, _stop)
    return daemon.run_forever()


if __name__ == "__main__":
    sys.exit(main())
