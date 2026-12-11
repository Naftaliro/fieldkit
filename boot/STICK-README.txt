fieldkit USB stick
==================

BOOT FROM IT (memory test)
  Boot the machine from this stick. Memtest86+ starts by itself after
  5 seconds. Works on UEFI and legacy BIOS. Turn Secure Boot off first.
  The menu is also sent to the first serial port (115200 8N1).

BOOT FROM IT (CPU and GPU stress test)
  In the boot menu pick "Hardware stress test". A small Linux starts from
  the stick (the machine's disks are not touched) and opens a menu:
  full burn-in of CPU and all NVIDIA GPUs, CPU only, GPUs only, or just
  the dashboard. It shows load, temperatures, fans and power, and watches
  for GPU, memory, CPU and PCIe errors.
  Results: reports/SERIAL_DATE-TIME/report.txt on this stick, and one
  line per run in reports/hwtest-status.txt.

PLUG IT INTO A RUNNING LINUX MACHINE (network / SSH / users)
  Find the stick and mount it:
      lsblk -o NAME,SIZE,LABEL          (look for FIELDKIT)
      sudo mount /dev/sdX1 /mnt
  Then:
      sudo bash /mnt/toolkit/netfix.sh            menu
      sudo bash /mnt/toolkit/netfix.sh --quick    SSH, network, IPs at a glance
      sudo bash /mnt/toolkit/netfix.sh --setup    static IP + SSH port
      sudo bash /mnt/toolkit/netfix.sh --users    list / add / remove users
      sudo bash /mnt/toolkit/netfix.sh --help     everything else
  When done:
      sudo umount /mnt

netfix reports are saved next to the script in toolkit/, hardware test
reports in reports/, so one stick collects the results from every machine.
