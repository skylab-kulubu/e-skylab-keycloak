#!/usr/bin/env bash
# Every client role description the config scripts write fits Keycloak's column: the role table's
# description is varchar(255), and a longer one makes the role's creation fail with "value too
# long" in the middle of a run. Reads the *_ROLE_DEFINITIONS arrays (the description is the last
# |-separated field), the ROLE_DESCRIPTION maps and ERASURE_ROLE_DESCRIPTION of config/*.sh with
# shell quoting rules; a variable inside a double-quoted entry counts as its literal text, which is
# never shorter than a client id. Needs no Keycloak; needs python3.
set -euo pipefail
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

python3 -I - "$SCRIPT_DIR/../config" <<'PY'
import pathlib
import re
import shlex
import sys

LIMIT = 255
start = re.compile(r"^(declare -A )?[A-Z_]*(ROLE_DEFINITIONS|ROLE_DESCRIPTION)=\($")
single = re.compile(r"^ERASURE_ROLE_DESCRIPTION=(.*)$")
checked, failed = 0, []


def check(where, text):
    global checked
    checked += 1
    size = len(text.encode("utf-8"))
    if size > LIMIT:
        failed.append(f"{where}: {size} bytes")


for path in sorted(pathlib.Path(sys.argv[1]).glob("*.sh")):
    lines = path.read_text(encoding="utf-8").splitlines()
    name = None
    for number, line in enumerate(lines, 1):
        where = f"{path.name}:{number}"
        if name is None:
            match = start.match(line)
            if match:
                name = match.group(2)
                continue
            match = single.match(line)
            if match:
                check(where, shlex.split(match.group(1))[0])
            continue
        stripped = line.strip()
        if stripped == ")":
            name = None
            continue
        if not stripped or stripped.startswith("#"):
            continue
        if name == "ROLE_DESCRIPTION":
            stripped = re.sub(r"^\[[^]]+\]=", "", stripped)
        words = shlex.split(stripped, comments=True)
        if len(words) != 1:
            sys.exit(f"{where}: expected one quoted entry, got {len(words)}")
        value = words[0]
        if name == "ROLE_DEFINITIONS":
            value = value.rsplit("|", 1)[-1]
        check(where, value)

if checked < 40:
    sys.exit(f"only {checked} role descriptions found; the check no longer reads the arrays")
if failed:
    print(f"role descriptions longer than {LIMIT} bytes:", *failed, sep="\n  ", file=sys.stderr)
    sys.exit(1)
print(f"All {checked} role descriptions fit in {LIMIT} bytes.")
PY
