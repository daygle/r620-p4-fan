# r620-p4-fan

GPU-temperature fan control for a **Dell PowerEdge R620** running **Proxmox**
with a passively cooled **NVIDIA Tesla P4** passed through to a VM.

iDRAC cannot see a third-party PCIe card's temperature, so it keeps the fans
slow while the P4 cooks (86-88 °C at 26 W in a 28 °C garage). Fan Speed Offset
fixes the heat but is loud all the time. This service reads the P4's
temperature from inside the VM every 30 s and holds it at a target with the
lowest fan speed that does the job, with a warmer, quieter target at night.

## How it works

- Runs on the **Proxmox host**: only the host can drive the fans (`ipmitool`).
- Reads the GPU through the **QEMU guest agent**:
  `qm guest exec <VMID> -- nvidia-smi ...` (the passed-through card is only
  visible inside the VM).
- Logs each fan change to the journal (`journalctl -t p4-fan`).
- After each fan change it reads the fan RPMs (`ipmitool sdr type fan`) and
  logs a warning if a fan still reads 0 RPM.

### Target temperature (default)

With `CONTROL=target` the script holds the GPU at **65 °C by day** and **75 °C
at night** (`DAY_TARGET` / `QUIET_TARGET`). A higher target is quieter.

- Below the target the fans slow down, to 15% (`FAN_MIN`) when the card is cool.
- Above it they speed up, to 60% (`FAN_MAX`) at most. At 8 °C above the target,
  or 3 °C below `GPU_MAX` if that is lower, they go to `FAN_MAX` at once.
- The script learns the speed that holds the target: it starts from the percent
  the curve below gives for that temperature and adjusts it slowly. The fans
  slow down by at most 4% a minute, and changes under 2% (4% within 1 °C of the
  target) are skipped, so the speed does not hunt up and down.

The hottest IPMI sensor (CPUs, exhaust) has a target too: **60 °C**, day and
night (`SYSTEM_TARGET`). The script works out a speed for the GPU and one for
that sensor and uses the higher one, so a busy CPU speeds the fans up before it
reaches `SYSTEM_MAX`. Its temperature is averaged over about 4 checks, so short
CPU spikes do not make the fans jump. When the sensor sets the speed, the
journal line starts with `system`:

```text
system 63C (target 60C), GPU 45C (quiet) -> fans 24%
```

A load that needs more air than the night curve gives runs cooler but louder
than with the curve. Raise `QUIET_TARGET` (78 at most by default) to trade
warmth for quiet.

### Fixed curves

With `CONTROL=curve` the fans follow fixed steps instead, from the GPU
temperature alone. Default curves
(`DAY_CURVE` / `QUIET_CURVE` in `/etc/default/p4-fan`):

| GPU °C | Day fans | Night fans |
|---|---|---|
| < 62 | 20% | 15% |
| 62-67 | 25% | 20% |
| 68-71 | 30% | 25% |
| 72-73 | 40% | 25% |
| 74-75 | 40% | 30% |
| 76-77 | 50% | 30% |
| 78-79 | 50% | 35% |
| 80-81 | 60% | 35% |
| ≥ 82 | 60% | 40% |

Day aims for about 65-70 °C, night for about 70-75 °C. The P4 slows itself
down at 91 °C and shuts off at 94 °C.

### Safety

The fans go back to **iDRAC automatic control** when:

- the GPU temperature or the system temperature sensors cannot be read 3
  times in a row;
- any IPMI temperature sensor (CPUs, exhaust) reaches `SYSTEM_MAX` (75 °C);
- the GPU reaches `GPU_MAX` (84 °C), above the top step of both curves;
- the fan commands fail 3 times in a row (tried again after 10 minutes);
- the service stops or crashes (`trap` + `ExecStopPost`).

After a temperature limit, iDRAC keeps the fans until the GPU and the system
sensors are both 5 °C below their limits, so control does not flap at the
limit. The current fan speed is also sent again every 5 minutes, in case iDRAC
took the fans back by itself (after an iDRAC reset, for example). To give the
fans to iDRAC yourself, stop the service.

