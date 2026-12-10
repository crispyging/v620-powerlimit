#!/usr/bin/env bash
# Read-only state verifier for a tuned V620 machine. Writes nothing.
#
# Expects are supplied by you, not baked in, so this file carries no
# machine-specific values:
#   V620_EXPECT_POWER_W=150  V620_EXPECT_OFFSET_MV=-30  V620_EXPECT_UCLK_MHZ=1075
#   V620_UUID_FILE=/etc/v620-tools/gpus.json   (optional exact-card pin)
#
# Exit 0 = every expectation holds. Non-zero = drift, with the failing
# check named on stderr. Safe to run in a cron/monitor.
set -euo pipefail

want_power=${V620_EXPECT_POWER_W:-}
want_offset=${V620_EXPECT_OFFSET_MV:-}
want_uclk=${V620_EXPECT_UCLK_MHZ:-}
uuid_file=${V620_UUID_FILE:-}

command -v amd-smi >/dev/null 2>&1 || { echo 'amd-smi is required' >&2; exit 2; }

bdfs=()
for dev in /sys/bus/pci/devices/0000:*; do
    [ -d "$dev" ] || continue
    [ "$(cat "$dev/vendor" 2>/dev/null)" = 0x1002 ] || continue
    [ "$(cat "$dev/device" 2>/dev/null)" = 0x73a1 ] || continue
    drv=$(readlink -f "$dev/driver" 2>/dev/null || true)
    [ "$(basename "${drv:-none}")" = amdgpu ] || continue
    bdfs+=("$(basename "$dev")")
done
[ "${#bdfs[@]}" -ge 1 ] || { echo 'FAIL: no amdgpu-bound V620 present' >&2; exit 1; }

fail=0
note() { printf '%-26s %s\n' "$1" "$2"; }
bad()  { printf 'FAIL %-22s %s\n' "$1" "$2" >&2; fail=1; }

# Which driver stack answered? If this is not the driver you expect,
# nothing else in this report means what you think it means.
amdgpu_src=$(basename "$(readlink -f /sys/bus/pci/devices/"${bdfs[0]}"/driver)" 2>/dev/null || echo '?')
note "driver" "$amdgpu_src ($(uname -r))"
note "kernel" "$(uname -s) $(uname -r) $(uname -m)"
note "cards" "${#bdfs[@]}"
amdgpu_ver=$(modinfo -F version amdgpu 2>/dev/null || echo '?')
amdgpu_path=$(modinfo -F filename amdgpu 2>/dev/null || echo '?')
note "amdgpu version" "$amdgpu_ver"
note "amdgpu module" "${amdgpu_path#/lib/modules/}"
amdsmi_ver=$(amd-smi --version 2>/dev/null | tr -d '\n' || echo '?')
note "amd-smi" "${amdsmi_ver:-?}"

if [ -n "$uuid_file" ]; then
    if [ -r "$uuid_file" ]; then
        amd-smi list --json > /tmp/.v620-inv.$$.json
        if python3 - /tmp/.v620-inv.$$.json "$uuid_file" <<'PY'
import json, sys
got = {x['bdf']: x['uuid'] for x in json.load(open(sys.argv[1]))}
want = json.load(open(sys.argv[2]))
sys.exit(0 if got == want else 1)
PY
        then note "inventory pin" "matches $uuid_file"; else bad "inventory pin" "cards differ from $uuid_file"; fi
        rm -f /tmp/.v620-inv.$$.json
    else
        bad "inventory pin" "$uuid_file not readable"
    fi
fi

