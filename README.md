# fieldkit

One USB stick for bench and field work on Linux machines:

- **Boot from it** to run Memtest86+ (UEFI and legacy BIOS, x86-64; ARM64 UEFI
  starts the memory test directly).
- **Plug it into a running machine** to run `toolkit/netfix.sh`: network
  diagnosis and repair, static IP, SSH install / port, and user management.

The image is about 1 GB on the stick and under 4 MB to download.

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
- UEFI firmware settings, boot first hard disk, reboot, power off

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

The build downloads Memtest86+ from memtest.org and checks it against a pinned
SHA-256. Nothing else is fetched.

## Test

```
sudo bash tests/boot-test.sh            # boots the image in QEMU (BIOS and UEFI), screenshots in dist/boot-test/
sudo bash tests/distro-test.sh          # runs the user-management tests in containers of 7 distros
```

The container tests have no systemd or real network, so they do not cover the
static-IP setup.

## Third-party software in the image

The released image contains unmodified binaries of:

- [Memtest86+](https://www.memtest.org/) 9.10, GPL-2.0. Source: <https://www.memtest.org/download/v9.10/mt86plus_9.10.src.zip>
- [GNU GRUB](https://www.gnu.org/software/grub/), GPL-3.0-or-later, as packaged by Ubuntu. Source: <https://packages.ubuntu.com/source/grub2>

## Site-specific files

Keep anything that belongs to a customer or employer (keys, host lists,
addresses) in `site/`. That folder and all reports are ignored by git.
