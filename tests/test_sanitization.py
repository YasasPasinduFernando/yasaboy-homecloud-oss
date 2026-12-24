import os
import re
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent

SKIP_DIRS = {".git", "target", "__pycache__", ".pytest_cache"}

FORBIDDEN_LITERALS = [
    (re.compile(r"\byasas\b", re.IGNORECASE), "personal username"),
    (re.compile(r"latitude-homecloud", re.IGNORECASE), "personal hostname"),
    (re.compile(r"192\.168\.8\.\d+"), "personal LAN IP"),
    (re.compile(r"192\.168\.1\.150"), "personal LAN IP"),
    (re.compile(r"(?:desktop|lan|login)\.yasaboy\.com", re.IGNORECASE), "personal domain"),
    (re.compile(r"/opt/yasaboy-homecloud"), "personal install path"),
    (re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH |PGP )?PRIVATE KEY-----"), "private key block"),
    (re.compile(r"ghp_[A-Za-z0-9]{20,}"), "GitHub PAT"),
    (re.compile(r"AKIA[0-9A-Z]{16}"), "AWS access key"),
    (re.compile(r"sk-[A-Za-z0-9]{20,}"), "API secret key"),
]


class SanitizationTest(unittest.TestCase):
    def test_no_secrets_or_personal_identifiers_in_working_tree(self):
        findings = []
        for root, dirs, files in os.walk(REPO_ROOT):
            dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
            for name in files:
                path = Path(root) / name
                rel = path.relative_to(REPO_ROOT)
                if rel.parts[0] == "tests" and name == "test_sanitization.py":
                    continue
                try:
                    text = path.read_text(encoding="utf-8", errors="ignore")
                except OSError:
                    continue
                for idx, line in enumerate(text.splitlines(), start=1):
                    for pattern, label in FORBIDDEN_LITERALS:
                        if pattern.search(line):
                            findings.append(f"{rel}:{idx} [{label}]: {line.strip()[:100]}")
        self.assertEqual(findings, [], "Sanitization findings:\n" + "\n".join(findings))


if __name__ == "__main__":
    unittest.main()
