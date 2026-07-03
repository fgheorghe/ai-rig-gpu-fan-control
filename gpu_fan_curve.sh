#!/bin/bash
# GPU Fan Curve Controller
# Reads max temp across all visible GPUs and sets PWM fan speed accordingly
# All configuration via environment variables (see .env)

# ── Configuration from environment ─────────────────────────────
HWMON_DEVICE="${HWMON_DEVICE:-octo}"
FAN_PWM_CHANNELS="${FAN_PWM_CHANNELS:-1}"
CURVE_TEMPS_STR="${FAN_CURVE_TEMPS:-32,36,40,50}"
CURVE_PWM_STR="${FAN_CURVE_PWM:-0,64,160,255}"
FAILSAFE_PWM="${FAILSAFE_PWM:-255}"
POLL_INTERVAL="${POLL_INTERVAL:-5}"

# Parse curve arrays
IFS=',' read -ra CURVE_TEMPS <<< "$CURVE_TEMPS_STR"
IFS=',' read -ra CURVE_PWM <<< "$CURVE_PWM_STR"

# Validate curve
if [ ${#CURVE_TEMPS[@]} -ne ${#CURVE_PWM[@]} ]; then
    echo "$(date '+%Y-%m-%d %H:%M:%S') - FATAL: FAN_CURVE_TEMPS and FAN_CURVE_PWM must have the same number of points" >&2
    exit 1
fi

if [ ${#CURVE_TEMPS[@]} -lt 2 ]; then
    echo "$(date '+%Y-%m-%d %H:%M:%S') - FATAL: Fan curve needs at least 2 points" >&2
    exit 1
fi

# ── Find PWM controller hwmon dynamically ────────────────────
find_hwmon() {
    for hwmon in /sys/class/hwmon/hwmon*; do
        if [ -f "$hwmon/name" ] && [ "$(cat "$hwmon/name")" = "$HWMON_DEVICE" ]; then
            echo "$hwmon"
            return
        fi
    done
    echo ""
}

HWMON_BASE=$(find_hwmon)
if [ -z "$HWMON_BASE" ]; then
    echo "$(date '+%Y-%m-%d %H:%M:%S') - FATAL: Could not find hwmon device '$HWMON_DEVICE'" >&2
    exit 1
fi

# ── Failsafe: full speed on exit ─────────────────────────────
cleanup() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') - Cleanup: setting all channels to full speed"
    IFS=',' read -ra CHANNELS <<< "$FAN_PWM_CHANNELS"
    for ch in "${CHANNELS[@]}"; do
        echo 0 > "$HWMON_BASE/pwm${ch}_enable" 2>/dev/null
    done
}
trap cleanup EXIT

# ── Functions ──────────────────────────────────────────────────

log_msg() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') - $1"
}

get_max_gpu_temp() {
    local max_temp=0
    local temps

    temps=$(nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader,nounits 2>/dev/null)

    if [ -z "$temps" ]; then
        echo "-1"
        return
    fi

    while IFS= read -r temp; do
        temp=$(echo "$temp" | xargs)
        if (( temp > max_temp )); then
            max_temp=$temp
        fi
    done <<< "$temps"

    if (( max_temp == 0 )); then
        echo "-1"
    else
        echo "$max_temp"
    fi
}

interpolate_pwm() {
    local temp=$1
    local num_points=${#CURVE_TEMPS[@]}

    # Below lowest point
    if (( temp <= CURVE_TEMPS[0] )); then
        echo "${CURVE_PWM[0]}"
        return
    fi

    # Above highest point
    if (( temp >= CURVE_TEMPS[num_points-1] )); then
        echo "${CURVE_PWM[num_points-1]}"
        return
    fi

    # Linear interpolation between curve points
    for (( i=0; i<num_points-1; i++ )); do
        local t1=${CURVE_TEMPS[i]}
        local t2=${CURVE_TEMPS[i+1]}
        local p1=${CURVE_PWM[i]}
        local p2=${CURVE_PWM[i+1]}

        if (( temp >= t1 && temp <= t2 )); then
            local pwm=$(( p1 + (temp - t1) * (p2 - p1) / (t2 - t1) ))
            echo "$pwm"
            return
        fi
    done

    echo "$FAILSAFE_PWM"
}

set_pwm() {
    local pwm_value=$1

    # Clamp value
    (( pwm_value < 0 )) && pwm_value=0
    (( pwm_value > 255 )) && pwm_value=255

    IFS=',' read -ra CHANNELS <<< "$FAN_PWM_CHANNELS"
    local failed=0

    for ch in "${CHANNELS[@]}"; do
        ch=$(echo "$ch" | xargs)
        local pwm_path="$HWMON_BASE/pwm${ch}"
        local enable_path="$HWMON_BASE/pwm${ch}_enable"

        if [ ! -f "$pwm_path" ]; then
            log_msg "ERROR: PWM path not found: $pwm_path"
            (( failed++ ))
            continue
        fi

        # Ensure manual mode
        if [ -f "$enable_path" ]; then
            current_mode=$(cat "$enable_path" 2>/dev/null)
            if [ "$current_mode" != "1" ]; then
                echo 1 > "$enable_path" 2>/dev/null
                log_msg "Set pwm${ch} to manual mode (was: $current_mode)"
            fi
        fi

        echo "$pwm_value" > "$pwm_path"
        if [ $? -ne 0 ]; then
            log_msg "ERROR: Failed to write $pwm_value to $pwm_path"
            (( failed++ ))
        fi
    done

    return $failed
}

# ── Main loop ──────────────────────────────────────────────────

log_msg "Starting fan controller: device=$HWMON_DEVICE channels=$FAN_PWM_CHANNELS interval=${POLL_INTERVAL}s"

while true; do
    max_temp=$(get_max_gpu_temp)

    if (( max_temp < 0 )); then
        log_msg "FAILSAFE: Could not read GPU temps, setting PWM to $FAILSAFE_PWM"
        set_pwm $FAILSAFE_PWM
    else
        target_pwm=$(interpolate_pwm "$max_temp")
        set_pwm "$target_pwm"
        log_msg "Max GPU temp: ${max_temp}°C → PWM: ${target_pwm}/255 (~$(( target_pwm * 100 / 255 ))%) [channels: $FAN_PWM_CHANNELS]"
    fi

    sleep "$POLL_INTERVAL"
done
