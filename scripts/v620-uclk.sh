#!/usr/bin/env bash
# UCLK (VRAM clock) ceiling control for a machine full of Radeon Pro V620s.
#
# UCLK is independent of the power cap and the VDDGFX offset: it can be changed
# without touching either, and vice versa. Never writes pp_table/pp_features.
#
# WHY THIS EXISTS: on a V620 the driver exposes no memory-clock *offset*
# (`-q -oc` and `--query-gpu=supported_memory_clocks` both report
# "Unsupported memory types"). You cannot lower VRAM clock by offset. The only
# sysfs lever is the ceiling -- write `m 1 <mhz>` to pp_od_clk_voltage, where
# <mhz> must be an entry the table itself advertises. This script is that lever,
# wrapped in ECC and kernel-log guards, because memory-clock changes are the
# class of change that produces silent data corruption rather than a crash.
#
# The set of legal <mhz> values depends on the driver build. A kernel that
# exposes an overclockable memory table advertises a P-state table whose second
# entry can be rewritten; check what yours offers:
#     grep -A4 '^OD_MCLK:' /sys/bus/pci/devices/<bdf>/pp_od_clk_voltage
#
# Cards are auto-discovered by PCI identity. To additionally pin the exact
# physical cards (recommended before a first apply on a machine you care
# about), dump an inventory once and point V620_UUID_FILE at it:
#     sudo v620-dump-inventory.sh > /etc/v620-tools/gpus.json
set -euo pipefail

usage() {
    cat >&2 <<'EOF'
usage:
  v620-uclk.sh status
  v620-uclk.sh dry-run [mhz]
  sudo v620-uclk.sh apply [mhz]
  sudo v620-uclk.sh rollback

  mhz must be one of the ceiling values your driver advertises; the
  default V620_STARTUP_UCLK_MHZ candidates are 1025|1050|1075|1100
  (default 1075). rollback restores the table's stock ceiling.
EOF
    exit 2
}

[ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage
action=$1
case "$action" in
    status|rollback) [ "$#" -eq 1 ] || usage; target= ;;
    dry-run|apply) target=${2:-${V620_UCLK_MHZ:-1075}}
                   [[ "$target" =~ ^[0-9]+$ ]] || usage ;;
    *) usage ;;
esac

work=${V620_STATE_DIR:-/var/lib/v620-tools}
uuid_file=${V620_UUID_FILE:-}
VENDOR_ID=0x1002
DEVICE_ID=0x73a1
# Kernel-log signatures that mean "stop touching the GPU". A UCLK apply that
# emits any of these is abandoned, not retried.
bad_pattern="SMU: I'm not done|not done with your previous command|ring .*timeout|fence .*timeout|GPU reset|GPU fault|amdgpu.*page fault|VM fault|RAS.*error|EDAC.*error|uncorrectable error|correctable error|AER:.*(error|fatal)|mce:|Machine check|Failed to import overdrive table"

discover() {
    local dev driver_link
    BDFS=()
    for dev in /sys/bus/pci/devices/0000:*; do
        [ -d "$dev" ] || continue
        [ "$(cat "$dev/vendor")" = "$VENDOR_ID" ] || continue
        [ "$(cat "$dev/device")" = "$DEVICE_ID" ] || continue
        driver_link=$(readlink -f "$dev/driver" 2>/dev/null || true)
        [ "$(basename "${driver_link:-none}")" = amdgpu ] || continue
        BDFS+=("$(basename "$dev")")
    done
    mapfile -t BDFS < <(printf '%s\n' "${BDFS[@]}" | sort)
    [ "${#BDFS[@]}" -ge 1 ] || { echo 'no amdgpu-bound V620 found' >&2; exit 1; }
}

