#!/bin/bash
# SAFE, SYNCHRONOUS hibernate dry-run ladder for MacBook8,1.
#
#   sudo bash test-hibernate-pmtest.sh                 stage 1 only: pm_test ladder
#   sudo bash test-hibernate-pmtest.sh --test-resume   stage 1, then stage 2
#
# RUN IT FROM A BARE TTY (Ctrl+Alt+F2, log in), never from the desktop: the
# kernel prints where it hangs onto the console, and that is only visible
# outside the graphical session. The script refuses to run anywhere else.
#
# Stage 1 (no risk beyond a hang): runs the hibernate path to each pm_test
#   phase, waits ~5s, resumes. No image is written, nothing powers off.
# Stage 2 (--test-resume): /sys/power/disk = test_resume. The kernel builds the
#   image, WRITES it to the swapfile, reads it back and resumes -- without ever
#   entering S4 or powering off. This is the phase pm_test cannot reach, and it
#   separates "image write hangs" from "Apple firmware S4 entry fails".
#
# Every step is appended (and fsynced) to hibernate-test.log next to this
# script, so the last line survives a forced power-off.
#
# History, do not undo:
# - 2026-10-21: "systemctl hibernate" is ASYNCHRONOUS; looping over it turned a
#   dry run into a real hibernate. This writes /sys/power/state directly (it
#   blocks) and re-reads pm_test / disk before every write, aborting on mismatch.
# - 2026-12-07 (Omarchy 4.6.0): facetimehd is now installed and deadlocks the
#   hibernation freeze. Upstream unloads it only inside the systemd sleep units,
#   which this script bypasses -- so it must unload it itself, via the same
#   upstream helper. The cmdline also has loglevel=0, so the console loglevel is
#   raised here or the TTY would show nothing.
set -uo pipefail

STAGE2=false; [[ ${1:-} == --test-resume ]] && STAGE2=true
# --reboot: stage 3 only (stages 1+2 passed 2026-12-07). REAL hibernate with
# /sys/power/disk=reboot: image is written, then the machine REBOOTS instead of
# entering S4. Enter the LUKS passphrase; the initramfs should resume into this
# very script. Tests boot-time resume while skipping Apple-firmware S4.
STAGE3=false; [[ ${1:-} == --reboot ]] && STAGE3=true
HERE=$(cd "$(dirname "$0")" && pwd)
LOG=$HERE/hibernate-test.log
FT=/usr/bin/omarchy-system-sleep-facetimehd
# Helpers: the copies next to this script, else the installed ones.
PREP=$HERE/macbook81-hibernate-prepare; [[ -x $PREP ]] || PREP=/usr/local/bin/macbook81-hibernate-prepare
REST=$HERE/macbook81-hibernate-restore; [[ -x $REST ]] || REST=/usr/local/bin/macbook81-hibernate-restore

[[ $EUID -eq 0 ]] || { echo "needs root"; exit 1; }
# sudo runs commands in its own pty, so tty(1) says /dev/pts/N even on a real
# console. Ask the kernel which VT is on screen and logind what runs there.
VT=$(</sys/class/tty/tty0/active)
VTTYPE=$(loginctl list-sessions --no-legend 2>/dev/null | awk -v t="$VT" '$7==t{print $1}' | head -1 |
  xargs -r loginctl show-session -p Type --value 2>/dev/null)
[[ $VTTYPE == tty ]] || { echo "run this from a text console (Ctrl+Alt+Fn+F2); $VT is '${VTTYPE:-no session}'"; exit 1; }
[[ -f /sys/power/pm_test ]] || { echo "no /sys/power/pm_test on this kernel"; exit 1; }

log(){ echo "$*"; echo "$(date +%T) $*" >> "$LOG"; sync "$LOG"; }
armed(){ grep -o '\[[a-z_]*\]' "$1" | tr -d '[]'; }

