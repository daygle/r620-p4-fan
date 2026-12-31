#!/bin/bash
# Tests p4-fan.sh without the R620: fake qm, ipmitool, logger, sleep and
# systemd-notify commands run the real script through its cases. Run: ./test.sh
set -u
DIR=$(cd "$(dirname "$0")" && pwd)
BIN=$(mktemp -d) || exit 1
STATE=$(mktemp -d) || exit 1
SIMS=$(mktemp -d) || exit 1   # state of the simulations that run in the background
trap 'rm -rf "$BIN" "$STATE" "$SIMS"' EXIT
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
rc=$(cat "$STATE/guest_rc" 2>/dev/null || echo 0)
printf '{"exitcode": %s, "exited": 1, "out-data": "%s\\n"}\n' "$rc" "$t"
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
  if [ "$n" = "$(cat "$STATE/sdr_spike_at" 2>/dev/null)" ]; then from=$n; fi   # hot once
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
# and stop after stop_after. With $STATE/watts, also heat or cool a fake P4
# and, with $STATE/cpu_watts, a fake CPU.
echo "$*" >> "$STATE/sleep_arg"
echo $(( $(cat "$STATE/clock" 2>/dev/null || echo 1000) + $* )) > "$STATE/clock"
n=$(cat "$STATE/sleeps" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$STATE/sleeps"
if [ -f "$STATE/watts" ]; then
  pct=$((16#$(tail -n1 "$STATE/setpct_log" | sed 's/.*0x//')))
  heat() {   # name room_C C/W_at_15% C/W_at_60% J/C: one step of $STATE/<name>_temp
    # $STATE/<name>watts holds "watts passes" lines.
    awk -v n="$n" -v pct="$pct" -v dt="$dt" -v temp="$(cat "$STATE/$1temp")" \
      -v room="$2" -v r15="$3" -v r60="$4" -v cap="$5" '
      { end += $2; if (!w && n <= end) w = $1 }
      END { b = (r15 - r60) / (15^-0.8 - 60^-0.8); r = r60 - b * 60^-0.8 + b * pct^-0.8
            for (i = 0; i < dt; i++) temp += (w - (temp - room) / r) / cap
            print temp }' "$STATE/$1watts" > "$STATE/new"
    mv "$STATE/new" "$STATE/$1temp"
  }
  dt=$1
  heat "" 28 2.2 1.0 100   # the P4: 26 W at 15% fans gives about the 86 C in the README
  printf '%.0f' "$(cat "$STATE/temp")" > "$STATE/gpu"
  if [ -f "$STATE/cpu_watts" ]; then
    heat cpu_ 30 0.75 0.35 150
    printf 'CPU Temp | 01h | ok | 3.1 | %.0f degrees C\n' "$(cat "$STATE/cpu_temp")" > "$STATE/sdr"
  fi
  echo "$n $(cat "$STATE/gpu") $pct $(grep -oE '[0-9]+ degrees' "$STATE/sdr" | sort -n | tail -n1)" >> "$STATE/trace"
fi
if [ "$n" -ge "$(cat "$STATE/stop_after" 2>/dev/null || echo 1)" ]; then kill -TERM "$PPID"; fi
EOF

cat > "$BIN/systemd-notify" <<'EOF'
#!/bin/bash
# fake systemd-notify: record each watchdog ping
echo "$*" >> "$STATE/notify"
EOF

cat > "$BIN/date" <<'EOF'
#!/bin/bash
# fake date: +%s reads the fake clock, +%H is $STATE/hour or 12; else real date
case "$1" in
  +%s) cat "$STATE/clock" 2>/dev/null || echo 1000 ;;
  +%H) cat "$STATE/hour" 2>/dev/null || echo 12 ;;
  *) exec "$REAL_DATE" "$@" ;;
esac
EOF

if ! command -v jq >/dev/null; then
  cat > "$BIN/jq" <<'EOF'
