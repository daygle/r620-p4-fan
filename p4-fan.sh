#!/bin/bash
# GPU-temperature-driven fan control for a Dell R620 (Proxmox host) with a
# passively cooled Tesla P4 passed through to a VM. Settings: /etc/default/p4-fan
#   - Day: normal curve (DAY_CURVE), aims for ~65-70 C.
#   - Night: quieter curve (QUIET_CURVE), lets the card run ~70-75 C, ramps
#     hard past 78 C.
#   - Fans step up at once and step down only after HYSTERESIS degrees below
#     the step and DROP_DELAY seconds of wanting the lower speed.
#   - Checks the numeric settings and the curves at start-up; a bad value logs
#     one error and exits before the fans are touched.
#   - Writes STATUS_FILE in Prometheus textfile format: GPU and system temp,
#     fan percent, the RPM of each fan, the number of fans reading 0 RPM, and
#     1 when p4-fan controls the fans or 0 when iDRAC does.
#   - Reads the fan RPMs every pass; logs a warning if a fan still reads 0 RPM
#     after a fan change.
#   - With --once, prints the readings, the active curve and the fan percent
#     it would choose, and exits without touching the fans.
#   - Hands the fans back to iDRAC automatic (set iDRAC to Maximum performance
#     + Low Offset as the fallback) when it cannot read the GPU or the system
#     sensors 3 times in a row, when a CPU/exhaust sensor reaches SYSTEM_MAX,
#     when the GPU reaches GPU_MAX, or when it stops.
#   - Kills a hung qm or ipmitool call after CMD_TIMEOUT seconds, so the loop
#     cannot freeze with the fans at the last manual speed, and pings the
#     systemd watchdog every pass (the service restarts if the loop stalls).
#     INTERVAL is shortened at start-up if a pass could outlast the watchdog.
# --once is a dry run: print what the script would do and touch no fan.
once=""
case "${1:-}" in
  "") ;;
  --once) once=1 ;;
  *) echo "usage: $0 [--once]" >&2; exit 2 ;;
esac

load_env() {   # read KEY=VALUE lines like systemd's EnvironmentFile, value verbatim
  local file=$1 line key val
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case $line in ''|'#'*|';'*) continue ;; esac
    key=${line%%=*}; val=${line#*=}
    [ "$key" != "$line" ] || continue
    case $key in
      VMID|QUIET_FROM|QUIET_UNTIL|DAY_CURVE|QUIET_CURVE|HYSTERESIS|DROP_DELAY|SYSTEM_MAX|GPU_MAX|INTERVAL|CMD_TIMEOUT|STATUS_FILE)
        printf -v "$key" '%s' "$val" ;;
    esac
  done < "$file"
}

# The service gets its settings from systemd; a dry run reads the same file.
SETTINGS_FILE=${SETTINGS_FILE:-/etc/default/p4-fan}
if [ -n "$once" ]; then load_env "$SETTINGS_FILE"; fi

VMID=${VMID:-100}               # VM the GPU is passed through to
QUIET_FROM=${QUIET_FROM:-20}     # quiet curve from this hour ...
QUIET_UNTIL=${QUIET_UNTIL:-7}    # ... until this hour (host local time)
SYSTEM_MAX=${SYSTEM_MAX:-75}    # CPU/exhaust temp (C) that returns control to iDRAC
GPU_MAX=${GPU_MAX:-84}          # GPU temp (C) that returns control to iDRAC
INTERVAL=${INTERVAL:-30}        # seconds between checks
CMD_TIMEOUT=${CMD_TIMEOUT:-15}  # seconds before a hung qm or ipmitool call is killed
# Fan curves: TEMP:PERCENT steps, comma separated, highest temperature first.
# The first step the GPU temperature reaches sets the fans; below the last
# step, its percent is used.
DAY_CURVE=${DAY_CURVE:-"80:60,76:50,72:40,68:30,62:25,0:20"}
QUIET_CURVE=${QUIET_CURVE:-"82:40,78:35,74:30,68:25,62:20,0:15"}
HYSTERESIS=${HYSTERESIS:-2}      # degrees below a step before the fans step down
DROP_DELAY=${DROP_DELAY:-120}   # seconds at a lower step before the fans step down
STATUS_FILE=${STATUS_FILE:-/var/lib/prometheus/node-exporter/p4_fan.prom}  # Prometheus textfile

