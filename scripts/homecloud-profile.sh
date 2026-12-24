#!/bin/bash
# Yasaboy HomeCloud — Reversible Resolution Profile Switcher
# Mode 1: Cinnamon HD (1366x768 @ 60Hz 1:1) - Native Panel Default
# Mode 2: Cinnamon Full HD (1920x1080 @ 60Hz) - XRandR Logical 1080p with 30s Independent Watchdog
set -euo pipefail

export DISPLAY="${DISPLAY:-:0}"
export XAUTHORITY="${XAUTHORITY:-${HOMECLOUD_XAUTHORITY:-/home/${HOMECLOUD_USER}/.Xauthority}}"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/1000}"
export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=${XDG_RUNTIME_DIR}/bus}"

# Safety guard: prevent virtual displays (like :92) from altering physical display parameters
if [ "${DISPLAY:-:0}" != ":0" ]; then
    case "${1:-status}" in
        status|status-json)
            echo '{"profile":"FULL_HD","geometry":"1920x1080","width":1920,"height":1080,"output":"Virtual-1080p","watchdog_active":false,"remaining_sec":0,"display_power":"virtual","virtual_display":true}'
            exit 0
            ;;
        power-settings)
            echo '{"enabled":false,"inactivity_seconds":0,"display_power":"virtual","virtual_display":true,"active_viewers":0,"override_active":false,"override_remaining_sec":0}'
            exit 0
            ;;
        display-off|display-on|clear-override|set-power-settings|fhd|hd|confirm|revert|fhd-arm)
            echo "Error: Physical monitor actions are prohibited on virtual display $DISPLAY" >&2
            exit 1
            ;;
    esac
fi

STATE_DIR="${HOMECLOUD_CONFIG_DIR:-/etc/homecloud}"
STATE_FILE="$STATE_DIR/profile.state"
WATCHDOG_STATE_FILE="$STATE_DIR/watchdog.state"
WATCHDOG_PID_FILE="/tmp/homecloud-watchdog.pid"
mkdir -p "$STATE_DIR"

# Native panel parameters
NATIVE_OUT="eDP-1"
NATIVE_MODE="1366x768"
NATIVE_SCALE="1x1"
FHD_SCALE_FROM="1920x1080"
TIMEOUT_SECS=30

get_current_geometry() {
    xwininfo -root 2>/dev/null | awk '/Width:/{w=$2} /Height:/{h=$2} END{if(w&&h) print w"x"h; else print "unknown"}'
}

get_active_profile() {
    local geom
    geom=$(get_current_geometry)
    if [ "$geom" = "1920x1080" ]; then
        echo "FULL_HD"
    elif [ "$geom" = "1366x768" ]; then
        echo "HD"
    else
        echo "CUSTOM ($geom)"
    fi
}