#!/bin/bash
sed -n '/"exitcode": 0,/s/.*"out-data": "\(.*\)\\n".*/\1/p'
EOF
fi
chmod +x "$BIN"/*

FAILED=0

reset() {   # fresh state: cool GPU, cool sensors, 3 loop passes, clock 1000
  rm -f "${STATE:?}"/*
  echo 1000 > "$STATE/clock"
  printf '45' > "$STATE/gpu"
  printf 'CPU Temp | 01h | ok | 45 degrees C\nExhaust Temp | 02h | ok | 38 degrees C\n' > "$STATE/sdr"
  printf 'Fan1A RPM | 30h | ok | 12.1 | 4800 RPM\nFan1B RPM | 31h | ok | 12.1 | 4800 RPM\n' > "$STATE/fans"
  echo 3 > "$STATE/stop_after"
}

hot() { printf 'CPU Temp | 01h | ok | 80 degrees C\n' > "$STATE/sdr_hot"; }

run() {   # run p4-fan.sh: quiet_from quiet_until [cmd_timeout] [watchdog_usec] [interval]
  PATH="$BIN:$PATH" VMID="${VMID:-100}" \
    QUIET_FROM="$1" QUIET_UNTIL="$2" \
    CMD_TIMEOUT="${3:-15}" WATCHDOG_USEC="${4:-}" INTERVAL="${5:-30}" \
    HYSTERESIS="${HYSTERESIS:-}" DROP_DELAY="${DROP_DELAY:-}" \
    SYSTEM_MAX="${SYSTEM_MAX:-}" GPU_MAX="${GPU_MAX:-}" \
    DAY_CURVE="${DAY_CURVE:-}" QUIET_CURVE="${QUIET_CURVE:-}" CONTROL="${CONTROL-curve}" \
    timeout "${LIMIT:-10}" bash "$DIR/p4-fan.sh" >/dev/null 2>&1
  echo $? > "$STATE/rc"
}

run_once() {   # run p4-fan.sh --once with settings from the environment
  PATH="$BIN:$PATH" VMID="${VMID:-100}" \
    QUIET_FROM="${QUIET_FROM:-20}" QUIET_UNTIL="${QUIET_UNTIL:-7}" \
    CMD_TIMEOUT=15 WATCHDOG_USEC="" INTERVAL=30 \
    HYSTERESIS="${HYSTERESIS:-}" DROP_DELAY="${DROP_DELAY:-}" \
    SYSTEM_MAX="${SYSTEM_MAX:-}" GPU_MAX="${GPU_MAX:-}" \
    DAY_CURVE="${DAY_CURVE:-}" QUIET_CURVE="${QUIET_CURVE:-}" CONTROL="${CONTROL-curve}" \
    SETTINGS_FILE="${SETTINGS_FILE:-$STATE/settings}" \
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

# The simulations for test 42 take the longest, so they run beside the others.
# A card idles at 8 W for 20 passes, then draws 30 W for 100 passes (an hour).
# With a fourth argument the card stays idle and a CPU goes from 40 W to 65 W.
simulate() {   # name quiet_from quiet_until [cpu]
  STATE=$SIMS/$1; mkdir "$STATE"; reset
  echo 45 > "$STATE/temp"; printf '8 20\n30 100\n' > "$STATE/watts"; echo 120 > "$STATE/stop_after"
  if [ -n "${4:-}" ]; then
    echo '8 120' > "$STATE/watts"; echo 45 > "$STATE/cpu_temp"; printf '40 20\n65 100\n' > "$STATE/cpu_watts"
  fi
  CONTROL="" LIMIT=60 run "$2" "$3"
}
simulate night 0 23 &
simulate day 0 0 &
simulate cpu 0 23 cpu &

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
check "bad curve: logged"          grep -q "^bad DAY_CURVE '80:60,0:120' in /etc/default/p4-fan; want TEMP:PCT steps" "$STATE/journal"
check "bad curve: rc 78"           grep -qx 78 "$STATE/rc"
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

# 25. Fan RPMs are read after a fan change, with no warning when all spin.
reset
run 0 0
check "fans: rpm read after change"  grep -qx 'sdr type fan' "$STATE/calls"
check "fans: rpm read once"          [ "$(grep -c '^sdr type fan' "$STATE/calls")" -eq 1 ]
check "fans: no warning"             [ "$(grep -c '^warning: ' "$STATE/journal")" -eq 0 ]

# 26. A fan that still reads 0 RPM logs one warning with its name.
reset
printf 'Fan1A RPM | 30h | ok | 12.1 | 4800 RPM\nFan3A RPM | 32h | ok | 12.1 | 0 RPM\nFan4A RPM | 33h | ok | 12.1 | 0.00 RPM\nFan6 RPM | 36h | ns | 12.1 | No Reading\n' > "$STATE/fans"
run 0 0
check "fans: 0 RPM warning"         grep -qx 'warning: fans still at 0 RPM after setting 20%: Fan3A RPM, Fan4A RPM' "$STATE/journal"
check "fans: warning once"          [ "$(grep -c '^warning: fans still at 0 RPM' "$STATE/journal")" -eq 1 ]
check "fans: change still logged"   grep -qx 'GPU 45C (day) -> fans 20%' "$STATE/journal"

# 27. --once prints the day curve choice and sends no fan command.
reset; printf '70' > "$STATE/gpu"
run_once
check "once day: output"        grep -qx 'GPU 70C, system 45C, day curve, fans 30%' "$STATE/out"
check "once day: no raw calls"  [ "$(grep -c '^raw ' "$STATE/calls")" -eq 0 ]
check "once day: no fan read"   [ "$(grep -c '^sdr type fan' "$STATE/calls")" -eq 0 ]
check "once day: no journal"    [ ! -e "$STATE/journal" ]

# 28. --once shows the night curve during quiet hours (fake hour is 12).
reset; printf '70' > "$STATE/gpu"
QUIET_FROM=0 QUIET_UNTIL=23 run_once
check "once quiet: output"      grep -qx 'GPU 70C, system 45C, quiet curve, fans 25%' "$STATE/out"

# 29. --once shows the iDRAC fallbacks and missing readings.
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

# 30. --once reads the settings file like systemd does.
reset; printf '70' > "$STATE/gpu"
printf 'GPU_MAX=90\nDAY_CURVE=70:33,0:17\n' > "$STATE/settings"
run_once
check "once settings: file used" grep -qx 'GPU 70C, system 45C, day curve, fans 33%' "$STATE/out"

# 31. --once with a bad setting exits 1 and prints the error to stderr.
reset; GPU_MAX=12 run_once
check "once bad setting: rc 1"   grep -qx '1' "$STATE/rc"
check "once bad setting: err"    grep -qx "p4-fan: bad GPU_MAX '12' in /etc/default/p4-fan; want a number from 30 to 120" "$STATE/err"
check "once bad setting: no calls" [ ! -s "$STATE/calls" ]
check "once bad setting: no journal" [ ! -e "$STATE/journal" ]

# 32. Leading zeros are decimal, not octal (08 used to become 0% fans).
reset
DAY_CURVE='62:010,0:08' run 0 0
check "leading zero curve: 8%"     grep -qx 'raw 0x30 0x30 0x02 0xff 0x08' "$STATE/calls"
check "leading zero curve: logged" grep -qx 'GPU 45C (day) -> fans 8%' "$STATE/journal"
reset; printf '70' > "$STATE/gpu"; printf '59' > "$STATE/gpu_after"; echo 2 > "$STATE/gpu_after_from"; echo 8 > "$STATE/stop_after"
HYSTERESIS=08 run 0 0
check "leading zero hysteresis: 30% then 25%" [ "$(cut -d' ' -f7 "$STATE/setpct_log" | tr '\n' ' ')" = "0x1e 0x19 " ]
reset; run 0 0 08 180000000 200
check "leading zero timeout: clamp works" grep -qx 'INTERVAL 200s is too long for the 180s watchdog; using 110s' "$STATE/journal"

# 33. Curves in the wrong order, with 0% or with no steps are refused.
for c in '0:20,62:25,80:60' '80:60,80:50,0:20' '80:20,0:60' '80:60,0:0' ','; do
  reset
  DAY_CURVE=$c run 0 0
  check "bad curve $c: logged"       grep -qF "bad DAY_CURVE '$c' in" "$STATE/journal"
  check "bad curve $c: no fan calls" [ ! -s "$STATE/calls" ]
done
reset; DAY_CURVE='80:60,60:30,' run 0 0
check "trailing comma: last step used" grep -qx 'GPU 45C (day) -> fans 30%' "$STATE/journal"

# 34. nvidia-smi errors are failed reads, whatever digits they contain.
reset; echo 'Unable to determine the device handle for GPU0000:00:06.0: Unknown Error' > "$STATE/gpu"
run_once
check "nvidia-smi error text"        grep -q '^GPU unknown, ' "$STATE/out"
reset; printf '45' > "$STATE/gpu"; echo 9 > "$STATE/guest_rc"
run_once
check "nvidia-smi exit code"         grep -q '^GPU unknown, ' "$STATE/out"

# 35. Fan commands that keep failing give the fans back to iDRAC for 600 s,
# then control is tried again (3 failures by clock 1060, next try at 1660).
reset; echo 3 > "$STATE/fail_setpct"; echo 24 > "$STATE/stop_after"
run 0 0
check "setpct keeps failing: fallback"  grep -qx 'fan commands failed 3 times in a row, next try in 600s; iDRAC auto' "$STATE/journal"
check "setpct keeps failing: auto twice" [ "$(grep -c '0x01 0x01' "$STATE/calls")" -eq 2 ]
check "setpct keeps failing: retry time" [ "$(cut -d' ' -f1 "$STATE/setpct_log" | tr '\n' ' ')" = "1000 1030 1060 1660 " ]
check "setpct keeps failing: recovers"  grep -qx 'GPU 45C (day) -> fans 20%' "$STATE/journal"

# 36. After a limit the fans come back only 5 C below it: 84 -> 83 -> 79.
reset; printf '84' > "$STATE/gpu"; printf '83' > "$STATE/gpu_after"; echo 2 > "$STATE/gpu_after_from"; echo 5 > "$STATE/stop_after"
run 0 0
check "resume gap: 83C stays with iDRAC" [ "$(grep -c '0x02 0xff' "$STATE/calls")" -eq 0 ]
check "resume gap: logged once"          [ "$(grep -c 'iDRAC auto$' "$STATE/journal")" -eq 1 ]
reset; printf '84' > "$STATE/gpu"; printf '79' > "$STATE/gpu_after"; echo 2 > "$STATE/gpu_after_from"
run 0 0
check "resume gap: 79C takes the fans"   grep -qx 'GPU 79C (day) -> fans 50%' "$STATE/journal"
reset; printf 'CPU Temp | 01h | ok | 3.1 | 75 degrees C\n' > "$STATE/sdr"; echo 2 > "$STATE/sdr_hot_from"
printf 'CPU Temp | 01h | ok | 3.1 | 71 degrees C\n' > "$STATE/sdr_hot"
run 0 0
check "resume gap: CPU 71C stays with iDRAC" [ "$(grep -c '0x02 0xff' "$STATE/calls")" -eq 0 ]

# 37. A failed return to iDRAC after bad reads is retried on the next pass.
reset; echo 1 > "$STATE/fail_auto"; echo 2 > "$STATE/gpu_fail_from"; echo 50 > "$STATE/gpu_fail_cnt"; echo 5 > "$STATE/stop_after"
run 0 0
check "failed auto after bad reads: retried" [ "$(grep -c '0x01 0x01' "$STATE/calls")" -eq 3 ]

# 38. A GPU that cannot be read from the start is logged once.
reset; rm -f "$STATE/gpu"; echo 10 > "$STATE/stop_after"
run 0 0
check "unreadable at start: logged once" [ "$(grep -cx 'cannot read GPU temp from VM 100; iDRAC auto' "$STATE/journal")" -eq 1 ]
check "unreadable at start: no manual"   [ "$(grep -c '0x01 0x00' "$STATE/calls")" -eq 0 ]

# 39. An unchanged speed is sent again after 300 s, manual mode first.
reset; echo 12 > "$STATE/stop_after"
run 0 0
check "refresh: sent at 0 and 300 s" [ "$(cut -d' ' -f1 "$STATE/setpct_log" | tr '\n' ' ')" = "1000 1300 " ]
check "refresh: manual mode too"     [ "$(grep -c '0x01 0x00' "$STATE/calls")" -eq 2 ]
check "refresh: logged once"         [ "$(grep -c 'fans 20%' "$STATE/journal")" -eq 1 ]

# 40. The default night window (20:00-07:00) crosses midnight.
for h in 19:day 20:quiet 23:quiet 00:quiet 06:quiet 07:day 08:day; do
  reset; echo "${h%:*}" > "$STATE/hour"
  run_once
  check "night window: ${h%:*}h is ${h#*:}" grep -q ", ${h#*:} curve, " "$STATE/out"
done

# 41. --once trims and unquotes the settings file like systemd does.
reset; printf '70' > "$STATE/gpu"
printf '# note\n  GPU_MAX="90"  \nDAY_CURVE= '"'"'70:33,0:17'"'"'\r\n' > "$STATE/settings"
run_once
check "once settings: quotes and spaces" grep -qx 'GPU 70C, system 45C, day curve, fans 33%' "$STATE/out"

# 42. CONTROL=target settles near the target without hunting: 75 C at night and
# 65 C by day (see simulate). A trace line is: pass, GPU temperature, fan percent.
wait
MAIN_STATE=$STATE
trace() { awk -v goal="$goal" "$1" "$STATE/trace"; }   # fails when a pass is bad
# shellcheck disable=SC2016  # the $1, $2 and $3 are awk fields
for name in night day; do
  STATE=$SIMS/$name
  goal=65; if [ "$name" = night ]; then goal=75; fi
  check "target $name: all passes ran"    [ "$(wc -l < "$STATE/trace")" -eq 120 ]
  check "target $name: 15% while idle"    trace '$1 <= 20 && $3 != 15 { exit 1 }'
  check "target $name: within 2 C"        trace '$1 > 80 && ($2 > goal + 2 || $2 < goal - 2) { exit 1 }'
  check "target $name: small overshoot"   trace '$2 > goal + 4 { exit 1 }'
  check "target $name: steady fans"       trace '$1 > 80 { if (!lo || $3 < lo) lo = $3; if ($3 > hi) hi = $3 } END { exit hi - lo > 4 }'
  check "target $name: few changes"       [ "$(wc -l < "$STATE/setpct_log")" -le 20 ]
done
STATE=$SIMS/cpu; goal=60
# shellcheck disable=SC2016
{
  check "cpu target: all passes ran"   [ "$(wc -l < "$STATE/trace")" -eq 120 ]
  check "cpu target: within 2 C"       trace '$1 > 90 && ($4 > goal + 2 || $4 < goal - 2) { exit 1 }'
  check "cpu target: below SYSTEM_MAX" trace '$4 >= 75 { exit 1 }'
  check "cpu target: steady fans"      trace '$1 > 90 { if (!lo || $3 < lo) lo = $3; if ($3 > hi) hi = $3 } END { exit hi - lo > 4 }'
  check "cpu target: few changes"      [ "$(wc -l < "$STATE/setpct_log")" -le 20 ]
  check "cpu target: journal line"     grep -qE '^system 6[0-9]C \(target 60C\), GPU [0-9]+C \(quiet\) -> fans [0-9]+%$' "$STATE/journal"
}
STATE=$MAIN_STATE

# 43. CONTROL=target near GPU_MAX (84 - 3) or 8 C above the target goes straight
# to FAN_MAX, then slows down by 4% a minute at most.
reset; printf '81' > "$STATE/gpu"; printf '50' > "$STATE/gpu_after"; echo 2 > "$STATE/gpu_after_from"; echo 5 > "$STATE/stop_after"
CONTROL=target run 0 23
check "target boost: journal line"   grep -qx 'GPU 81C (quiet, target 75C) -> fans 60%' "$STATE/journal"
check "target boost: slow way down"  [ "$(cut -d' ' -f7 "$STATE/setpct_log" | tr '\n' ' ')" = "0x3c 0x3a 0x38 0x36 0x34 " ]
reset; printf '73' > "$STATE/gpu"
CONTROL=target run 0 0
check "target boost: 8 C above day"  grep -qx 'GPU 73C (day, target 65C) -> fans 60%' "$STATE/journal"

# 43b. One short CPU spike does not move the fans; a CPU 3 C below SYSTEM_MAX
# for long enough sends them to FAN_MAX without a handover to iDRAC.
reset; printf 'CPU Temp | 01h | ok | 3.1 | 52 degrees C\n' > "$STATE/sdr"
printf 'CPU Temp | 01h | ok | 3.1 | 74 degrees C\n' > "$STATE/sdr_hot"; echo 3 > "$STATE/sdr_spike_at"
echo 5 > "$STATE/stop_after"
CONTROL=target run 0 23
check "cpu spike: fans stay at 15%"  [ "$(cut -d' ' -f7 "$STATE/setpct_log" | sort -u)" = "0x0f" ]
reset; printf 'CPU Temp | 01h | ok | 3.1 | 73 degrees C\n' > "$STATE/sdr"
CONTROL=target run 0 23
check "cpu near limit: fans 60%"     grep -qx 'system 73C (target 60C), GPU 45C (quiet) -> fans 60%' "$STATE/journal"
check "cpu near limit: no fallback"  [ "$(grep -c '0x01 0x01' "$STATE/calls")" -eq 1 ]

# 44. --once shows the target; bad target settings are refused.
reset; printf '70' > "$STATE/gpu"
CONTROL="" run_once
check "once target: output"          grep -qx 'GPU 70C, system 45C, day target 65C, system target 60C, fans start at 35%' "$STATE/out"
for s in CONTROL=fast FAN_MIN=0 FAN_MIN=70 FAN_MAX=101 DAY_TARGET=70C QUIET_TARGET=79 SYSTEM_TARGET=70; do
  reset
  env "$s" STATE="$STATE" PATH="$BIN:$PATH" timeout 10 bash "$DIR/p4-fan.sh" > /dev/null 2>&1
  check "bad $s: logged"             grep -q "^bad ${s%%=*} '${s#*=}' in " "$STATE/journal"
  check "bad $s: no fan calls"       [ ! -s "$STATE/calls" ]
done

if [ "$FAILED" -eq 0 ]; then
  echo "All tests passed."
else
  echo "$FAILED test(s) failed." >&2
  exit 1
fi
