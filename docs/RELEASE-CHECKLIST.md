# Release Checklist

- [ ] All automated tests pass (`cargo test`, `python3 -m unittest discover -s tests`)
- [ ] `bash scripts/validate-config.sh` passes with zero errors
- [ ] `tests/test_sanitization.py` confirms zero personal IPs, hostnames, usernames, or private keys
- [ ] Fresh Git history verified (`git log --oneline` contains no private commits)
- [ ] `.env.example` and `.gitignore` verified
- [ ] `LICENSE` (MIT) and `SECURITY.md` present and accurate
- [ ] `CHANGELOG.md` updated with release version and notes
- [ ] Explicit owner approval received before switching staging repo from `PRIVATE` to `PUBLIC`
