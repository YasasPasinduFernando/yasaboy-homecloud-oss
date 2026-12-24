# Changelog

All notable changes to the Yasaboy HomeCloud Community Edition will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0-rc.1] - 2026-12-24

### Added
- Sanitized open-source project structure (`crates/homecloud-transferd`, `config/`, `deploy/`, `systemd/`, `scripts/`, `patches/`, `docs/`, `tests/`).
- Environment-driven configuration for `homecloud-transferd` (`HOMECLOUD_TRANSFER_DIR`, `HOMECLOUD_CONFIG_DIR`, `HOMECLOUD_AUTH_USER`, `HOMECLOUD_WAN_HOST`, `HOMECLOUD_TRANSFER_BIND`) with `0600` permissions on `transfer.secret` and strict CORS origin handling.
- Portable `scripts/install.sh`, `scripts/uninstall.sh`, `scripts/restore.sh`, and `scripts/validate-config.sh` with `--dry-run` / isolated root support.
- Comprehensive open-source documentation (`README.md`, `SECURITY.md`, `CONTRIBUTING.md`, `docs/ARCHITECTURE.md`, `docs/INSTALLATION.md`, `docs/CONFIGURATION.md`, `docs/SECURITY-GUIDELINES.md`, `docs/BACKUP-AND-RECOVERY.md`, `docs/RELEASE-CHECKLIST.md`).
- Automated test suite for sanitization hygiene, config validation, backup/restore with dummy data, and install/uninstall smoke tests.
