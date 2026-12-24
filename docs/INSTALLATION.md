# Installation Guide

## Prerequisites

- Ubuntu 24.04 LTS or Linux Mint 22.x (X11 desktop session)
- Rust toolchain (`cargo`) for building `crates/homecloud-transferd` and patched `voxl`
- System packages:
  ```bash
  sudo apt-get update
  sudo apt-get install -y nginx ufw pipewire wireplumber v4l2loopback-dkms \
    python3 apache2-utils openssl flameshot copyq
  ```

## Step 1: Prepare Environment

```bash
cp .env.example .env
chmod 600 .env
# Edit .env with your host user, LAN IP, subnet, and strong passwords
```

## Step 2: Generate Host TLS Certificate (LAN)

```bash
sudo mkdir -p /etc/homecloud/tls
sudo openssl req -x509 -nodes -newkey rsa:2048 -days 365 \
  -keyout /etc/homecloud/tls/homecloud.key \
  -out /etc/homecloud/tls/homecloud.crt \
  -subj "/CN=homecloud.local" \
  -addext "subjectAltName=DNS:homecloud.local,DNS:localhost,IP:127.0.0.1,IP:192.168.1.100"
sudo chmod 600 /etc/homecloud/tls/homecloud.key
```

## Step 3: Build `homecloud-transferd` & Patched `voxl`

```bash
(cd crates/homecloud-transferd && cargo build --release)
# To build patched voxl v0.3.4:
git clone https://github.com/tembo/voxl.git /tmp/voxl-build
cd /tmp/voxl-build && git checkout v0.3.4
git apply /path/to/yasaboy-homecloud-community/patches/voxl-0.3.4-homecloud-integrated.patch
cargo build --release
```

## Step 4: Dry-Run & Install

```bash
bash scripts/validate-config.sh
bash scripts/install.sh --dry-run
sudo bash scripts/install.sh
```

## Uninstallation

```bash
sudo bash scripts/uninstall.sh --dry-run
sudo bash scripts/uninstall.sh
```
