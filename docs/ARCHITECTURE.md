# Architecture

## Component Breakdown

1. **Reverse Proxy & TLS Termination (`deploy/nginx/`)**
   - `voxl-lan.conf.template` (Port `6081` HTTPS): Terminates TLS, proxies `/` to `voxl` (`127.0.0.1:6901`), `/1080p/` to `voxl-1080p` (`127.0.0.1:6992`), and `/transfer/` to `homecloud-transferd` (`127.0.0.1:6902`). Enforces RFC 1918 / loopback allowlists and rejects Cloudflare WAN headers on LAN-only routes.
   - `homecloud-transfer-lan.conf.template` (Port `6082` HTTPS): Dedicated zero-buffer high-speed LAN transfer endpoint.
   - `novnc-lan.conf.template` (Port `6080` HTTPS): Pre-login LightDM greeter access via `x11vnc` + `websockify`.

2. **Streaming Engine (`patches/voxl-0.3.4-homecloud-integrated.patch`)**
   - Built atop MIT-licensed `voxl` v0.3.4.
   - Captures X11 via MIT-SHM (`GetImage`), encodes H.264 (`x264`), streams Opus audio (`HomeCloud_Audio_<S>.monitor`), receives Opus mic (`HomeCloud_Mic_<S>`), and decodes MJPEG camera frames to `/dev/video10`.

3. **Large LAN File Transfer Daemon (`crates/homecloud-transferd`)**
   - Rust (`axum` + `tokio`) service listening on `127.0.0.1:6902`.
   - Implements the `tus` resumable upload protocol (`POST`, `HEAD`, `PATCH`, `DELETE`) plus `Range`-capable downloads and periodic 24h incomplete-upload garbage collection.

4. **Physical Privacy & Power Control (`scripts/homecloud-display-power.py`)**
   - Runs as a privileged systemd daemon communicating over a Unix domain socket (`/run/homecloud-display-power.sock`).
   - Controls `/sys/class/backlight/*/brightness`, tracks physical `evdev` input inactivity (`120s` default auto-off), and grabs `KEY_POWER` only while the screen is intentionally off so a short press wakes the LCD instead of suspending the host.

5. **Media & Camera Isolation (`scripts/homecloud-media.sh`, `config/`)**
   - WirePlumber/PipeWire virtual sinks (`HomeCloud_Audio_0`, `HomeCloud_Audio_92`) and virtual sources (`HomeCloud_Mic_0`, `HomeCloud_Mic_92`).
   - Isolates physical ALSA card and `uvcvideo` webcam while any remote client is connected, restoring local hardware when all remote clients disconnect.