is_watchdog_active() {
    if systemctl --user is-active --quiet homecloud-fhd-watchdog.timer 2>/dev/null; then
        return 0
    fi
    if [ -f "$WATCHDOG_PID_FILE" ]; then
        local pid
        pid=$(cat "$WATCHDOG_PID_FILE" 2>/dev/null || true)
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

get_remaining_seconds() {
    if ! is_watchdog_active; then
        echo 0
        return
    fi
    if [ -f "$WATCHDOG_STATE_FILE" ]; then
        local expiry now rem
        expiry=$(grep "^EXPIRES_AT=" "$WATCHDOG_STATE_FILE" 2>/dev/null | cut -d= -f2 || echo 0)
        now=$(date +%s)
        rem=$(( expiry - now ))
        if [ "$rem" -lt 0 ]; then
            echo 0
        else
            echo "$rem"
        fi
    else
        echo 0
    fi
}

kill_watchdog() {
    systemctl --user stop homecloud-fhd-watchdog.timer homecloud-fhd-watchdog.service 2>/dev/null || true
    systemctl --user reset-failed homecloud-fhd-watchdog.service homecloud-fhd-watchdog.timer 2>/dev/null || true
    rm -f "$WATCHDOG_STATE_FILE"
    if [ -f "$WATCHDOG_PID_FILE" ]; then
        local pid
        pid=$(cat "$WATCHDOG_PID_FILE" 2>/dev/null || true)
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            pkill -P "$pid" 2>/dev/null || true
            kill -9 "$pid" 2>/dev/null || true
        fi
        rm -f "$WATCHDOG_PID_FILE"
    fi
}

arm_systemd_watchdog() {
    kill_watchdog
    local now expiry
    now=$(date +%s)
    expiry=$(( now + TIMEOUT_SECS ))
    echo "ARM_TIME=$now" > "$WATCHDOG_STATE_FILE"
    echo "EXPIRES_AT=$expiry" >> "$WATCHDOG_STATE_FILE"

    # Primary: Independent systemd user timer with precise 100ms accuracy
    systemd-run --user \
        --unit=homecloud-fhd-watchdog \
        --timer-property=AccuracySec=100ms \
        --setenv=DISPLAY=:0 \
        --setenv=XAUTHORITY=${HOMECLOUD_XAUTHORITY:-/home/${HOMECLOUD_USER}/.Xauthority} \
        --on-active="${TIMEOUT_SECS}s" \
        ${HOMECLOUD_BIN_DIR:-/usr/local/bin}/homecloud-screen-reset >/dev/null 2>&1 || true

    # Secondary: Independent dual-track subshell fallback
    (
        sleep "$TIMEOUT_SECS"
        if [ -f "$WATCHDOG_STATE_FILE" ]; then
            ${HOMECLOUD_BIN_DIR:-/usr/local/bin}/homecloud-screen-reset >/dev/null 2>&1 || true
        fi
    ) </dev/null >/dev/null 2>&1 &
    disown "$!" 2>/dev/null || true
    echo "$!" > "$WATCHDOG_PID_FILE"
}

DISPLAY_POWER_CTL="/usr/local/libexec/homecloud-display-power"

display_power_ctl() {
    [ -x "$DISPLAY_POWER_CTL" ] && "$DISPLAY_POWER_CTL" --ctl "$@"
}

apply_hd() {
    kill_watchdog
    echo "[homecloud-profile] Applying Mode 1: HD (1366x768 @ 60Hz 1:1)..."
    xrandr --output "$NATIVE_OUT" --mode "$NATIVE_MODE" --scale "$NATIVE_SCALE" --panning "$NATIVE_MODE" 2>/dev/null || true
    display_power_ctl REASSERT_IF_OFF >/dev/null 2>&1 || true
    echo "MODE=HD" > "$STATE_FILE"
    echo "RESOLUTION=1366x768" >> "$STATE_FILE"
    echo "UPDATED=$(date -Iseconds)" >> "$STATE_FILE"
    echo "[homecloud-profile] Active profile is now HD (1366x768)."
}

apply_fhd_arm() {
    # Non-interactive arm and switch for API / web client
    arm_systemd_watchdog
    echo "MODE=FULL_HD_PENDING" > "$STATE_FILE"
    echo "RESOLUTION=1920x1080" >> "$STATE_FILE"
    echo "UPDATED=$(date -Iseconds)" >> "$STATE_FILE"
    xrandr --output "$NATIVE_OUT" --mode "$NATIVE_MODE" --scale-from "$FHD_SCALE_FROM" --panning "$FHD_SCALE_FROM"
    display_power_ctl REASSERT_IF_OFF >/dev/null 2>&1 || true
    echo "[homecloud-profile] FHD armed with ${TIMEOUT_SECS}s systemd watchdog. Scale applied: $FHD_SCALE_FROM on $NATIVE_MODE."
}

confirm_fhd() {
    kill_watchdog
    local geom
    geom=$(get_current_geometry)
    if [ "$geom" != "1920x1080" ]; then
        xrandr --output "$NATIVE_OUT" --mode "$NATIVE_MODE" --scale-from "$FHD_SCALE_FROM" --panning "$FHD_SCALE_FROM" 2>/dev/null || true
        display_power_ctl REASSERT_IF_OFF >/dev/null 2>&1 || true
    fi
    echo "MODE=FULL_HD" > "$STATE_FILE"
    echo "RESOLUTION=1920x1080" >> "$STATE_FILE"
    echo "UPDATED=$(date -Iseconds)" >> "$STATE_FILE"
    echo "[homecloud-profile] Confirmed: Full HD (1920x1080) mode retained."
}

apply_display_off() {
    echo "[homecloud-profile] Turning physical Host LCD backlight OFF..."
    systemctl --user stop homecloud-display-off-watchdog.timer homecloud-display-off-watchdog.service 2>/dev/null || true
    rm -f /run/user/1000/homecloud-display-override 2>/dev/null || true
    if ! display_power_ctl DISPLAY_OFF; then
        echo "[homecloud-profile] Error: homecloud-display-power daemon unreachable." >&2
        return 1
    fi
    echo "[homecloud-profile] Physical LCD backlight turned OFF. Remote stream active."
}

apply_display_on() {
    local override_sec="${2:-300}"
    echo "[homecloud-profile] Turning physical Host LCD backlight ON..."
    systemctl --user stop homecloud-display-off-watchdog.timer homecloud-display-off-watchdog.service 2>/dev/null || true
    display_power_ctl DISPLAY_ON "$override_sec" >/dev/null || ${HOMECLOUD_BIN_DIR:-/usr/local/bin}/homecloud-backlight-restore
    if xset q 2>/dev/null | grep -iE "Monitor is.*(off|standby|suspend)" >/dev/null; then
        ${HOMECLOUD_BIN_DIR:-/usr/local/bin}/homecloud-dpms-restore
    fi
    echo "[homecloud-profile] Physical LCD backlight turned ON."
}

apply_fhd_supervised() {
    echo "=================================================================="
    echo "  Activating Mode 2: FULL HD (1920x1080 @ 60Hz Experimental)      "
    echo "=================================================================="
    echo "Arming independent systemd background watchdog (${TIMEOUT_SECS} seconds)..."
    
    arm_systemd_watchdog

    echo "Applying XRandR --scale-from $FHD_SCALE_FROM on $NATIVE_OUT..."
    xrandr --output "$NATIVE_OUT" --scale-from "$FHD_SCALE_FROM"

    local active_geom
    active_geom=$(get_current_geometry)
    echo "Active X11 Root Window: $active_geom"
    echo ""
    echo "------------------------------------------------------------------"
    echo " 1920x1080 Framebuffer is now ACTIVE."
    echo " Systemd watchdog countdown running: ${TIMEOUT_SECS} seconds."
    echo ""
    echo " To CONFIRM and KEEP Full HD, type: keep (then press Enter)"
    echo " To REVERT immediately, press [ENTER] or [Ctrl+C]"
    echo "------------------------------------------------------------------"

    local choice=""
    if read -r -t "$TIMEOUT_SECS" choice; then
        if [ "$choice" = "keep" ]; then
            confirm_fhd
            return 0
        fi
    fi

    echo ""
    echo "[homecloud-profile] Reverting to Mode 1 (HD 1366x768 baseline)..."
    apply_hd
}

launch_gui() {
    if ! command -v zenity >/dev/null 2>&1; then
        echo "Error: zenity is required for GUI mode." >&2
        exit 1
    fi

    local current_mode
    current_mode=$(get_active_profile)

    local selected
    selected=$(zenity --list --radiolist \
        --title="Yasaboy HomeCloud Profile Switcher" \
        --text="Select Display Resolution Profile:\nCurrent Mode: <b>$current_mode</b>\n<i>(Full HD includes a 30s auto-revert safety countdown)</i>" \
        --column="Select" --column="Profile" --column="Description" \
        "$([ "$current_mode" = "HD" ] && echo TRUE || echo FALSE)" "HD" "1366×768 @ 60Hz (Stable Default)" \
        "$([ "$current_mode" = "FULL_HD" ] && echo TRUE || echo FALSE)" "FULL_HD" "1920×1080 @ 60Hz (Experimental)" \
        --width=480 --height=260) || exit 0

    case "$selected" in
        HD)
            apply_hd
            zenity --info --title="Profile Switcher" --text="Switched to Mode 1: HD (1366×768 @ 60Hz).\nStable baseline active." --timeout=3
            ;;
        FULL_HD)
            arm_systemd_watchdog
            xrandr --output "$NATIVE_OUT" --scale-from "$FHD_SCALE_FROM"

            if zenity --question \
                --title="Confirm Full HD Mode (30s Timeout)" \
                --text="Full HD (1920×1080) mode is currently active.\n\nDoes the display look correct on your remote browser?\n\nClick 'Yes' within 30 seconds to KEEP this mode.\nClick 'No' or wait to automatically REVERT." \
                --ok-label="Keep Changes" --cancel-label="Revert to HD" \
                --timeout="$TIMEOUT_SECS"; then
                confirm_fhd
                zenity --info --title="Confirmed" --text="Full HD (1920×1080) mode confirmed and retained." --timeout=3
            else
                apply_hd
                zenity --info --title="Reverted" --text="Reverted to Mode 1: HD (1366×768 baseline)." --timeout=3
            fi
            ;;
    esac
}

