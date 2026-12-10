#!/usr/bin/env bash
# Runtime power-cap and VDDGFX-offset control for Radeon Pro V620 (gfx1030).
#
# Never writes pp_table or pp_features. All settings are runtime-only: they
# disappear when AMDGPU reinitializes or the machine reboots, which is why this
# ships alongside a boot-time applier (see v620-apply-startup.sh).
#
# Power, voltage and the separate UCLK controller are independent operations.
#
# REQUIRES a driver that advertises a low power floor. On a stock V620 the power
# table declares 250 W as a MINIMUM and the driver rejects anything lower, so
# `apply-power 150` fails with "below minimum" until the floor is unlocked
# (custom kernel build, or the v620_toolbox kernel patch). Check first:
#     cat /sys/class/hwmon/hwmon*/power1_cap_min
#
# GPUs are auto-discovered by PCI identity; nothing host-specific is hardcoded.
set -euo pipefail
shopt -s nullglob

readonly VENDOR_ID=0x1002
readonly DEVICE_ID=0x73a1
readonly DEFAULT_OFFSET_MV=0
# Expected card count; override for other population counts.
readonly EXPECTED_GPUS="${V620_EXPECTED_GPUS:-4}"

declare -a BDFS=()
declare -A UUIDS CURRENT_CAP CURRENT_OFFSET DEFAULT_CAP MIN_CAP MAX_CAP
TARGET_SET=0
TARGET_POWER_W=
TARGET_OFFSET_MV=
TARGET_CAP_UW=
MODE=combined

