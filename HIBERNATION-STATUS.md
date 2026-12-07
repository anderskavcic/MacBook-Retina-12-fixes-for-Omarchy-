# Hibernation on MacBook8,1 — open issue

**Status: does not work. Not fixed. PRs welcome.**

Suspend (`s2idle`) works perfectly — see the [README](README.md). Hibernation does not.

Last tested **2026-12-07** on Omarchy 4.6.0, kernel 7.3.6-11-omarchy, limine + UKI, LUKS root,
btrfs, 8 GB RAM. Earlier rounds: Omarchy 4.0.2 / kernel 7.1.9 (2026-09-01) and Omarchy 4.0.6 /
kernel 7.2.8 (2026-10-21).

## Where it stands

| Phase | Result |
|---|---|
| Freeze tasks, suspend devices, platform, CPUs (`pm_test` ladder) | ✅ passes at every level |
| Build the image, **write it to the swapfile, read it back, restore** (`test_resume`) | ✅ passes, 13 s |
| Real hibernate in `reboot` mode: image written, machine reboots | ✅ |
| **Resume from that image at the next boot** | ❌ image is found and loaded, screen stays black, then the **machine resets itself** |
| Firmware S4 power-off (`platform` mode) | ❓ not retested since 2026-09; then it entered S4 and the firmware powered back on ~1 s later |

So the open fault is **restoring the image after a real restart**, when the hardware has been
reset. `test_resume` cannot exercise that: the devices never lose power there. The failed resume
boot leaves no journal and no pstore record, so the driver at fault is not yet identified.

Cost so far: **six** forced power-offs or lost sessions. No filesystem damage, but **do not retry
casually** and never from the desktop.

## ⚠ Omarchy makes hibernation reachable anyway

Since Omarchy 4.0.6 hibernation is set up by default, and nothing knows it is broken here:

- **System menu → Hibernate is live** (`omarchy-hibernation-available` passes). Do not click it.
  To remove it: `omarchy-hibernation-remove`, or override the entry in
  `~/.config/omarchy/omarchy-menu.jsonc`.
- **Critical battery triggers it automatically.** UPower's `CriticalPowerAction=Auto` resolves to
  a hibernate variant, so `upowerd` requests `suspend-then-hibernate`. Hiding the menu entry does
  not cover this. Fix: [`conf/90-macbook81-critical-poweroff.conf`](conf/90-macbook81-critical-poweroff.conf)
  — see the README.

## Corrections to earlier versions of this document

Earlier revisions stated conclusions that later testing disproved. If you read them before:

- ~~"`zram0` at priority 100 causes the hang."~~ **Wrong.** On 2026-10-21 hibernation failed
  identically with zram absent. It was correlation.
- ~~"It hangs at `PM: hibernation: hibernation entry`."~~ **Unproven.** That is merely the last
  line journald managed to flush; nothing after the freeze reaches the disk. The 2026-12 tests
  show the path continues well past that point.
- "`ARPT` armed as an S4 wake source is the prime suspect" — still unverified. Disarming it did
  not change the outcome of any attempt, but the S4 power-off path has not been reached again
  since.

## New in Omarchy 4.6.0: `facetimehd` is a second hang source

Omarchy 4.6.0 installs `facetimehd-dkms` on Macs with the Broadcom 1570 camera. Upstream states
the driver **deadlocks the hibernation freeze**, and guards it with drop-ins on
`systemd-hibernate`, `systemd-hybrid-sleep` and `systemd-suspend-then-hibernate` that run
`omarchy-system-sleep-facetimehd pre|post` (unloads and reloads the module).

That guard only exists inside the systemd units. **Anything that writes `/sys/power/state`
directly bypasses it** and must unload `facetimehd` itself — the test script below does. The
driver was not installed during the 2026-09 and 2026-10 failures, so it does not explain them.

## Traps that cost a power-off each — do not repeat

- **`systemctl hibernate` is asynchronous.** It returns when logind accepts the request, not when
  the hibernate finishes. A loop of `echo <level> > /sys/power/pm_test; systemctl hibernate`
  fires every iteration at once, the script then resets `pm_test` to `none`, and the queued job
  runs afterwards **as a real hibernate**. Drive `pm_test` by writing `/sys/power/state` directly
  (it blocks), and re-read `pm_test` before every write.
- **Test from a text console, not the desktop.** With `quiet splash` and Hyprland running, kernel
  console output is invisible. On the built-in keyboard the VT switch is **Ctrl+Alt+Fn+F2**
  (`applespi` defaults to media keys); back with Ctrl+Alt+Fn+F1.