show_status() {
    local profile geom w_active rem
    profile=$(get_active_profile)
    geom=$(get_current_geometry)
    w_active="Idle"
    if is_watchdog_active; then
        rem=$(get_remaining_seconds)
        w_active="ACTIVE (${rem}s remaining)"
    fi
    echo "=========================================================="
    echo "  Yasaboy HomeCloud — Resolution Profile Status           "
    echo "=========================================================="
    echo "  Active Profile:       $profile"
    echo "  Root Window Geometry: $geom"
    echo "  Physical Output:      $NATIVE_OUT"
    echo "  Native Matrix:        $NATIVE_MODE @ 60 Hz"
    echo "  Voxl Target:          60 FPS, CRF 22, ultrafast"
    echo "  Watchdog Status:      $w_active"
    echo "=========================================================="
}

show_status_json() {
    local profile geom w_active rem width height dpms_state ctl_json
    profile=$(get_active_profile)
    geom=$(get_current_geometry)
    width=$(echo "$geom" | cut -d'x' -f1)
    height=$(echo "$geom" | cut -d'x' -f2)
    rem=0
    w_active=false
    if is_watchdog_active; then
        w_active=true
        rem=$(get_remaining_seconds)
    fi
    dpms_state="on"
    if ctl_json=$(display_power_ctl STATUS 2>/dev/null); then
        dpms_state=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d.get("display_power","on"))' "$ctl_json" 2>/dev/null || echo "on")
    else
        local bri blp
        bri=$(cat /sys/class/backlight/intel_backlight/brightness 2>/dev/null || echo 1)
        blp=$(cat /sys/class/backlight/intel_backlight/bl_power 2>/dev/null || echo 0)
        if [ "${bri:-1}" -eq 0 ] || [ "${blp:-0}" -ne 0 ] || xset q 2>/dev/null | grep -iE "Monitor is.*(off|standby|suspend)" >/dev/null; then
            dpms_state="off"
        fi
    fi
    printf '{"profile":"%s","geometry":"%s","width":%s,"height":%s,"output":"%s","watchdog_active":%s,"remaining_sec":%s,"display_power":"%s"}\n' \
        "$profile" "$geom" "${width:-0}" "${height:-0}" "$NATIVE_OUT" "$w_active" "$rem" "$dpms_state"
}

