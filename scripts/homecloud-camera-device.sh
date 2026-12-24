#!/bin/bash
# ==============================================================================
# Yasaboy HomeCloud — Virtual Camera Device Supervisor (/dev/video10)
# Safely loads Canonical-signed v4l2loopback matching active kernel without
# colliding with Integrated_Webcam_HD (/dev/video0, /dev/video1) or GPUs.
# ==============================================================================
set -euo pipefail

VIDEO_NR=10
CARD_LABEL="HomeCloud Remote Camera"
KVER="$(uname -r)"

if [ ! -e "/dev/video${VIDEO_NR}" ]; then
    if ! modinfo v4l2loopback >/dev/null 2>&1; then
        echo "[homecloud-camera] v4l2loopback module unavailable for kernel $KVER" >&2
        exit 0
    fi
    if grep -q '^v4l2loopback\b' /proc/modules; then
        # Loaded with different parameters; leave existing device untouched if busy
        echo "[homecloud-camera] v4l2loopback loaded without /dev/video${VIDEO_NR}; skipping reload to avoid collision" >&2
        exit 0
    fi
    modprobe v4l2loopback video_nr=${VIDEO_NR} card_label="${CARD_LABEL}" exclusive_caps=1 max_buffers=4
    udevadm settle --timeout=5 || true
fi

if [ -e "/dev/video${VIDEO_NR}" ]; then
    chgrp video "/dev/video${VIDEO_NR}" || true
    chmod 0660 "/dev/video${VIDEO_NR}" || true
    echo "[homecloud-camera] /dev/video${VIDEO_NR} ready: $(cat /sys/class/video4linux/video${VIDEO_NR}/name 2>/dev/null || echo unknown)"
fi
