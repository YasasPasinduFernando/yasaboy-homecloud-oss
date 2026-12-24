# Security Policy

## Supported Versions

| Version | Supported |
| --- | --- |
| `0.1.0-rc.1` (main) | Yes |

## Security Architecture Highlights

- **Loopback-Only Backends:** `voxl` (`127.0.0.1:6901`), `voxl-1080p` (`127.0.0.1:6992`), and `homecloud-transferd` (`127.0.0.1:6902`) bind exclusively to loopback and are exposed only through Nginx TLS reverse proxies with Basic Auth / token verification.
- **LAN-Only High-Risk Endpoints:** Large file transfers (`/transfer/`, port `6082`), `/api/transfer/`, and virtual 1080p workspace (`/1080p/`) enforce RFC 1918 / loopback socket allowlists and explicitly reject Cloudflare/WAN headers (`CF-Ray`, `CF-Connecting-IP`, `CDN-Loop`).
- **Physical Privacy Lock:** When remote sessions are active, physical LCD backlight can be forced to `0`, physical speakers/microphone are isolated to PipeWire virtual devices, and physical webcam (`uvcvideo`) is unbound.
- **Secret Hygiene:** `.env`, `secrets/`, TLS private keys, and `transfer.secret` (`0600`) must never be committed to version control.

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities.
Instead, report security issues privately via GitHub Security Advisories ("Report a vulnerability" in the repository Security tab) with:
- Affected component and version
- Reproduction steps or proof of concept
- Impact assessment