usage() {
  cat <<'EOF'
Usage:
  v620-tune.sh status
  v620-tune.sh dry-run <power_w> <offset_mv>
  sudo v620-tune.sh apply <power_w> <offset_mv>
  sudo v620-tune.sh dry-run-power <power_w>
  sudo v620-tune.sh apply-power <power_w>
  sudo v620-tune.sh dry-run-voltage <offset_mv>
  sudo v620-tune.sh apply-voltage <offset_mv>
  sudo v620-tune.sh rollback
  sudo v620-tune.sh rollback-power
  sudo v620-tune.sh rollback-voltage
  sudo v620-tune.sh gpu-reset

Examples:
  v620-tune.sh status
  sudo v620-tune.sh dry-run-power 160
  sudo v620-tune.sh apply-power 160
  sudo v620-tune.sh apply-voltage -40
  sudo v620-tune.sh apply 160 -40
  sudo v620-tune.sh rollback-power
  sudo v620-tune.sh rollback-voltage

Power and voltage are independent. The accepted power range is whatever the
driver advertises (power1_cap_min..power1_cap_max); a driver with an unlocked
floor commonly exposes 140-250 W, a patched one 120-250 W. Voltage accepts
0 through -150 mV.

Mutating operations deliberately do NOT check whether GPU device files are in
use -- apply them while serving is acceptable. The script still enforces root,
exact V620 identity, the driver's own advertised ranges, transactional rollback
on partial failure, and readback verification of every write.
`gpu-reset` IS disruptive and does require idle GPU device files.
EOF
  exit 2
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

require_root() {
  [ "$EUID" -eq 0 ] || die "run this command with sudo"
}

discover_gpus() {
  BDFS=()
  local dev driver_link bdf
  for dev in /sys/bus/pci/devices/0000:*; do
    [ -d "$dev" ] || continue
    [ "$(<"$dev/vendor")" = "$VENDOR_ID" ] || continue
    [ "$(<"$dev/device")" = "$DEVICE_ID" ] || continue
    driver_link=$(readlink -f "$dev/driver" 2>/dev/null || true)
    [ "$(basename "$driver_link")" = "amdgpu" ] || continue
    bdf=$(basename "$dev")
    BDFS+=("$bdf")
  done
  mapfile -t BDFS < <(printf '%s\n' "${BDFS[@]}" | sort)
  [ "${#BDFS[@]}" -eq "$EXPECTED_GPUS" ] ||
    die "expected $EXPECTED_GPUS Radeon Pro V620 GPUs, found ${#BDFS[@]} (${BDFS[*]-none}); set V620_EXPECTED_GPUS"
}

load_uuids() {
  command -v amd-smi >/dev/null 2>&1 || die "amd-smi is required"
  command -v python3 >/dev/null 2>&1 || die "python3 is required"
  local json bdf uuid
  json=$(amd-smi list --json) || die "amd-smi list --json failed"
  UUIDS=()
  while read -r bdf uuid; do
    [ -n "$bdf" ] || continue
    UUIDS["$bdf"]=$uuid
  done < <(printf '%s' "$json" | python3 -c '
import json, sys
for row in json.load(sys.stdin):
    bdf = row.get("bdf", "")
    uuid = row.get("uuid", "")
    if bdf:
        print(bdf, uuid)
')
}

paths_for() {
  local bdf=$1
  DEV="/sys/bus/pci/devices/$bdf"
  [ -d "$DEV" ] || die "missing PCI device $bdf"
  local matches=("$DEV"/hwmon/hwmon*)
  [ "${#matches[@]}" -eq 1 ] || die "$bdf has ${#matches[@]} hwmon nodes"
  HW=${matches[0]}
  CAP="$HW/power1_cap"
  OD="$DEV/pp_od_clk_voltage"
  [ -r "$CAP" ] || die "$bdf missing power cap control"
  [ -r "$OD" ] || die "$bdf missing voltage offset control"
}

offset_for() {
  local od=$1
  awk '/OD_VDDGFX_OFFSET:/{getline; gsub(/mV/, ""); print $1}' "$od"
}

validate_power_target() {
  [[ "$TARGET_POWER_W" =~ ^[0-9]+$ ]] || die "power_w must be a positive integer"
  [ "$TARGET_POWER_W" -gt 0 ] || die "power_w must be positive"
  TARGET_CAP_UW=$((TARGET_POWER_W * 1000000))
  TARGET_SET=1
}

validate_offset_target() {
  [[ "$TARGET_OFFSET_MV" =~ ^-?[0-9]+$ ]] || die "offset_mv must be an integer"
  [ "$TARGET_OFFSET_MV" -le 0 ] || die "offset_mv must be 0 or negative"
  [ "$TARGET_OFFSET_MV" -ge -150 ] || die "offset_mv is limited to -150 mV or less-negative"
  TARGET_SET=1
}

snapshot_devices() {
  local bdf uuid vram visible
  CURRENT_CAP=(); CURRENT_OFFSET=(); DEFAULT_CAP=(); MIN_CAP=(); MAX_CAP=()
  for bdf in "${BDFS[@]}"; do
    paths_for "$bdf"
    uuid=${UUIDS[$bdf]-}
    [ -n "$uuid" ] || die "amd-smi did not report UUID for $bdf"
    [ "$(<"$DEV/vendor")" = "$VENDOR_ID" ] || die "$bdf is not AMD"
    [ "$(<"$DEV/device")" = "$DEVICE_ID" ] || die "$bdf is not a V620"
    vram=$(<"$DEV/mem_info_vram_total")
    visible=$(<"$DEV/mem_info_vis_vram_total")
    [ "$vram" = "$visible" ] || die "$bdf has incomplete visible VRAM ($visible/$vram)"
    case "$vram" in
      32195477504|34342961152) ;;
      *) die "$bdf has unexpected VRAM total $vram" ;;
    esac
    CURRENT_CAP["$bdf"]=$(<"$CAP")
    CURRENT_OFFSET["$bdf"]=$(offset_for "$OD")
    DEFAULT_CAP["$bdf"]=$(<"$HW/power1_cap_default")
    MIN_CAP["$bdf"]=$(<"$HW/power1_cap_min")
    MAX_CAP["$bdf"]=$(<"$HW/power1_cap_max")
    if [ -n "${TARGET_CAP_UW:-}" ]; then
      [ "${MIN_CAP[$bdf]}" -le "$TARGET_CAP_UW" ] ||
        die "$bdf rejects ${TARGET_POWER_W} W: below the driver's advertised minimum ${MIN_CAP[$bdf]} uW (floor not unlocked?)"
      [ "${MAX_CAP[$bdf]}" -ge "$TARGET_CAP_UW" ] || die "$bdf rejects ${TARGET_POWER_W} W: above maximum"
    fi
  done
}

