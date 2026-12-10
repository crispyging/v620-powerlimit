#!/usr/bin/env bash
# Dump this machine's V620 inventory as the JSON that V620_UUID_FILE expects.
# Read-only. Run once on a machine you have physically verified, keep the file
# under version control or in /etc, and every mutating script will then refuse
# to touch a machine whose cards are not the cards you inventoried.
#
#   sudo ./v620-dump-inventory.sh > /etc/v620-tools/gpus.json
#   ./v620-dump-inventory.sh            # works without sudo, prints to stdout
set -euo pipefail
command -v amd-smi >/dev/null 2>&1 || { echo 'amd-smi is required' >&2; exit 1; }

amd-smi list --json | python3 -c '
import json, sys, pathlib

rows = json.load(sys.stdin)
out = {}
for row in rows:
    bdf = row.get("bdf", "")
    uuid = row.get("uuid", "")
    if not bdf:
        continue
    dev = pathlib.Path("/sys/bus/pci/devices") / bdf
    if not dev.is_dir():
        continue
    vendor = (dev / "vendor").read_text().strip()
    device = (dev / "device").read_text().strip()
    if vendor != "0x1002" or device != "0x73a1":
        continue  # not a V620
    out[bdf] = uuid

print(json.dumps(dict(sorted(out.items())), indent=2))
'