auto() {   # return the fans to iDRAC automatic control; log a failure
  local err
  if ! err=$(timeout -k 5 "$CMD_TIMEOUT" ipmitool raw 0x30 0x30 0x01 0x01 2>&1); then
    logger -t p4-fan "ipmitool failed to return fans to iDRAC auto: ${err:-no output}"
    return 1
  fi
}
manual() {
  timeout -k 5 "$CMD_TIMEOUT" ipmitool raw 0x30 0x30 0x01 0x00 >/dev/null \
    || { logger -t p4-fan "cannot switch to manual fan control"; return 1; }
}
setpct() {
  timeout -k 5 "$CMD_TIMEOUT" ipmitool raw 0x30 0x30 0x02 0xff "$(printf '0x%02x' "$1")" >/dev/null \
    || { logger -t p4-fan "cannot set fans to $1%"; return 1; }
}

heartbeat() {   # ping the systemd watchdog; nothing to do outside systemd
  if [ -n "${WATCHDOG_USEC:-}" ] && command -v systemd-notify >/dev/null; then
    systemd-notify WATCHDOG=1 2>/dev/null || true
  fi
}

gpu_temp() {   # print the GPU temp (0-120 C), or nothing on a bad read
  local t
  # qm has its own 10 s guest-command limit; CMD_TIMEOUT kills a hung qm itself.
  t=$(timeout -k 5 "$CMD_TIMEOUT" qm guest exec "$VMID" --timeout 10 -- \
    nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader,nounits 2>/dev/null \
    | jq -r '."out-data" // empty' 2>/dev/null | head -n1 | tr -dc '0-9')
  if [ -n "$t" ] && [ "$t" -le 120 ]; then echo "$t"; fi
}

system_temp() {   # hottest IPMI temperature sensor (inlet, exhaust, CPUs)
  timeout -k 5 "$CMD_TIMEOUT" ipmitool sdr type temperature 2>/dev/null \
    | grep -oE '[0-9]+ degrees C' | grep -oE '^[0-9]+' | sort -n | tail -1
}