preflight() {
  discover_gpus
  load_uuids
  snapshot_devices
}

require_idle() {
  local nodes=(/dev/kfd /dev/dri/card* /dev/dri/renderD*)
  if fuser -s "${nodes[@]}" 2>/dev/null; then
    echo "GPU device files are in use; refusing disruptive reset:" >&2
    fuser -v "${nodes[@]}" 2>&1 >&2 || true
    exit 1
  fi
}

write_value() {
  local value=$1 path=$2 description=$3
  if ! printf '%s\n' "$value" | timeout 10s tee "$path" >/dev/null; then
    echo "$description failed or timed out" >&2
    return 1
  fi
}

show_status() {
  local bdf target uuid
  printf 'Discovered V620s: %s\n' "${#BDFS[@]}"
  if [ "$TARGET_SET" -eq 1 ]; then
    case "$MODE" in
      power) target="${TARGET_POWER_W}W" ;;
      voltage) target="${TARGET_OFFSET_MV}mV" ;;
      *) target="${TARGET_POWER_W}W/${TARGET_OFFSET_MV}mV" ;;
    esac
    printf 'Target: %s\n' "$target"
  fi
  printf '%-14s %-38s %11s %11s %11s %9s %12s\n' \
    BDF UUID current_uW min_uW max_uW offset_mV target
  for bdf in "${BDFS[@]}"; do
    uuid=${UUIDS[$bdf]-unknown}
    target='-'
    if [ "$TARGET_SET" -eq 1 ]; then
      case "$MODE" in
        power) target="${TARGET_POWER_W}W" ;;
        voltage) target="${TARGET_OFFSET_MV}mV" ;;
        *) target="${TARGET_POWER_W}W/${TARGET_OFFSET_MV}mV" ;;
      esac
    fi
    printf '%-14s %-38s %11s %11s %11s %9s %12s\n' \
      "$bdf" "$uuid" "${CURRENT_CAP[$bdf]}" "${MIN_CAP[$bdf]}" \
      "${MAX_CAP[$bdf]}" "${CURRENT_OFFSET[$bdf]}" "$target"
  done
}

restore_snapshot() {
  local bdf=$1 original_offset original_cap
  paths_for "$bdf"
  original_offset=${CURRENT_OFFSET[$bdf]}
  original_cap=${CURRENT_CAP[$bdf]}
  write_value r "$OD" "$bdf OD reset" || return 1
  write_value c "$OD" "$bdf OD reset commit" || return 1
  if [ "$original_offset" != "$DEFAULT_OFFSET_MV" ]; then
    write_value "vo $original_offset" "$OD" "$bdf offset restore staging" || return 1
    write_value c "$OD" "$bdf offset restore commit" || return 1
  fi
  write_value "$original_cap" "$CAP" "$bdf power cap restore" || return 1
  [ "$(offset_for "$OD")" = "$original_offset" ] || return 1
  [ "$(cat "$CAP")" = "$original_cap" ] || return 1
}

restore_power_snapshot() {
  local bdf=$1 original_cap=${CURRENT_CAP[$1]}
  paths_for "$bdf"
  write_value "$original_cap" "$CAP" "$bdf power cap restore" || return 1
  [ "$(cat "$CAP")" = "$original_cap" ]
}

restore_voltage_snapshot() {
  local bdf=$1 original_offset=${CURRENT_OFFSET[$1]}
  paths_for "$bdf"
  write_value "vo $original_offset" "$OD" "$bdf offset restore staging" || return 1
  write_value c "$OD" "$bdf offset restore commit" || return 1
  [ "$(offset_for "$OD")" = "$original_offset" ]
}

