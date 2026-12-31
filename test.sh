#!/bin/bash
# Tests p4-fan.sh without the R620: fake qm, ipmitool, logger, sleep and
# systemd-notify commands run the real script through its cases. Run: ./test.sh
set -u
DIR=$(cd "$(dirname "$0")" && pwd)
BIN=$(mktemp -d) || exit 1
STATE=$(mktemp -d) || exit 1
trap 'rm -rf "$BIN" "$STATE"' EXIT
REAL_SLEEP=$(command -v sleep)
REAL_DATE=$(command -v date)
export STATE REAL_SLEEP REAL_DATE

cat > "$BIN/qm" <<'EOF'
#!/bin/bash
# fake qm: returns the GPU temp in $STATE/gpu, or fails or hangs on request
n=$(cat "$STATE/qm_calls" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$STATE/qm_calls"
h=$(cat "$STATE/hang_qm" 2>/dev/null || echo 0)
if [ "$h" -gt 0 ]; then
  echo $((h - 1)) > "$STATE/hang_qm"; touch "$STATE/hung_qm"
  exec "$REAL_SLEEP" 30
fi
from=$(cat "$STATE/gpu_fail_from" 2>/dev/null || echo 0)
cnt=$(cat "$STATE/gpu_fail_cnt" 2>/dev/null || echo 0)
if [ "$from" -gt 0 ] && [ "$n" -ge "$from" ] && [ "$n" -lt $((from + cnt)) ]; then exit 1; fi
t=$(cat "$STATE/gpu" 2>/dev/null)
from=$(cat "$STATE/gpu_after_from" 2>/dev/null || echo 0)
if [ "$from" -gt 0 ] && [ "$n" -ge "$from" ]; then t=$(cat "$STATE/gpu_after" 2>/dev/null); fi
[ -n "$t" ] || exit 1
printf '{"out-data": "%s\\n"}\n' "$t"
EOF

cat > "$BIN/ipmitool" <<'EOF'
#!/bin/bash
# fake ipmitool: logs calls, reads sensors from $STATE, fails or hangs on request
echo "$*" >> "$STATE/calls"
name=""
if [ "$1" = "sdr" ]; then
  if [ "$3" = "fan" ]; then name=fan; else name=sdr; fi
else
  case "$4 $5" in
    "0x01 0x01") name=auto ;;      # iDRAC automatic
    "0x01 0x00") name=manual ;;    # manual control
    "0x02 0xff") name=setpct ;;    # set fan percent
  esac
fi
if [ "$name" = "setpct" ]; then
  echo "$(cat "$STATE/clock" 2>/dev/null || echo 0) $*" >> "$STATE/setpct_log"
fi
# hang: sleep for 30 s so the script's timeout has to kill us
h=$(cat "$STATE/hang_$name" 2>/dev/null || echo 0)
if [ -n "$name" ] && [ "$h" -gt 0 ]; then
  echo $((h - 1)) > "$STATE/hang_$name"; touch "$STATE/hung_$name"
  exec "$REAL_SLEEP" 30
fi
if [ "$name" = "fan" ]; then
  cat "$STATE/fans" 2>/dev/null
  exit 0