Each `qm` or `ipmitool` call is killed after `CMD_TIMEOUT` seconds (15), so a
hung BMC or `qm` call counts as a failed read and the loop carries on.
`p4-fan.sh` also pings the systemd watchdog every pass. If the loop stalls,
`p4-fan.service` (`WatchdogSec=180`) stops the service, and `ExecStopPost`
returns the fans to iDRAC. At start-up the script shortens `INTERVAL` if a
pass could outlast the watchdog.

Set iDRAC's fallback to something that is safe for the P4 on its own: on this
server **Thermal Base Algorithm: Maximum performance** with **Fan Speed Offset:
Low** held the card at about 70 °C (F2 → iDRAC Settings → Thermal). If the
server suddenly gets loud, the script is not in control: check
`systemctl status p4-fan`.

## Install

1. In the GPU VM:

   ```bash
   apt install qemu-guest-agent && systemctl enable --now qemu-guest-agent
   ```

2. On the Proxmox host, as root:

   ```bash
   apt install -y git
   git clone https://github.com/daygle/r620-p4-fan.git /opt/r620-p4-fan
   /opt/r620-p4-fan/install.sh
   ```

   Proxmox does not ship `git`, hence the first line.

   The repo must live at **`/opt/r620-p4-fan`**: the service runs
   `p4-fan.sh` from there, and `install.sh` refuses to run anywhere else.

   The installer creates `/etc/default/p4-fan`, installs `ipmitool` and `jq`,
   loads the IPMI modules, enables the guest agent option on the VM, checks the
   settings and that it can read both the server's sensors and the GPU, then
   installs and starts the service. If it has to enable the guest agent option, shut the VM down
   fully, start it again, and run `install.sh` again.

3. Watch it:

   ```bash
   journalctl -t p4-fan -f
   # GPU 71C (day, target 65C) -> fans 37%
   ```

## Configure

Edit `/etc/default/p4-fan`, then `systemctl restart p4-fan`. Write one
`KEY=VALUE` per line, with no comment after the value. Quotes are not needed.

| Setting | Default | |
|---|---|---|
| `VMID` | `100` | VM the GPU is passed through to |
| `QUIET_FROM` / `QUIET_UNTIL` | `20` / `7` | Night curve hours, host local time (`timedatectl`) |
| `CONTROL` | `target` | `target` holds a temperature, `curve` uses fixed steps |
| `DAY_TARGET` / `QUIET_TARGET` | `65` / `75` | GPU temperature to hold by day / at night |
| `SYSTEM_TARGET` | `60` | Temperature to hold the hottest CPU/exhaust sensor at (`CONTROL=target`) |
| `FAN_MIN` / `FAN_MAX` | `15` / `60` | Lowest and highest fan percent with `CONTROL=target` |
| `DAY_CURVE` | `80:60,76:50,72:40,68:30,62:25,0:20` | Day fan curve: `TEMP:PCT` steps, highest first |
| `QUIET_CURVE` | `82:40,78:35,74:30,68:25,62:20,0:15` | Night fan curve: `TEMP:PCT` steps, highest first |
| `HYSTERESIS` | `2` | Degrees below a step before the fans step down (`CONTROL=curve`) |
| `DROP_DELAY` | `120` | Seconds at a lower speed before the fans step down (`CONTROL=curve`) |
| `SYSTEM_MAX` | `75` | Sensor temperature that hands control back to iDRAC |
| `GPU_MAX` | `84` | GPU temperature that hands control back to iDRAC |
| `INTERVAL` | `30` | Seconds between checks; shortened at start-up to fit the 180 s watchdog |
| `CMD_TIMEOUT` | `15` | Seconds before a hung `qm` or `ipmitool` call is killed |

`DAY_CURVE` and `QUIET_CURVE` are comma-separated `TEMP:PERCENT` steps, highest
temperature first. The first step the GPU temperature reaches sets the fans;
if it is below every step, the percent of the last step is used. With
`CONTROL=curve` the fans step up at once, but step down only when the GPU is
`HYSTERESIS` degrees (2) below the step and the lower speed has been wanted for
`DROP_DELAY` seconds (120), so the speed does not flap near a step. Set
`DROP_DELAY=0` to step down at once.

A setting that is missing from `/etc/default/p4-fan` uses the same default,
built into `p4-fan.sh`. Some R620s report fan warnings below about
12-15%.

