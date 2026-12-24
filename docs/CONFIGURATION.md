# Configuration Guide

All environment-specific settings are controlled through `.env` (see [.env.example](../.env.example)) and template files in `deploy/` and `config/`.

## Key Environment Variables

| Variable | Default | Purpose |
| --- | --- | --- |
| `HOMECLOUD_USER` | `homecloud` | Linux desktop user running X11 `:0` |
| `HOMECLOUD_LAN_IP` | `192.168.1.100` | Host LAN IPv4 address |
| `HOMECLOUD_LAN_SUBNET` | `192.168.1.0/24` | Allowed LAN subnet for UFW/Nginx |
| `HOMECLOUD_WAN_HOST` | `desktop.example.com` | Optional WAN hostname (blocked from `/transfer/` & `/1080p/`) |
| `HOMECLOUD_TRANSFER_DIR` | `/var/lib/homecloud/transfers` | Root directory for `homecloud-transferd` |
| `HOMECLOUD_CONFIG_DIR` | `/etc/homecloud` | Directory storing `transfer.secret` and state |
| `HOMECLOUD_AUTH_USER` | `homecloud` | Basic Auth username for `voxl` & `homecloud-transferd` |
| `HOMECLOUD_INACTIVITY_SECONDS` | `120` | Physical inactivity timeout before LCD backlight auto-off |

## Display Power Configuration (`config/backlight.conf`)

- `INACTIVITY_SECONDS=120`: Turns off physical LCD after 2 minutes without physical keyboard/touchpad/mouse input.
- `ALLOW_POWER_BUTTON_WAKE=true`: Short-pressing the physical power button while locked off wakes the LCD instead of suspending.

## PipeWire & Virtual Camera (`config/`)

- `config/90-homecloud-devices.conf`: Defines `HomeCloud_Audio_0`, `HomeCloud_Audio_92`, `HomeCloud_Mic_0`, and `HomeCloud_Mic_92`.
- `config/99-homecloud-v4l2.rules` & `config/homecloud-camera-modprobe.conf`: Pins the virtual webcam to `/dev/video10`.
