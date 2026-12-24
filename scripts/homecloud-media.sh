#!/usr/bin/env python3
"""
Yasaboy HomeCloud — Application-Wide Remote Audio, Microphone & Camera Session Manager

Manages per-session PipeWire virtual devices & hardware isolation:
  - Session :0  -> HomeCloud_Audio_0  (Audio/Sink) / HomeCloud_Mic_0  (Audio/Source/Virtual)
  - Session :92 -> HomeCloud_Audio_92 (Audio/Sink) / HomeCloud_Mic_92 (Audio/Source/Virtual)

During an active remote media session:
  1. Pins Default Sink/Source to HomeCloud_Audio_<S> / HomeCloud_Mic_<S>.
  2. Cleanly removes internal Host audio (alsa_card off) & internal Host webcam (hwcam remote -> uvcvideo unbind)
     so Firefox, Chrome, Google Meet, Zoom, and Teams use remote devices exclusively.
  3. On session disconnect (with a 3s grace window for :0 <-> :92 transitions) or rollback,
     automatically restores local Host webcam, speakers, and microphone.
"""
import argparse
import contextlib
import fcntl
import json
import os
import subprocess
import sys
import time
from pathlib import Path

UID = os.getuid()
RUNTIME_DIR = f"/run/user/{UID}"
BUS_ADDR = f"unix:path={RUNTIME_DIR}/bus"
CONFIG_DIR = Path.home() / ".config" / "homecloud"
BASELINE_FILE = CONFIG_DIR / "audio-baseline.json"
STATE_FILE = Path(RUNTIME_DIR) / "homecloud-media-state.json"
LOCK_FILE = Path(RUNTIME_DIR) / "homecloud-media.lock"
HWCAM_MODE_FILE = Path(RUNTIME_DIR) / "homecloud-hwcam.mode"
HWCAM_TRIGGER_FILE = Path(RUNTIME_DIR) / "homecloud-hwcam.trigger"
ALSA_CARD = "alsa_card.pci-0000_00_1f.3"
DEFAULT_ALSA_PROFILE = "output:analog-stereo+input:analog-stereo"
GRACE_SECONDS = 3.0

SESSIONS = {
    "0": {
        "sink": "HomeCloud_Audio_0",
        "sink_desc": "HomeCloud Remote Audio",
        "mic": "HomeCloud_Mic_0",
        "mic_desc": "HomeCloud Remote Microphone",
        "display": ":0",
    },
    "92": {
        "sink": "HomeCloud_Audio_92",
        "sink_desc": "HomeCloud Remote Audio (1080p)",
        "mic": "HomeCloud_Mic_92",
        "mic_desc": "HomeCloud Remote Microphone (1080p)",
        "display": ":92",
    },
}


def pa_env():
    env = os.environ.copy()
    env.setdefault("XDG_RUNTIME_DIR", RUNTIME_DIR)
    env.setdefault("DBUS_SESSION_BUS_ADDRESS", BUS_ADDR)
    return env


def run(cmd, check=False, timeout=5):
    return subprocess.run(
        cmd, env=pa_env(), capture_output=True, text=True, check=check, timeout=timeout
    )


def pactl_json(*args):
    r = run(["pactl", "-f", "json", *args], check=False)
    if r.returncode != 0 or not r.stdout.strip():
        return None
    try:
        return json.loads(r.stdout)
    except Exception:
        return None


def pactl(*args):
    return run(["pactl", *args], check=False)


def esc_modarg(val: str) -> str:
    return val.replace("\\", "\\\\").replace("'", "").replace('"', "")


