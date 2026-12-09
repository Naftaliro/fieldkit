fieldkit USB stick
==================

BOOT FROM IT (memory test)
  Boot the machine from this stick. Memtest86+ starts by itself after
  5 seconds. Works on UEFI and legacy BIOS. Turn Secure Boot off first.
  The menu is also sent to the first serial port (115200 8N1).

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

Reports are saved next to the script in toolkit/, so one stick collects
the results from every machine.
