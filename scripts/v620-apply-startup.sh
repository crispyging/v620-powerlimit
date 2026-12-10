#!/usr/bin/env bash
# Boot-time applier for V620 power cap, VDDGFX offset and UCLK ceiling.
#
# Runtime caps do not survive reboot or AMDGPU reinitialisation, so a boot unit
# is what actually keeps a machine at its tuned operating point. Runs strictly
# before the container/workload layer so the engine never starts under an
# untuned cap.
#
# Everything is opt-in through the service environment. With no variables set
# this applies only the UCLK ceiling; power and voltage are left exactly as the
# driver loaded them.
#
#   V620_STARTUP_POWER_W=150      power cap per card (needs an unlocked floor)
#   V620_STARTUP_OFFSET_MV=-30    VDDGFX undervolt offset
#   V620_STARTUP_UCLK_MHZ=1075    VRAM clock ceiling
#   V620_UUID_FILE=/etc/v620-tools/gpus.json   optional exact-card pin
set -euo pipefail
shopt -s nullglob

lib=${V620_TOOL_DIR:-/usr/local/lib/v620-tools}
state=${V620_STATE_DIR:-/var/lib/v620-tools}
startup_power=${V620_STARTUP_POWER_W:-}
startup_offset=${V620_STARTUP_OFFSET_MV:-}
startup_uclk=${V620_STARTUP_UCLK_MHZ:-1075}

[ "$EUID" -eq 0 ] || { echo 'startup tuning requires root' >&2; exit 1; }
mkdir -p "$state/artifacts" "$state/uclk-transactions"
rm -f "$state/startup-last-ok"

# Discover cards by PCI identity rather than hardcoding slots: the same unit
# works on a 1-card workstation and a 4-card server.
BDFS=()
for dev in /sys/bus/pci/devices/0000:*; do
    [ -d "$dev" ] || continue
    [ "$(cat "$dev/vendor" 2>/dev/null)" = 0x1002 ] || continue
    [ "$(cat "$dev/device" 2>/dev/null)" = 0x73a1 ] || continue
    drv=$(readlink -f "$dev/driver" 2>/dev/null || true)
    [ "$(basename "${drv:-none}")" = amdgpu ] || continue
    BDFS+=("$(basename "$dev")")
done
mapfile -t BDFS < <(printf '%s\n' "${BDFS[@]}" | sort)
[ "${#BDFS[@]}" -ge 1 ] || { echo 'no amdgpu-bound V620 found' >&2; exit 1; }

# Wait for amdgpu and its management nodes to finish initialising. Boot-order
# races here are the usual cause of a cap that "silently didn't take".
ready=0
for _ in $(seq 1 90); do
    ready=1
    for bdf in "${BDFS[@]}"; do
        [ -r "/sys/bus/pci/devices/$bdf/pp_od_clk_voltage" ] || ready=0
        hws=(/sys/bus/pci/devices/"$bdf"/hwmon/hwmon*)
        [ "${#hws[@]}" -eq 1 ] || ready=0
    done
    amd-smi list --json >/dev/null 2>&1 || ready=0
    [ "$ready" -eq 0 ] || break
    sleep 2
done
[ "$ready" -eq 1 ] || { echo 'V620 controls did not become ready' >&2; exit 1; }

amd-smi list --json > "$state/startup-gpus.json"

# Optional pin: refuse to tune a machine whose cards are not the ones
# this inventory was made for.
if [ -n "${V620_UUID_FILE:-}" ] && [ -r "$V620_UUID_FILE" ]; then
    python3 - "$state/startup-gpus.json" "$V620_UUID_FILE" <<'PY'
import json, sys
got = {x['bdf']: x['uuid'] for x in json.load(open(sys.argv[1]))}
want = json.load(open(sys.argv[2]))
assert got == want, (got, want)
PY
fi

if [ -n "$startup_power" ]; then
    "$lib/v620-tune.sh" apply-power "$startup_power"
fi
if [ -n "$startup_offset" ]; then
    "$lib/v620-tune.sh" apply-voltage "$startup_offset"
fi
V620_STATE_DIR="$state" "$lib/v620-uclk.sh" apply "$startup_uclk"

# Post-apply verification: re-read every control from sysfs. A boot unit that
# exits 0 without verifying is how a silently-failed cap runs for months.
for bdf in "${BDFS[@]}"; do
    d=/sys/bus/pci/devices/$bdf; od=$d/pp_od_clk_voltage; hws=("$d"/hwmon/hwmon*)
    if [ -n "$startup_power" ]; then
        [ "$(cat "${hws[0]}/power1_cap")" = "$((startup_power * 1000000))" ] ||
            { echo "$bdf power cap did not take" >&2; exit 1; }
    fi
    if [ -n "$startup_offset" ]; then
        grep -q "^${startup_offset}mV$" "$od" ||
            { echo "$bdf voltage offset did not take" >&2; exit 1; }
    fi
    if [ -n "$startup_uclk" ]; then
        grep -q "^1: ${startup_uclk}MHz$" "$od" ||
            { echo "$bdf UCLK ceiling did not take" >&2; exit 1; }
    fi
done

amd-smi metric --ecc -g all --json > "$state/startup-ecc.json"
python3 - "$state/startup-ecc.json" <<'PY'
import json, sys
for gpu in json.load(open(sys.argv[1]))['gpu_data']:
    assert all(v == 0 for v in gpu['ecc'].values() if isinstance(v, int)), gpu
PY

first=${BDFS[0]}
first_hw=(/sys/bus/pci/devices/"$first"/hwmon/hwmon*)
power_w=$(( $(cat "${first_hw[0]}/power1_cap") / 1000000 ))
offset_mv=$(awk '/OD_VDDGFX_OFFSET:/{getline;gsub(/mV/,"");print $1}' "/sys/bus/pci/devices/$first/pp_od_clk_voltage")
printf 'timestamp=%s\nkernel=%s\ncards=%s\npower_w=%s\noffset_mv=%s\nuclk_max_mhz=%s\n' \
    "$(date -u +%FT%TZ)" "$(uname -r)" "${#BDFS[@]}" "$power_w" "$offset_mv" "$startup_uclk" \
    > "$state/startup-last-ok"
echo V620_STARTUP_TUNING_OK