fi
if [ "$name" = "sdr" ]; then
  n=$(cat "$STATE/sdr_calls" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$STATE/sdr_calls"
  from=$(cat "$STATE/sdr_fail_from" 2>/dev/null || echo 0)
  [ "$from" -gt 0 ] && [ "$n" -ge "$from" ] && exit 1
  from=$(cat "$STATE/sdr_hot_from" 2>/dev/null || echo 0)
  if [ "$from" -gt 0 ] && [ "$n" -ge "$from" ]; then cat "$STATE/sdr_hot"; else cat "$STATE/sdr" 2>/dev/null; fi
  exit 0
fi
if [ -n "$name" ] && [ -f "$STATE/fail_$name" ]; then
  n=$(cat "$STATE/fail_$name")
  if [ "$n" -gt 0 ]; then echo $((n - 1)) > "$STATE/fail_$name"; exit 1; fi
fi
exit 0
EOF

cat > "$BIN/logger" <<'EOF'
#!/bin/bash
shift 2; echo "$*" >> "$STATE/journal"
EOF

cat > "$BIN/sleep" <<'EOF'
#!/bin/bash
# fake sleep: advance the fake clock, record the interval, count loop passes
# and stop after stop_after
echo "$*" >> "$STATE/sleep_arg"
echo $(( $(cat "$STATE/clock" 2>/dev/null || echo 1000) + $* )) > "$STATE/clock"
cp "$STATUS_FILE" "$STATE/status_during" 2>/dev/null
n=$(cat "$STATE/sleeps" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$STATE/sleeps"
if [ "$n" -ge "$(cat "$STATE/stop_after" 2>/dev/null || echo 1)" ]; then kill -TERM "$PPID"; fi
EOF

cat > "$BIN/systemd-notify" <<'EOF'
#!/bin/bash
# fake systemd-notify: record each watchdog ping
echo "$*" >> "$STATE/notify"
EOF

cat > "$BIN/date" <<'EOF'
#!/bin/bash
# fake date: +%s reads the fake clock, +%H is always 12; else use real date
case "$1" in
  +%s) cat "$STATE/clock" 2>/dev/null || echo 1000 ;;
  +%H) echo 12 ;;
  *) exec "$REAL_DATE" "$@" ;;
esac
EOF

if ! command -v jq >/dev/null; then
  cat > "$BIN/jq" <<'EOF'