- **`loglevel=0` hides everything even on the console.** Raise it for the test
  (`echo 7 > /proc/sys/kernel/printk`). `dmesg -n` cannot restore `0` afterwards; write procfs.
- **`sudo` runs commands in a pty**, so `tty` reports `/dev/pts/N` on a real console. Check
  `/sys/class/tty/tty0/active` instead.
- **`HibernateMode=shutdown` made things worse** in 2026-09, despite being the usual Mac advice.
- **Reviving zram needs a device reset**, not `swapon`:
  `echo 1 > /sys/block/zram0/reset`, `systemctl reset-failed dev-zram0.swap systemd-zram-setup@zram0.service`,
  `systemctl start dev-zram0.swap`. A reboot also restores it.
- **`systemd-sleep` runs its hooks in parallel**, not in name order. A filename prefix orders
  nothing.

## Test tooling

[`tools/hibernate/`](tools/hibernate/) holds what produced the table above:

| File | Purpose |
|---|---|
| `test-hibernate-pmtest.sh` | Synchronous, logged test ladder. No argument: the five `pm_test` levels. `--test-resume`: adds the image write + read-back. `--reboot`: a **real** hibernate in `reboot` mode |
| `macbook81-hibernate-prepare` / `-restore` | Swap zram off, disarm `ARPT`, allow D3cold on the Wi-Fi card — and undo it |
| `10-macbook81.conf` | Optional drop-in wiring those two into `systemd-hibernate.service` |

```sh
# From a text console (Ctrl+Alt+Fn+F2). Save your work first.
sudo bash tools/hibernate/test-hibernate-pmtest.sh                 # safe: no image, no power-off
sudo bash tools/hibernate/test-hibernate-pmtest.sh --test-resume   # safe: image written and read back
sudo bash tools/hibernate/test-hibernate-pmtest.sh --reboot        # REAL hibernate; currently fails at resume
```

Every step is appended and fsynced to `hibernate-test.log` next to the script, so the last line
survives a forced power-off: a run whose last line says `ENTERING` never came back. The script
refuses to run outside a text console, unloads `facetimehd` through Omarchy's own helper, and
verifies `pm_test` / `disk` by read-back before every write to `/sys/power/state`.

The first two stages are worth running on any new kernel: if either stops passing, something
regressed in a phase that works today.

## If you want to pick this up

The next step is to **make the failing resume boot visible**, then bisect by driver:

1. For the resume boot, edit the limine entry to drop `quiet splash loglevel=0` and add
   `ignore_loglevel`, so the restore crash prints on screen. Load `efi_pstore` before hibernating
   so a panic may be captured.
2. Run the `--reboot` stage and read (photograph) the last lines before the reset.
3. Rule out drivers by unloading one before hibernating: `brcmfmac` (Wi-Fi), `applespi` (the SPI
   topcase runs in PIO via `initcall_blacklist=dw_pci_driver_init`, an unusual configuration to
   restore into), then consider `i915`.
4. Only once `--reboot` round-trips is the firmware S4 power-off (`platform` mode, `ARPT` wake
   source) worth revisiting. If S4 stays unusable, `HibernateMode=reboot` would be a usable
   fallback at that point.

Also unverified: which limine entry the resume boot used. Omarchy installs two kernels
(`linux-omarchy` and stock `linux`); resuming under a different kernel than the one that wrote
the image is a variable worth pinning.

## Prerequisites (already satisfied — not the problem)

- Swapfile `/swap/swapfile`, 7.7 GB, priority 0.
- `resume=/dev/mapper/root` and `resume_offset=` on the kernel command line; the offset is
  correct (`test_resume` wrote and read the image through it).
- `/sys/power/resume` = `253:0`, `/sys/power/state` includes `disk`.
- `resume` hook via `/etc/mkinitcpio.conf.d/omarchy_resume.conf`.

## Safety notes

- Take a snapshot before experimenting (`snapper -c root create -d "pre-hibernate"`).
- After any forced power-off: `sudo btrfs device stats /`,
  `journalctl -k -b | grep -i 'btrfs.*error'`, `systemctl --failed`, `swapon --show`, and confirm
  `/sys/power/disk` reads `[platform]`.
- After a failed resume the next boot logs `PM: Image not found (code -22)`. That is expected:
  the signature is consumed when the image is loaded.