od_path() { printf '/sys/bus/pci/devices/%s/pp_od_clk_voltage' "$1"; }
hw_path() {
    local paths=(/sys/bus/pci/devices/"$1"/hwmon/hwmon*)
    [ "${#paths[@]}" -eq 1 ] || return 1
    printf '%s' "${paths[0]}"
}
mclk_max() {
    awk '/^OD_MCLK:/{x=1;next} x&&/^1:/{gsub(/MHz/,"",$2);print $2;exit}' "$(od_path "$1")"
}
stock_mclk_max() {
    # P-state 2 of the table as the driver loaded it, i.e. what rollback targets.
    awk '/^OD_MCLK:/{x=1;next} x&&/^2:/{gsub(/MHz/,"",$2);print $2;exit}' "$(od_path "$1")"
}
offset() {
    awk '/^OD_VDDGFX_OFFSET:/{getline;gsub(/mV/,"");print $1}' "$(od_path "$1")"
}
current_mclk() {
    timeout 4s awk '$2=="MHz" && $3=="(MCLK)" {print $1;exit}' \
        "/sys/kernel/debug/dri/$1/amdgpu_pm_info" 2>/dev/null || printf '?'
}

validate_identity() {
    local tmp i bdf d od hw
    tmp=$(mktemp); trap 'rm -f "$tmp"' RETURN
    amd-smi list --json > "$tmp"
    # Optional hard pin: refuse to touch a machine whose cards are not the
    # inventory we were handed.
    if [ -n "$uuid_file" ]; then
        python3 - "$tmp" "$uuid_file" <<'PY'
import json, sys
got = {x['bdf']: x['uuid'] for x in json.load(open(sys.argv[1]))}
want = json.load(open(sys.argv[2]))
assert got == want, (got, want)
PY
    fi
    for i in "${!BDFS[@]}"; do
        bdf=${BDFS[$i]}; d=/sys/bus/pci/devices/$bdf; od=$(od_path "$bdf"); hw=$(hw_path "$bdf") || return 1
        [ "$(cat "$d/vendor")" = "$VENDOR_ID" ] && [ "$(cat "$d/device")" = "$DEVICE_ID" ]
        [ -r "$od" ] || return 1
        grep -q '^OD_MCLK:$' "$od" || { echo "$bdf: no OD_MCLK table -- driver does not expose a memory ceiling; cannot tune UCLK" >&2; return 1; }
        [ -n "$(stock_mclk_max "$bdf")" ] || { echo "$bdf: cannot read stock ceiling from OD_MCLK" >&2; return 1; }
        [ -r "$hw/power1_cap_min" ] || return 1
    done
    trap - RETURN; rm -f "$tmp"
}

verify_target_advertised() {
    # Never write a clock the table does not advertise: an out-of-table value is
    # silently rejected by SMU at best and destabilises memory at worst.
    local bdf=$1 od=$2 advertised
    advertised=$(awk '/^OD_MCLK:/{x=1;next} x&&/^[0-9]+:/{gsub(/MHz/,"",$2);print $2}' "$od")
    grep -qx "$target" <<<"$advertised" || {
        echo "$bdf: driver does not advertise a $target MHz ceiling (advertised: $(tr '\n' ' ' <<<"$advertised"))" >&2
        return 1
    }
}

require_zero_ecc() {
    local tmp
    tmp=$(mktemp); trap 'rm -f "$tmp"' RETURN
    amd-smi metric --ecc -g all --json > "$tmp"
    python3 - "$tmp" <<'PY'
import json, sys
for gpu in json.load(open(sys.argv[1]))['gpu_data']:
    assert all(v == 0 for v in gpu['ecc'].values() if isinstance(v, int)), gpu
PY
    trap - RETURN; rm -f "$tmp"
}

set_one() {
    local bdf=$1 mhz=$2 od
    od=$(od_path "$bdf")
    printf '%s\n' "m 1 $mhz" | timeout 10s tee "$od" >/dev/null
    printf '%s\n' c | timeout 10s tee "$od" >/dev/null
    [ "$(mclk_max "$bdf")" = "$mhz" ]
}

interfaces_healthy() {
    local bdf
    for bdf in "${BDFS[@]}"; do
        timeout 3s test -d "/sys/bus/pci/devices/$bdf" || return 1
        timeout 3s cat "$(od_path "$bdf")" >/dev/null || return 1
    done
}

check_new_log() {
    journalctl -k -b --no-pager | tail -n "+$((log_lines + 1))" > "$transaction/kernel-new.log"
    ! grep -Ei "$bad_pattern" "$transaction/kernel-new.log"
}

rollback_internal() {
    local bdf rc=0 stock
    for bdf in "${BDFS[@]}"; do
        stock=$(stock_mclk_max "$bdf")
        set_one "$bdf" "$stock" || rc=1
    done
    return "$rc"
}