#!/bin/bash
sed -n 's/.*"out-data": "\([0-9]*\)\\n".*/\1/p'
EOF
fi
chmod +x "$BIN"/*

FAILED=0

reset() {   # fresh state: cool GPU, cool sensors, 3 loop passes, clock 1000
  rm -f "$STATE"/*
  echo 1000 > "$STATE/clock"
  printf '45' > "$STATE/gpu"
  printf 'CPU Temp | 01h | ok | 45 degrees C\nExhaust Temp | 02h | ok | 38 degrees C\n' > "$STATE/sdr"
  printf 'Fan1A RPM | 30h | ok | 12.1 | 4800 RPM\nFan1B RPM | 31h | ok | 12.1 | 4800 RPM\n' > "$STATE/fans"
  echo 3 > "$STATE/stop_after"
}

hot() { printf 'CPU Temp | 01h | ok | 80 degrees C\n' > "$STATE/sdr_hot"; }

run() {   # run p4-fan.sh: quiet_from quiet_until [cmd_timeout] [watchdog_usec] [interval]
  local status=${STATUS_FILE:-$STATE/status}
  PATH="$BIN:$PATH" VMID="${VMID:-100}" \
    QUIET_FROM="$1" QUIET_UNTIL="$2" \
    CMD_TIMEOUT="${3:-15}" WATCHDOG_USEC="${4:-}" INTERVAL="${5:-30}" \
    HYSTERESIS="${HYSTERESIS:-}" DROP_DELAY="${DROP_DELAY:-}" \
    SYSTEM_MAX="${SYSTEM_MAX:-}" GPU_MAX="${GPU_MAX:-}" \
    DAY_CURVE="${DAY_CURVE:-}" QUIET_CURVE="${QUIET_CURVE:-}" \
    STATUS_FILE="$status" \
    timeout 10 bash "$DIR/p4-fan.sh" >/dev/null 2>&1
}

run_once() {   # run p4-fan.sh --once with settings from the environment
  local status=${STATUS_FILE:-$STATE/status}
  PATH="$BIN:$PATH" VMID="${VMID:-100}" \
    QUIET_FROM="${QUIET_FROM:-20}" QUIET_UNTIL="${QUIET_UNTIL:-7}" \
    CMD_TIMEOUT=15 WATCHDOG_USEC="" INTERVAL=30 \
    HYSTERESIS="${HYSTERESIS:-}" DROP_DELAY="${DROP_DELAY:-}" \
    SYSTEM_MAX="${SYSTEM_MAX:-}" GPU_MAX="${GPU_MAX:-}" \
    DAY_CURVE="${DAY_CURVE:-}" QUIET_CURVE="${QUIET_CURVE:-}" \
    STATUS_FILE="$status" SETTINGS_FILE="${SETTINGS_FILE:-$STATE/settings}" \
    timeout 10 bash "$DIR/p4-fan.sh" --once > "$STATE/out" 2> "$STATE/err"
  echo $? > "$STATE/rc"
}

check() {   # check "name" command...
  local name=$1; shift
  if "$@" >/dev/null 2>&1; then
    echo "ok   $name"
  else
    echo "FAIL $name"
    echo "--- journal ---"; cat "$STATE/journal"
    echo "--- ipmitool calls ---"; cat "$STATE/calls"
    FAILED=$((FAILED + 1))
  fi
}

# 1. Normal control: cool GPU on the day curve -> manual, 20%, set once.
reset
run 0 0
check "normal: manual mode on"      grep -qx 'raw 0x30 0x30 0x01 0x00' "$STATE/calls"
check "normal: fans set to 20%"     grep -qx 'raw 0x30 0x30 0x02 0xff 0x14' "$STATE/calls"
check "normal: fans set only once"  [ "$(grep -c '0x02 0xff' "$STATE/calls")" -eq 1 ]
check "normal: journal line"        grep -qx 'GPU 45C (day) -> fans 20%' "$STATE/journal"
check "normal: iDRAC auto on exit"  grep -qx 'raw 0x30 0x30 0x01 0x01' "$STATE/calls"

# 2. A failed fan percent command is logged and sent again next pass.
reset; echo 1 > "$STATE/fail_setpct"
run 0 0
check "failed setpct: logged"       grep -qx 'cannot set fans to 20%' "$STATE/journal"
check "failed setpct: retried"      [ "$(grep -c '0x02 0xff' "$STATE/calls")" -eq 2 ]
check "failed setpct: then works"   grep -qx 'GPU 45C (day) -> fans 20%' "$STATE/journal"

# 3. A failed manual-mode command is logged and tried again.
reset; echo 1 > "$STATE/fail_manual"
run 0 0
check "failed manual: logged"       grep -qx 'cannot switch to manual fan control' "$STATE/journal"
check "failed manual: retried"      grep -qx 'GPU 45C (day) -> fans 20%' "$STATE/journal"

# 4. A failed iDRAC auto command is logged and tried again while a sensor is hot.
reset; hot; echo 1 > "$STATE/fail_auto"; echo 2 > "$STATE/sdr_hot_from"; echo 4 > "$STATE/stop_after"
run 0 0
check "failed auto: logged"         grep -qx 'ipmitool failed to return fans to iDRAC auto: no output' "$STATE/journal"
check "failed auto: retried"        [ "$(grep -c '0x01 0x01' "$STATE/calls")" -eq 3 ]

# 5. GPU read failures: iDRAC auto after 3 in a row, then control again.
reset; echo 2 > "$STATE/gpu_fail_from"; echo 3 > "$STATE/gpu_fail_cnt"; echo 6 > "$STATE/stop_after"
run 0 0
check "gpu read fails: fallback logged"  grep -qx 'cannot read GPU temp from VM 100; iDRAC auto' "$STATE/journal"
check "gpu read fails: auto twice"       [ "$(grep -c '0x01 0x01' "$STATE/calls")" -eq 2 ]
check "gpu read fails: fans set again"   [ "$(grep -c '0x02 0xff' "$STATE/calls")" -eq 2 ]

# 6. System sensor read failures count the same way.
reset; echo 2 > "$STATE/sdr_fail_from"; echo 6 > "$STATE/stop_after"
run 0 0
check "sensor read fails: fallback logged"  grep -qx 'cannot read system temperature sensors; iDRAC auto' "$STATE/journal"
check "sensor read fails: auto twice"       [ "$(grep -c '0x01 0x01' "$STATE/calls")" -eq 2 ]

# 7. A hot system sensor hands the fans back to iDRAC.
reset; hot; echo 2 > "$STATE/sdr_hot_from"; echo 4 > "$STATE/stop_after"
run 0 0
check "hot sensor: fallback logged"  grep -qx 'system sensor 80C >= 75C; iDRAC auto' "$STATE/journal"
check "hot sensor: auto twice"       [ "$(grep -c '0x01 0x01' "$STATE/calls")" -eq 2 ]
check "hot sensor: not set again"    [ "$(grep -c '0x02 0xff' "$STATE/calls")" -eq 1 ]

# 8. Night curve: 70 C gives 25% (the day curve gives 30%). Fake hour is 12.
reset; printf '70' > "$STATE/gpu"
run 0 23
check "night curve: 70C -> 25%"      grep -qx 'raw 0x30 0x30 0x02 0xff 0x19' "$STATE/calls"
check "night curve: journal line"    grep -qx 'GPU 70C (quiet) -> fans 25%' "$STATE/journal"

# 9. A hung qm call is killed by the timeout and counts as a failed GPU read.
reset; echo 1 > "$STATE/hang_qm"
run 0 0 1
check "hung qm: hang happened"       [ -f "$STATE/hung_qm" ]
check "hung qm: loop kept going"     grep -qx 'GPU 45C (day) -> fans 20%' "$STATE/journal"
check "hung qm: fans set once"       [ "$(grep -c '0x02 0xff' "$STATE/calls")" -eq 1 ]

# 10. A hung ipmitool sensor read is killed and the loop keeps going.
reset; echo 1 > "$STATE/hang_sdr"
run 0 0 1
check "hung sdr: hang happened"      [ -f "$STATE/hung_sdr" ]
check "hung sdr: loop kept going"    grep -qx 'GPU 45C (day) -> fans 20%' "$STATE/journal"
check "hung sdr: all 3 reads tried"  [ "$(grep -c '^sdr type temperature' "$STATE/calls")" -eq 3 ]

# 11. A hung fan percent command is killed, logged and retried next pass.
reset; echo 1 > "$STATE/hang_setpct"
run 0 0 1
check "hung setpct: hang happened"   [ -f "$STATE/hung_setpct" ]
check "hung setpct: failure logged"  grep -qx 'cannot set fans to 20%' "$STATE/journal"
check "hung setpct: retried and set" grep -qx 'GPU 45C (day) -> fans 20%' "$STATE/journal"

# 12. The watchdog heartbeat is sent on every pass inside systemd.
reset
run 0 0 15 180000000
check "watchdog: heartbeat every pass" [ "$(grep -c '^WATCHDOG=1$' "$STATE/notify")" -eq 3 ]
check "watchdog: default interval fits" [ "$(grep -c 'too long' "$STATE/journal")" -eq 0 ]

# 13. No heartbeat is sent when systemd did not ask for one.
reset
run 0 0
check "watchdog: quiet outside systemd" [ ! -e "$STATE/notify" ]

# 14. A large INTERVAL is shortened to fit the systemd watchdog.
# 180 s watchdog, 15 s timeout: 180 - 5 * (15 + 5) - 5 = 75 s.
reset
run 0 0 15 180000000 200
check "interval clamp: logged"       grep -qx 'INTERVAL 200s is too long for the 180s watchdog; using 75s' "$STATE/journal"
check "interval clamp: shorter sleep" [ "$(sort -u "$STATE/sleep_arg")" = "75" ]
check "interval clamp: heartbeats"    [ "$(grep -c '^WATCHDOG=1$' "$STATE/notify")" -eq 3 ]

# 15. A watchdog that is too short for CMD_TIMEOUT is reported by log.
reset
run 0 0 60 180000000
check "short watchdog: logged"       grep -qx 'watchdog 180s is too short for CMD_TIMEOUT 60s; raise WatchdogSec in p4-fan.service' "$STATE/journal"

# 16. A very hot GPU hands the fans back to iDRAC auto.
reset; printf '85' > "$STATE/gpu_after"; echo 2 > "$STATE/gpu_after_from"; echo 4 > "$STATE/stop_after"
run 0 0
check "gpu limit: fallback logged"   grep -qx 'GPU 85C >= 84C; iDRAC auto' "$STATE/journal"
check "gpu limit: auto twice"        [ "$(grep -c '0x01 0x01' "$STATE/calls")" -eq 2 ]
check "gpu limit: not set again"     [ "$(grep -c '0x02 0xff' "$STATE/calls")" -eq 1 ]

# 17. A GPU just below GPU_MAX still uses the curve (day: 83 C -> 60%).
reset; printf '83' > "$STATE/gpu"
run 0 0
check "gpu below limit: fans 60%"    grep -qx 'raw 0x30 0x30 0x02 0xff 0x3c' "$STATE/calls"
check "gpu below limit: no fallback" [ "$(grep -c '0x01 0x01' "$STATE/calls")" -eq 1 ]

# 18. Curves come from the settings: a custom day curve is used.
reset; printf '65' > "$STATE/gpu"
DAY_CURVE='90:70,60:35,0:22' run 0 0
check "custom day curve: 65C -> 35%"      grep -qx 'raw 0x30 0x30 0x02 0xff 0x23' "$STATE/calls"
check "custom day curve: journal line"    grep -qx 'GPU 65C (day) -> fans 35%' "$STATE/journal"

# 19. A custom quiet curve with no matching step uses the last step's percent.
reset; printf '70' > "$STATE/gpu"
QUIET_CURVE='90:50,80:30' run 0 23
check "custom quiet curve: last step"     grep -qx 'raw 0x30 0x30 0x02 0xff 0x1e' "$STATE/calls"
check "custom quiet curve: journal line"  grep -qx 'GPU 70C (quiet) -> fans 30%' "$STATE/journal"

# 20. A malformed curve is logged and the fans are not touched.
reset
DAY_CURVE='80:60,0:120' run 0 0
check "bad curve: logged"          grep -qx 'bad DAY_CURVE or QUIET_CURVE in /etc/default/p4-fan; want TEMP:PCT steps like 80:60,68:30,0:20' "$STATE/journal"
check "bad curve: no fan calls"    [ ! -s "$STATE/calls" ]

# 21. Stepping down waits for DROP_DELAY (120 s) after hysteresis allows it.
# Pass 1: 70 C -> 30% at clock 1000. From pass 2: 58 C wants 20%. The drop
# happens at pass 6 (clock 1150), 120 s after the lower speed was first wanted.
reset; printf '70' > "$STATE/gpu"; printf '58' > "$STATE/gpu_after"; echo 2 > "$STATE/gpu_after_from"; echo 8 > "$STATE/stop_after"
run 0 0
check "drop delay: 30% set first"     grep -qx '1000 raw 0x30 0x30 0x02 0xff 0x1e' "$STATE/setpct_log"
check "drop delay: 20% set at +120s"  grep -qx '1150 raw 0x30 0x30 0x02 0xff 0x14' "$STATE/setpct_log"
check "drop delay: only two changes"  [ "$(wc -l < "$STATE/setpct_log")" -eq 2 ]
check "drop delay: journal line"      grep -qx 'GPU 58C (day) -> fans 20%' "$STATE/journal"

# 22. Stepping up happens at once, with no delay.
reset; printf '45' > "$STATE/gpu"; printf '72' > "$STATE/gpu_after"; echo 2 > "$STATE/gpu_after_from"; echo 4 > "$STATE/stop_after"
run 0 0
check "step up: 20% at clock 1000"    grep -qx '1000 raw 0x30 0x30 0x02 0xff 0x14' "$STATE/setpct_log"
check "step up: 40% at clock 1030"    grep -qx '1030 raw 0x30 0x30 0x02 0xff 0x28' "$STATE/setpct_log"
check "step up: only two changes"     [ "$(wc -l < "$STATE/setpct_log")" -eq 2 ]

# 23. Hysteresis holds the current speed near a step: at 66 C (2 C below the
# 68 C step) the fans stay at 30% instead of dropping to 25%.
reset; printf '70' > "$STATE/gpu"; printf '66' > "$STATE/gpu_after"; echo 2 > "$STATE/gpu_after_from"; echo 8 > "$STATE/stop_after"
run 0 0
check "hysteresis: 30% kept"          grep -qx '1000 raw 0x30 0x30 0x02 0xff 0x1e' "$STATE/setpct_log"
check "hysteresis: only one change"   [ "$(wc -l < "$STATE/setpct_log")" -eq 1 ]
check "hysteresis: no 25% call"       [ "$(grep -c '0x19' "$STATE/calls")" -eq 0 ]

# 24. Bad numeric settings: one clear error, no ipmitool calls, no loop.
reset; VMID='"100"' run 0 0
check "bad VMID: one error"        [ "$(wc -l < "$STATE/journal")" -eq 1 ]
check "bad VMID: logged"           grep -qx "bad VMID '\"100\"' in /etc/default/p4-fan; want a number from 100 to 999999999" "$STATE/journal"
check "bad VMID: no fan calls"     [ ! -s "$STATE/calls" ]

reset; run '8x' 0
check "bad QUIET_FROM: logged"     grep -qx "bad QUIET_FROM '8x' in /etc/default/p4-fan; want a number from 0 to 23" "$STATE/journal"
check "bad QUIET_FROM: no calls"   [ ! -s "$STATE/calls" ]

reset; run 0 25
check "bad QUIET_UNTIL: logged"    grep -qx "bad QUIET_UNTIL '25' in /etc/default/p4-fan; want a number from 0 to 23" "$STATE/journal"

reset; run 0 0 15 '' '5m'
check "bad INTERVAL: logged"       grep -qx "bad INTERVAL '5m' in /etc/default/p4-fan; want a number from 1 to 3600" "$STATE/journal"

reset; run 0 0 '1x'
check "bad CMD_TIMEOUT: logged"    grep -qx "bad CMD_TIMEOUT '1x' in /etc/default/p4-fan; want a number from 1 to 3600" "$STATE/journal"

reset; HYSTERESIS='2C' run 0 0
check "bad HYSTERESIS: logged"     grep -qx "bad HYSTERESIS '2C' in /etc/default/p4-fan; want a number from 0 to 20" "$STATE/journal"

reset; DROP_DELAY=-1 run 0 0
check "bad DROP_DELAY: logged"     grep -qx "bad DROP_DELAY '-1' in /etc/default/p4-fan; want a number from 0 to 3600" "$STATE/journal"

reset; SYSTEM_MAX='75C' run 0 0
check "bad SYSTEM_MAX: logged"     grep -qx "bad SYSTEM_MAX '75C' in /etc/default/p4-fan; want a number from 30 to 120" "$STATE/journal"

reset; GPU_MAX=12 run 0 0
check "bad GPU_MAX: logged"        grep -qx "bad GPU_MAX '12' in /etc/default/p4-fan; want a number from 30 to 120" "$STATE/journal"

# 25. The status file shows temps, fan percent and p4-fan in control.
reset
run 0 0
check "status: gpu temp"           grep -qx 'p4_fan_gpu_temp_c 45' "$STATE/status_during"
check "status: system temp"        grep -qx 'p4_fan_system_temp_c 45' "$STATE/status_during"
check "status: fan percent"        grep -qx 'p4_fan_speed_percent 20' "$STATE/status_during"
check "status: p4-fan in control"  grep -qx 'p4_fan_control 1' "$STATE/status_during"
check "status exit: iDRAC control" grep -qx 'p4_fan_control 0' "$STATE/status"
check "status exit: speed dropped" [ "$(grep -c '^p4_fan_speed_percent ' "$STATE/status")" -eq 0 ]

# 26. A fallback to iDRAC shows control 0 and no fan percent.
reset; hot; echo 2 > "$STATE/sdr_hot_from"; echo 4 > "$STATE/stop_after"
run 0 0
check "status fallback: iDRAC"     grep -qx 'p4_fan_control 0' "$STATE/status_during"
check "status fallback: no speed"  [ "$(grep -c '^p4_fan_speed_percent ' "$STATE/status_during")" -eq 0 ]
check "status fallback: hot sensor" grep -qx 'p4_fan_system_temp_c 80' "$STATE/status_during"

# 27. A failed GPU read leaves the GPU temperature out of the status file.
reset; echo 2 > "$STATE/gpu_fail_from"; echo 2 > "$STATE/gpu_fail_cnt"
run 0 0
check "status no gpu: gpu omitted"  [ "$(grep -c '^p4_fan_gpu_temp_c ' "$STATE/status_during")" -eq 0 ]
check "status no gpu: system temp"  grep -qx 'p4_fan_system_temp_c 45' "$STATE/status_during"
check "status no gpu: still control" grep -qx 'p4_fan_control 1' "$STATE/status_during"

# 28. An unwritable status file is logged once and the script keeps going.
reset
STATUS_FILE="$STATE/no/such/dir/status" run 0 0
check "status write fails: logged once" [ "$(grep -c '^cannot write status file ' "$STATE/journal")" -eq 1 ]
check "status write fails: fans set"    grep -qx 'GPU 45C (day) -> fans 20%' "$STATE/journal"

# 29. Fan RPMs are read on every pass, with no warning when all spin.
reset
run 0 0
check "fans: rpm read every pass"    [ "$(grep -c '^sdr type fan' "$STATE/calls")" -eq 3 ]
check "fans: no warning"             [ "$(grep -c '^warning: ' "$STATE/journal")" -eq 0 ]

# 30. A fan that still reads 0 RPM logs one warning with its name.
reset
printf 'Fan1A RPM | 30h | ok | 12.1 | 4800 RPM\nFan3A RPM | 32h | ok | 12.1 | 0 RPM\nFan4A RPM | 33h | ok | 12.1 | 0.00 RPM\nFan6 RPM | 36h | ns | 12.1 | No Reading\n' > "$STATE/fans"
run 0 0
check "fans: 0 RPM warning"         grep -qx 'warning: fans still at 0 RPM after setting 20%: Fan3A RPM, Fan4A RPM' "$STATE/journal"
check "fans: warning once"          [ "$(grep -c '^warning: fans still at 0 RPM' "$STATE/journal")" -eq 1 ]
check "fans: change still logged"   grep -qx 'GPU 45C (day) -> fans 20%' "$STATE/journal"

# 31. --once prints the day curve choice and sends no fan command.
reset; printf '70' > "$STATE/gpu"
run_once
check "once day: output"        grep -qx 'GPU 70C, system 45C, day curve, fans 30%' "$STATE/out"
check "once day: no raw calls"  [ "$(grep -c '^raw ' "$STATE/calls")" -eq 0 ]
check "once day: no fan read"   [ "$(grep -c '^sdr type fan' "$STATE/calls")" -eq 0 ]
check "once day: no status"     [ ! -e "$STATE/status" ]
check "once day: no journal"    [ ! -e "$STATE/journal" ]

# 32. --once shows the night curve during quiet hours (fake hour is 12).
reset; printf '70' > "$STATE/gpu"
QUIET_FROM=0 QUIET_UNTIL=23 run_once
check "once quiet: output"      grep -qx 'GPU 70C, system 45C, quiet curve, fans 25%' "$STATE/out"

# 33. --once shows the iDRAC fallbacks and missing readings.
reset; printf '85' > "$STATE/gpu"
run_once
check "once gpu limit"          grep -qx 'GPU 85C, system 45C, iDRAC auto (GPU 85C >= 84C)' "$STATE/out"
reset; hot; echo 1 > "$STATE/sdr_hot_from"
run_once
check "once hot sensor"         grep -qx 'GPU 45C, system 80C, iDRAC auto (system sensor 80C >= 75C)' "$STATE/out"
reset; rm -f "$STATE/gpu"
run_once
check "once no gpu"             grep -qx 'GPU unknown, system 45C, no fan percent (cannot read GPU temp)' "$STATE/out"
reset; : > "$STATE/sdr"
run_once
check "once no sensors"         grep -qx 'GPU 45C, system unknown, no fan percent (cannot read system sensors)' "$STATE/out"

# 34. --once reads the settings file like systemd does.
reset; printf '70' > "$STATE/gpu"
printf 'GPU_MAX=90\nDAY_CURVE=70:33,0:17\n' > "$STATE/settings"
run_once
check "once settings: file used" grep -qx 'GPU 70C, system 45C, day curve, fans 33%' "$STATE/out"

# 35. --once with a bad setting exits 1 and prints the error to stderr.
reset; GPU_MAX=12 run_once
check "once bad setting: rc 1"   grep -qx '1' "$STATE/rc"
check "once bad setting: err"    grep -qx "p4-fan: bad GPU_MAX '12' in /etc/default/p4-fan; want a number from 30 to 120" "$STATE/err"
check "once bad setting: no calls" [ ! -s "$STATE/calls" ]

# 36. The status file counts the fans that read 0 RPM.
reset
printf 'Fan1A RPM | 30h | ok | 12.1 | 4800 RPM\nFan3A RPM | 32h | ok | 12.1 | 0 RPM\nFan4A RPM | 33h | ok | 12.1 | 0.00 RPM\nFan6 RPM | 36h | ns | 12.1 | No Reading\n' > "$STATE/fans"
run 0 0
check "status fans: 2 zero in run"  grep -qx 'p4_fan_zero_rpm_fans 2' "$STATE/status_during"
check "status fans: 2 zero on exit" grep -qx 'p4_fan_zero_rpm_fans 2' "$STATE/status"

# 37. The status file shows 0 when every fan spins.
reset
run 0 0
check "status fans: none zero"      grep -qx 'p4_fan_zero_rpm_fans 0' "$STATE/status_during"

# 38. The status file leaves the fans out when no fan can be read.
reset; rm -f "$STATE/fans"
run 0 0
check "status fans: count omitted"  [ "$(grep -c '^p4_fan_zero_rpm_fans ' "$STATE/status_during")" -eq 0 ]
check "status fans: rpm omitted"    [ "$(grep -c '^p4_fan_rpm' "$STATE/status_during")" -eq 0 ]

# 39. The status file has one RPM series per fan, without the RPM suffix.
reset
run 0 0
check "status rpm: Fan1A"          grep -qx 'p4_fan_rpm{fan="Fan1A"} 4800' "$STATE/status_during"
check "status rpm: Fan1B"          grep -qx 'p4_fan_rpm{fan="Fan1B"} 4800' "$STATE/status_during"
check "status rpm: two series"     [ "$(grep -c '^p4_fan_rpm{' "$STATE/status_during")" -eq 2 ]

# 40. A dead fan reads 0 in its own series; a fan without a value is left out.
reset
printf 'Fan1A RPM | 30h | ok | 12.1 | 4800 RPM\nFan3A RPM | 32h | ok | 12.1 | 0 RPM\nFan4A RPM | 33h | ok | 12.1 | 0.00 RPM\nFan6 RPM | 36h | ns | 12.1 | No Reading\n' > "$STATE/fans"
run 0 0
check "status rpm: dead fan 0"     grep -qx 'p4_fan_rpm{fan="Fan3A"} 0' "$STATE/status_during"
check "status rpm: dead fan 0.00"  grep -qx 'p4_fan_rpm{fan="Fan4A"} 0' "$STATE/status"
check "status rpm: live fan kept"  grep -qx 'p4_fan_rpm{fan="Fan1A"} 4800' "$STATE/status_during"
check "status rpm: No Reading out" [ "$(grep -c 'fan="Fan6"' "$STATE/status_during")" -eq 0 ]

if [ "$FAILED" -eq 0 ]; then
  echo "All tests passed."
else
  echo "$FAILED test(s) failed." >&2
  exit 1
fi
