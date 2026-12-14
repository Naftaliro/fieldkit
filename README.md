# fieldkit

One USB stick for bench and field work on Linux machines:

- **Boot from it** to run Memtest86+ (UEFI and legacy BIOS, x86-64; ARM64 UEFI
  starts the memory test directly).
- **Boot from it** into a small live Linux that stress-tests the CPU and every
  NVIDIA GPU together, shows load, temperatures, fans and power while it runs,
  and saves a pass/fail report to the stick. Nothing on the machine's disks is
  touched.
- **Plug it into a running machine** to run `toolkit/netfix.sh`: network
  diagnosis and repair, static IP, SSH install / port, and user management.

The image is 1.8 GB and fits a 2 GB stick. Nothing is downloaded when the
stick is used.

## Make a stick

Get `fieldkit.img` (build it, or unzip `fieldkit.img.zip`), then either:

- **Windows:** Rufus, select the image, write in **DD Image** mode. Or balenaEtcher.
- **Linux:** `sudo dd if=fieldkit.img of=/dev/sdX bs=4M conv=fsync status=progress`
  (check `lsblk` first: this erases the target).

UEFI-only shortcut, no imaging tool: format a stick as FAT32 and copy the
contents of `dist/usb/` onto it.

Turn Secure Boot off on the machine before booting the stick.

## Use it

Boot menu (Memtest86+ starts by itself after 5 seconds; the menu is also sent
to the first serial port at 115200 for BMC / serial-over-LAN consoles):

- Memtest86+ memory test
- Memtest86+ with output on serial port ttyS0
- Hardware stress test: CPU and GPU, with monitoring
- Hardware stress test with the console on serial port ttyS0
- Hardware stress test copied to RAM first (the stick can then be removed)
- UEFI firmware settings, boot first hard disk, reboot, power off

### Hardware stress test

The live system logs in by itself and opens a menu:

| Choice | What it does |
|---|---|
| Full burn-in | `stress-ng` on all CPU threads and `gpustress` on all GPUs at once, for the minutes you enter |
| CPU only / GPUs only | One of the two |
| Monitor only | The dashboard without load |
| btop, nvtop, shell | The usual tools; `nvidia-smi`, `ipmitool`, `sensors`, `smartctl`, `nvme` are there too |
| Turn on SSH | Sets a root password for this boot and starts SSH, so you can run `hwtest monitor` from another machine |

While a test runs, the dashboard shows per GPU: load, temperature, fan, power
against its limit, memory, PCIe link, and the test's loop and error counts. For
the CPU: load, temperature and clock. Fans, power and temperatures from the BMC
are shown when the board has IPMI. The kernel log is watched for GPU Xid errors,
machine checks, ECC memory errors, PCIe errors, lockups and thermal throttling.

The result is PASS, WARN, FAIL or ABORTED. Each run is saved to
`reports/SERIAL_DATE-TIME/` on the stick (`report.txt`, `samples.csv` with a
reading every 2 seconds, the tool logs), and one line per run is appended to
`reports/hwtest-status.txt`. The files are copied to the stick every minute
during a run, so a machine that locks up still leaves its readings behind.

`gpustress` (in `toolkit/gpustress/`) loads each GPU with arithmetic and
matrix work whose results are checked every loop, and fills about 90% of video
memory with a pattern that is verified and rewritten continuously. It uses
OpenCL, which is part of the GPU driver.

**NVIDIA cards covered.** The stick carries two drivers and loads the one that
fits the cards it finds:

- 620 (open kernel modules): GTX 16xx, RTX 20xx and newer, and the matching
  workstation and data-centre cards
- 580 (legacy): GTX 750 Ti / 9xx / 10xx, GT 1030, Quadro K620 / K2200 and the
  M- and P-series, Titan V and others the current driver has dropped

Older cards (GTX 6xx/7xx, older Quadro K-series and before) are not covered. A card newer than the
driver on the stick needs the versions in `build/build-live.sh` raised and a
rebuild. A machine with both a legacy card and a current one gets the current
driver, and the legacy card is not tested. AMD and Intel GPUs are monitored by
`btop` only.