read_fans() {   # read fan RPMs: sets fan_zero, fan_zero_names and fan_metrics
  local out rest
  fan_zero=""; fan_zero_names=""; fan_metrics=""
  out=$(timeout -k 5 "$CMD_TIMEOUT" ipmitool sdr type fan 2>/dev/null \
    | awk -F'|' '{ r=$NF; gsub(/^[ \t]+|[ \t]+$/, "", r)
                   n=$1; gsub(/^[ \t]+|[ \t]+$/, "", n)
                   if (r ~ /^[0-9]+(\.[0-9]+)? *RPM$/) {
                     total++; rpm=r; sub(/ *RPM$/, "", rpm)
                     if (r ~ /^0+(\.0+)? *RPM$/) { zeros++; rpm="0"; names = names (names ? ", " : "") n }
                     fn=n; sub(/ RPM$/, "", fn)
                     gsub(/\\/, "\\\\", fn); gsub(/"/, "\\\"", fn)
                     lines = lines "p4_fan_rpm{fan=\"" fn "\"} " rpm "\n"
                   } }
                 END { if (total) printf "%d\n%s\n%s", zeros + 0, names, lines }')
  [ -n "$out" ] || return 0
  fan_zero=${out%%$'\n'*}
  rest=${out#*$'\n'}
  if [ "$fan_zero" = "$out" ]; then return 0; fi
  fan_zero_names=${rest%%$'\n'*}
  if [ "$fan_zero_names" != "$rest" ]; then fan_metrics=${rest#*$'\n'}; fi
}

is_quiet() {
  local h=$((10#$(date +%H)))
  if [ "$QUIET_FROM" -gt "$QUIET_UNTIL" ]; then
    [ "$h" -ge "$QUIET_FROM" ] || [ "$h" -lt "$QUIET_UNTIL" ]
  else
    [ "$h" -ge "$QUIET_FROM" ] && [ "$h" -lt "$QUIET_UNTIL" ]
  fi
}

valid_curve() {   # true when the "TEMP:PCT,..." steps have digits and PCT 0-100
  local pair
  [ -n "$1" ] || return 1
  for pair in ${1//,/ }; do
    [[ $pair =~ ^[0-9]+:[0-9]+$ ]] || return 1
    [ "${pair#*:}" -le 100 ] || return 1
  done
}

fan_curve() {   # fan_curve "TEMP:PCT,..." GPU_C -> fan %
  local steps=$1 t=$2 pair pct
  steps=${steps//,/ }
  pct=${steps##* }          # last step's percent, used when no step matches
  pct=${pct#*:}
  for pair in $steps; do
    if [ "$t" -ge "${pair%%:*}" ]; then pct=${pair#*:}; break; fi
  done
  echo "$pct"
}

status_write() {   # status_write GPU_C SYS_C: write the Prometheus textfile
  local tmp="$STATUS_FILE.tmp"
  if {
    echo "# HELP p4_fan_gpu_temp_c GPU temperature in degrees Celsius."
    echo "# TYPE p4_fan_gpu_temp_c gauge"
    if [ -n "$1" ]; then echo "p4_fan_gpu_temp_c $1"; fi
    echo "# HELP p4_fan_system_temp_c Hottest IPMI temperature sensor in degrees Celsius."
    echo "# TYPE p4_fan_system_temp_c gauge"
    if [ -n "$2" ]; then echo "p4_fan_system_temp_c $2"; fi
    echo "# HELP p4_fan_speed_percent Fan percent set by p4-fan."
    echo "# TYPE p4_fan_speed_percent gauge"
    if [ "$mode" = manual ] && [ -n "$last" ]; then echo "p4_fan_speed_percent $last"; fi
    echo "# HELP p4_fan_rpm Fan speed in RPM, one series per fan."
    echo "# TYPE p4_fan_rpm gauge"
    if [ -n "$fan_metrics" ]; then printf '%s\n' "$fan_metrics"; fi
    echo "# HELP p4_fan_zero_rpm_fans Number of fans that read 0 RPM."
    echo "# TYPE p4_fan_zero_rpm_fans gauge"
    if [ -n "$fan_zero" ]; then echo "p4_fan_zero_rpm_fans $fan_zero"; fi
    echo "# HELP p4_fan_control 1 while p4-fan controls the fans, 0 while iDRAC does."
    echo "# TYPE p4_fan_control gauge"
    if [ "$mode" = manual ]; then echo "p4_fan_control 1"; else echo "p4_fan_control 0"; fi
  } > "$tmp" 2>/dev/null && mv -f "$tmp" "$STATUS_FILE" 2>/dev/null; then
    status_err=""
    return 0
  fi
  rm -f "$tmp" 2>/dev/null
  if [ -z "$status_err" ]; then
    logger -t p4-fan "cannot write status file $STATUS_FILE"
    status_err=1
  fi
  return 1
}

check_number() {   # name value min max: log one error and exit on a bad setting
  local name=$1 v=$2 lo=$3 hi=$4
  case $v in
    ''|*[!0-9]*) ;;
    *) [ "$v" -ge "$lo" ] && [ "$v" -le "$hi" ] && return 0 ;;
  esac
  local msg="bad $name '$v' in /etc/default/p4-fan; want a number from $lo to $hi"
  logger -t p4-fan "$msg"
  if [ -n "$once" ]; then echo "p4-fan: $msg" >&2; fi
  exit 1
}

# A typo or a quoted value (systemd keeps quotes, bash drops them) stops here
# before the fans are touched, so iDRAC stays in control.
check_number VMID        "$VMID"        100 999999999
check_number QUIET_FROM  "$QUIET_FROM"  0   23
check_number QUIET_UNTIL "$QUIET_UNTIL" 0   23
check_number INTERVAL    "$INTERVAL"    1   3600
check_number CMD_TIMEOUT "$CMD_TIMEOUT" 1   3600
check_number HYSTERESIS  "$HYSTERESIS"  0   20
check_number DROP_DELAY  "$DROP_DELAY"  0   3600
check_number SYSTEM_MAX  "$SYSTEM_MAX"  30  120
check_number GPU_MAX     "$GPU_MAX"     30  120

if ! valid_curve "$DAY_CURVE" || ! valid_curve "$QUIET_CURVE"; then
  msg="bad DAY_CURVE or QUIET_CURVE in /etc/default/p4-fan; want TEMP:PCT steps like 80:60,68:30,0:20"
  logger -t p4-fan "$msg"
  if [ -n "$once" ]; then echo "p4-fan: $msg" >&2; fi
  exit 1
fi

# The watchdog is pinged once per pass. A pass takes at most INTERVAL plus
# five calls that hang until they are killed (GPU temp, sensors, fan RPMs,
# manual mode, fan percent). Shorten INTERVAL if that could outlast the
# systemd watchdog.
if [ -n "${WATCHDOG_USEC:-}" ]; then
  wd=$((WATCHDOG_USEC / 1000000))
  max=$((wd - 5 * (CMD_TIMEOUT + 5) - 5))
  if [ "$INTERVAL" -gt "$max" ]; then
    if [ "$max" -ge 1 ]; then
      logger -t p4-fan "INTERVAL ${INTERVAL}s is too long for the ${wd}s watchdog; using ${max}s"
      INTERVAL=$max
    else
      logger -t p4-fan "watchdog ${wd}s is too short for CMD_TIMEOUT ${CMD_TIMEOUT}s; raise WatchdogSec in p4-fan.service"
    fi
  fi
fi

if [ -n "$once" ]; then   # dry run: print the choice, touch no fan
  t=$(gpu_temp); s=$(system_temp)
  g="unknown"; [ -n "$t" ] && g="${t}C"
  y="unknown"; [ -n "$s" ] && y="${s}C"
  if [ -z "$t" ]; then
    echo "GPU unknown, system $y, no fan percent (cannot read GPU temp)"
  elif [ -z "$s" ]; then
    echo "GPU $g, system unknown, no fan percent (cannot read system sensors)"
  elif [ "$s" -ge "$SYSTEM_MAX" ]; then
    echo "GPU $g, system $y, iDRAC auto (system sensor ${s}C >= ${SYSTEM_MAX}C)"
  elif [ "$t" -ge "$GPU_MAX" ]; then
    echo "GPU $g, system $y, iDRAC auto (GPU ${t}C >= ${GPU_MAX}C)"
  else
    if is_quiet; then steps=$QUIET_CURVE; which=quiet; else steps=$DAY_CURVE; which=day; fi
    echo "GPU $g, system $y, ${which} curve, fans $(fan_curve "$steps" "$t")%"
  fi
  exit 0
fi

on_exit() {   # hand the fans to iDRAC and show that in the status file
  auto
  mode=auto; last=""
  status_write "$t" "$s"
}

trap 'exit 0' INT TERM
trap 'on_exit' EXIT
fails=0; last=""; mode=auto; down_since=""; status_err=""; fan_zero=""; fan_zero_names=""; fan_metrics=""
logger -t p4-fan "started (VM $VMID, quiet ${QUIET_FROM}:00-${QUIET_UNTIL}:00)"
status_write "" ""
while true; do
  heartbeat
  changed=""
  t=$(gpu_temp); s=$(system_temp)
  if [ -z "$t" ] || [ -z "$s" ]; then
    fails=$((fails + 1))
    if [ "$fails" -ge 3 ] && [ "$mode" != auto ]; then
      if [ -z "$t" ]; then
        logger -t p4-fan "cannot read GPU temp from VM $VMID; iDRAC auto"
      else
        logger -t p4-fan "cannot read system temperature sensors; iDRAC auto"
      fi
      if auto; then mode=auto; last=""; fi
      fails=0
    fi
  else
    fails=0
    why=""
    if [ "$s" -ge "$SYSTEM_MAX" ]; then
      why="system sensor ${s}C >= ${SYSTEM_MAX}C"
    elif [ "$t" -ge "$GPU_MAX" ]; then
      why="GPU ${t}C >= ${GPU_MAX}C"
    fi
    if [ -n "$why" ]; then
      if [ "$mode" != auto ]; then
        logger -t p4-fan "$why; iDRAC auto"
        if auto; then mode=auto; last=""; fi
      fi
    else
      if [ "$mode" != manual ] && manual; then mode=manual; last=""; down_since=""; fi
      if [ "$mode" = manual ]; then
        if is_quiet; then steps=$QUIET_CURVE; which=quiet; else steps=$DAY_CURVE; which=day; fi
        pct=$(fan_curve "$steps" "$t")
        target=$pct
        if [ -n "$last" ] && [ "$pct" -lt "$last" ]; then
          # Step down only when the GPU is HYSTERESIS degrees below the step
          # and the lower speed has been wanted for DROP_DELAY seconds.
          target=$(fan_curve "$steps" $((t + HYSTERESIS)))
          if [ "$target" -ge "$last" ]; then
            target=$last; down_since=""
          else
            [ -n "$down_since" ] || down_since=$(date +%s)
            if [ $(( $(date +%s) - down_since )) -lt "$DROP_DELAY" ]; then target=$last; fi
          fi
        else
          down_since=""
        fi
        if [ "$target" != "$last" ] && setpct "$target"; then
          last=$target; down_since=""; changed=1
          logger -t p4-fan "GPU ${t}C (${which}) -> fans ${target}%"
        fi
      fi
    fi
  fi
  read_fans
  if [ -n "$changed" ] && [ -n "$fan_zero_names" ]; then
    logger -t p4-fan "warning: fans still at 0 RPM after setting ${last}%: ${fan_zero_names}"
  fi
  status_write "$t" "$s"
  sleep "$INTERVAL"
done
