# Yasaboy HomeCloud (Community Edition)

**Yasaboy HomeCloud** turns an Ubuntu / Linux Mint workstation into a low-latency, privacy-hardened personal cloud workstation accessible over LAN and optional WAN tunnels — featuring H.264 60 FPS desktop streaming, PipeWire virtual audio/mic isolation, V4L2 camera passthrough, physical LCD privacy lock, and 50 GB+ resumable LAN file transfers.

> [!IMPORTANT]
> **Release Candidate (`v0.1.0-rc.1`):** This open-source edition is derived from a working personal Linux Mint 22.3 / Ubuntu 24.04 installation. Review [docs/INSTALLATION.md](docs/INSTALLATION.md) and [SECURITY.md](SECURITY.md) before deploying to a host.

---

## Architecture Overview

![Yasaboy HomeCloud Sanitized Demo Preview](docs/assets/homecloud-demo-dashboard.svg)

```mermaid
flowchart LR
    Client["Remote Browser / Mobile Client"] -->|HTTPS :6081| Nginx["Nginx TLS Reverse Proxy"]
    Client -->|HTTPS :6082 LAN-Only| Nginx
    Client -->|HTTPS :6080 Pre-Login| Nginx
    Nginx -->|127.0.0.1:6901| Voxl0["voxl :0 (Physical Desktop)"]
    Nginx -->|127.0.0.1:6992 LAN-Only| Voxl92["voxl :92 (Virtual 1080p XFCE)"]
    Nginx -->|127.0.0.1:6902 LAN-Only| Transferd["homecloud-transferd (tus + Range)"]
    Voxl0 -->|Unix Socket| DisplayPower["homecloud-display-power (LCD Backlight Lock)"]
    Voxl0 -->|PipeWire| VirtualAudio["HomeCloud_Audio / HomeCloud_Mic"]
    Voxl0 -->|V4L2 Loopback| VirtualCam["/dev/video10 (HomeCloud Remote Camera)"]
```

---

## Visual Showcase

> [!NOTE]
> The showcase graphics below pair illustrative workspace compositions with genuine, sanitized UI crops from the running viewer (`docs/assets/real-ui-crops/`).

| Overview & Controls | Performance & Media | File Transfers & Access |
| :---: | :---: | :---: |
| ![HomeCloud concept and genuine right-side toolbar](docs/assets/showcase/01-your-pc-your-cloud.webp) | ![Full HD rendering and encoder benchmark](docs/assets/showcase/02-full-hd-rendering.webp) | ![Rust LAN file sharing and recovery](docs/assets/showcase/05-lan-file-sharing.webp) |
| ![Real bottom and right-side toolbar details](docs/assets/showcase/03-session-controls.webp) | ![Real audio and media controls](docs/assets/showcase/04-audio-video-devices.webp) | ![LAN-first and optional remote access](docs/assets/showcase/06-lan-first-remote-access.webp) |

Sanitized real UI crops: [Bottom Toolbar](docs/assets/real-ui-crops/bottom-toolbar-sanitized.webp) · [Right-Side Toolbar](docs/assets/real-ui-crops/right-side-toolbar.webp) · [Audio & Devices Drawer](docs/assets/real-ui-crops/audio-devices-drawer.webp) · [Fullscreen Exit Modal](docs/assets/real-ui-crops/fullscreen-exit-modal.webp) · [Taskbar Brand](docs/assets/real-ui-crops/yasaboy-taskbar-brand.webp)

---

## Verified vs. Planned Features

### Verified in Production & Automated Tests
- **Low-Latency Desktop Streaming (`patches/voxl-0.3.4-homecloud-integrated.patch`):** H.264 4:4:4 / 4:2:0 WebCodecs streaming, Cinnamon HD/FHD profile switching, isolated virtual `:92` XFCE session, mobile touch zoom/keyboard, and fullscreen Keyboard Lock.
- **Large LAN File Transfers (`crates/homecloud-transferd`):** Rust `axum` + `tus` resumable chunked upload daemon (`16 MiB` chunks, path-traversal protection, `HTTP Range` downloads, RFC 1918 LAN-only enforcement).
- **Physical Privacy Lock (`scripts/homecloud-display-power.py`):** Sysfs `brightness=0` LCD lock, 2-minute physical inactivity auto-off, conditional ACPI Power-button wake (`EVIOCGRAB`), and automatic LCD off on final viewer disconnect.
- **Media & Hardware Isolation (`scripts/homecloud-media.sh`, `config/90-homecloud-devices.conf`):** PipeWire virtual sink/source routing, Opus audio/mic streaming, single-owner device handoff (`patches/voxl-0.3.4-audio-handoff.patch`), and `uvcvideo` hardware webcam unbind during remote sessions.
- **Pre-Login Greeter & Fallback:** `x11vnc` + `noVNC` (`:6080`) for LightDM login access, plus optional Apache Guacamole `compose.yaml`.
- **Backup & Config Validation:** `scripts/homecloud-backup.sh`, `scripts/restore.sh`, and `scripts/validate-config.sh`.

### Planned / Not Yet Implemented in Community Edition
- Multi-user RBAC beyond single-owner `/media` switching and Basic Auth / `htpasswd`.
- Automated Let's Encrypt ACME DNS-01 certificate renewal integration.
- Wayland compositor capture (currently X11 MIT-SHM + XRandR).

---

## Supported Environments & Prerequisites

- **OS:** Ubuntu 24.04 LTS / Linux Mint 22.x (X11 / LightDM / Cinnamon; optional XFCE for `:92` virtual session)
- **Packages:** `nginx`, `pipewire`, `wireplumber`, `libopus-dev`, `libx11-dev`, `libxtst-dev`, `v4l2loopback-dkms`, `ufw`, `python3`, `rustc`/`cargo` (for building `homecloud-transferd` and patched `voxl` v0.3.4)
- **Limitations:** Requires X11 (`DISPLAY=:0`), root/systemd privileges for sysfs backlight and `v4l2loopback`, and Chromium Fullscreen Keyboard Lock API for OS-level `Win`/`Alt+Tab`/`PrintScreen` capture.

---

## Quick Start

1. **Configure environment:**
   ```bash
   cp .env.example .env
   # Edit .env with your host IP, username, domains, and strong passwords
   ```
2. **Validate configuration & templates:**
   ```bash
   bash scripts/validate-config.sh
   ```
3. **Dry-run or install:**
   ```bash
   bash scripts/install.sh --dry-run
   # When ready on target Linux host:
   sudo bash scripts/install.sh
   ```
4. **Health check:**
   ```bash
   python3 scripts/homecloud-health-check.py
   ```

---

## Documentation & Attribution

- [Architecture](docs/ARCHITECTURE.md)
- [Installation Guide](docs/INSTALLATION.md)
- [Configuration Guide](docs/CONFIGURATION.md)
- [Security Guidelines](docs/SECURITY-GUIDELINES.md)
- [Backup & Recovery](docs/BACKUP-AND-RECOVERY.md)
- [Release Checklist](docs/RELEASE-CHECKLIST.md)
- [Security Policy](SECURITY.md) | [Contributing](CONTRIBUTING.md) | [Changelog](CHANGELOG.md) | [License (MIT)](LICENSE)

### Third-Party Attribution
- **Voxl (`voxl` v0.3.4):** Patches in `patches/` target upstream [tembo/voxl](https://github.com/tembo/voxl) (MIT License, Copyright (c) 2026 Tembo).
- **Apache Guacamole:** Optional fallback stack in `compose.yaml` uses official Apache Guacamole images (Apache License 2.0).