@contextlib.contextmanager
def with_lock():
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    Path(RUNTIME_DIR).mkdir(parents=True, exist_ok=True)
    with open(LOCK_FILE, "a+") as f:
        fcntl.flock(f.fileno(), fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(f.fileno(), fcntl.LOCK_UN)


def default_state():
    return {
        "sessions": {
            "0": {"audio_active": False, "mic_active": False, "prev_sink": None, "prev_source": None, "muted_hw_sinks": [], "muted_hw_sources": []},
            "92": {"audio_active": False, "mic_active": False, "prev_sink": None, "prev_source": None, "muted_hw_sinks": [], "muted_hw_sources": []},
        },
        "leases": {},
        "release_seq": 0,
        "isolation_active": False,
        "hw_card_prev_profile": None,
        "modules": {},
    }


def load_state():
    st = default_state()
    if STATE_FILE.exists():
        try:
            raw = json.loads(STATE_FILE.read_text())
            for k in ("0", "92"):
                if isinstance(raw.get("sessions", {}).get(k), dict):
                    st["sessions"][k].update(raw["sessions"][k])
            if isinstance(raw.get("leases"), dict):
                st["leases"] = raw["leases"]
            st["release_seq"] = int(raw.get("release_seq") or 0)
            st["isolation_active"] = bool(raw.get("isolation_active", False))
            st["hw_card_prev_profile"] = raw.get("hw_card_prev_profile")
            if isinstance(raw.get("modules"), dict):
                st["modules"] = raw["modules"]
        except Exception:
            pass
    return st


def save_state(st):
    tmp = STATE_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(st, indent=2))
    os.chmod(tmp, 0o600)
    tmp.replace(STATE_FILE)


def is_virtual_sink(name: str) -> bool:
    return name.startswith("HomeCloud_Audio_") or name.startswith("HomeCloud_MicSink_")


def is_virtual_source(name: str) -> bool:
    return name.startswith("HomeCloud_Mic_") or name.startswith("HomeCloud_Audio_") or name.startswith("HomeCloud_MicSink_")


def pid_alive(pid: int) -> bool:
    if pid <= 1:
        return False
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def prune_dead_leases(st: dict):
    dead = []
    now = time.time()
    for sess, info in list((st.get("leases") or {}).items()):
        if not isinstance(info, dict):
            dead.append(sess)
            continue
        pid = info.get("voxl_pid")
        if isinstance(pid, int) and pid > 1 and not pid_alive(pid):
            dead.append(sess)
        elif pid is None and now - info.get("ts", 0) > 30:
            dead.append(sess)
    for sess in dead:
        st["leases"].pop(sess, None)


def set_hwcam_mode(mode: str):
    """Signals root systemd path watcher (homecloud-hwcam.path) to unbind/rebind physical webcam."""
    cur_mode = ""
    if HWCAM_MODE_FILE.exists():
        try:
            cur_mode = HWCAM_MODE_FILE.read_text().strip()
        except Exception:
            pass
    phys_present = Path("/dev/video0").exists() or Path("/dev/video1").exists()
    usb_unbound = (
        Path("/sys/bus/usb/devices/1-11:1.0").exists()
        and not Path("/sys/bus/usb/drivers/uvcvideo/1-11:1.0").exists()
    )
    needs_sync = (
        cur_mode != mode
        or (mode == "remote" and phys_present)
        or (mode == "local" and usb_unbound)
    )
    if not needs_sync:
        return
    tmp = HWCAM_MODE_FILE.with_suffix(".tmp")
    tmp.write_text(f"{mode}\n")
    os.chmod(tmp, 0o644)
    tmp.replace(HWCAM_MODE_FILE)
    HWCAM_TRIGGER_FILE.write_text(f"{mode}:{time.time():.6f}\n")


def get_card_profile(card_name: str) -> str | None:
    cards = pactl_json("list", "cards") or []
    for c in cards:
        if c.get("name") == card_name:
            return c.get("active_profile")
    return None


def cleanup_legacy_mic_modules():
    """Remove old fragile module-null-sink/module-remap-source mic bridges & stale -1 metadata."""
    r = run(["pactl", "list", "short", "modules"])
    if r.returncode == 0 and r.stdout:
        to_unload = []
        for line in r.stdout.splitlines():
            parts = line.split("\t")
            if len(parts) >= 2 and parts[0].isdigit():
                arg = "\t".join(parts[1:])
                if (
                    "HomeCloud_MicSink_" in arg
                    or ("module-remap-source" in arg and "HomeCloud_Mic_" in arg)
                ):
                    to_unload.append(parts[0])
        for mid in reversed(to_unload):
            pactl("unload-module", mid)