show_status() {
    printf '%-15s %-38s %8s %9s %8s %8s %8s %8s\n' \
        BDF UUID cap_W offset_mV max_MHz now_MHz hot_C mem_C
    local i bdf hw cap_w hot mem
    for i in "${!BDFS[@]}"; do
        bdf=${BDFS[$i]}; hw=$(hw_path "$bdf")
        cap_w=$(( $(cat "$hw/power1_cap") / 1000000 ))
        hot=$(( $(cat "$hw/temp2_input") / 1000 )); mem=$(( $(cat "$hw/temp3_input") / 1000 ))
        printf '%-15s %-38s %8s %9s %8s %8s %8s %8s\n' \
            "$bdf" "$(_uuid_for "$bdf")" "$cap_w" "$(offset "$bdf")" \
            "$(mclk_max "$bdf")" "$(current_mclk "$bdf")" "$hot" "$mem"
    done
}

_uuid_for() {
    local bdf=$1
    [ -n "${_INVENTORY_JSON:-}" ] || return 0
    printf '%s' "$_INVENTORY_JSON" | python3 -c '
import json, sys
bdf = sys.argv[1]
for row in json.load(sys.stdin):
    if row.get("bdf") == bdf:
        print(row.get("uuid", ""))
        break
' "$bdf" 2>/dev/null
}

discover
command -v amd-smi >/dev/null 2>&1 || { echo 'amd-smi is required' >&2; exit 1; }
_INVENTORY_JSON=$(amd-smi list --json 2>/dev/null || true)
validate_identity
if [ "$action" = status ]; then show_status; exit 0; fi

# UCLK is deliberately NOT gated on the current power cap, VDDGFX offset or
# device-file users. Identity, "target is advertised", ECC, interface health,
# kernel-log and readback checks are all still enforced.
require_zero_ecc
if [ "$action" = dry-run ]; then
    for bdf in "${BDFS[@]}"; do verify_target_advertised "$bdf" "$(od_path "$bdf")" || exit 1; done
    echo "Dry run passed for ${#BDFS[@]} V620s: requested ceiling $target MHz; no controls written."
    show_status
    exit 0
fi
[ "$EUID" -eq 0 ] || { echo 'mutating action requires root' >&2; exit 1; }
for bdf in "${BDFS[@]}"; do verify_target_advertised "$bdf" "$(od_path "$bdf")" || exit 1; done

stamp=$(date -u +%Y%m%dT%H%M%SZ)
transaction=$work/uclk-transactions/$stamp-$action${target:+-$target}
mkdir -p "$transaction" "$work/artifacts"
exec > >(tee "$transaction/run.log") 2>&1
log_lines=$(journalctl -k -b --no-pager | wc -l)
amd-smi metric --ecc -g all --json > "$transaction/ecc-before.json"
show_status > "$transaction/status-before.txt"

if [ "$action" = rollback ]; then
    rollback_internal
    check_new_log
    show_status | tee "$transaction/status-after.txt"
    echo V620_UCLK_ROLLBACK_OK
    exit 0
fi

printf 'Applying requested ceiling %s MHz to %s GPUs\n' "$target" "${#BDFS[@]}"
for bdf in "${BDFS[@]}"; do
    if ! set_one "$bdf" "$target"; then
        if interfaces_healthy && check_new_log; then rollback_internal || true; fi
        echo "commit/readback failure on $bdf" >&2
        exit 10
    fi
    if ! check_new_log; then
        echo 'kernel/SMU fault after commit; issue no further GPU commands' >&2
        exit 20
    fi
done
for bdf in "${BDFS[@]}"; do
    [ "$(mclk_max "$bdf")" = "$target" ]
done
if ! require_zero_ecc; then
    if interfaces_healthy && check_new_log; then rollback_internal || true; fi
    echo 'ECC/RAS counter is nonzero after apply' >&2
    exit 11
fi
if ! check_new_log; then
    echo 'kernel/SMU fault after apply; issue no further GPU commands' >&2
    exit 21
fi
show_status | tee "$transaction/status-after.txt"
printf '%s\n' "$transaction" > "$work/artifacts/uclk-final-apply.latest"
echo V620_UCLK_APPLY_OK
