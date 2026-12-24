# Contributing to Yasaboy HomeCloud (Community Edition)

Thank you for contributing!

## Guidelines

1. **Never commit secrets or personal data:** Run `python3 -m unittest tests/test_sanitization.py` (or `pytest`) before opening a PR.
2. **Keep configurations portable:** Never hardcode usernames, home directories, LAN IPs, or personal domains; use environment variables and `.template` files.
3. **Test in isolation:** Never modify host firewall rules or live system services in automated tests; use temporary directories and mock sockets.
4. **Static checks & tests:**
   - Rust: `cargo test` in `crates/homecloud-transferd/`
   - Python/Shell: `python3 -m py_compile` and `bash -n` on all scripts
   - Suite: `python3 -m unittest discover -s tests -p "test_*.py"` and `bash tests/test_config_validation.sh`

## Pull Request Checklist

- [ ] Code formatted (`cargo fmt` for Rust)
- [ ] All unit, config-validation, and sanitization tests pass
- [ ] Documentation (`README.md`, `docs/`, `CHANGELOG.md`) updated if behavior changes