def save_baseline(force=False):
    if BASELINE_FILE.exists() and not force:
        return
    info = pactl_json("info") or {}
    sinks = pactl_json("list", "sinks") or []
    sources = pactl_json("list", "sources") or []
    def_sink = info.get("default_sink_name") or ""
    def_src = info.get("default_source_name") or ""
    if is_virtual_sink(def_sink):
        hw = [s["name"] for s in sinks if not is_virtual_sink(s.get("name", ""))]
        def_sink = hw[0] if hw else def_sink
    if is_virtual_source(def_src):
        hw = [s["name"] for s in sources if not is_virtual_source(s.get("name", "")) and not s.get("name", "").endswith(".monitor")]
        def_src = hw[0] if hw else def_src
    card_prof = get_card_profile(ALSA_CARD)
    if not card_prof or card_prof == "off":
        card_prof = DEFAULT_ALSA_PROFILE
    baseline = {
        "captured_at": int(time.time()),
        "default_sink": def_sink,
        "default_source": def_src,
        "card_profiles": {ALSA_CARD: card_prof},
        "sink_mutes": {
            s["name"]: bool(s.get("mute", False))
            for s in sinks
            if not is_virtual_sink(s.get("name", ""))
        },
        "source_mutes": {
            s["name"]: bool(s.get("mute", False))
            for s in sources
            if not is_virtual_source(s.get("name", "")) and not s.get("name", "").endswith(".monitor")
        },
    }
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    tmp = BASELINE_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(baseline, indent=2))
    os.chmod(tmp, 0o600)
    tmp.replace(BASELINE_FILE)


def ensure_sink(session: str, st: dict) -> bool:
    cfg = SESSIONS[session]
    sinks = pactl_json("list", "sinks") or []
    found = any(s.get("name") == cfg["sink"] for s in sinks)
    if not found:
        desc = esc_modarg(cfg["sink_desc"])
        r = pactl(
            "load-module",
            "module-null-sink",
            f"sink_name={cfg['sink']}",
            "format=float32le",
            "rate=48000",
            "channels=2",
            f'sink_properties="device.description=\'{desc}\'"',
        )
        if r.returncode != 0:
            return False
        mod_id = r.stdout.strip()
        if mod_id.isdigit():
            st.setdefault("modules", {})[cfg["sink"]] = int(mod_id)
    pactl("set-sink-mute", cfg["sink"], "0")
    pactl("set-sink-volume", cfg["sink"], "100%")
    pactl("set-source-mute", f"{cfg['sink']}.monitor", "0")
    return True


def ensure_mic(session: str, _st: dict) -> bool:
    cleanup_legacy_mic_modules()
    cfg = SESSIONS[session]
    sources = pactl_json("list", "sources") or []
    if not any(s.get("name") == cfg["mic"] for s in sources):
        desc = cfg["mic_desc"].replace('"', "")
        args_str = (
            f'{{ factory.name = support.null-audio-sink '
            f'node.name = "{cfg["mic"]}" '
            f'node.description = "{desc}" '
            f'media.class = "Audio/Source/Virtual" '
            f'audio.rate = 48000 audio.channels = 1 audio.position = "MONO" '
            f'monitor.channel-volumes = true monitor.passthrough = true '
            f'node.pause-on-idle = false priority.session = 550 priority.driver = 550 '
            f'object.linger = true }}'
        )
        r = run(["pw-cli", "create-node", "adapter", args_str])
        if r.returncode != 0:
            return False
        time.sleep(0.1)
    pactl("set-source-mute", cfg["mic"], "0")
    pactl("set-source-volume", cfg["mic"], "100%")
    return True


def pid_display(pid_str: str) -> str | None:
    if not pid_str or not pid_str.isdigit():
        return None
    cur = int(pid_str)
    for _ in range(6):
        if cur <= 1:
            break
        try:
            raw = Path(f"/proc/{cur}/environ").read_bytes()
            for item in raw.split(b"\x00"):
                if item.startswith(b"DISPLAY="):
                    val = item.split(b"=", 1)[1].decode("utf-8", "ignore")
                    if val.startswith(":92"):
                        return "92"
                    if val.startswith(":0"):
                        return "0"
        except Exception:
            pass
        try:
            stat = Path(f"/proc/{cur}/stat").read_text()
            after = stat.rsplit(")", 1)[1].split()
            cur = int(after[1])
        except Exception:
            break
    return None