show_power_settings_json() {
    local ctl_json
    if ctl_json=$(display_power_ctl STATUS 2>/dev/null); then
        echo "$ctl_json"
        return 0
    fi
    local conf="${HOMECLOUD_CONFIG_DIR:-/etc/homecloud}/screen-off.conf"
    local enabled="true"
    local timeout="120"
    if [ -f "$conf" ]; then
        if grep -qi "ENABLED=false" "$conf"; then enabled="false"; fi
        local t
        t=$(grep -i "INACTIVITY_SECONDS=" "$conf" | cut -d'=' -f2 | tr -d ' ' || true)
        if [ -n "$t" ]; then timeout="$t"; fi
    fi
    local bri blp dpms_state="on"
    bri=$(cat /sys/class/backlight/intel_backlight/brightness 2>/dev/null || echo 1)
    blp=$(cat /sys/class/backlight/intel_backlight/bl_power 2>/dev/null || echo 0)
    if [ "${bri:-1}" -eq 0 ] || [ "${blp:-0}" -ne 0 ] || xset q 2>/dev/null | grep -iE "Monitor is.*(off|standby|suspend)" >/dev/null; then
        dpms_state="off"
    fi
    local viewers=0
    if [ -f "/run/user/1000/homecloud-viewers-0" ]; then
        viewers=$(cat "/run/user/1000/homecloud-viewers-0" 2>/dev/null || echo 0)
    elif [ -f "/run/user/1000/homecloud-viewers" ]; then
        viewers=$(cat "/run/user/1000/homecloud-viewers" 2>/dev/null || echo 0)
    fi
    printf '{"enabled":%s,"inactivity_seconds":%s,"display_power":"%s","policy":"%s","active_viewers":%s,"override_active":false,"override_remaining_sec":0}\n' \
        "$enabled" "$timeout" "$dpms_state" "$dpms_state" "${viewers:-0}"
}

