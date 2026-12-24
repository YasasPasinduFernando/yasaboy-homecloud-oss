#!/bin/bash
# ==============================================================================
# Yasaboy HomeCloud — Safe Media & Virtual Camera Rollback Utility
# Restores Host baseline audio sinks/sources/card profile & internal webcam,
# unloads runtime virtual sinks/sources/drop-ins, and optionally unloads v4l2loopback.
# ==============================================================================
set -euo pipefail

echo "[*] Restoring Yasaboy HomeCloud audio & hardware device baseline..."
${HOMECLOUD_BIN_DIR:-/usr/local/bin}/homecloud-media restore-baseline || true

UID_VAL="$(id -u)"
export XDG_RUNTIME_DIR="/run/user/${UID_VAL}"
export DBUS_SESSION_BUS_ADDRESS="unix:path=${XDG_RUNTIME_DIR}/bus"

# Unload any runtime PulseAudio virtual sinks & sources (reverse ID order)
MODS="$(pactl list short modules 2>/dev/null | awk '/HomeCloud_Audio_|HomeCloud_MicSink_|HomeCloud_Mic_/{print $1}' | tac || true)"
for mid in $MODS; do
    pactl unload-module "$mid" 2>/dev/null || true
done

rm -f /tmp/voxl-mic-0.fifo /tmp/voxl-mic-92.fifo /run/user/1000/homecloud-cam-owner.json /run/user/1000/homecloud-media-state.json /run/user/1000/homecloud-cam.sock 2>/dev/null || true

if [ "${1:-}" = "--full" ] || [ "${1:-}" = "--unload-camera" ]; then
    echo "[*] Removing user PipeWire/WirePlumber drop-ins & resetting camera/hwcam..."
    rm -f /home/${HOMECLOUD_USER}/.config/pipewire/pipewire.conf.d/90-homecloud-devices.conf \
          /home/${HOMECLOUD_USER}/.config/wireplumber/main.lua.d/60-homecloud-policy.lua 2>/dev/null || true
    systemctl --user restart pipewire pipewire-pulse wireplumber 2>/dev/null || true
    SUDO_ASKPASS="${SUDO_ASKPASS:-${HOMECLOUD_BIN_DIR:-/usr/local/bin}/homecloud-askpass}" \
    DISPLAY="${DISPLAY:-:0}" XAUTHORITY="${XAUTHORITY:-${HOMECLOUD_XAUTHORITY:-/home/${HOMECLOUD_USER}/.Xauthority}}" \
    sudo -A bash -c 'systemctl stop homecloud-camd.service 2>/dev/null || true; /usr/local/libexec/homecloud-hwcam local 2>/dev/null || true; modprobe -r v4l2loopback || true'
fi

echo "[+] Audio & peripheral baseline restored cleanly."
pactl info | grep -E "Default Sink|Default Source" || true
ls -la /dev/video* 2>/dev/null || true