# dmesg -n cannot set 0, which is what loglevel=0 on the cmdline gives; the
# first runs therefore left the console at 7. Restore via procfs, from cmdline.
PRINTK=$(grep -oP '(?<=\bloglevel=)\d+' /proc/cmdline || cut -f1 /proc/sys/kernel/printk)
FT_DONE=false
cleanup(){
  echo none > /sys/power/pm_test 2>/dev/null
  echo platform > /sys/power/disk 2>/dev/null
  "$REST" || true
  $FT_DONE && [[ -x $FT ]] && $FT post
  echo "$PRINTK" > /proc/sys/kernel/printk
  log "[cleanup: pm_test=$(armed /sys/power/pm_test) disk=$(armed /sys/power/disk)]"
  chown --reference="$HERE" "$LOG" 2>/dev/null
}
trap cleanup EXIT

log "===== $(date -Is) kernel $(uname -r) stage2=$STAGE2 ====="
dmesg -n 7
echo 1 > /sys/power/pm_debug_messages 2>/dev/null

if [[ -x $FT ]]; then
  $FT pre || { log "facetimehd could not be unloaded (camera in use?); aborting"; exit 1; }
  FT_DONE=true
fi
[[ -d /sys/module/facetimehd ]] && { log "ABORT: facetimehd still loaded"; exit 1; }
log "facetimehd unloaded"

"$PREP" || { log "prepare failed; aborting"; exit 1; }
log "swap now: $(swapon --show=NAME,PRIO --noheadings | tr '\n' ' ')"

if $STAGE3; then
  [[ $(armed /sys/power/pm_test) == none ]] || { log "ABORT: pm_test not none"; exit 1; }
  echo reboot > /sys/power/disk 2>/dev/null
  [[ $(armed /sys/power/disk) == reboot ]] || { log "ABORT: disk mode is '$(armed /sys/power/disk)', not reboot"; exit 1; }
  B0=$(</proc/sys/kernel/random/boot_id)
  sync
  log "stage 3 reboot-mode hibernate: ENTERING (machine reboots; unlock the disk; it should come back HERE)"
  t0=$(date +%s)
  if echo disk > /sys/power/state 2>/dev/null; then
    log "stage 3: RESUMED from image after $(( $(date +%s) - t0 ))s wall time (same boot_id: $([[ $(</proc/sys/kernel/random/boot_id) == "$B0" ]] && echo yes || echo no)) -- boot-time resume WORKS"
  else
    log "stage 3: write FAILED (kernel refused, not a hang)"
  fi
  journalctl -k --since "-3min" --no-pager 2>/dev/null | grep -iE "hibernation|PM: |error|fail" | tail -20 >> "$LOG"
  exit 0
fi

for level in freezer devices platform processors core; do
  if ! echo "$level" > /sys/power/pm_test 2>/dev/null; then
    log "level $level: cannot arm, skipping"; continue
  fi
  got=$(armed /sys/power/pm_test)
  [[ $got == "$level" ]] || { log "ABORT: pm_test reads '$got', not '$level'"; exit 1; }
  log "level $level: ENTERING (blocks ~5s; if this is the last line, $level hangs)"
  t0=$(date +%s)
  if echo disk > /sys/power/state 2>/dev/null; then
    log "level $level: PASSED in $(( $(date +%s) - t0 ))s"
  else
    log "level $level: write FAILED (kernel refused, not a hang)"
  fi
done
echo none > /sys/power/pm_test
log "stage 1 complete"

$STAGE2 || { log "stage 2 not requested (rerun with --test-resume)"; exit 0; }

[[ $(armed /sys/power/pm_test) == none ]] || { log "ABORT: pm_test not none"; exit 1; }
echo test_resume > /sys/power/disk 2>/dev/null
[[ $(armed /sys/power/disk) == test_resume ]] || { log "ABORT: disk mode is '$(armed /sys/power/disk)', not test_resume"; exit 1; }
sync
log "stage 2 test_resume: ENTERING (image write + read-back, no power-off; if this is the last line, the image write/read hangs)"
t0=$(date +%s)
if echo disk > /sys/power/state 2>/dev/null; then
  log "stage 2 test_resume: PASSED in $(( $(date +%s) - t0 ))s -- image path works; the remaining suspect is S4 entry/wake"
else
  log "stage 2 test_resume: write FAILED (kernel refused, not a hang)"
fi
journalctl -k --since "-90s" --no-pager 2>/dev/null | grep -iE "hibernation|PM: |error|fail" | tail -15 >> "$LOG"
