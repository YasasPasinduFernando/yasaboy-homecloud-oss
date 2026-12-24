#!/bin/bash
# Yasaboy HomeCloud Multi-Subnet UFW Firewall Configuration
# Allows private RFC 1918 subnets, IPv6 local scopes, and mDNS multicast
# while blocking public WAN traffic.
set -euo pipefail

DRY_RUN=0
if [ "${1:-}" = "--dry-run" ]; then
    DRY_RUN=1
fi

run_ufw() {
    if [ "$DRY_RUN" = "1" ]; then
        echo "[DRY-RUN] ufw $*"
    else
        sudo -A ufw "$@"
    fi
}

export SUDO_ASKPASS="${SUDO_ASKPASS:-${HOMECLOUD_BIN_DIR:-/usr/local/bin}/homecloud-askpass}"

echo "Applying Yasaboy HomeCloud UFW firewall rules for private subnets..."

# 1. Allow all RFC 1918 private IPv4 subnets and link-local
for subnet in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16; do
    run_ufw allow from "$subnet" to any port 6081 proto tcp comment "homecloud-voxl-private"
    run_ufw allow from "$subnet" to any port 6080 proto tcp comment "homecloud-novnc-private"
    run_ufw allow from "$subnet" to any port 6082 proto tcp comment "homecloud-transfer-private"
    run_ufw allow from "$subnet" to any port 443 proto tcp comment "homecloud-https-private"
    run_ufw allow from "$subnet" to any port 80 proto tcp comment "homecloud-http-private"
    run_ufw allow from "$subnet" to any port 22 proto tcp comment "homecloud-ssh-private"
    run_ufw allow from "$subnet" to any port 445 proto tcp comment "homecloud-smb-private"
    run_ufw allow from "$subnet" to any port 5353 proto udp comment "homecloud-mdns-private"
done

# 2. Allow IPv6 local unicast (Link-Local fe80::/10 and ULA fc00::/7)
for v6subnet in fe80::/10 fc00::/7; do
    run_ufw allow from "$v6subnet" to any port 6081 proto tcp comment "homecloud-voxl-v6"
    run_ufw allow from "$v6subnet" to any port 6080 proto tcp comment "homecloud-novnc-v6"
    run_ufw allow from "$v6subnet" to any port 6082 proto tcp comment "homecloud-transfer-v6"
    run_ufw allow from "$v6subnet" to any port 443 proto tcp comment "homecloud-https-v6"
    run_ufw allow from "$v6subnet" to any port 80 proto tcp comment "homecloud-http-v6"
    run_ufw allow from "$v6subnet" to any port 22 proto tcp comment "homecloud-ssh-v6"
    run_ufw allow from "$v6subnet" to any port 445 proto tcp comment "homecloud-smb-v6"
    run_ufw allow from "$v6subnet" to any port 5353 proto udp comment "homecloud-mdns-v6"
done

# 3. Allow mDNS Multicast groups (IPv4 224.0.0.251, IPv6 ff02::fb)
run_ufw allow proto udp to 224.0.0.251 port 5353 comment "mDNS-multicast-v4"
run_ufw allow proto udp to ff02::fb port 5353 comment "mDNS-multicast-v6"

run_ufw reload
echo "UFW firewall configuration updated successfully."