for bdf in "${bdfs[@]}"; do
    d=/sys/bus/pci/devices/$bdf
    hws=("$d"/hwmon/hwmon*)
    od="$d/pp_od_clk_voltage"
    [ "${#hws[@]}" -eq 1 ] || { bad "$bdf hwmon" "found ${#hws[@]} nodes"; continue; }
    hw=${hws[0]}

    cap=$(( $(cat "$hw/power1_cap") / 1000000 ))
    cmin=$(( $(cat "$hw/power1_cap_min") / 1000000 ))
    cmax=$(( $(cat "$hw/power1_cap_max") / 1000000 ))
    cdef=$(( $(cat "$hw/power1_cap_default") / 1000000 ))
    hot=$(( $(cat "$hw/temp2_input") / 1000 ))
    mem=$(( $(cat "$hw/temp3_input") / 1000 ))
    off=$(awk '/OD_VDDGFX_OFFSET:/{getline; gsub(/mV/,""); print $1}' "$od")
    uclk=$(awk '/^OD_MCLK:/{x=1;next} x&&/^1:/{gsub(/MHz/,"",$2); print $2; exit}' "$od")

    printf '%-14s cap=%-4s floor=%-4s default=%-4s offset=%-5s uclk=%-5s hot=%-4s mem=%-4s\n' \
        "$bdf" "$cap" "$cmin" "$cdef" "$off" "$uclk" "$hot" "$mem"

    # Floor is the tell: an unmodified driver advertises a floor equal to
    # the default TBP. A floor below that means a patched power controller.
    if [ "$cmin" -ge "$cdef" ]; then
        note "floor status" "stock driver floor ($cmin W) -- low caps will be rejected"
    else
        note "floor status" "unlocked floor ($cmin W)"
    fi

    [ -n "$want_power" ] && { [ "$cap" = "$want_power" ] || bad "$bdf power cap" "$cap W != ${want_power} W"; }
    [ -n "$want_offset" ] && { [ "$off" = "$want_offset" ] || bad "$bdf offset" "$off mV != ${want_offset} mV"; }
    [ -n "$want_uclk" ] && { [ "$uclk" = "$want_uclk" ] || bad "$bdf UCLK ceiling" "$uclk MHz != ${want_uclk} MHz"; }
    [ "$hot" -lt 85 ] || bad "$bdf hotspot" "$hot C"
    [ "$mem" -lt 80 ] || bad "$bdf memory temp" "$mem C"
done

# ECC: nonzero counters mean the machine is not in a state to accept
# more clock/voltage change.
ecc_out=$(amd-smi metric --ecc -g all --json 2>/dev/null || true)
if [ -n "$ecc_out" ]; then
    if printf '%s' "$ecc_out" | python3 -c '
import json, sys
for gpu in json.load(sys.stdin)["gpu_data"]:
    if any(v for v in gpu["ecc"].values() if isinstance(v, int)):
        sys.exit(1)
'; then note "ECC/RAS" "all counters zero"; else bad "ECC/RAS" "nonzero counter present"; fi
fi

# Kernel-log sanity: the signatures that mean "stop tuning, investigate".
bad_pattern="SMU: I'm not done|not done with your previous command|ring .*timeout|fence .*timeout|GPU reset|GPU fault|amdgpu.*page fault|VM fault|RAS.*error|EDAC.*error|uncorrectable error|correctable error|AER:.*(error|fatal)|mce:|Machine check|Failed to import overdrive table"
if command -v journalctl >/dev/null 2>&1; then
    hits=$(journalctl -k -b --no-pager 2>/dev/null | grep -Eic "$bad_pattern" || true)
    if [ "${hits:-0}" -eq 0 ]; then note "kernel log" "no GPU fault signatures this boot"
    else bad "kernel log" "$hits GPU fault signature line(s) this boot"; fi
fi

# Is the boot applier wired up, and did it report success?
unit=$(systemctl list-unit-files --no-legend 'v620*startup*' 'v620-tuning*' 2>/dev/null | awk '{print $1, $2}' | tr '\n' '; ' || true)
note "boot unit" "${unit:-none installed}"
if [ -r "${V620_STATE_DIR:-/var/lib/v620-tools}/startup-last-ok" ]; then
    note "last apply" "$(tr '\n' ' ' < "${V620_STATE_DIR:-/var/lib/v620-tools}/startup-last-ok")"
else
    note "last apply" "no startup-last-ok marker"
fi

if [ "$fail" -eq 0 ]; then echo V620_STATE_OK; else echo "V620_STATE_DRIFT (see FAIL lines above)" >&2; exit 1; fi