def resolve_stream_session(props: dict) -> str | None:
    disp = str(props.get("window.x11.display") or "")
    if disp.startswith(":92"):
        return "92"
    if disp.startswith(":0"):
        return "0"
    return pid_display(str(props.get("application.process.id") or ""))


def is_voxl_internal_stream(props: dict) -> bool:
    app = str(props.get("application.name") or "").lower()
    binary = str(props.get("application.process.binary") or "").lower()
    node = str(props.get("node.name") or "").lower()
    media = str(props.get("media.name") or "")
    return (
        app == "voxl"
        or app.startswith("voxl-mic")
        or binary == "voxl"
        or node.startswith("voxl")
        or media == "HomeCloud Mic Upstream"
    )


def active_owner_session(st: dict, fallback: str) -> str:
    leases = st.get("leases") or {}
    if fallback in leases:
        return fallback
    if len(leases) == 1:
        return next(iter(leases.keys()))
    return fallback


def sync_streams(session: str, st: dict):
    cfg = SESSIONS[session]
    sess_st = st["sessions"][session]
    isolated = bool(st.get("isolation_active"))
    audio_on = bool(sess_st.get("audio_active")) or isolated
    mic_on = bool(sess_st.get("mic_active")) or isolated
    single_lease = len(st.get("leases") or {}) == 1 and session in (st.get("leases") or {})

    if audio_on:
        inputs = pactl_json("list", "sink-inputs") or []
        for si in inputs:
            props = si.get("properties") or {}
            if is_voxl_internal_stream(props):
                continue
            target_sess = resolve_stream_session(props)
            if target_sess == session or ((session == "0" or single_lease) and target_sess is None):
                pactl("move-sink-input", str(si["index"]), cfg["sink"])

    if mic_on:
        outputs = pactl_json("list", "source-outputs") or []
        for so in outputs:
            props = so.get("properties") or {}
            if is_voxl_internal_stream(props):
                continue
            # Never touch internal WirePlumber/monitor loopbacks
            if str(props.get("node.name") or "").startswith("input.HomeCloud_"):
                continue
            target_sess = resolve_stream_session(props)
            if target_sess == session or ((session == "0" or single_lease) and target_sess is None):
                pactl("move-source-output", str(so["index"]), cfg["mic"])


def hw_sinks_quiet_check(st: dict, force_active: bool = False):
    """Mute any remaining non-virtual sinks (e.g. BT/HDMI) while remote audio is isolated."""
    if not (force_active or st.get("isolation_active") or st["sessions"]["0"]["audio_active"] or st["sessions"]["92"]["audio_active"]):
        return
    sinks = pactl_json("list", "sinks") or []
    for s in sinks:
        name = s.get("name", "")
        if is_virtual_sink(name):
            continue
        if not s.get("mute", False):
            pactl("set-sink-mute", name, "1")
            if name not in st["sessions"]["0"]["muted_hw_sinks"]:
                st["sessions"]["0"]["muted_hw_sinks"].append(name)


def mute_hw_sinks() -> list[str]:
    """Mute all non-virtual hardware playback sinks and return their names."""
    sinks = pactl_json("list", "sinks") or []
    hw = [s["name"] for s in sinks if s.get("name") and not is_virtual_sink(s["name"])]
    for name in hw:
        pactl("set-sink-mute", name, "1")
    return hw