Wired network comes up by DHCP. The live system has no static-IP setup.

On a running Linux machine:

```
lsblk -o NAME,SIZE,LABEL            # find FIELDKIT
sudo mount /dev/sdX1 /mnt
sudo bash /mnt/toolkit/netfix.sh    # menu
```

| Command | What it does |
|---|---|
| `netfix.sh --quick` | SSH on? network ok? private and public IP, static or DHCP. One line per machine, appended to `netfix-status.txt` on the stick |
| `netfix.sh --check` / `--deep` | Diagnose only, save a report |
| `netfix.sh --auto` | Apply the safe fixes |
| `netfix.sh --setup` | Static IP and SSH port (installs openssh-server if missing), with backup and rollback |
| `netfix.sh --users` | List users: sudo, password state, whether SSH will let them in |
| `netfix.sh --adduser NAME [--admin] [--key FILE]` | Add a user, optionally with sudo and SSH public keys |
| `netfix.sh --deluser NAME [--keep-home] [--yes]` | Remove a user. Refuses root, system accounts, your own account, and the last sudo user |

Supported: Ubuntu 20.04+ (server and desktop), Debian, RHEL / Rocky / AlmaLinux /
CentOS Stream 8-10. The static-IP setup needs NetworkManager or netplan.

## Build

On Debian / Ubuntu (WSL works):

```
sudo bash build/setup-build-host.sh     # once: installs the build and test tools
sudo bash build/build-image.sh          # writes dist/fieldkit.img, dist/fieldkit.img.zip, dist/usb/
```

The first build takes a while and needs about 6 GB of free disk: it builds
the live Linux (`build/build-live.sh`, kept in `dist/live/`). Later builds reuse
it; run `build/build-live.sh` again after changing `live/`, `toolkit/hwtest/`
or `toolkit/gpustress/`. `build-image.sh --no-live` makes the small image with
only the memory test and the toolkit.

Downloads during the build, each checked against a pinned SHA-256 or a signed
package index: Memtest86+ from memtest.org, Debian 13 packages from
deb.debian.org, and two NVIDIA driver packages from download.nvidia.com. The
NVIDIA packages are unpacked with `tar`; their installer script is not run.

## Test

```
sudo bash tests/boot-test.sh            # boots the image in QEMU (BIOS and UEFI), screenshots in dist/boot-test/
sudo bash tests/live-test.sh            # boots the live system through the menu (BIOS and UEFI), runs its self-test
bash tests/gpustress-test.sh            # gpustress on a CPU OpenCL driver: clean run passes, planted fault is caught
sudo bash tests/distro-test.sh          # runs the user-management tests in containers of 7 distros
```

The container tests have no systemd or real network, so they do not cover the
static-IP setup. QEMU has no NVIDIA GPU, so the live test does not cover the
NVIDIA driver or a GPU run.

## Third-party software in the image

The released image contains unmodified binaries of:

- [Memtest86+](https://www.memtest.org/) 9.10, GPL-2.0. Source: <https://www.memtest.org/download/v9.10/mt86plus_9.10.src.zip>
- [GNU GRUB](https://www.gnu.org/software/grub/), GPL-3.0-or-later, as packaged by Ubuntu. Source: <https://packages.ubuntu.com/source/grub2>
- [Debian](https://www.debian.org/) 13 packages (Linux kernel, systemd, stress-ng, btop, nvtop, ipmitool and others), each under its own free licence; `/usr/share/doc/*/copyright` in the live system. Source: <https://sources.debian.org/>
- NVIDIA Linux drivers 620.73.04 and 580.196.11: proprietary user-space files and firmware, redistributed unmodified under the [NVIDIA software licence](https://www.nvidia.com/en-us/drivers/nvidia-license/) (copy in `/opt/nvidia/*/LICENSE`), with kernel modules built from the same packages

## Site-specific files

Keep anything that belongs to a customer or employer (keys, host lists,
addresses) in `site/`. That folder and all reports are ignored by git.

## License

fieldkit's own scripts and files are under the [MIT License](LICENSE).
The third-party software listed above keeps its own licence.
