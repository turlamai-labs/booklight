#!/usr/bin/env python3
"""Prevent legacy framework dependencies from returning during migration.

Only the updater adapter, its regression tests and the temporary Windows
package installer may reference the retired framework. Remove these
exceptions after the shared updater lands.
"""
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parent.parent
ALLOWED = {
    "app/updater.rkt",
    "racket/tests/updater-test.rkt",
    "scripts/ci-install-windows-deps.rkt",
}
LEGACY = re.compile(r"(?<![\w-])rivet(?:/|\b)", re.IGNORECASE)
errors = []
for directory in ("app", "host", "racket", "spike", "scripts"):
    for path in (ROOT / directory).rglob("*.rkt"):
        relative = path.relative_to(ROOT).as_posix()
        if relative in ALLOWED:
            continue
        # Racket line comments do not represent module dependencies.
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            code = line.split(";", 1)[0]
            if LEGACY.search(code):
                errors.append(f"{relative}:{number}: {line.strip()}")
for retired in ("app/backend.rkt", "rivet-schema.json", "rivet.rktd"):
    if (ROOT / retired).exists():
        errors.append(f"retired file returned: {retired}")
if errors:
    print("Legacy dependency gate FAILED:", *errors, sep="\n")
    sys.exit(1)
print("Legacy dependency gate PASS (only updater and installer exceptions remain)")