def engage_isolation(session: str, st: dict):
    save_baseline(force=False)
    cur_prof = get_card_profile(ALSA_CARD)
    if cur_prof and cur_prof != "off":
        st["hw_card_prev_profile"] = cur_prof
        # Pre-mute physical sinks before tearing down card profile so WirePlumber remembers mute=true on restore.
        hw_sinks_quiet_check(st, force_active=True)
        time.sleep(0.03)
        pactl("set-card-profile", ALSA_CARD, "off")
        time.sleep(0.06)
    st["isolation_active"] = True
    ensure_sink(session, st)
    ensure_mic(session, st)
    pactl("set-default-sink", SESSIONS[session]["sink"])
    pactl("set-default-source", SESSIONS[session]["mic"])
    sync_streams(session, st)
    hw_sinks_quiet_check(st)
    set_hwcam_mode("remote")


def restore_hw_isolation(st: dict):
    set_hwcam_mode("local")
    baseline = {}
    if BASELINE_FILE.exists():
        try:
            baseline = json.loads(BASELINE_FILE.read_text())
        except Exception:
            pass

    # Silence non-voxl playback streams across the card/sink transition to prevent any burst
    # on Host physical speakers while ALSA sinks initialize and streams move back.
    muted_temp_inputs = []
    for si in pactl_json("list", "sink-inputs") or []:
        props = si.get("properties") or {}
        if not is_voxl_internal_stream(props) and not si.get("mute", False):
            idx_str = str(si["index"])
            if pactl("set-sink-input-mute", idx_str, "1").returncode == 0:
                muted_temp_inputs.append(idx_str)

    try:
        mute_hw_sinks()

        target_prof = (
            st.get("hw_card_prev_profile")
            or (baseline.get("card_profiles") or {}).get(ALSA_CARD)
            or DEFAULT_ALSA_PROFILE
        )
        if get_card_profile(ALSA_CARD) == "off":
            candidates = []
            for prof in (target_prof, DEFAULT_ALSA_PROFILE, "output:analog-stereo"):
                if prof and prof not in candidates:
                    candidates.append(prof)
            for prof in candidates:
                if pactl("set-card-profile", ALSA_CARD, prof).returncode == 0:
                    break
            for _ in range(75):
                if mute_hw_sinks():
                    break
                time.sleep(0.02)

        for sess_k in ("0", "92"):
            for name in list(st["sessions"][sess_k].get("muted_hw_sources") or []):
                pactl("set-source-mute", name, "0")
            st["sessions"][sess_k]["muted_hw_sinks"] = []
            st["sessions"][sess_k]["muted_hw_sources"] = []

        hw_sinks = [s["name"] for s in (pactl_json("list", "sinks") or []) if s.get("name") and not is_virtual_sink(s["name"])]
        def_sink = baseline.get("default_sink")
        if not def_sink or def_sink not in hw_sinks:
            def_sink = hw_sinks[0] if hw_sinks else None
        if def_sink:
            pactl("set-default-sink", def_sink)
            for si in pactl_json("list", "sink-inputs") or []:
                props = si.get("properties") or {}
                if not is_voxl_internal_stream(props):
                    pactl("move-sink-input", str(si["index"]), def_sink)
            pactl("set-sink-mute", def_sink, "0")
            pactl("set-sink-volume", def_sink, "100%")
        for name in hw_sinks:
            pactl("set-sink-mute", name, "0")

        sources = pactl_json("list", "sources") or []
        hw_srcs = [
            s["name"] for s in sources
            if not is_virtual_source(s.get("name", "")) and not s.get("name", "").endswith(".monitor")
        ]
        def_src = baseline.get("default_source")
        if not def_src or def_src not in hw_srcs:
            def_src = hw_srcs[0] if hw_srcs else None
        if def_src:
            pactl("set-default-source", def_src)
            for so in pactl_json("list", "source-outputs") or []:
                props = so.get("properties") or {}
                if not is_voxl_internal_stream(props):
                    pactl("move-source-output", str(so["index"]), def_src)

        for k, v in (baseline.get("source_mutes") or {}).items():
            pactl("set-source-mute", k, "1" if v else "0")

        st["isolation_active"] = False
        st["hw_card_prev_profile"] = None
    finally:
        for idx_str in muted_temp_inputs:
            pactl("set-sink-input-mute", idx_str, "0")