Each `TEMP` must be lower than the one before it, and each `PERCENT` must be
1-100 and no higher than the one before it. If a curve breaks these rules, the
script logs an error and exits, so the fans stay with iDRAC.

At start-up the script checks the numeric settings: `VMID` 100-999999999,
`QUIET_FROM` and `QUIET_UNTIL` 0-23, `INTERVAL` and `CMD_TIMEOUT` 1-3600,
`HYSTERESIS` 0-20, `DROP_DELAY` 0-3600, `SYSTEM_MAX` and `GPU_MAX` 30-120. With
`CONTROL=target` it also checks `FAN_MIN` and `FAN_MAX` (1-100, lowest first)
and the targets (25 or more, and more than 5 below `GPU_MAX`, or below
`SYSTEM_MAX` for `SYSTEM_TARGET`). A
value that is not a number in range logs one error, the script exits, and the
fans stay with iDRAC. The service then stays stopped (it is not restarted every
10 seconds) until you fix the setting and run `systemctl restart p4-fan`.

## Dry run

```bash
/opt/r620-p4-fan/p4-fan.sh --once
# GPU 70C, system 45C, day target 65C, system target 60C, fans start at 35%
```

Run as root on the Proxmox host. It reads the temperatures once, prints the
day or night target (or curve) and the fan percent it would start with, and
exits. It reads
`/etc/default/p4-fan` itself (set `SETTINGS_FILE` to use another file). It
sends no fan command and logs nothing to the journal.
It prints `iDRAC auto (...)` when the GPU or a system sensor is at its limit,
and `no fan percent (...)` when a reading fails. A bad setting goes to stderr
and exits 1.

## Test

```bash
./test.sh
```

Runs `p4-fan.sh` with fake `qm`, `ipmitool`, `logger`, `sleep` and
`systemd-notify` commands. It covers normal control, failed fan commands,
sensor read failures, hung calls, the watchdog heartbeat and `INTERVAL`
shortening, the GPU limit, the hot-sensor fallback, the night curve, custom or
malformed curves from the settings, the start-up setting checks, the
hysteresis and delay before stepping down, the fan RPM warning, `nvidia-smi`
errors, taking the fans back from iDRAC, the `--once` dry run, and holding the
target temperatures of a simulated card and CPU. No R620, root or IPMI needed.

## Update

Run as root on the Proxmox host. The installer keeps `/etc/default/p4-fan`.

```bash
cd /opt/r620-p4-fan
git pull
diff -u /etc/default/p4-fan p4-fan.default   # add new or changed settings by hand
./test.sh                                    # optional: check the new scripts
./install.sh
journalctl -t p4-fan -n 10 --no-pager        # expect "started ..." and a fan line
```

Versions before `CONTROL` was added always used the curves. After updating from
one, the script holds a target temperature. Add `CONTROL=curve` to
`/etc/default/p4-fan` to keep the curves.

`install.sh` restarts the service. During the restart the fans go back to iDRAC
automatic control, then `p4-fan` takes them again. An older one-shot install
(`/usr/local/bin/p4-fan.sh`) is converted automatically.

- Run `git pull` as root: the installer gives the repo to root. If it says
  `detected dubious ownership in repository`, the repo still belongs to another
  user. Fix it with `chown -R root:root /opt/r620-p4-fan`, then pull again.
- If `git pull` stops because you edited a repo file yourself, copy your edits
  out, run `git checkout -- <file>`, pull, then add your edits back. Fan curves
  live in `/etc/default/p4-fan`, so tuning them does not touch the repo.
- `./test.sh` checks the new scripts without the R620. Run it after the pull.

## Uninstall

```bash
cd /opt/r620-p4-fan
./uninstall.sh               # remove the service; fans back to iDRAC
```

`uninstall.sh` leaves `/opt/r620-p4-fan` and `/etc/default/p4-fan` in place;
delete them yourself if you no longer want them.

## Manual fan commands

```bash
ipmitool raw 0x30 0x30 0x01 0x00         # manual control
ipmitool raw 0x30 0x30 0x02 0xff 0x28    # all fans 40% (hex percent)
ipmitool raw 0x30 0x30 0x01 0x01         # back to iDRAC automatic
```