apply_one() {
  local bdf=$1
  paths_for "$bdf"
  write_value "vo $TARGET_OFFSET_MV" "$OD" "$bdf voltage staging" || return 1
  write_value c "$OD" "$bdf voltage commit" || return 1
  [ "$(offset_for "$OD")" = "$TARGET_OFFSET_MV" ] || { echo "$bdf voltage readback mismatch" >&2; return 1; }
  write_value "$TARGET_CAP_UW" "$CAP" "$bdf power cap" || return 1
  [ "$(cat "$CAP")" = "$TARGET_CAP_UW" ] || { echo "$bdf power cap readback mismatch" >&2; return 1; }
}

apply_power_one() {
  local bdf=$1
  paths_for "$bdf"
  write_value "$TARGET_CAP_UW" "$CAP" "$bdf power cap" || return 1
  [ "$(cat "$CAP")" = "$TARGET_CAP_UW" ] || { echo "$bdf power cap readback mismatch" >&2; return 1; }
}

apply_voltage_one() {
  local bdf=$1
  paths_for "$bdf"
  write_value "vo $TARGET_OFFSET_MV" "$OD" "$bdf voltage staging" || return 1
  write_value c "$OD" "$bdf voltage commit" || return 1
  [ "$(offset_for "$OD")" = "$TARGET_OFFSET_MV" ] || { echo "$bdf voltage readback mismatch" >&2; return 1; }
}

apply_all() {
  require_root
  preflight
  local bdf restore
  local -a changed=()
  for bdf in "${BDFS[@]}"; do
    changed+=("$bdf")
    echo "Applying $bdf: ${TARGET_POWER_W} W, ${TARGET_OFFSET_MV} mV"
    if ! apply_one "$bdf"; then
      echo "Apply failed; restoring previously changed GPU controls" >&2
      for restore in "${changed[@]}"; do
        restore_snapshot "$restore" || echo "WARNING: restore failed for $restore" >&2
      done
      return 1
    fi
  done
  snapshot_devices
  show_status
  echo "Applied runtime power and voltage settings to all V620s."
}

apply_power_all() {
  require_root
  preflight
  local bdf restore
  local -a changed=()
  for bdf in "${BDFS[@]}"; do
    changed+=("$bdf")
    echo "Applying $bdf power cap: ${TARGET_POWER_W} W"
    if ! apply_power_one "$bdf"; then
      echo "Power apply failed; restoring previously changed power caps" >&2
      for restore in "${changed[@]}"; do
        restore_power_snapshot "$restore" || echo "WARNING: power restore failed for $restore" >&2
      done
      return 1
    fi
  done
  snapshot_devices
  show_status
  echo "Applied runtime power caps independently; voltage and UCLK were not changed."
}

apply_voltage_all() {
  require_root
  preflight
  local bdf restore
  local -a changed=()
  for bdf in "${BDFS[@]}"; do
    changed+=("$bdf")
    echo "Applying $bdf VDDGFX offset: ${TARGET_OFFSET_MV} mV"
    if ! apply_voltage_one "$bdf"; then
      echo "Voltage apply failed; restoring previously changed offsets" >&2
      for restore in "${changed[@]}"; do
        restore_voltage_snapshot "$restore" || echo "WARNING: voltage restore failed for $restore" >&2
      done
      return 1
    fi
  done
  snapshot_devices
  show_status
  echo "Applied runtime voltage offsets independently; power and UCLK were not changed."
}

rollback_all() {
  require_root
  TARGET_SET=0
  TARGET_CAP_UW=
  preflight
  local bdf default_cap
  for bdf in "${BDFS[@]}"; do
    paths_for "$bdf"
    default_cap=${DEFAULT_CAP[$bdf]}
    echo "Rolling back $bdf: 0 mV, $((default_cap / 1000000)) W"
    write_value r "$OD" "$bdf OD reset"
    write_value c "$OD" "$bdf OD reset commit"
    [ "$(offset_for "$OD")" = "$DEFAULT_OFFSET_MV" ] || die "$bdf offset rollback readback mismatch"
    write_value "$default_cap" "$CAP" "$bdf default power cap"
    [ "$(cat "$CAP")" = "$default_cap" ] || die "$bdf power rollback readback mismatch"
  done
  snapshot_devices
  show_status
  echo "All V620s restored to their driver defaults."
}