def _claim_session_unlocked(session: str, st: dict, caller_pid: int | None = None):
    prune_dead_leases(st)
    lease = {"ts": int(time.time())}
    if caller_pid and caller_pid > 1:
        try:
            comm = Path(f"/proc/{caller_pid}/comm").read_text().strip()
            if comm == "voxl":
                lease["voxl_pid"] = caller_pid
        except Exception:
            pass
    st.setdefault("leases", {})[session] = lease
    st["release_seq"] = int(st.get("release_seq") or 0) + 1
    engage_isolation(session, st)


def claim_session(session: str, caller_pid: int | None = None):
    with with_lock():
        st = load_state()
        _claim_session_unlocked(session, st, caller_pid=caller_pid)
        save_state(st)


def release_session(session: str, immediate: bool = False):
    spawn_seq = None
    with with_lock():
        st = load_state()
        prune_dead_leases(st)
        st.get("leases", {}).pop(session, None)
        st["sessions"][session]["audio_active"] = False
        st["sessions"][session]["mic_active"] = False
        remaining = st.get("leases") or {}
        if remaining:
            other = next(iter(remaining.keys()))
            engage_isolation(other, st)
        elif immediate:
            st["release_seq"] = int(st.get("release_seq") or 0) + 1
            restore_hw_isolation(st)
        else:
            st["release_seq"] = int(st.get("release_seq") or 0) + 1
            spawn_seq = st["release_seq"]
        save_state(st)

    if spawn_seq is not None:
        subprocess.Popen(
            [sys.executable, str(Path(__file__).resolve()), "deferred-release", "--seq", str(spawn_seq)],
            env=pa_env(),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )


def deferred_release(seq: int):
    time.sleep(GRACE_SECONDS)
    with with_lock():
        st = load_state()
        prune_dead_leases(st)
        if int(st.get("release_seq") or 0) != seq:
            return
        if st.get("leases"):
            return
        restore_hw_isolation(st)
        save_state(st)


def enable_audio(session: str, caller_pid: int | None = None):
    with with_lock():
        st = load_state()
        st["sessions"][session]["audio_active"] = True
        _claim_session_unlocked(session, st, caller_pid=caller_pid)
        save_state(st)


def disable_audio(session: str):
    with with_lock():
        st = load_state()
        st["sessions"][session]["audio_active"] = False
        save_state(st)


def enable_mic(session: str, caller_pid: int | None = None):
    with with_lock():
        st = load_state()
        st["sessions"][session]["mic_active"] = True
        _claim_session_unlocked(session, st, caller_pid=caller_pid)
        save_state(st)


def disable_mic(session: str):
    with with_lock():
        st = load_state()
        st["sessions"][session]["mic_active"] = False
        save_state(st)


def watch_loop(session: str, duration: int = 0):
    """Real-time PipeWire event watcher isolating new streams to active remote virtual devices."""
    proc = subprocess.Popen(
        ["pactl", "subscribe"], env=pa_env(), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True
    )
    t0 = time.time()
    try:
        for line in proc.stdout:
            if duration > 0 and time.time() - t0 > duration:
                break
            if ("'new' on sink-input" in line) or ("'new' on source-output" in line):
                with with_lock():
                    st = load_state()
                    target = active_owner_session(st, session)
                    sync_streams(target, st)
                    hw_sinks_quiet_check(st)
                    save_state(st)
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=2)
        except Exception:
            proc.kill()


