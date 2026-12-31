#!/bin/bash
# GPU-temperature-driven fan control for a Dell R620 (Proxmox host) with a
# passively cooled Tesla P4 passed through to a VM. Settings: /etc/default/p4-fan
#   - CONTROL=target (default): holds the GPU at DAY_TARGET or, at night, the
#     warmer and quieter QUIET_TARGET. The fans speed up while the card is above
#     the target and slow down gradually while it is below, between FAN_MIN and
#     FAN_MAX percent. The hottest system sensor (CPUs, exhaust) is held at
#     SYSTEM_TARGET the same way, and the higher of the two speeds is used.
#   - CONTROL=curve: fixed steps from DAY_CURVE and QUIET_CURVE. Fans step up at
#     once and step down only after HYSTERESIS degrees below the step and
#     DROP_DELAY seconds of wanting the lower speed.
#   - Checks the numeric settings and the curves at start-up; a bad value logs
#     one error and exits before the fans are touched. Exit status 78 tells
#     p4-fan.service not to restart it.
#   - After a fan change, reads the fan RPMs and logs a warning if a fan still
#     reads 0 RPM.
#   - With --once, prints the readings, the active curve and the fan percent
#     it would choose, and exits without touching the fans.
#   - Hands the fans back to iDRAC automatic (set iDRAC to Maximum performance
#     + Low Offset as the fallback) when it cannot read the GPU or the system
#     sensors 3 times in a row, when a CPU/exhaust sensor reaches SYSTEM_MAX,
#     when the GPU reaches GPU_MAX, when the fan commands fail 3 times in a row,
#     or when it stops. After a temperature limit it takes the fans again only
#     once both readings are RESUME_GAP degrees below their limits.
#   - Sends the fan speed again every REFRESH seconds, in case iDRAC took the
#     fans back by itself (an iDRAC reset, for example).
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

