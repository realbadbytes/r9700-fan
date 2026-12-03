#!/usr/bin/env bash
# Headless boot-time applier for the r9700_fan GPU0 fan profile:
# wait for amdgpu to bind the card, load the module, capture the SMU
# context, upload the curve, and verify by firmware readback.
# Run as root, e.g. from r9700-fan.service (oneshot).
set -Eeuo pipefail

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

CONFIG=/etc/default/r9700-fan
LOG=/var/log/r9700-fan-apply.log

exec >> "$LOG" 2>&1

log() {
    printf '[%s] %s\n' "$(date '+%F %T')" "$*"
}

die() {
    log "ERROR: $*"
    exit 1
}

[[ -r "$CONFIG" ]] || die "Missing configuration: $CONFIG"
source "$CONFIG"

# Required: CARD_BDF, MODULE_PATH, TARGET_TEMP, PWM_CURVE
[[ -n "${CARD_BDF:-}" ]] || die "CARD_BDF not set in $CONFIG"
[[ -n "${MODULE_PATH:-}" ]] || die "MODULE_PATH not set in $CONFIG"
[[ -n "${TARGET_TEMP:-}" ]] || die "TARGET_TEMP not set in $CONFIG"
[[ -n "${PWM_CURVE:-}" ]] || die "PWM_CURVE not set in $CONFIG"

# Fixed temperature breakpoints of the SMU hotspot table.
TEMP_GRID=40,55,65,75,85,100

find_gpu() {
    local card pci hwmon

    for card in /sys/class/drm/card[0-9]*; do
        [[ -e "$card/device" ]] || continue
        pci=$(basename "$(readlink -f "$card/device")")

        [[ "$pci" == "$CARD_BDF" ]] || continue

        for hwmon in "$card"/device/hwmon/hwmon*; do
            [[ -r "$hwmon/fan1_input" ]] || continue
            CARD_PATH="$card"
            FAN_PATH="$hwmon/fan1_input"
            return 0
        done
    done

    return 1
}

CARD_PATH=""
FAN_PATH=""

# Allow AMDGPU and the target GPU's hwmon interface to initialize.
for attempt in $(seq 1 120); do
    DRIVER=$(readlink -f "/sys/bus/pci/devices/$CARD_BDF/driver" 2>/dev/null || true)

    if [[ "${DRIVER##*/}" == "amdgpu" ]] && find_gpu; then
        break
    fi

    sleep 5
done

[[ -n "$FAN_PATH" ]] || die "Could not find AMDGPU fan sensor for $CARD_BDF"
[[ -r "$MODULE_PATH" ]] || die "Module not found: $MODULE_PATH"

VERMAGIC=$(modinfo -F vermagic "$MODULE_PATH" | awk '{print $1}')
[[ "$VERMAGIC" == "$(uname -r)" ]] ||
    die "Module kernel mismatch: $VERMAGIC versus $(uname -r)"

# Load our module after the in-tree AMDGPU driver, with the curve from
# config. The curve is fixed at load time, so a changed curve requires
# reloading the module.
load_module() {
    insmod "$MODULE_PATH" hotspot_curve_pwm="$PWM_CURVE" \
        || die "Could not load r9700_fan.ko"
}

if [[ -d /sys/module/r9700_fan ]]; then
    LOADED_CURVE=$(cat /sys/module/r9700_fan/parameters/hotspot_curve_pwm 2>/dev/null || true)
    if [[ "$LOADED_CURVE" != "$PWM_CURVE" ]]; then
        log "PWM curve changed ($LOADED_CURVE -> $PWM_CURVE); reloading module"
        rmmod r9700_fan || die "Could not unload r9700_fan"
        load_module
    fi
else
    load_module
fi

P=/sys/module/r9700_fan/parameters

for parameter in capture_pid capture_armed capture_done \
                 hotspot_curve_pwm target_temp_only hotspot_curve_apply fan_inspect; do
    [[ -e "$P/$parameter" ]] || die "Missing module parameter: $parameter"
done

# Capture the SMU context belonging to this exact GPU.
# Bash's read builtin is intentional: it keeps the sensor read in this PID.
printf '%s\n' "$$" > "$P/capture_pid"
printf '1\n' > "$P/capture_armed"

IFS= read -r rpm < "$FAN_PATH" || die "Could not read GPU fan sensor"

CAPTURE=$(cat "$P/capture_done")
[[ "$CAPTURE" == "Y" || "$CAPTURE" == "1" ]] ||
    die "SMU context capture failed; fan settings not applied"

log "Captured $CARD_BDF at $rpm RPM"

# Set the saved target first. The curve application afterward selects
# FAN_MODE_MANUAL_LINEAR, so automatic mode cannot be left active.
if ! printf '%s\n' "$TARGET_TEMP" > "$P/target_temp_only"; then
    log "Target write returned an error; checking final firmware readback"
fi

# The SMU may occasionally report an upload acknowledgement error even
# when the table was committed. Always make the final decision by readback.
if ! printf '1\n' > "$P/hotspot_curve_apply"; then
    log "Curve write returned an error; checking final firmware readback"
fi

OLD_TABLE=$(dmesg --color=never | grep 'r9700_fan: OD table' | tail -1 || true)

printf '0\n' > "$P/fan_inspect" || true
printf '1\n' > "$P/fan_inspect" || log "Inspection parameter returned an error"

# The readback line lands a few seconds after the trigger; poll for the
# fresh line (each dmesg line carries a distinct timestamp).
TABLE=""
for attempt in $(seq 1 20); do
    sleep 0.5
    TABLE=$(dmesg --color=never | grep 'r9700_fan: OD table' | tail -1 || true)
    [[ "$TABLE" == "$OLD_TABLE" ]] || break
done
log "Firmware readback: $TABLE"

[[ "$TABLE" == *"PWM=$PWM_CURVE"* ]] ||
    die "PWM curve readback mismatch (expected $PWM_CURVE)"

[[ "$TABLE" == *"TEMP=$TEMP_GRID"* ]] ||
    die "Temperature breakpoint readback mismatch (expected $TEMP_GRID)"

[[ "$TABLE" == *"TARGET_TEMP=$TARGET_TEMP"* ]] ||
    die "Target temperature readback mismatch"

[[ "$TABLE" == *"FAN_MODE=1"* ]] ||
    die "Manual linear mode was not confirmed"

log "SUCCESS: GPU $CARD_BDF custom hotspot fan profile applied and verified"