set_power_settings() {
    local enabled="${1:-true}"
    local timeout="${2:-120}"
    if ! display_power_ctl SET_AUTO "$enabled" "$timeout" >/dev/null 2>&1; then
        local conf="${HOMECLOUD_CONFIG_DIR:-/etc/homecloud}/screen-off.conf"
        mkdir -p "${HOMECLOUD_CONFIG_DIR:-/etc/homecloud}"
        echo "ENABLED=$enabled" > "$conf"
        echo "INACTIVITY_SECONDS=$timeout" >> "$conf"
        if [ "$enabled" = "false" ] || [ "$timeout" = "0" ]; then
            apply_display_on
        fi
    fi
    echo "[homecloud-profile] Power settings updated: ENABLED=$enabled, TIMEOUT=${timeout}s"
}

clear_override() {
    display_power_ctl CLEAR_OVERRIDE >/dev/null 2>&1 || rm -f /run/user/1000/homecloud-display-override 2>/dev/null || true
    echo "[homecloud-profile] Manual display override cleared."
}

sync_gpu_user_env() {
    local target="$1"
    local uid_num
    uid_num=$(id -u homecloud 2>/dev/null || echo 1000)
    export XDG_RUNTIME_DIR="/run/user/${uid_num}"
    if [ -S "${XDG_RUNTIME_DIR}/bus" ]; then
        export DBUS_SESSION_BUS_ADDRESS="unix:path=${XDG_RUNTIME_DIR}/bus"
    fi
    if [ "$target" = "nvidia" ]; then
        systemctl --user set-environment __NV_PRIME_RENDER_OFFLOAD=1 __GLX_VENDOR_LIBRARY_NAME=nvidia __VK_LAYER_NV_optimus=NVIDIA_only DRI_PRIME=1 2>/dev/null || true
    elif [ "$target" = "intel" ]; then
        systemctl --user unset-environment __NV_PRIME_RENDER_OFFLOAD __GLX_VENDOR_LIBRARY_NAME __VK_LAYER_NV_optimus 2>/dev/null || true
        systemctl --user set-environment DRI_PRIME=0 2>/dev/null || true
    else
        # Auto Hybrid: keep desktop & everyday apps on Intel HD 630; switcherooctl / homecloud-gpu-run handles 940MX on demand
        systemctl --user unset-environment __NV_PRIME_RENDER_OFFLOAD __GLX_VENDOR_LIBRARY_NAME __VK_LAYER_NV_optimus DRI_PRIME 2>/dev/null || true
    fi
}

