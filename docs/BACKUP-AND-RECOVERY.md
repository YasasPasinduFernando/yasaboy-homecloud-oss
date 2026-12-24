# Backup and Recovery Guide

## Creating a Backup

Use `scripts/homecloud-backup.sh` to archive configuration files, systemd units, nginx configs, and scripts into a timestamped tarball:

```bash
HOMECLOUD_BACKUP_DIR=/var/backups/homecloud bash scripts/homecloud-backup.sh
```

> [!WARNING]
> Backups may contain `.env` or `/etc/homecloud` secrets. Store backup archives in a root-protected directory (`0700`) and never commit them to Git.

## Restoring from a Backup

Use `scripts/restore.sh` (supports `--dry-run` and custom `--target-root` for safe verification):

```bash
# Preview restore
bash scripts/restore.sh --backup /var/backups/homecloud/homecloud-backup-YYYYMMDD_HHMMSS.tar.gz --dry-run

# Restore to target root
sudo bash scripts/restore.sh --backup /var/backups/homecloud/homecloud-backup-YYYYMMDD_HHMMSS.tar.gz --target-root /
```