def get_status(session: str):
    info = pactl_json("info") or {}
    sinks = pactl_json("list", "sinks") or []
    sources = pactl_json("list", "sources") or []
    inputs = pactl_json("list", "sink-inputs") or []
    outputs = pactl_json("list", "source-outputs") or []
    cfg = SESSIONS[session]
    st = load_state()
    prune_dead_leases(st)
    sess_st = st["sessions"][session]
    sink_obj = next((s for s in sinks if s.get("name") == cfg["sink"]), None)
    mic_obj = next((s for s in sources if s.get("name") == cfg["mic"]), None)
    hw_sinks = [
        {"name": s["name"], "mute": bool(s.get("mute")), "desc": s.get("description", "")}
        for s in sinks if not is_virtual_sink(s.get("name", ""))
    ]
    hw_sink_indices = {s["index"] for s in sinks if not is_virtual_sink(s.get("name", ""))}
    local_active_inputs = sum(
        1 for si in inputs
        if si.get("sink") in hw_sink_indices and not is_voxl_internal_stream(si.get("properties") or {})
    )
    cam_path = Path("/dev/video10")
    cam_name = ""
    if Path("/sys/class/video4linux/video10/name").exists():
        cam_name = Path("/sys/class/video4linux/video10/name").read_text().strip()
    pw_links = run(["pw-link", "-l"]).stdout
    return {
        "session": session,
        "default_sink": info.get("default_sink_name"),
        "default_source": info.get("default_source_name"),
        "alsa_card_profile": get_card_profile(ALSA_CARD),
        "isolation_active": bool(st.get("isolation_active")),
        "active_leases": list((st.get("leases") or {}).keys()),
        "virtual_sink": cfg["sink"],
        "virtual_sink_present": sink_obj is not None,
        "virtual_sink_active": bool(sess_st.get("audio_active")),
        "virtual_mic": cfg["mic"],
        "virtual_mic_present": mic_obj is not None,
        "virtual_mic_active": bool(sess_st.get("mic_active")),
        "hw_sinks": hw_sinks,
        "local_hw_sink_inputs": local_active_inputs,
        "source_outputs_count": len(outputs),
        "camera_device": str(cam_path) if cam_path.exists() else None,
        "camera_label": cam_name or None,
        "physical_webcam_present": Path("/dev/video0").exists(),
        "mic_pw_link_ok": f"{cfg['mic']}:input_MONO" in pw_links,
    }


def restore_baseline():
    with with_lock():
        st = load_state()
        st["leases"] = {}
        st["release_seq"] = int(st.get("release_seq") or 0) + 1
        st["sessions"]["0"]["audio_active"] = False
        st["sessions"]["0"]["mic_active"] = False
        st["sessions"]["92"]["audio_active"] = False
        st["sessions"]["92"]["mic_active"] = False
        restore_hw_isolation(st)
        save_state(st)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("action", choices=[
        "save-baseline", "restore-baseline", "ensure-session",
        "claim-session", "release-session", "deferred-release",
        "enable-audio", "disable-audio", "enable-mic", "disable-mic",
        "sync-streams", "watch", "status"
    ])
    p.add_argument("--session", choices=["0", "92"], default="0")
    p.add_argument("--force", action="store_true")
    p.add_argument("--immediate", action="store_true")
    p.add_argument("--seq", type=int, default=0)
    p.add_argument("--duration", type=int, default=0)
    args = p.parse_args()
    ppid = os.getppid()

    if args.action == "save-baseline":
        with with_lock():
            save_baseline(force=args.force)
    elif args.action == "restore-baseline":
        restore_baseline()
    elif args.action == "ensure-session":
        with with_lock():
            save_baseline(force=False)
            st = load_state()
            ok1 = ensure_sink(args.session, st)
            ok2 = ensure_mic(args.session, st)
            save_state(st)
            print(json.dumps({"sink_ok": ok1, "mic_ok": ok2}))
    elif args.action == "claim-session":
        claim_session(args.session, caller_pid=ppid)
    elif args.action == "release-session":
        release_session(args.session, immediate=args.immediate)
    elif args.action == "deferred-release":
        deferred_release(args.seq)
    elif args.action == "enable-audio":
        enable_audio(args.session, caller_pid=ppid)
    elif args.action == "disable-audio":
        disable_audio(args.session)
    elif args.action == "enable-mic":
        enable_mic(args.session, caller_pid=ppid)
    elif args.action == "disable-mic":
        disable_mic(args.session)
    elif args.action == "sync-streams":
        with with_lock():
            st = load_state()
            target = active_owner_session(st, args.session)
            sync_streams(target, st)
            hw_sinks_quiet_check(st)
            save_state(st)
    elif args.action == "watch":
        watch_loop(args.session, duration=args.duration)
    elif args.action == "status":
        print(json.dumps(get_status(args.session), indent=2))


if __name__ == "__main__":
    main()