show_gpu_json() {
    local conf="${HOMECLOUD_CONFIG_DIR:-/etc/homecloud}/gpu.conf"
    local mode="auto"
    if [ -f "$conf" ]; then
        local m
        m=$(grep -i "^GPU_MODE=" "$conf" | cut -d'=' -f2 | tr -d ' ' || true)
        if [ "$m" = "intel" ] || [ "$m" = "nvidia" ] || [ "$m" = "auto" ]; then
            mode="$m"
        fi
    fi
    local nv_ver="none"
    local nv_temp="0"
    local nv_vram="2048"
    local nv_used="0"
    local nv_pstate="P8"
    if command -v nvidia-smi >/dev/null 2>&1; then
        local q
        q=$(nvidia-smi --query-gpu=driver_version,temperature.gpu,memory.total,memory.used,pstate --format=csv,noheader,nounits 2>/dev/null | head -n1 || true)
        if [ -n "$q" ]; then
            nv_ver=$(echo "$q" | cut -d',' -f1 | tr -d ' ')
            nv_temp=$(echo "$q" | cut -d',' -f2 | tr -d ' ')
            nv_vram=$(echo "$q" | cut -d',' -f3 | tr -d ' ')
            nv_used=$(echo "$q" | cut -d',' -f4 | tr -d ' ')
            nv_pstate=$(echo "$q" | cut -d',' -f5 | tr -d ' ')
        fi
    fi
    local switcheroo_ok="false"
    if systemctl is-active --quiet switcheroo-control 2>/dev/null && command -v switcherooctl >/dev/null 2>&1; then
        switcheroo_ok="true"
    fi
    local active_name="Auto Hybrid (Intel Display + NVIDIA On-Demand)"
    local driver_str="i915 + NVIDIA ${nv_ver} (PRIME)"
    local prime_offload="false"
    local note="Compositor & normal apps stay on Intel HD 630; 3D/PRIME apps (switcherooctl / homecloud-gpu-run) use NVIDIA 940MX on demand."
    if [ "$mode" = "nvidia" ]; then
        if [ "$nv_ver" != "none" ]; then
            active_name="NVIDIA GeForce 940MX (Prefer PRIME for New 3D Apps)"
            driver_str="NVIDIA ${nv_ver} (OpenGL 4.6 / CUDA)"
            prime_offload="true"
            note="New systemd/DBus & homecloud-gpu-run launches prefer NVIDIA 940MX; already-running apps and Xorg stay on their launch GPU."
        else
            active_name="NVIDIA GeForce 940MX (Driver Unavailable)"
            note="NVIDIA driver inactive; falling back to Intel HD 630."
        fi
    elif [ "$mode" = "intel" ]; then
        active_name="Intel HD Graphics 630 (Forced Power-Save)"
        driver_str="i915 / Mesa Intel KBL GT2"
        note="All desktop apps and homecloud-gpu-run launches stay on Intel HD 630."
    elif [ "$nv_ver" = "none" ]; then
        active_name="Auto Hybrid (Intel HD 630 Active)"
        driver_str="i915 / Mesa Intel KBL GT2"
    fi
    printf '{"mode":"%s","active_gpu":"%s","display_gpu":"Intel HD Graphics 630 (i915)","vendor":"Intel [8086:591b] + NVIDIA [10de:179c]","driver":"%s","nvidia_driver":"%s","vram_mb":%s,"vram_used_mb":%s,"temp_c":%s,"pstate":"%s","prime_offload":%s,"switcheroo_available":%s,"nvenc_available":false,"changes_video_encoder":false,"note":"%s","status":"active"}\n' \
        "$mode" "$active_name" "$driver_str" "$nv_ver" "${nv_vram:-2048}" "${nv_used:-0}" "${nv_temp:-0}" "${nv_pstate:-P8}" "$prime_offload" "$switcheroo_ok" "$note"
}