load_env() {   # read KEY=VALUE lines like systemd's EnvironmentFile: trim, unquote
  local file=$1 line key val
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line#"${line%%[![:space:]]*}"}; line=${line%"${line##*[![:space:]]}"}
    case $line in ''|'#'*|';'*) continue ;; esac
    key=${line%%=*}; val=${line#*=}
    [ "$key" != "$line" ] || continue
    val=${val#"${val%%[![:space:]]*}"}
    if [[ $val =~ ^\"(.*)\"$ || $val =~ ^\'(.*)\'$ ]]; then
      val=${BASH_REMATCH[1]}
    fi
    case $key in
      VMID|QUIET_FROM|QUIET_UNTIL|CONTROL|DAY_TARGET|QUIET_TARGET|FAN_MIN|FAN_MAX|DAY_CURVE|QUIET_CURVE|HYSTERESIS|DROP_DELAY|SYSTEM_MAX|GPU_MAX|SYSTEM_TARGET|INTERVAL|CMD_TIMEOUT)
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
CONTROL=${CONTROL:-target}      # target: hold a GPU temperature; curve: fixed steps
DAY_TARGET=${DAY_TARGET:-65}    # GPU temp (C) to hold by day
QUIET_TARGET=${QUIET_TARGET:-75}  # GPU temp (C) to hold in the quiet hours
SYSTEM_TARGET=${SYSTEM_TARGET:-60}  # hottest CPU/exhaust temp (C) to hold, day and night
FAN_MIN=${FAN_MIN:-15}          # lowest fan percent with CONTROL=target
FAN_MAX=${FAN_MAX:-60}          # highest fan percent with CONTROL=target
# Fan curves: TEMP:PERCENT steps, comma separated, highest temperature first.
# The first step the GPU temperature reaches sets the fans; below the last
# step, its percent is used. CONTROL=target only starts from the percent that the
# curve gives for the target.
DAY_CURVE=${DAY_CURVE:-"80:60,76:50,72:40,68:30,62:25,0:20"}
QUIET_CURVE=${QUIET_CURVE:-"82:40,78:35,74:30,68:25,62:20,0:15"}
HYSTERESIS=${HYSTERESIS:-2}      # degrees below a step before the fans step down
DROP_DELAY=${DROP_DELAY:-120}   # seconds at a lower step before the fans step down

# State of hold_target, set afresh when $last is empty.
declare -A base smooth   # per loop: gpu and system
fan=0 driver=gpu         # speed in hundredths of a percent, and the loop that chose it

# Fixed limits, not settings.
RESUME_GAP=5      # degrees below SYSTEM_MAX and GPU_MAX before taking the fans again
REFRESH=300       # seconds before an unchanged fan speed is sent again
CONTROL_HOLD=600  # seconds iDRAC keeps the fans after repeated fan command failures
BOOST=8           # degrees above the target that send the fans straight to FAN_MAX ...
BOOST_GAP=3       # ... or this many below GPU_MAX, if that is lower
KP=2              # fan percent per degree above the target (1 below it)
SYSTEM_SMOOTH=4   # passes over which the system temperature is averaged
MIN_CHANGE=2      # smallest fan percent change worth sending; double within 1 C of the target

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
  [ "${1:-0}" -ge 1 ] || { logger -t p4-fan "refusing to set fans to '$1'%"; return 1; }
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
  # Only a line that is just a number counts: nvidia-smi prints some errors to
  # stdout, and their PCI addresses must not be read as a temperature.
  # qm has its own 10 s guest-command limit; CMD_TIMEOUT kills a hung qm itself.
  t=$(timeout -k 5 "$CMD_TIMEOUT" qm guest exec "$VMID" --timeout 10 -- \
    nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader,nounits 2>/dev/null \
    | jq -r 'select((.exitcode // 0) == 0) | ."out-data" // empty' 2>/dev/null \
    | head -n1 | tr -d ' \t\r')
  if [[ $t =~ ^[0-9]{1,3}$ ]] && [ "$t" -le 120 ]; then echo $((10#$t)); fi
}

system_temp() {   # hottest IPMI temperature sensor (inlet, exhaust, CPUs)
  timeout -k 5 "$CMD_TIMEOUT" ipmitool sdr type temperature 2>/dev/null \
    | grep -oE '[0-9]+ degrees C' | grep -oE '^[0-9]+' | sort -n | tail -1
}

check_fans() {   # warn when a fan still reads 0 RPM after a speed change
  local zeros
  zeros=$(timeout -k 5 "$CMD_TIMEOUT" ipmitool sdr type fan 2>/dev/null \
    | awk -F'|' '{ r=$NF; gsub(/^[ \t]+|[ \t]+$/, "", r)
                   if (r ~ /^0+(\.0+)? *RPM$/) { n=$1; gsub(/^[ \t]+|[ \t]+$/, "", n); print n } }')
  zeros=${zeros//$'\n'/, }
  if [ -n "$zeros" ]; then
    logger -t p4-fan "warning: fans still at 0 RPM after setting ${last}%: ${zeros}"
  fi
}

is_quiet() {
  local h=$((10#$(date +%H)))
  if [ "$QUIET_FROM" -gt "$QUIET_UNTIL" ]; then
    [ "$h" -ge "$QUIET_FROM" ] || [ "$h" -lt "$QUIET_UNTIL" ]
  else
    [ "$h" -ge "$QUIET_FROM" ] && [ "$h" -lt "$QUIET_UNTIL" ]
  fi
}

pick_mode() {   # set the day or night curve, target and name
  if is_quiet; then
    steps=$QUIET_CURVE; goal=$QUIET_TARGET; which=quiet
  else
    steps=$DAY_CURVE; goal=$DAY_TARGET; which=day
  fi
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

# One PI controller, in hundredths of a degree and of a percent. Its speed is
# "base" plus KP percent per degree above its target, or minus 1 percent per
# degree below it. base moves by 0.5% per minute for each degree of error, until
# it is the speed that holds the target. Uses hold_target's lo, hi and dt.
control_loop() {   # gpu|system TEMP_C goal_C passes jump: sets $out
  local loop=$1 t=$(($2 * 100)) goal=$(($3 * 100)) n=$4 jump=$5 diff err gain
  # Average over about "n" passes to even out flicker and short spikes, but
  # follow a change of "jump" (hundredths of a degree) or more at once.
  diff=$((t - smooth[$loop]))
  if [ "${diff#-}" -lt "$jump" ]; then smooth[$loop]=$((((n - 1) * smooth[$loop] + t) / n)); else smooth[$loop]=$t; fi
  err=$((smooth[$loop] - goal))
  gain=$KP; if [ "$err" -lt 0 ]; then gain=1; fi
  out=$((base[$loop] + gain * err))
  # Leave base alone within 1 C of the target, and when the fans are already at
  # the limit it would push them past.
  if [ "$err" -ge 100 ] && [ "$driver" != "$loop" ] && [ "$out" -lt "$fan" ]; then
    base[$loop]=$((fan - gain * err))   # too warm at the other loop's speed: start from there
  elif [ "$err" -ge 100 ] && [ "$out" -lt "$hi" ]; then
    base[$loop]=$((base[$loop] + err * dt / 120))
  elif [ "$err" -le -100 ] && [ "$out" -gt "$lo" ] && [ "$driver" = "$loop" ]; then
    base[$loop]=$((base[$loop] + err * dt / 120))
  fi
  if [ "${base[$loop]}" -lt "$lo" ]; then base[$loop]=$lo; elif [ "${base[$loop]}" -gt "$hi" ]; then base[$loop]=$hi; fi
  out=$((base[$loop] + gain * err))
}

# Work out a speed for the GPU and one for the hottest system sensor, and use
# the higher one. The GPU starts from the curve's percent for its target, so the
# fans rise before the card gets there. Sets $target and $driver.
hold_target() {   # GPU_C SYSTEM_C gpu_goal_C seconds_since_last_pass curve
  local t=$1 s=$2 goal=$3 dt=$4 lo=$((FAN_MIN * 100)) hi=$((FAN_MAX * 100))
  local out gpu_out floor diff min
  if [ "$dt" -lt 0 ]; then dt=0; elif [ "$dt" -gt 300 ]; then dt=300; fi
  if [ -z "$last" ]; then
    base=([gpu]=$(($(fan_curve "$5" "$goal") * 100)) [system]=$lo)
    smooth=([gpu]=$((t * 100)) [system]=$((s * 100)))
    fan=$lo; dt=0; driver=gpu
  fi
  control_loop gpu "$t" "$goal" 2 200; gpu_out=$out
  if [ "$t" -ge $((goal + BOOST)) ] || [ "$t" -ge $((GPU_MAX - BOOST_GAP)) ]; then gpu_out=$hi; fi
  control_loop system "$s" "$SYSTEM_TARGET" "$SYSTEM_SMOOTH" 100000   # CPUs spike: never jump
  if [ "${smooth[system]}" -ge $(((SYSTEM_MAX - BOOST_GAP) * 100)) ]; then out=$hi; fi
  if [ "$out" -gt "$gpu_out" ] && [ "$out" -gt "$lo" ]; then
    driver=system; diff=$((s - SYSTEM_TARGET))
  else
    driver=gpu; diff=$((t - goal)); out=$gpu_out
  fi
  floor=$((fan - dt * 20 / 3))   # slow down by 4% per minute at most
  if [ "$out" -lt "$floor" ]; then out=$floor; fi
  if [ "$out" -lt "$lo" ]; then out=$lo; elif [ "$out" -gt "$hi" ]; then out=$hi; fi
  fan=$out
  target=$(((fan + 50) / 100))
  if [ -n "$last" ]; then
    min=$MIN_CHANGE
    if [ "${diff#-}" -le 1 ]; then min=$((2 * MIN_CHANGE)); fi
    diff=$((target - last))
    if [ "${diff#-}" -lt "$min" ] && [ "$target" != "$FAN_MIN" ] && [ "$target" != "$FAN_MAX" ]; then
      target=$last
    fi
  fi
}

bad_setting() {   # name value wanted: report one error and exit
  local msg="bad $1 '$2' in /etc/default/p4-fan; want $3"
  if [ -n "$once" ]; then echo "p4-fan: $msg" >&2; exit 1; fi
  logger -t p4-fan "$msg"
  exit 78   # RestartPreventExitStatus in p4-fan.service
}

# Both checks store the value back without leading zeros: bash arithmetic and
# printf read 010 as octal 8, and 08 as an error that became 0% fans.
check_number() {   # name value min max
  local name=$1 v=$2 lo=$3 hi=$4
  if [[ $v =~ ^[0-9]{1,9}$ ]] && [ "$v" -ge "$lo" ] && [ "$v" -le "$hi" ]; then
    printf -v "$name" '%d' "$((10#$v))"
  else
    bad_setting "$name" "$v" "a number from $lo to $hi"
  fi
}

check_curve() {   # name value: TEMP must fall and PCT must not rise at each step
  local name=$1 v=$2 pair temp pct prev_temp=1000 prev_pct=100 out=""
  local want="TEMP:PCT steps, highest TEMP first, PCT 1-100 and never higher at a lower TEMP, like 80:60,68:30,0:20"
  for pair in ${v//,/ }; do
    [[ $pair =~ ^([0-9]{1,3}):([0-9]{1,3})$ ]] || bad_setting "$name" "$v" "$want"
    temp=$((10#${BASH_REMATCH[1]})); pct=$((10#${BASH_REMATCH[2]}))
    if [ "$temp" -ge "$prev_temp" ] || [ "$pct" -gt "$prev_pct" ] || [ "$pct" -lt 1 ]; then
      bad_setting "$name" "$v" "$want"
    fi
    out+="${out:+,}$temp:$pct"
    prev_temp=$temp; prev_pct=$pct
  done
  [ -n "$out" ] || bad_setting "$name" "$v" "$want"
  printf -v "$name" '%s' "$out"
}

# A typo stops here before the fans are touched, so iDRAC stays in control.
check_number VMID        "$VMID"        100 999999999
check_number QUIET_FROM  "$QUIET_FROM"  0   23
check_number QUIET_UNTIL "$QUIET_UNTIL" 0   23
check_number INTERVAL    "$INTERVAL"    1   3600
check_number CMD_TIMEOUT "$CMD_TIMEOUT" 1   3600
check_number HYSTERESIS  "$HYSTERESIS"  0   20
check_number DROP_DELAY  "$DROP_DELAY"  0   3600
check_number SYSTEM_MAX  "$SYSTEM_MAX"  30  120
check_number GPU_MAX     "$GPU_MAX"     30  120
check_curve  DAY_CURVE   "$DAY_CURVE"
check_curve  QUIET_CURVE "$QUIET_CURVE"
case $CONTROL in
  curve) ;;
  target)
    check_number FAN_MAX "$FAN_MAX" 1 100
    check_number FAN_MIN "$FAN_MIN" 1 "$FAN_MAX"
    # Stay below the temperature at which the fans are taken back from iDRAC.
    for name in DAY_TARGET QUIET_TARGET; do
      check_number "$name" "${!name}" 25 120
      if [ "${!name}" -ge $((GPU_MAX - RESUME_GAP)) ]; then
        bad_setting "$name" "${!name}" "less than $((GPU_MAX - RESUME_GAP)), which is GPU_MAX - $RESUME_GAP"
      fi
    done
    check_number SYSTEM_TARGET "$SYSTEM_TARGET" 25 120
    if [ "$SYSTEM_TARGET" -ge $((SYSTEM_MAX - RESUME_GAP)) ]; then
      bad_setting SYSTEM_TARGET "$SYSTEM_TARGET" "less than $((SYSTEM_MAX - RESUME_GAP)), which is SYSTEM_MAX - $RESUME_GAP"
    fi ;;
  *) bad_setting CONTROL "$CONTROL" "target or curve" ;;
esac

# The watchdog is pinged once per pass. A pass takes at most INTERVAL plus
# five calls that hang until they are killed (GPU temp, sensors, manual mode,
# fan percent, then fan RPMs or iDRAC auto). Shorten INTERVAL if that could
# outlast the systemd watchdog.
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
    pick_mode
    if [ "$CONTROL" = target ]; then
      last=""; hold_target "$t" "$s" "$goal" 0 "$steps"
      echo "GPU $g, system $y, ${which} target ${goal}C, system target ${SYSTEM_TARGET}C, fans start at ${target}%"
    else
      echo "GPU $g, system $y, ${which} curve, fans $(fan_curve "$steps" "$t")%"
    fi
  fi
  exit 0
fi

hand_back() {   # kind reason: return the fans to iDRAC, retried on every pass
  # Log when the fans change hands, on each retry, and when the kind of reason
  # changes; not on every pass while iDRAC already has the fans.
  if [ "$mode" != auto ] || [ "$1" != "$kind" ]; then
    logger -t p4-fan "$2; iDRAC auto"
  fi
  kind=$1; last=""; down_since=""
  if [ "$mode" != auto ] && auto; then mode=auto; fi
}

trap 'exit 0' INT TERM
trap 'auto' EXIT
mode=auto        # auto: iDRAC has the fans; manual: this script has, or may have
kind=""          # why iDRAC has the fans (see hand_back)
last=""          # fan percent last set
sent=0           # when it was last sent
down_since=""    # when a lower speed was first wanted
prev=0           # when hold_target last ran
fails=0          # failed reads in a row
control_fails=0  # failed fan commands in a row
hold_until=0     # iDRAC keeps the fans until then after failed fan commands
hot=""           # set at a temperature limit, until RESUME_GAP below it
logger -t p4-fan "started (VM $VMID, quiet ${QUIET_FROM}:00-${QUIET_UNTIL}:00, control $CONTROL)"
while true; do
  heartbeat
  t=$(gpu_temp); s=$(system_temp); now=$(date +%s)
  if [ -z "$t" ] || [ -z "$s" ]; then
    fails=$((fails + 1))
    if [ "$fails" -ge 3 ]; then
      if [ -z "$t" ]; then
        hand_back gpu-read "cannot read GPU temp from VM $VMID"
      else
        hand_back system-read "cannot read system temperature sensors"
      fi
    fi
  else
    fails=0
    if [ "$s" -le $((SYSTEM_MAX - RESUME_GAP)) ] && [ "$t" -le $((GPU_MAX - RESUME_GAP)) ]; then
      hot=""
    fi
    if [ "$s" -ge "$SYSTEM_MAX" ]; then
      hot=1; hand_back system-hot "system sensor ${s}C >= ${SYSTEM_MAX}C"
    elif [ "$t" -ge "$GPU_MAX" ]; then
      hot=1; hand_back gpu-hot "GPU ${t}C >= ${GPU_MAX}C"
    elif [ -n "$hot" ]; then
      hand_back "$kind" "GPU ${t}C, system ${s}C, still within ${RESUME_GAP}C of a limit"
    elif [ "$now" -lt "$hold_until" ]; then
      hand_back control "fan commands failed"
    else
      pick_mode
      if [ "$CONTROL" = target ]; then
        hold_target "$t" "$s" "$goal" $((now - prev)) "$steps"
        prev=$now; note="GPU ${t}C (${which}, target ${goal}C)"
        if [ "$driver" = system ]; then note="system ${s}C (target ${SYSTEM_TARGET}C), GPU ${t}C (${which})"; fi
      else
        note="GPU ${t}C (${which})"
        target=$(fan_curve "$steps" "$t")
        if [ -n "$last" ] && [ "$target" -lt "$last" ]; then
          # Step down only when the GPU is HYSTERESIS degrees below the step
          # and the lower speed has been wanted for DROP_DELAY seconds.
          target=$(fan_curve "$steps" $((t + HYSTERESIS)))
          if [ "$target" -ge "$last" ]; then
            target=$last; down_since=""
          else
            [ -n "$down_since" ] || down_since=$now
            if [ $((now - down_since)) -lt "$DROP_DELAY" ]; then target=$last; fi
          fi
        else
          down_since=""
        fi
      fi
      if [ "$target" != "$last" ] || [ $((now - sent)) -ge "$REFRESH" ]; then
        # A failed command may still have reached the BMC, so from here on the
        # fans count as ours until iDRAC auto succeeds.
        mode=manual; kind=""
        if manual && setpct "$target"; then
          control_fails=0; sent=$now
          if [ "$target" != "$last" ]; then
            last=$target; down_since=""
            logger -t p4-fan "${note} -> fans ${target}%"
            check_fans
          fi
        else
          control_fails=$((control_fails + 1))
          if [ "$control_fails" -ge 3 ]; then
            control_fails=0; hold_until=$((now + CONTROL_HOLD))
            hand_back control "fan commands failed 3 times in a row, next try in ${CONTROL_HOLD}s"
          fi
        fi
      fi
    fi
  fi
  sleep "$INTERVAL"
done
