#!/usr/bin/env bash
# ==============================================================================
# Yasaboy HomeCloud — Optional Full HD (1080p) Secondary Desktop Controller
# Manages homecloud-1080p-display, homecloud-1080p-session and voxl-1080p services without touching :0
# ==============================================================================
set -euo pipefail

SUDO_ASKPASS="${HOMECLOUD_BIN_DIR:-/usr/local/bin}/homecloud-askpass"
SUDO_CMD="SUDO_ASKPASS=$SUDO_ASKPASS DISPLAY=:0 XAUTHORITY=${HOMECLOUD_XAUTHORITY:-/home/${HOMECLOUD_USER}/.Xauthority} sudo -A"

action="${1:-status}"

case "$action" in
    status)
        echo "==========================================================="
        echo "   YASABOY HOMECLOUD — 1080P SECONDARY DESKTOP STATUS"
        echo "==========================================================="
        systemctl status homecloud-1080p-display.service --no-pager || true
        echo ""
        systemctl status homecloud-1080p-session.service --no-pager || true
        echo ""
        systemctl status voxl-1080p.service --no-pager || true
        echo ""
        echo "[*] Localhost Listeners:"
        ss -tulpn | grep 6992 || echo "[-] Port 6992 not listening"
        echo "[*] Display :92 Status:"
        if [ -S "/tmp/.X11-unix/X92" ]; then
            echo "[+] Display socket /tmp/.X11-unix/X92 exists"
            DISPLAY=:92 xdpyinfo 2>/dev/null | grep "dimensions:" || echo "[-] Display query failed"
        else
            echo "[-] Display :92 is stopped"
        fi
        echo "==========================================================="
        ;;
    start)
        echo "[*] Starting 1080p secondary desktop services..."
        eval "$SUDO_CMD systemctl start homecloud-1080p-display.service"
        sleep 1
        eval "$SUDO_CMD systemctl start homecloud-1080p-session.service"
        sleep 1
        eval "$SUDO_CMD systemctl start voxl-1080p.service"
        echo "[+] 1080p secondary desktop started."
        echo "    Local Endpoint: http://127.0.0.1:6992"
        echo "    SSH Access: ssh -N -L 6992:127.0.0.1:6992 homecloud@192.168.1.100"
        ;;
    stop)
        echo "[*] Stopping 1080p secondary desktop services..."
        eval "$SUDO_CMD systemctl stop voxl-1080p.service" || true
        eval "$SUDO_CMD systemctl stop homecloud-1080p-session.service" || true
        eval "$SUDO_CMD systemctl stop homecloud-1080p-display.service" || true
        echo "[+] 1080p secondary desktop stopped. Primary display :0 unaffected."
        ;;
    restart)
        echo "[*] Restarting 1080p secondary desktop..."
        eval "$SUDO_CMD systemctl restart homecloud-1080p-display.service"
        sleep 1
        eval "$SUDO_CMD systemctl restart homecloud-1080p-session.service"
        sleep 1
        eval "$SUDO_CMD systemctl restart voxl-1080p.service"
        echo "[+] 1080p secondary desktop restarted."
        ;;
    enable)
        echo "[*] Enabling 1080p secondary desktop on system boot..."
        eval "$SUDO_CMD systemctl enable homecloud-1080p-display.service"
        eval "$SUDO_CMD systemctl enable homecloud-1080p-session.service"
        eval "$SUDO_CMD systemctl enable voxl-1080p.service"
        echo "[+] 1080p services enabled."
        ;;
    disable)
        echo "[*] Disabling 1080p secondary desktop on system boot..."
        eval "$SUDO_CMD systemctl disable voxl-1080p.service" || true
        eval "$SUDO_CMD systemctl disable homecloud-1080p-session.service" || true
        eval "$SUDO_CMD systemctl disable homecloud-1080p-display.service" || true
        echo "[+] 1080p services disabled."
        ;;
    rollback)
        echo "[*] Rolling back 1080p secondary desktop services..."
        eval "$SUDO_CMD systemctl stop voxl-1080p.service" || true
        eval "$SUDO_CMD systemctl stop homecloud-1080p-session.service" || true
        eval "$SUDO_CMD systemctl stop homecloud-1080p-display.service" || true
        eval "$SUDO_CMD systemctl disable voxl-1080p.service" || true
        eval "$SUDO_CMD systemctl disable homecloud-1080p-session.service" || true
        eval "$SUDO_CMD systemctl disable homecloud-1080p-display.service" || true
        eval "$SUDO_CMD rm -f /etc/systemd/system/voxl-1080p.service /etc/systemd/system/homecloud-1080p-session.service /etc/systemd/system/homecloud-1080p-display.service"
        eval "$SUDO_CMD rm -f /usr/local/libexec/homecloud-1080p-display /usr/local/libexec/homecloud-1080p-session /usr/local/libexec/homecloud-1080p-session-init"
        eval "$SUDO_CMD systemctl daemon-reload"
        echo "[+] 1080p secondary desktop completely rolled back. Production display :0 unaffected."
        ;;
    *)
        echo "Usage: $0 {status|start|stop|restart|enable|disable|rollback}"
        exit 1
        ;;
esac
