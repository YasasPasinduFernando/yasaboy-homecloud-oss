# Security Guidelines

1. **Never Expose Backend Ports Directly:** Ensure `voxl` (`127.0.0.1:6901`), `voxl-1080p` (`127.0.0.1:6992`), and `homecloud-transferd` (`127.0.0.1:6902`) remain bound to loopback only, guarded by `ufw` (`scripts/setup-ufw-firewall.sh`).
2. **Use Strong, Unique Credentials:** Set strong passwords in `/etc/voxl/environment` (`0600` root-only) and `/etc/novnc/htpasswd` (`htpasswd -B`). Never commit `.env` or `secrets/`.
3. **Keep High-Risk Endpoints LAN-Only:** Never remove the `CF-Ray` / `CF-Connecting-IP` / RFC 1918 checks in `deploy/nginx/voxl-lan.conf.template` or `crates/homecloud-transferd/src/auth.rs`.
4. **TLS Certificates:** Replace self-signed certificates with per-host certificates and verify fingerprints on first connection.
5. **Audit Before Publishing:** Always run `python3 -m unittest tests/test_sanitization.py` before committing changes.
