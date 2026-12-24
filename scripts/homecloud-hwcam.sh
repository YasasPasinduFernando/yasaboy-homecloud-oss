#!/bin/bash
# ==============================================================================
# Yasaboy HomeCloud — Root Helper for Physical Webcam Isolation & V4L2 Reprobe
# Triggered by homecloud-hwcam.path (keeping voxl NoNewPrivileges=true intact).
# - mode=remote: unbinds kernel uvcvideo driver from Host 0bda:568c (1-11:1.0/1.1)
#                so /dev/video10 ("HomeCloud Remote Camera") is the sole webcam.
# - mode=local : rebinds 1-11:1.0/1.1 to restore Host's internal webcam cleanly.
# ==============================================================================
set -euo pipefail

RUNTIME_DIR="/run/user/1000"
MODE_FILE="${RUNTIME_DIR}/homecloud-hwcam.mode"
REPROBE_FILE="${RUNTIME_DIR}/homecloud-v4l2-reprobe"
USB_DEV="1-11"
USB_IFACES="1-11:1.0 1-11:1.1"
UVC_DRV="/sys/bus/usb/drivers/uvcvideo"

reprobe_v4l2_loopback() {
    if [ -e /sys/class/video4linux/video10 ]; then
        udevadm trigger --action=remove /sys/class/video4linux/video10 2>/dev/null || true
        sleep 0.15
        udevadm trigger --action=add /sys/class/video4linux/video10 2>/dev/null || true
        udevadm settle --timeout=2 2>/dev/null || true
    fi
}

is_dell_webcam() {
    local vid pid
    [ -r "/sys/bus/usb/devices/${USB_DEV}/idVendor" ] || return 1
    [ -r "/sys/bus/usb/devices/${USB_DEV}/idProduct" ] || return 1
    vid="$(cat "/sys/bus/usb/devices/${USB_DEV}/idVendor" 2>/dev/null || true)"
    pid="$(cat "/sys/bus/usb/devices/${USB_DEV}/idProduct" 2>/dev/null || true)"
    [ "${vid}:${pid}" = "0bda:568c" ]
}

set_hwcam_remote() {
    if ! is_dell_webcam; then
        return 0
    fi
    local iface
    for iface in $USB_IFACES; do
        if [ -e "${UVC_DRV}/${iface}" ]; then
            printf '%s' "$iface" > "${UVC_DRV}/unbind" 2>/dev/null || true
        fi
    done
}

set_hwcam_local() {
    if ! is_dell_webcam; then
        return 0
    fi
    modprobe uvcvideo 2>/dev/null || true
    local iface
    for iface in $USB_IFACES; do
        if [ -e "/sys/bus/usb/devices/${iface}" ] && [ ! -e "${UVC_DRV}/${iface}" ]; then
            printf '%s' "$iface" > "${UVC_DRV}/bind" 2>/dev/null || true
        fi
    done
    udevadm settle --timeout=2 2>/dev/null || true
}

if [ -f "$REPROBE_FILE" ]; then
    rm -f "$REPROBE_FILE" 2>/dev/null || true
    reprobe_v4l2_loopback
fi

ACTION="${1:-}"
if [ -z "$ACTION" ]; then
    if [ -r "$MODE_FILE" ]; then
        ACTION="$(tr -d '[:space:]' < "$MODE_FILE" 2>/dev/null || true)"
    else
        ACTION="local"
    fi
fi

case "$ACTION" in
    remote)
        set_hwcam_remote
        ;;
    reprobe)
        reprobe_v4l2_loopback
        ;;
    local|"")
        set_hwcam_local
        ;;
    *)
        echo "Unknown action: $ACTION" >&2
        exit 2
        ;;
esac