set_gpu_mode() {
    local target="${1:-auto}"
    if [ "$target" != "intel" ] && [ "$target" != "nvidia" ]; then
        target="auto"
    fi
    local conf="${HOMECLOUD_CONFIG_DIR:-/etc/homecloud}/gpu.conf"
    mkdir -p "${HOMECLOUD_CONFIG_DIR:-/etc/homecloud}"
    echo "GPU_MODE=$target" > "$conf"
    if [ "$target" = "nvidia" ]; then
        echo "DRI_PRIME=1" >> "$conf"
        echo "__NV_PRIME_RENDER_OFFLOAD=1" >> "$conf"
        echo "__GLX_VENDOR_LIBRARY_NAME=nvidia" >> "$conf"
        echo "__VK_LAYER_NV_optimus=NVIDIA_only" >> "$conf"
    elif [ "$target" = "intel" ]; then
        echo "DRI_PRIME=0" >> "$conf"
    else
        echo "HYBRID_ONDEMAND=1" >> "$conf"
    fi
    sync_gpu_user_env "$target"
    show_gpu_json
}

case "${1:-status}" in
    gpu|gpu-status)
        show_gpu_json
        ;;
    set-gpu)
        set_gpu_mode "${2:-auto}"
        ;;
    power-settings)
        show_power_settings_json
        ;;
    set-power-settings)
        set_power_settings "${2:-true}" "${3:-120}"
        ;;
    display-off)
        apply_display_off
        ;;
    display-on)
        apply_display_on "$@"
        ;;
    clear-override)
        clear_override
        ;;
    hd|stable|1)
        apply_hd
        ;;
    fhd|experimental|2)
        apply_fhd_supervised
        ;;
    fhd-arm)
        apply_fhd_arm
        ;;
    confirm)
        confirm_fhd
        ;;
    revert)
        apply_hd
        ;;
    status)
        show_status
        ;;
    status-json)
        show_status_json
        ;;
    reset)
        apply_hd
        ;;
    gui)
        launch_gui
        ;;
    watchdog-status)
        if is_watchdog_active; then
            echo "active $(get_remaining_seconds)"
        else
            echo "idle 0"
        fi
        ;;
    transfer-token)
        python3 -c '
import hmac, hashlib, base64, time, os, json
conf_dir = os.path.expanduser("~/.config/homecloud")
secret_file = os.path.join(conf_dir, "transfer.secret")
if os.path.exists(secret_file):
    with open(secret_file) as f:
        secret = f.read().strip()
else:
    secret = "default_secret"
username = "homecloud"
exp = int(time.time()) + 86400 * 7
payload = f"{username}:{exp}"
hasher = hashlib.sha256()
hasher.update(secret.encode() + b":" + payload.encode())
sig = hasher.hexdigest()
combined = f"{payload}:{sig}"
token = base64.urlsafe_b64encode(combined.encode()).decode().rstrip("=")
print(json.dumps({"token": token, "username": username, "expires_at": exp}))
'
        ;;
    *)
        echo "Usage: $0 {status|status-json|hd|fhd|fhd-arm|confirm|revert|reset|gui|watchdog-status}"
        echo ""
        echo "Modes & Commands:"
        echo "  status          - Human-readable status"
        echo "  status-json     - JSON-formatted status for web interface & APIs"
        echo "  hd              - Switch to Mode 1 (HD 1366x768 @ 60Hz, Stable Default)"
        echo "  fhd             - Interactive supervised Full HD switch"
        echo "  fhd-arm         - Non-interactive Full HD switch with 30s systemd watchdog"
        echo "  confirm         - Disarm watchdog and confirm Full HD mode"
        echo "  revert          - Disarm watchdog and restore HD baseline immediately"
        echo "  reset           - Emergency reset to HD baseline"
        echo "  gui             - Graphical Zenity profile switcher"
        echo "  watchdog-status - Query remaining watchdog seconds"
        exit 1
        ;;
esac