rollback_power_all() {
  require_root
  TARGET_SET=0
  TARGET_CAP_UW=
  preflight
  local bdf default_cap
  for bdf in "${BDFS[@]}"; do
    paths_for "$bdf"
    default_cap=${DEFAULT_CAP[$bdf]}
    echo "Rolling back $bdf power cap: $((default_cap / 1000000)) W"
    write_value "$default_cap" "$CAP" "$bdf default power cap"
    [ "$(cat "$CAP")" = "$default_cap" ] || die "$bdf power rollback readback mismatch"
  done
  snapshot_devices
  show_status
  echo "Power caps restored; voltage and UCLK were not changed."
}

rollback_voltage_all() {
  require_root
  TARGET_SET=0
  TARGET_CAP_UW=
  preflight
  local bdf
  for bdf in "${BDFS[@]}"; do
    paths_for "$bdf"
    echo "Rolling back $bdf VDDGFX offset: 0 mV"
    write_value "vo $DEFAULT_OFFSET_MV" "$OD" "$bdf offset rollback staging"
    write_value c "$OD" "$bdf offset rollback commit"
    [ "$(offset_for "$OD")" = "$DEFAULT_OFFSET_MV" ] || die "$bdf offset rollback readback mismatch"
  done
  snapshot_devices
  show_status
  echo "Voltage offsets restored; power and UCLK were not changed."
}

gpu_reset_all() {
  require_root
  require_idle
  preflight
  echo "Performing a disruptive AMDGPU reset on all V620s."
  echo "All GPU device contexts will be lost; no GPU workload may be running."
  amd-smi reset --gpureset -g all
  sleep 5
  preflight
  show_status
  echo "AMDGPU reset completed."
}

case "${1:-}" in
  status)
    [ "$#" -eq 1 ] || usage
    preflight
    show_status
    ;;
  dry-run|apply)
    [ "$#" -eq 3 ] || usage
    MODE=combined
    TARGET_POWER_W=$2
    TARGET_OFFSET_MV=$3
    validate_power_target
    validate_offset_target
    if [ "$1" = "dry-run" ]; then
      preflight
      show_status
      echo "Dry run passed; no GPU controls were written."
    else
      apply_all
    fi
    ;;
  dry-run-power|apply-power)
    [ "$#" -eq 2 ] || usage
    MODE=power
    TARGET_POWER_W=$2
    TARGET_OFFSET_MV=
    TARGET_CAP_UW=
    validate_power_target
    if [ "$1" = "dry-run-power" ]; then
      preflight
      show_status
      echo "Power dry run passed; voltage and UCLK were not changed."
    else
      apply_power_all
    fi
    ;;
  dry-run-voltage|apply-voltage)
    [ "$#" -eq 2 ] || usage
    MODE=voltage
    TARGET_POWER_W=
    TARGET_OFFSET_MV=$2
    TARGET_CAP_UW=
    validate_offset_target
    if [ "$1" = "dry-run-voltage" ]; then
      preflight
      show_status
      echo "Voltage dry run passed; power and UCLK were not changed."
    else
      apply_voltage_all
    fi
    ;;
  rollback) [ "$#" -eq 1 ] || usage; rollback_all ;;
  rollback-power) [ "$#" -eq 1 ] || usage; rollback_power_all ;;
  rollback-voltage) [ "$#" -eq 1 ] || usage; rollback_voltage_all ;;
  gpu-reset|reset-gpus) [ "$#" -eq 1 ] || usage; gpu_reset_all ;;
  -h|--help) usage ;;
  *) usage ;;
esac
