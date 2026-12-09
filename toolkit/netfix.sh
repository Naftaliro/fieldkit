#!/usr/bin/env bash
# Next line: if this file picked up Windows line endings on the way here, run a clean copy.
if grep -q "$(printf '\r')" "$0" 2>/dev/null; then t=$(mktemp) && tr -d '\r' < "$0" > "$t" && NETFIX_SELF="$0" exec bash "$t" "$@"; fi #
# netfix - find and fix network problems, set up SSH, and manage users on
# Ubuntu, Debian and the RHEL family (RHEL, Rocky, AlmaLinux, CentOS Stream).
#
#   sudo bash netfix.sh                     menu: quick check, find + fix, setup, users, undo
#   sudo bash netfix.sh --quick             SSH on? network ok? IPs, static? One line per server
#   sudo bash netfix.sh --check             look only, change no config, save a report
#   sudo bash netfix.sh --auto              apply the safe fixes without asking
#   sudo bash netfix.sh --deep              --check plus a close look at the switch side
#   sudo bash netfix.sh --setup             set a static IP and the SSH port, then check
#   sudo bash netfix.sh --setup --nm        same, configuring through NetworkManager
#   sudo bash netfix.sh --setup --netplan   same, configuring through netplan (Ubuntu)
#   sudo bash netfix.sh --users             list the users (menu to add / remove in a terminal)
#   sudo bash netfix.sh --adduser NAME      add a user; --admin gives sudo, --key FILE adds SSH keys
#   sudo bash netfix.sh --deluser NAME      remove a user; --keep-home keeps files, --yes skips questions
#
# Works offline with NetworkManager or netplan. Uses only what ships with
# Ubuntu 20.04+ and RHEL / Rocky Linux 8+.
# Config is backed up to /var/backups/netfix before any change.

[ -n "${BASH_VERSION:-}" ] || { echo "Run it with bash: sudo bash netfix.sh"; exit 1; }
if ((BASH_VERSINFO[0] < 4)); then echo "Needs bash 4 or newer."; exit 1; fi

VERSION="1.5"
shopt -s nullglob

SELF="${NETFIX_SELF:-${BASH_SOURCE[0]}}"
SCRIPT_DIR=$(cd "$(dirname "$SELF")" 2>/dev/null && pwd)
HOST=$(hostname 2>/dev/null || uname -n 2>/dev/null || echo server)
STAMP=$(date +%Y%m%d-%H%M%S)
BACKUP_ROOT=/var/backups/netfix
BACKUP_DIR=""
NP_DIR=${NETFIX_NETPLAN_DIR:-/etc/netplan}
NM_CONN_DIR=${NETFIX_NM_DIR:-/etc/NetworkManager/system-connections}
NM_CONF_DIR=${NETFIX_NM_CONF_DIR:-/etc/NetworkManager/conf.d}
IFCFG_DIR=${NETFIX_IFCFG_DIR:-/etc/sysconfig/network-scripts}
SYSNET=${NETFIX_SYSNET:-/sys/class/net}
MODROOT=${NETFIX_MODROOT:-/lib/modules}
RESOLV=${NETFIX_RESOLV:-/etc/resolv.conf}
KNOWN=${NETFIX_KNOWN:-/var/lib/netfix/known-good}
SSH_PORT_NOW=""
PING_HOSTS="8.8.8.8 1.1.1.1"
REPORT=/dev/null
US=$'\x1f'
APPLIED=()
NP_APPLIED=0
SNAP=""
NP_BROKEN=0
DEEP=0
ROUND=0
SETUP_ARGS=()

OS_ID=""
OS_LIKE=""
OS_PRETTY="Linux"
IS_RHEL=0
if [ -r /etc/os-release ]; then
  # shellcheck disable=SC1091
  eval "$(. /etc/os-release 2>/dev/null; printf 'OS_ID=%q OS_LIKE=%q OS_PRETTY=%q' "${ID:-}" "${ID_LIKE:-}" "${PRETTY_NAME:-Linux}")"
fi
case " $OS_ID $OS_LIKE " in
  *" rocky "*|*" rhel "*|*" centos "*|*" almalinux "*|*" fedora "*) IS_RHEL=1 ;;
esac
if [ "$IS_RHEL" = 1 ]; then
  DNS_NAME=dl.rockylinux.org
else
  DNS_NAME=archive.ubuntu.com
fi

# ---------------------------------------------------------------- output

if [ -t 1 ]; then
  R=$'\e[31m' G=$'\e[32m' Y=$'\e[33m' C=$'\e[36m' B=$'\e[1m' N=$'\e[0m'
else
  R='' G='' Y='' C='' B='' N=''
fi

init_report() {
  local d
  for d in "$SCRIPT_DIR" /var/log/netfix /root; do
    [ -n "$d" ] || continue
    mkdir -p "$d" 2>/dev/null
    if (: > "$d/.netfix-test") 2>/dev/null; then
      rm -f "$d/.netfix-test"
      REPORT="$d/netfix-report-$HOST-$STAMP.txt"
      break
    fi
  done
  {
    echo "netfix $VERSION report for $HOST"
    echo "Date:   $(date)"
    echo "OS:     $OS_PRETTY"
    echo "Kernel: $(uname -r)"
  } > "$REPORT"
}

log()     { printf '%s\n' "$*" >> "$REPORT"; }
section() { printf '\n%s%s== %s ==%s\n' "$B" "$C" "$1" "$N"; log ""; log "== $1 =="; }
ok()      { printf '  %s[ OK ]%s %s\n' "$G" "$N" "$1"; log "  [ OK ] $1"; }
warn()    { printf '  %s[WARN]%s %s\n' "$Y" "$N" "$1"; log "  [WARN] $1"; }
bad()     { printf '  %s[FAIL]%s %s\n' "$R" "$N" "$1"; log "  [FAIL] $1"; }
info()    { printf '         %s\n' "$1"; log "         $1"; }
note()    { printf '%s\n' "$1"; log "$1"; }
verdict() { printf '\n  %s%s%s\n' "$B" "$1" "$N"; log ""; log "  $1"; }
step()    { printf '\n%s> %s%s\n' "$B" "$1" "$N"; log ""; log "> $1"; }
indent()  { sed 's/^/    /'; }

# log_cmd TITLE CMD...: put a command's output in the report only
log_cmd() {
  local t=$1; shift
  { echo "--- $t"; "$@" 2>&1 | head -n 80; } >> "$REPORT"
}

# run CMD...: show a command, run it, show and log its output
run() {
  printf '  %s$ %s%s\n' "$C" "$*" "$N"; log "  \$ $*"
  "$@" 2>&1 | tee -a "$REPORT" | indent
  return "${PIPESTATUS[0]}"
}

# ---------------------------------------------------------------- ui

UI=text
command -v whiptail >/dev/null 2>&1 && [ -t 0 ] && [ -t 1 ] && UI=whiptail

ui_size() {
  local l c
  l=$(tput lines 2>/dev/null); c=$(tput cols 2>/dev/null)
  l=${l:-24}; c=${c:-80}
  UI_H=$(( l > 30 ? 28 : l - 2 ))
  UI_W=$(( c > 90 ? 84 : c - 4 ))
}

pause() { read -r -p "Press Enter to continue..." _ </dev/tty; }

ui_msg() {
  if [ "$UI" = whiptail ]; then ui_size; whiptail --title "$1" --msgbox "$2" 12 "$UI_W"
  else printf '\n%s\n' "$2"; pause; fi
}

ui_yesno() {
  if [ "$UI" = whiptail ]; then ui_size; whiptail --title "$1" --yesno "$2" 12 "$UI_W"; return; fi
  local a; read -r -p "$2 [y/N] " a </dev/tty; [[ $a == [yY]* ]]
}

# ui_menu TITLE TEXT TAG DESC [TAG DESC]...  -> prints the picked tag
ui_menu() {
  local title=$1 text=$2 n lh t a tags=(); shift 2; n=$(( $# / 2 ))
  if [ "$UI" = whiptail ]; then
    ui_size; lh=$n; (( lh > UI_H - 8 )) && lh=$((UI_H - 8))
    whiptail --title "$title" --menu "$text" $((lh + 8)) "$UI_W" "$lh" "$@" 3>&1 1>&2 2>&3
    return
  fi
  { echo; echo "$title"; echo "$text"; } >&2
  while [ $# -gt 0 ]; do printf '  %s) %s\n' "$1" "$2" >&2; tags+=("$1"); shift 2; done
  read -r -p "> " a </dev/tty || return 1
  for t in "${tags[@]}"; do [ "$a" = "$t" ] && { printf '%s\n' "$t"; return 0; }; done
  return 1
}

# ui_checklist TITLE TEXT TAG DESC ON|OFF [...]  -> prints picked tags, one per line
ui_checklist() {
  local title=$1 text=$2 n lh i a tags=() descs=() states=(); shift 2; n=$(( $# / 3 ))
  if [ "$UI" = whiptail ]; then
    ui_size; lh=$n; (( lh > UI_H - 9 )) && lh=$((UI_H - 9))
    whiptail --title "$title" --notags --separate-output --checklist "$text" \
      $((lh + 9)) "$UI_W" "$lh" "$@" 3>&1 1>&2 2>&3
    return
  fi
  while [ $# -gt 0 ]; do tags+=("$1"); descs+=("$2"); states+=("$3"); shift 3; done
  {
    echo; echo "$title"
    for i in "${!tags[@]}"; do
      if [ "${states[$i]}" = ON ]; then a=x; else a=' '; fi
      printf '  %d) [%s] %s\n' $((i + 1)) "$a" "${descs[$i]}"
    done
    echo "Enter = do the [x] ones. Or type numbers (like: 1 3). n = none."
  } >&2
  read -r -p "> " a </dev/tty || return 1
  case $a in
    "") for i in "${!tags[@]}"; do [ "${states[$i]}" = ON ] && echo "${tags[$i]}"; done ;;
    n|N|no) return 0 ;;
    *) for i in $a; do
         [[ $i =~ ^[0-9]+$ ]] && (( i >= 1 && i <= ${#tags[@]} )) && echo "${tags[$((i - 1))]}"
       done ;;
  esac
  return 0
}

# ---------------------------------------------------------------- helpers

have()           { command -v "$1" >/dev/null 2>&1; }
svc_active()     { systemctl is-active "$1" 2>/dev/null; }
svc_exists()     { [ -n "$(systemctl list-unit-files "$1" --no-legend 2>/dev/null)" ]; }
is_ipv4()        { [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; }
can_ping()       { have ping && ping -c 2 -W 2 -q "$1" >/dev/null 2>&1; }
can_tcp()        { timeout 4 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null; }
expects_ip()     { [ "${D_DHCP[$1]}" = yes ] || [ "${D_ADDR[$1]}" != - ]; }
nm_expects_ip()  { [ "${NMC_METHOD[$1]}" = auto ] || [ "${NMC_ADDR[$1]}" != - ]; }

# Rocky Linux / RHEL uses sshd.service; Ubuntu uses ssh.service / ssh.socket.
ssh_svc_name() {
  if [ "$IS_RHEL" = 1 ]; then
    if svc_exists sshd.service || svc_exists sshd.socket; then echo sshd
    elif svc_exists ssh.service || svc_exists ssh.socket; then echo ssh
    else echo sshd; fi
  else
    if svc_exists ssh.service || svc_exists ssh.socket; then echo ssh
    elif svc_exists sshd.service || svc_exists sshd.socket; then echo sshd
    else echo ssh; fi
  fi
}

# shellcheck disable=SC2086
ip2int() { local IFS=.; set -- $1; echo $(( ($1 << 24) + ($2 << 16) + ($3 << 8) + $4 )); }
int2ip() { echo "$(( ($1 >> 24) & 255 )).$(( ($1 >> 16) & 255 )).$(( ($1 >> 8) & 255 )).$(( $1 & 255 ))"; }

# in_subnet IP CIDR
in_subnet() {
  local net=${2%/*} len=${2#*/} mask
  [ "$len" = "$2" ] && len=32
  is_ipv4 "$1" && is_ipv4 "$net" || return 1
  mask=$(( len == 0 ? 0 : (0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF ))
  (( ($(ip2int "$1") & mask) == ($(ip2int "$net") & mask) ))
}

# Interfaces that never carry the main connection (containers, VMs, VPNs).
noise_if() {
  case $1 in
    lo|docker*|br-*|virbr*|lxdbr*|lxcbr*|cni*|flannel*|cali*|veth*|vnet*|tun*|tap*|kube*|tailscale*|wg*|zt*|vxlan*|genev*|ovs-system) return 0 ;;
  esac
  return 1
}

# Is this session coming in over SSH?
on_ssh() {
  [ -n "${SSH_CONNECTION:-}" ] || [ -n "${SSH_CLIENT:-}" ] ||
    who -m 2>/dev/null | grep -qE '\([0-9a-fA-F.:]+\)'
}

# ---------------------------------------------------------------- findings

reset_findings() {
  PROBLEMS=(); ADVICE=(); MISSING=(); NM_MISSING=()
  FIX_ID=(); FIX_PRI=(); FIX_SAFE=(); FIX_DESC=(); FIX_CMD=()
}

# problem FAIL|WARN TEXT [HINT]
problem() {
  PROBLEMS+=("$1$US$2$US${3:-}")
  if [ "$1" = FAIL ]; then bad "$2"; else warn "$2"; fi
  if [ -n "${3:-}" ]; then info "-> $3"; fi
}

# add_fix ID PRIORITY SAFE DESCRIPTION CMD [ARGS...]
#   SAFE 1 = done by --auto and ticked in the menu
#   SAFE 2 = ticked in the menu, never done by --auto
#   SAFE 0 = offered, not ticked
add_fix() {
  local id=$1 pri=$2 safe=$3 desc=$4 x; shift 4
  for x in "${APPLIED[@]}" "${FIX_ID[@]}"; do [ "$x" = "$id" ] && return 0; done
  # A broken netplan file blocks every netplan change. Fix the typo first.
  if [ "$NP_BROKEN" = 1 ]; then
    case $1 in
      fix_netplan_*|fix_add_*|fix_find_gateway|fix_rename_pick|fix_mac_pick)
        safe=0; desc="$desc (after the typo is fixed)" ;;
    esac
  fi
  FIX_ID+=("$id"); FIX_PRI+=("$pri"); FIX_SAFE+=("$safe"); FIX_DESC+=("$desc")
  FIX_CMD+=("$(printf '%q ' "$@")")
}

fix_order() {
  local i
  for i in "${!FIX_ID[@]}"; do echo "${FIX_PRI[$i]} $i"; done | sort -n | awk '{print $2}'
}

# ---------------------------------------------------------------- interfaces

if_kind() {
  local n=$1 p=$SYSNET/$1 t
  t=$(cat "$p/type" 2>/dev/null)
  if [ "$n" = lo ] || [ "$t" = 772 ]; then echo loopback
  elif [ -d "$p/bonding" ]; then echo bond
  elif [ -d "$p/bridge" ]; then echo bridge
  elif [ -e "/proc/net/vlan/$n" ]; then echo vlan
  elif [ -d "$p/wireless" ] || [ -e "$p/phy80211" ]; then echo wifi
  elif [ "$t" = 32 ]; then echo infiniband
  elif [ -e "$p/device" ]; then echo ether
  else echo virtual; fi
}

scan_ifaces() {
  IF_LIST=(); PHYS=()
  declare -gA IF_KIND=() IF_MAC=() IF_DRV=() IF_UP=() IF_OPER=() IF_CARRIER=() \
              IF_SPEED=() IF_IP4=() IF_MASTER=() IF_PROBED=()
  local p n d f
  for p in "$SYSNET"/*; do
    [ -d "$p" ] || continue   # skips files like bonding_masters
    n=${p##*/}
    IF_LIST+=("$n")
    IF_KIND[$n]=$(if_kind "$n")
    IF_MAC[$n]=$(cat "$p/address" 2>/dev/null)
    d=$(readlink "$p/device/driver" 2>/dev/null); IF_DRV[$n]=${d##*/}
    d=$(readlink "$p/master" 2>/dev/null); IF_MASTER[$n]=${d##*/}
    f=$(cat "$p/flags" 2>/dev/null); IF_UP[$n]=$(( ${f:-0} & 1 ))
    IF_OPER[$n]=$(cat "$p/operstate" 2>/dev/null)
    IF_CARRIER[$n]=$(cat "$p/carrier" 2>/dev/null)
    IF_SPEED[$n]=$(cat "$p/speed" 2>/dev/null)
    IF_IP4[$n]=$(ip -4 -o addr show dev "$n" scope global 2>/dev/null | awk '{print $4}' | paste -sd, -)
    [ "${IF_KIND[$n]}" = ether ] && PHYS+=("$n")
  done
}

# Ports that are off can't tell if a cable is in. Turn them on for a few
# seconds, read the link, and turn them back off.
probe_cables() {
  local n raised=() all
  for n in "${PHYS[@]}"; do
    [ "${IF_UP[$n]}" = 1 ] && continue
    ip link set dev "$n" up 2>/dev/null && raised+=("$n")
  done
  [ ${#raised[@]} -gt 0 ] || return 0
  info "Turning on ${raised[*]} for a few seconds to look for a cable..."
  for _ in 1 2 3 4 5 6 7 8; do
    sleep 1; all=1
    for n in "${raised[@]}"; do [ "$(cat "$SYSNET/$n/carrier" 2>/dev/null)" = 1 ] || all=0; done
    [ $all = 1 ] && break
  done
  for n in "${raised[@]}"; do
    IF_CARRIER[$n]=$(cat "$SYSNET/$n/carrier" 2>/dev/null)
    IF_SPEED[$n]=$(cat "$SYSNET/$n/speed" 2>/dev/null)
    IF_PROBED[$n]=1
    ip link set dev "$n" down 2>/dev/null
  done
}

row() {
  printf '  %-15s %-12s %-8s %-6s %-6s %-18s %s\n' "$@"
  printf '  %-15s %-12s %-8s %-6s %-6s %-18s %s\n' "$@" >> "$REPORT"
}

print_iface_table() {
  local n st cab sp probed=0
  row PORT TYPE STATE CABLE SPEED MAC IPv4
  for n in "${IF_LIST[@]}"; do
    [ "${IF_KIND[$n]}" = loopback ] && continue
    case $n in veth*|cali*|tap*|vnet*) continue ;; esac
    if [ "${IF_UP[$n]}" != 1 ]; then st=off; else st=${IF_OPER[$n]:-?}; fi
    case ${IF_CARRIER[$n]} in 1) cab=yes ;; 0) cab=no ;; *) cab=- ;; esac
    if [ "${IF_PROBED[$n]:-}" = 1 ]; then cab="$cab*"; probed=1; fi
    sp=${IF_SPEED[$n]}
    if [[ $sp =~ ^[0-9]+$ ]] && (( sp > 0 )); then
      if (( sp % 1000 == 0 )); then sp="$((sp / 1000))G"; else sp="${sp}M"; fi
    else
      sp=-
    fi
    row "$n" "${IF_KIND[$n]}${IF_MASTER[$n]:+>${IF_MASTER[$n]}}" "$st" "$cab" "$sp" "${IF_MAC[$n]:--}" "${IF_IP4[$n]:--}"
  done
  [ $probed = 1 ] && info "* port was off; turned on briefly to test the cable"
}

# ---------------------------------------------------------------- checks: hardware

pci_name() {
  local s=$1 out=""
  have lspci && out=$(lspci -s "$s" 2>/dev/null | cut -d' ' -f2-)
  out=${out#*: }
  [ -n "$out" ] || out="PCI $s [$(cat "/sys/bus/pci/devices/$s/vendor" 2>/dev/null):$(cat "/sys/bus/pci/devices/$s/device" 2>/dev/null)]"
  printf '%s' "${out:0:60}"
}

check_hardware() {
  section "Network hardware"
  local d x slot cls drv mod name nets count=0 kr
  kr=$(uname -r)
  if [ ! -d "$MODROOT/$kr" ]; then
    problem FAIL "Drivers for the running kernel ($kr) are missing" "An update probably removed them."
    NEED_OLD_KERNEL=1
  fi
  for d in /sys/bus/pci/devices/*; do
    cls=$(cat "$d/class" 2>/dev/null)
    case $cls in 0x02*) ;; *) continue ;; esac
    count=$((count + 1)); slot=${d##*/}
    name=$(pci_name "$slot")
    drv=$(readlink "$d/driver" 2>/dev/null); drv=${drv##*/}
    nets=""; for x in "$d"/net/*; do nets+="${nets:+,}${x##*/}"; done
    if [ -n "$drv" ] && [ -n "$nets" ]; then
      ok "$name -> $nets ($drv)"
    elif [ -n "$drv" ]; then
      if [ -d "$d/infiniband" ]; then ok "$name ($drv, InfiniBand)"
      else problem WARN "$name has driver $drv but no port" "Look for firmware errors: dmesg | grep $drv"; fi
    else
      mod=$(modprobe -R "$(cat "$d/modalias" 2>/dev/null)" 2>/dev/null | head -n1)
      if [ -n "$mod" ]; then
        problem FAIL "$name has no driver loaded" "The $mod driver is there but not loaded."
        add_fix "modprobe-$mod" 10 1 "Load the $mod network driver" fix_modprobe "$mod"
        HW_FIX=1
      else
        problem FAIL "$name has no driver in kernel $kr" "Common after a kernel update when the card needs an add-on driver."
        NEED_OLD_KERNEL=1; NIC_NO_DRIVER=1
      fi
    fi
  done
  if [ $count -eq 0 ] && [ ${#PHYS[@]} -eq 0 ]; then
    problem FAIL "No network card found" "Check the card is seated and turned on in the BIOS."
  fi
  check_dkms
  check_kernels
  check_nic_errors
}

check_dkms() {
  have dkms || return 0
  local kr st m missing=""
  kr=$(uname -r)
  st=$(dkms status 2>/dev/null)
  [ -n "$st" ] || return 0
  log "--- dkms status"; log "$st"
  # shellcheck disable=SC2013
  for m in $(sed -E 's/[,/:].*//' <<< "$st" | sort -u); do
    grep -E "^${m}[,/]" <<< "$st" | grep -F ", $kr," | grep -q installed || missing+="${missing:+, }$m"
  done
  if [ -z "$missing" ]; then
    ok "Add-on drivers (DKMS) are built for this kernel"
  elif [ -d "$MODROOT/$kr/build" ]; then
    problem WARN "Add-on drivers not built for this kernel: $missing" "They can be rebuilt here. Takes a few minutes."
    add_fix dkms 15 "$NIC_NO_DRIVER" "Rebuild add-on drivers ($missing)" fix_dkms
    [ "$NIC_NO_DRIVER" = 1 ] && HW_FIX=1
  else
    problem WARN "Add-on drivers not built for this kernel: $missing" "Kernel headers/devel for $kr are missing, so they can't be rebuilt offline."
    [ "$NIC_NO_DRIVER" = 1 ] && NEED_OLD_KERNEL=1
  fi
}

check_kernels() {
  local kr f list newest prev
  kr=$(uname -r)
  list=$(for f in /boot/vmlinuz-*; do
    [[ $f == *-rescue-* ]] && continue
    echo "${f#/boot/vmlinuz-}"
  done | sort -V)
  newest=$(tail -n1 <<< "$list")
  prev=$(grep -vxF "$kr" <<< "$list" | tail -n1)
  info "Kernel $kr (installed: $(paste -sd' ' - <<< "$list"))"
  if [ -n "$newest" ] && [ "$newest" != "$kr" ]; then info "Kernel $newest is installed but not running yet."; fi
  if [ "$NEED_OLD_KERNEL" = 1 ]; then
    if [ -n "$prev" ]; then
      if [ "$IS_RHEL" = 1 ]; then
        ADVICE+=("Boot the older kernel $prev: reboot and pick the $prev entry (not rescue) in the GRUB menu (or run: sudo grubby --set-default /boot/vmlinuz-$prev && sudo reboot). If the network works there, the new kernel is missing the driver.")
      else
        ADVICE+=("Boot the older kernel $prev: reboot, hold Shift (or tap Esc) as it starts, pick 'Advanced options for Ubuntu', then the $prev line (not recovery). If the network works there, the new kernel is missing the driver.")
      fi
    else
      ADVICE+=("No other kernel is installed to fall back to. The card's driver has to be installed for $kr.")
    fi
  fi
}

check_nic_errors() {
  local lines drv n
  log_cmd "dmesg (network)" bash -c "dmesg | grep -iE 'eth|eno|enp|ens|ib[0-9]|mlx|link (is )?(up|down)|renamed from|firmware|watchdog|bond' | tail -n 60"
  lines=$(dmesg 2>/dev/null | grep -E 'NETDEV WATCHDOG|transmit queue [0-9]+ timed out|Detected Hardware Unit Hang|Reset adapter|tx timeout' | tail -n 5)
  [ -n "$lines" ] || return 0
  problem WARN "The kernel logged network card hangs or timeouts" "$(tail -n1 <<< "$lines" | cut -c1-140)"
  for drv in $(for n in "${PHYS[@]}"; do echo "${IF_DRV[$n]}"; done | sort -u); do
    grep -qF "$drv" <<< "$lines" &&
      add_fix "reload-$drv" 60 2 "Reset the $drv driver (unload and load it)" fix_reload_driver "$drv"
  done
}

check_infiniband() {
  local p t dev port st ph
  for p in /sys/class/infiniband/*/ports/*; do
    [ "$(cat "$p/link_layer" 2>/dev/null)" = InfiniBand ] || continue
    t=${p%/ports/*}; dev=${t##*/}; port=${p##*/}
    st=$(cat "$p/state" 2>/dev/null); ph=$(cat "$p/phys_state" 2>/dev/null)
    if [[ $st == *ACTIVE* ]]; then
      ok "InfiniBand $dev port $port is active"
    elif [[ $ph == *LinkUp* ]]; then
      problem WARN "InfiniBand $dev port $port has link but is ${st#*: }" "No subnet manager answered. opensm must run on one node or the IB switch."
    else
      info "InfiniBand $dev port $port: no link (${ph#*: })"
    fi
  done
}

# Signs of a bad cable, transceiver or switch port on ports that have link.
check_link_health() {
  local n s d cc err crc
  for n in "${PHYS[@]}"; do
    [ "${IF_CARRIER[$n]}" = 1 ] || continue
    s=${IF_SPEED[$n]}; d=$(cat "$SYSNET/$n/duplex" 2>/dev/null)
    if [ "$d" = half ]; then
      problem WARN "$n runs at half duplex" "Bad cable, or the switch port is set wrong. Expect slow, flaky connections."
    fi
    if [[ $s =~ ^[0-9]+$ ]] && (( s > 0 && s < 1000 )); then
      problem WARN "$n linked at only $s Mb/s" "Usually a damaged cable or a bad port."
    fi
    cc=$(cat "$SYSNET/$n/carrier_changes" 2>/dev/null)
    if [[ $cc =~ ^[0-9]+$ ]] && (( cc > 20 )); then
      problem WARN "$n's link went up or down $cc times since boot" "Loose cable, bad transceiver, or a flapping switch port."
    fi
    err=$(cat "$SYSNET/$n/statistics/rx_errors" 2>/dev/null)
    crc=$(cat "$SYSNET/$n/statistics/rx_crc_errors" 2>/dev/null)
    if [[ $err =~ ^[0-9]+$ ]] && (( err > 1000 )); then
      problem WARN "$n has $err receive errors (${crc:-0} CRC)" "Damaged data on the wire: cable or transceiver."
    fi
  done
}

check_interfaces() {
  section "Ports"
  probe_cables
  print_iface_table
  check_link_health
  check_infiniband
}

# ---------------------------------------------------------------- checks: config

# Reads every netplan file and prints one line per device it defines,
# and which real port (if any) that device lands on.
IFS= read -r -d '' NP_PY <<'PY'
import os, sys, glob, fnmatch
try:
    import yaml
except Exception:
    print("NOYAML")
    sys.exit(0)

sysnet = sys.argv[1]
dirs = sys.argv[2:]

def rd(p):
    try:
        with open(p) as fh:
            return fh.read().strip()
    except Exception:
        return ""

ifaces = {}
for n in sorted(os.listdir(sysnet)):
    p = os.path.join(sysnet, n)
    if not os.path.isdir(p):
        continue
    mac = rd(os.path.join(p, "bonding_slave", "perm_hwaddr")) or rd(os.path.join(p, "address"))
    dl = os.path.join(p, "device", "driver")
    drv = os.path.basename(os.path.realpath(dl)) if os.path.exists(dl) else ""
    ifaces[n] = {"mac": mac.lower(), "drv": drv, "phys": os.path.exists(os.path.join(p, "device"))}

files = {}
for d in dirs:
    for f in glob.glob(os.path.join(d, "*.yaml")):
        files[os.path.basename(f)] = f

def clean(v):
    s = " ".join(str(v).split())
    return s if s else "-"

def yes(v):
    return str(v).lower() in ("true", "yes", "on", "y")

def flat(v):
    out = []
    if isinstance(v, list):
        for a in v:
            out.extend([str(k) for k in a] if isinstance(a, dict) else [str(a)])
    elif isinstance(v, str) and v:
        out.append(v)
    return out

renderer = ""
has_nm_devs = False
devs = {}
order = []
for base in sorted(files):
    path = files[base]
    try:
        with open(path) as fh:
            doc = yaml.load(fh, Loader=yaml.BaseLoader)
    except Exception as e:
        print("ERR\t%s\t%s" % (path, clean(e)))
        continue
    net = doc.get("network") if isinstance(doc, dict) else None
    if not isinstance(net, dict):
        continue
    if net.get("renderer"):
        renderer = str(net["renderer"])
    if isinstance(net.get("nm-devices"), dict) and net["nm-devices"]:
        has_nm_devs = True
    for kind in ("ethernets", "wifis", "bonds", "bridges", "vlans"):
        sect = net.get(kind)
        if not isinstance(sect, dict):
            continue
        srend = str(sect.get("renderer") or "")
        for did, cfg in sect.items():
            if did == "renderer":
                continue
            if not isinstance(cfg, dict):
                cfg = {}
            key = (kind, str(did))
            if key not in devs:
                devs[key] = {"files": [], "cfg": {}, "rend": ""}
                order.append(key)
            d = devs[key]
            if path not in d["files"]:
                d["files"].append(path)
            d["cfg"].update(cfg)
            d["rend"] = str(cfg.get("renderer") or srend or d["rend"])

def resolve(kind, did, cfg):
    m = cfg.get("match")
    if kind in ("ethernets", "wifis") and isinstance(m, dict) and m:
        hits = []
        for n, i in ifaces.items():
            if not i["phys"]:
                continue
            if "name" in m and not fnmatch.fnmatch(n, str(m["name"])):
                continue
            if "macaddress" in m and i["mac"] != str(m["macaddress"]).lower():
                continue
            if "driver" in m:
                pats = m["driver"] if isinstance(m["driver"], list) else [m["driver"]]
                if not any(fnmatch.fnmatch(i["drv"], str(x)) for x in pats):
                    continue
            hits.append(n)
        return hits
    return [did] if did in ifaces else []

if has_nm_devs and not renderer:
    renderer = "NetworkManager"

for key in order:
    kind, did = key
    d = devs[key]
    cfg = d["cfg"]
    m = cfg.get("match") if isinstance(cfg.get("match"), dict) else {}
    gw = str(cfg.get("gateway4") or "")
    routes = cfg.get("routes") if isinstance(cfg.get("routes"), list) else []
    for r in routes:
        if isinstance(r, dict) and str(r.get("to")) in ("default", "0.0.0.0/0") and not gw:
            gw = str(r.get("via") or "")
    ns = cfg.get("nameservers")
    ns = flat(ns.get("addresses")) if isinstance(ns, dict) else []
    match = ";".join("%s=%s" % (k, ",".join(flat(v)) if isinstance(v, list) else v) for k, v in m.items())
    print("\t".join([
        "DEV", kind, clean(did), clean(",".join(d["files"])),
        clean(",".join(resolve(kind, did, cfg))), clean(match),
        "yes" if yes(cfg.get("dhcp4")) else "no",
        clean(",".join(flat(cfg.get("addresses")))), clean(gw), clean(",".join(ns)),
        clean(",".join(flat(cfg.get("interfaces")))), clean(cfg.get("link") or ""),
        clean(d["rend"] or renderer or "networkd"), "yes" if routes else "no"]))
print("RENDERER\t" + clean(renderer or "networkd"))
print("OK")
PY

read_netplan() {
  NP_FILES=(); NP_ERRS=(); NP_RENDERER=networkd; NP_PARSED=0
  D_KIND=(); D_ID=(); D_FILES=(); D_RES=(); D_MATCH=(); D_DHCP=(); D_ADDR=()
  D_GW=(); D_NS=(); D_MEM=(); D_LINK=(); D_REND=(); D_ROUTES=()
  local f line key val F
  for f in /lib/netplan/*.yaml "$NP_DIR"/*.yaml /run/netplan/*.yaml; do NP_FILES+=("$f"); done
  have python3 || return 0
  while IFS= read -r line; do
    key=${line%%$'\t'*}; val=${line#*$'\t'}
    case $key in
      ERR) NP_ERRS+=("$val") ;;
      RENDERER) NP_RENDERER=$val ;;
      OK) NP_PARSED=1 ;;
      DEV)
        IFS=$'\t' read -r -a F <<< "$val"
        D_KIND+=("${F[0]}"); D_ID+=("${F[1]}"); D_FILES+=("${F[2]}"); D_RES+=("${F[3]}")
        D_MATCH+=("${F[4]}"); D_DHCP+=("${F[5]}"); D_ADDR+=("${F[6]}"); D_GW+=("${F[7]}")
        D_NS+=("${F[8]}"); D_MEM+=("${F[9]}"); D_LINK+=("${F[10]}"); D_REND+=("${F[11]}")
        D_ROUTES+=("${F[12]}") ;;
    esac
  done < <(python3 -I -c "$NP_PY" "$SYSNET" /lib/netplan "$NP_DIR" /run/netplan 2>/dev/null)
}

# Reads NetworkManager device states and saved ethernet/bond/bridge/vlan profiles.
IFS= read -r -d '' NM_PY <<'PY'
import os, re, subprocess, sys

sysnet = sys.argv[1]

def rd(p):
    try:
        with open(p) as fh:
            return fh.read().strip()
    except Exception:
        return ""

def nm(*args):
    try:
        r = subprocess.run(["nmcli", *args], capture_output=True, text=True, timeout=15)
        return r.stdout if r.returncode == 0 else ""
    except Exception:
        return ""

def split_terse(line):
    out, cur, esc = [], [], False
    for ch in line:
        if esc:
            cur.append(ch); esc = False
        elif ch == "\\":
            esc = True
        elif ch == ":":
            out.append("".join(cur)); cur = []
        else:
            cur.append(ch)
    out.append("".join(cur))
    return out

def clean(v):
    s = " ".join(str(v).split())
    return s if s and s != "--" else "-"

def split_list(v):
    if not v or v == "--":
        return []
    return [x.strip() for x in re.split(r"[,|\s]+", v) if x.strip() and x.strip() != "--"]

ifaces = {}
for n in sorted(os.listdir(sysnet)):
    p = os.path.join(sysnet, n)
    if not os.path.isdir(p):
        continue
    mac = rd(os.path.join(p, "bonding_slave", "perm_hwaddr")) or rd(os.path.join(p, "address"))
    ifaces[n] = {"mac": mac.lower(), "phys": os.path.exists(os.path.join(p, "device"))}

net_state = nm("networking").strip() or "unknown"
print("NET\t" + clean(net_state))

act_uuid_by_dev = {}
act_dev_by_uuid = {}
for line in nm("-t", "-f", "DEVICE,UUID", "connection", "show", "--active").splitlines():
    parts = split_terse(line)
    if len(parts) >= 2 and parts[0] and parts[1]:
        act_uuid_by_dev[parts[0]] = parts[1]
        act_dev_by_uuid[parts[1]] = parts[0]

for line in nm("-t", "-f", "DEVICE,TYPE,STATE", "device").splitlines():
    parts = split_terse(line)
    if len(parts) < 3:
        continue
    dev, typ, state = parts[0], parts[1], parts[2]
    if typ not in ("ethernet", "bond", "bridge", "vlan"):
        continue
    print("\t".join(["DEV", clean(dev), clean(typ), clean(state), clean(act_uuid_by_dev.get(dev, ""))]))

fields = ",".join([
    "connection.interface-name", "connection.autoconnect", "connection.filename",
    "802-3-ethernet.mac-address", "ipv4.method", "ipv4.addresses",
    "ipv4.gateway", "ipv4.dns",
])
for line in nm("-t", "-f", "UUID,NAME,TYPE,DEVICE", "connection", "show").splitlines():
    parts = split_terse(line)
    if len(parts) < 4:
        continue
    uuid, name, typ, act_dev = parts[0], parts[1], parts[2], parts[3]
    if typ not in ("802-3-ethernet", "bond", "bridge", "vlan"):
        continue
    props = {}
    for pline in nm("-t", "-f", fields, "connection", "show", "uuid", uuid).splitlines():
        k, sep, v = pline.partition(":")
        if not sep:
            continue
        if k in props and props[k]:
            props[k] += "," + v
        else:
            props[k] = v
    iface = props.get("connection.interface-name", "").strip()
    if iface == "--":
        iface = ""
    mac = props.get("802-3-ethernet.mac-address", "").replace("\\:", ":").strip().lower()
    if mac == "--":
        mac = ""
    fname = props.get("connection.filename", "").strip()
    base = os.path.basename(fname)
    is_np_gen = fname.startswith("/run/NetworkManager/system-connections/netplan-") and not base.startswith("netplan-NM-")
    act_dev = act_dev_by_uuid.get(uuid, "") or (act_dev if act_dev != "--" else "")
    res = []
    if act_dev and act_dev in ifaces:
        res = [act_dev]
    elif iface:
        if iface in ifaces:
            res = [iface]
    elif mac:
        res = [n for n, i in ifaces.items() if i["phys"] and i["mac"] == mac]
    else:
        res = ["*"]
    method = props.get("ipv4.method", "").strip()
    addrs = split_list(props.get("ipv4.addresses", ""))
    gw = props.get("ipv4.gateway", "").strip()
    dns = split_list(props.get("ipv4.dns", ""))
    autocon = "no" if props.get("connection.autoconnect", "yes").strip().lower() in ("no", "false", "0") else "yes"
    print("\t".join([
        "CON", clean(uuid), clean(name), clean(typ), clean(iface), clean(mac),
        clean(",".join(res)), clean(method), clean(",".join(addrs)), clean(gw),
        clean(",".join(dns)), autocon, clean(act_dev), "yes" if is_np_gen else "no",
    ]))
print("OK")
PY

read_nm() {
  NM_NET_STATE=unknown; NM_DEV_LIST=()
  NMC_UUID=(); NMC_NAME=(); NMC_TYPE=(); NMC_IFACE=(); NMC_MAC=(); NMC_RES=()
  NMC_METHOD=(); NMC_ADDR=(); NMC_GW=(); NMC_DNS=(); NMC_AUTOCON=(); NMC_ACT_DEV=(); NMC_NP_GEN=()
  declare -gA NM_STATE=() NM_ACT_UUID=() NM_CFG_OF=()
  have nmcli || return 0
  [ "$(svc_active NetworkManager)" = active ] || return 0
  local line key val F dev typ state
  if have python3; then
    while IFS= read -r line; do
      key=${line%%$'\t'*}; val=${line#*$'\t'}
      case $key in
        NET) NM_NET_STATE=$val ;;
        DEV)
          IFS=$'\t' read -r -a F <<< "$val"
          NM_DEV_LIST+=("${F[0]}")
          NM_STATE[${F[0]}]=${F[2]}
          [ "${F[3]}" != - ] && NM_ACT_UUID[${F[0]}]=${F[3]} ;;
        CON)
          IFS=$'\t' read -r -a F <<< "$val"
          NMC_UUID+=("${F[0]}"); NMC_NAME+=("${F[1]}"); NMC_TYPE+=("${F[2]}")
          NMC_IFACE+=("${F[3]}"); NMC_MAC+=("${F[4]}"); NMC_RES+=("${F[5]}")
          NMC_METHOD+=("${F[6]}"); NMC_ADDR+=("${F[7]}"); NMC_GW+=("${F[8]}")
          NMC_DNS+=("${F[9]}"); NMC_AUTOCON+=("${F[10]}"); NMC_ACT_DEV+=("${F[11]}")
          NMC_NP_GEN+=("${F[12]}") ;;
      esac
    done < <(python3 -I -c "$NM_PY" "$SYSNET" 2>/dev/null)
  else
    NM_NET_STATE=$(nmcli networking 2>/dev/null)
    while IFS=: read -r dev typ state; do
      case $typ in ethernet|bond|bridge|vlan) ;; *) continue ;; esac
      NM_DEV_LIST+=("$dev")
      NM_STATE[$dev]=$state
    done < <(nmcli -t -f DEVICE,TYPE,STATE device 2>/dev/null)
  fi
}

describe_dev() {
  local i=$1 s=""
  [ "${D_DHCP[$i]}" = yes ] && s="DHCP"
  [ "${D_ADDR[$i]}" != - ] && s+="${s:+ + }${D_ADDR[$i]}"
  [ -n "$s" ] || s="no IP"
  [ "${D_GW[$i]}" != - ] && s+=", gateway ${D_GW[$i]}"
  [ "${D_MEM[$i]}" != - ] && s+=", ports ${D_MEM[$i]}"
  [ "${D_LINK[$i]}" != - ] && s+=", on ${D_LINK[$i]}"
  printf '%s' "$s"
}

describe_nm_con() {
  local i=$1 s=""
  case ${NMC_METHOD[$i]} in
    auto) s="DHCP" ;;
    manual) s="${NMC_ADDR[$i]}" ;;
    disabled) s="IPv4 off" ;;
    link-local) s="link-local" ;;
    shared) s="shared" ;;
    *) s="${NMC_METHOD[$i]}" ;;
  esac
  [ "${NMC_METHOD[$i]}" = auto ] && [ "${NMC_ADDR[$i]}" != - ] && s+=" + ${NMC_ADDR[$i]}"
  [ -n "$s" ] && [ "$s" != - ] || s="no IP"
  [ "${NMC_GW[$i]}" != - ] && s+=", gateway ${NMC_GW[$i]}"
  printf '%s' "$s"
}

check_netplan() {
  local e f out rc i n kind id res
  if [ ${#NP_FILES[@]} -eq 0 ]; then
    if [ "$(svc_active NetworkManager)" = active ]; then
      info "No netplan files in $NP_DIR (NetworkManager is active)."
    else
      problem FAIL "There are no netplan files in $NP_DIR" "Nothing tells the system how to set up the network."
    fi
  else
    info "Files: ${NP_FILES[*]}"
    for f in "${NP_FILES[@]}"; do log_cmd "$f" cat "$f"; done
  fi
  out=$(timeout 30 netplan generate 2>&1); rc=$?
  log "--- netplan generate (exit $rc)"; log "$out"
  if [ $rc -ne 0 ]; then
    NP_BROKEN=1
    local first efile eline
    first=$(grep -m1 -v '^[[:space:]]*$' <<< "$out")
    problem FAIL "The netplan config has a typo or error" "${first:0:160}"
    head -n 6 <<< "$out" | indent
    if [[ $first =~ ^(/[^:]+\.yaml):([0-9]+): ]]; then
      efile=${BASH_REMATCH[1]}; eline=${BASH_REMATCH[2]}
      ADVICE+=("Fix line $eline of $efile (spaces matter in YAML, no tabs), then run: sudo netplan apply")
      add_fix "edit-$efile" 5 2 "Open ${efile##*/} at line $eline to fix it (nano)" fix_edit_file "$efile" "$eline"
    else
      ADVICE+=("Fix the netplan error shown above, then run: sudo netplan apply")
    fi
  else
    for e in "${NP_ERRS[@]}"; do problem FAIL "Can't read ${e%%$'\t'*}" "${e#*$'\t'}"; done
    [ ${#NP_FILES[@]} -gt 0 ] && ok "The netplan config is valid"
  fi
  [[ $out == *"too open"* ]] && add_fix np-perms 90 1 "Make the netplan files private (chmod 600)" fix_netplan_perms

  if [ "$NP_PARSED" != 1 ]; then
    [ ${#NP_FILES[@]} -gt 0 ] && info "(python3-yaml is missing, so detailed config checks are skipped.)"
    return 0
  fi
  [ "$NP_RENDERER" = NetworkManager ] && NEED_NM=1
  for i in "${!D_ID[@]}"; do
    kind=${D_KIND[$i]}; id=${D_ID[$i]}; res=${D_RES[$i]}
    [ "$kind" = wifis ] && continue
    if [ "${D_REND[$i]}" = NetworkManager ]; then NEED_NM=1; else NEED_ND=1; fi
    if [ "$res" != - ]; then
      for n in ${res//,/ }; do CFG_OF[$n]=$i; done
      if [ "$res" = "$id" ]; then ok "$id: $(describe_dev "$i")"
      else ok "$id ($res): $(describe_dev "$i")"; fi
    elif [ "$kind" = ethernets ]; then
      MISSING+=("$i")
      if [ "${D_MATCH[$i]}" = - ]; then
        problem FAIL "Config is for $id, but there's no port called $id" "The port was renamed (kernel, BIOS or card change) or its driver is missing."
      else
        problem FAIL "Config is for $id (${D_MATCH[$i]}), but no port matches" "The card was swapped, or its driver is missing."
      fi
    else
      problem FAIL "$id is in the config but doesn't exist" "Applying the config creates it."
      add_fix np-apply 50 1 "Apply the netplan config" fix_netplan_apply
    fi
  done
}

check_nm() {
  NM_ANY=0
  have nmcli || return 0
  [ "$(svc_active NetworkManager)" = active ] || return 0
  local i n dev state idx cur
  if [ "$NM_NET_STATE" = disabled ]; then
    problem FAIL "NetworkManager has networking turned off"
    add_fix nm-on 12 1 "Turn networking back on (nmcli networking on)" run nmcli networking on
  fi

  # Map saved NetworkManager connections to the ports they target.
  for i in "${!NMC_UUID[@]}"; do
    [ "${NMC_NP_GEN[$i]}" = yes ] && continue
    if [ "${NMC_RES[$i]}" != - ] && [ "${NMC_RES[$i]}" != "*" ]; then
      for n in ${NMC_RES[$i]//,/ }; do
        [ -n "${CFG_OF[$n]:-}" ] && continue
        cur=${NM_CFG_OF[$n]:-}
        if [ -z "$cur" ]; then
          NM_CFG_OF[$n]=$i
        elif [ "${NMC_ACT_DEV[$i]}" = "$n" ]; then
          NM_CFG_OF[$n]=$i
        elif [ "${NMC_ACT_DEV[$cur]}" != "$n" ] && [ "${NMC_AUTOCON[$i]}" = yes ] && [ "${NMC_AUTOCON[$cur]}" != yes ]; then
          NM_CFG_OF[$n]=$i
        fi
      done
    elif [ "${NMC_RES[$i]}" = - ] && [ "${NMC_TYPE[$i]}" = 802-3-ethernet ]; then
      if [ "${NMC_AUTOCON[$i]}" = yes ] || [ "${NMC_METHOD[$i]}" = manual ]; then
        NM_MISSING+=("$i")
        if [ "${NMC_IFACE[$i]}" != - ]; then
          problem FAIL "NetworkManager profile '${NMC_NAME[$i]}' is for ${NMC_IFACE[$i]}, but there's no port called ${NMC_IFACE[$i]}" "The port was renamed (kernel, BIOS or card change) or its driver is missing."
        else
          problem FAIL "NetworkManager profile '${NMC_NAME[$i]}' (MAC ${NMC_MAC[$i]}) matches no port" "The card was swapped, or its driver is missing."
        fi
      fi
    fi
  done

  for dev in "${NM_DEV_LIST[@]}"; do
    state=${NM_STATE[$dev]}
    case $state in unmanaged|*externally*) continue ;; esac
    NM_ANY=1
    idx=${NM_CFG_OF[$dev]:-}
    if [ -n "${CFG_OF[$dev]:-}" ]; then
      # Netplan already described this port; only flag if NM left a cabled port disconnected.
      if [ "$state" = disconnected ] && [ "${IF_CARRIER[$dev]:-0}" = 1 ]; then
        problem FAIL "NetworkManager: $dev has a cable but isn't connected"
        add_fix "nm-connect-$dev" 45 1 "Connect $dev (nmcli device connect)" run nmcli device connect "$dev"
      fi
      continue
    fi
    case $state in
      connected)
        if [ -n "$idx" ]; then
          ok "NetworkManager: $dev (${NMC_NAME[$idx]}): $(describe_nm_con "$idx")"
        else
          ok "NetworkManager: $dev is connected"
        fi ;;
      disconnected)
        if [ "${IF_CARRIER[$dev]:-0}" = 1 ]; then
          problem FAIL "NetworkManager: $dev has a cable but isn't connected"
          if [ -n "$idx" ]; then
            add_fix "nm-up-$dev" 45 1 "Activate NetworkManager profile '${NMC_NAME[$idx]}' on $dev" fix_nm_up "${NMC_UUID[$idx]}" "$dev"
          else
            add_fix "nm-connect-$dev" 45 1 "Connect $dev (nmcli device connect)" run nmcli device connect "$dev"
          fi
        elif [ -n "$idx" ]; then
          info "NetworkManager: $dev (${NMC_NAME[$idx]}): $(describe_nm_con "$idx") [disconnected]"
        fi ;;
      *)
        [ -n "$idx" ] && info "NetworkManager: $dev (${NMC_NAME[$idx]}): $(describe_nm_con "$idx") [$state]" ;;
    esac
    if [ -n "$idx" ] && [ "${NMC_AUTOCON[$idx]}" != yes ] &&
       { [ "${NMC_METHOD[$idx]}" = manual ] || [ "${NMC_ACT_DEV[$idx]}" = "$dev" ]; }; then
      problem WARN "NetworkManager profile '${NMC_NAME[$idx]}' on $dev won't connect at boot (autoconnect is off)"
      add_fix "nm-autocon-${NMC_UUID[$idx]}" 46 1 "Enable autoconnect on '${NMC_NAME[$idx]}'" \
        run nmcli connection modify uuid "${NMC_UUID[$idx]}" connection.autoconnect yes
    fi
  done
}

check_ifupdown() {
  IFUPDOWN_ANY=0
  declare -gA IFUPDOWN_OF=()
  local names n
  names=$(awk '$1=="iface" && $2!="lo" {print $2}' /etc/network/interfaces /etc/network/interfaces.d/* 2>/dev/null | sed 's/:.*//' | sort -u)
  [ -n "$names" ] || return 0
  info "Old-style config in /etc/network/interfaces: $(paste -sd' ' - <<< "$names")"
  if ! have ifup; then
    problem WARN "/etc/network/interfaces has settings, but ifupdown isn't installed" "The system ignores that file now. Settings belong in $NP_DIR or NetworkManager."
    return 0
  fi
  IFUPDOWN_ANY=1
  for n in $names; do
    IFUPDOWN_OF[$n]=1
    [ -e "$SYSNET/$n" ] ||
      problem FAIL "/etc/network/interfaces uses $n, which doesn't exist" "Change it to the right port name, then: sudo systemctl restart networking"
  done
}

check_services() {
  local st en
  if [ "$NEED_ND" = 1 ]; then
    st=$(svc_active systemd-networkd)
    if [ "$st" = active ]; then
      ok "systemd-networkd is running"
    else
      en=$(systemctl is-enabled systemd-networkd 2>/dev/null)
      problem FAIL "systemd-networkd is ${st:-stopped} (${en:-unknown})" "It's the service that sets up the network from netplan."
      log_cmd "journalctl -u systemd-networkd" journalctl -b -u systemd-networkd -n 30 --no-pager
      add_fix start-networkd 30 1 "Start systemd-networkd" fix_start_service systemd-networkd
      add_fix np-apply 50 1 "Apply the netplan config" fix_netplan_apply
    fi
  fi
  if [ "$NEED_NM" = 1 ] || [ "$NM_ANY" = 1 ]; then
    if ! have nmcli; then
      problem FAIL "netplan wants NetworkManager, but it isn't installed" "Servers normally use networkd."
      add_fix np-renderer 28 2 "Switch netplan from NetworkManager to networkd" fix_netplan_renderer
    elif [ "$(svc_active NetworkManager)" != active ]; then
      problem FAIL "NetworkManager isn't running" "It needs to run to manage the network."
      add_fix start-nm 30 1 "Start NetworkManager" fix_start_service NetworkManager
    else
      ok "NetworkManager is running"
    fi
  elif [ "$NEED_ND" != 1 ] && [ ${#NP_FILES[@]} -eq 0 ] && svc_exists NetworkManager.service && [ "$(svc_active NetworkManager)" != active ]; then
    if [ "$IS_RHEL" = 1 ]; then
      problem FAIL "NetworkManager isn't running" "NetworkManager manages the network on this system, but it is stopped."
    else
      problem FAIL "NetworkManager isn't running" "No netplan config was found and NetworkManager is stopped."
    fi
    add_fix start-nm 30 1 "Start NetworkManager" fix_start_service NetworkManager
  fi
}

# Ports that no config uses, and config that points at ports that are gone.
check_unconfigured() {
  local n i id m oldmac cand safe free=() live=() pool=() uuid name
  for n in "${PHYS[@]}"; do
    [ -n "${CFG_OF[$n]:-}" ] && continue
    [ -n "${NM_CFG_OF[$n]:-}" ] && continue
    [ -n "${IF_MASTER[$n]}" ] && continue
    [ -n "${IFUPDOWN_OF[$n]:-}" ] && continue
    [ "${NM_STATE[$n]:-}" = connected ] && continue
    free+=("$n")
    [ "${IF_CARRIER[$n]}" = 1 ] && live+=("$n")
  done

  if { [ ${#MISSING[@]} -gt 0 ] || [ ${#NM_MISSING[@]} -gt 0 ]; } && [ "$HW_FIX" = 1 ]; then
    info "Fix the driver first. Port names get checked again after."
    return 0
  fi

  for i in "${MISSING[@]}"; do
    id=${D_ID[$i]}; m=${D_MATCH[$i]}; safe=0; cand=""
    pool=("${live[@]}"); [ ${#pool[@]} -gt 0 ] || pool=("${free[@]}")
    if [ ${#pool[@]} -eq 0 ]; then
      ADVICE+=("The config wants $id, but there's no free port for it. See 'Network hardware'.")
      continue
    fi
    if [ ${#pool[@]} -eq 1 ]; then
      cand=${pool[0]}
      if [ "${IF_CARRIER[$cand]}" = 1 ] || [ ${#PHYS[@]} -eq 1 ]; then safe=1; fi
      [ "$NIC_NO_DRIVER" = 1 ] && safe=0
    fi
    if [ "$m" = - ]; then
      if [ -n "$cand" ]; then
        add_fix "rename-$id" 20 $safe "Use $cand instead of $id in netplan (same IP settings)" fix_netplan_rename "$id" "$cand"
      else
        add_fix "rename-$id" 20 0 "Move $id's settings to another port (you pick)" fix_rename_pick "$id" "${pool[*]}"
      fi
    elif [[ $m == macaddress=* && $m != *";"* ]]; then
      oldmac=${m#macaddress=}
      if [ -n "$cand" ]; then
        add_fix "mac-$id" 20 $safe "Point $id at $cand (MAC ${IF_MAC[$cand]}) in netplan" fix_netplan_mac "$oldmac" "${IF_MAC[$cand]}"
      else
        add_fix "mac-$id" 20 0 "Point $id at another card (you pick)" fix_mac_pick "$oldmac" "${pool[*]}"
      fi
    else
      ADVICE+=("$id matches '$m' and no port fits. Edit ${D_FILES[$i]} by hand.")
    fi
  done

  for i in "${NM_MISSING[@]}"; do
    uuid=${NMC_UUID[$i]}; name=${NMC_NAME[$i]}; id=${NMC_IFACE[$i]}; oldmac=${NMC_MAC[$i]}
    safe=0; cand=""
    pool=("${live[@]}"); [ ${#pool[@]} -gt 0 ] || pool=("${free[@]}")
    if [ ${#pool[@]} -eq 0 ]; then
      ADVICE+=("NetworkManager profile '$name' has no free port to move to. See 'Network hardware'.")
      continue
    fi
    if [ ${#pool[@]} -eq 1 ]; then
      cand=${pool[0]}
      if [ "${IF_CARRIER[$cand]}" = 1 ] || [ ${#PHYS[@]} -eq 1 ]; then safe=1; fi
      [ "$NIC_NO_DRIVER" = 1 ] && safe=0
    fi
    if [ "$id" != - ]; then
      if [ -n "$cand" ]; then
        add_fix "nm-rename-$uuid" 20 $safe "Move NetworkManager profile '$name' from $id to $cand" fix_nm_rename "$uuid" "$cand"
      else
        add_fix "nm-rename-$uuid" 20 0 "Move NetworkManager profile '$name' to another port (you pick)" fix_nm_rename_pick "$uuid" "$name" "$id" "${pool[*]}"
      fi
    elif [ "$oldmac" != - ]; then
      if [ -n "$cand" ]; then
        add_fix "nm-mac-$uuid" 20 $safe "Point NetworkManager profile '$name' at $cand (MAC ${IF_MAC[$cand]})" fix_nm_mac "$uuid" "${IF_MAC[$cand]}" "$cand"
      else
        add_fix "nm-mac-$uuid" 20 0 "Point NetworkManager profile '$name' at another card (you pick)" fix_nm_mac_pick "$uuid" "$name" "${pool[*]}"
      fi
    fi
  done

  # The configured port has no cable, but exactly one free port does.
  if [ ${#live[@]} -eq 1 ] && [ ${#MISSING[@]} -eq 0 ] && [ ${#NM_MISSING[@]} -eq 0 ]; then
    for n in $(printf '%s\n' "${!CFG_OF[@]}" | sort); do
      i=${CFG_OF[$n]}
      [ "${IF_KIND[$n]}" = ether ] && [ "${D_KIND[$i]}" = ethernets ] && [ "${D_MATCH[$i]}" = - ] || continue
      [ "${IF_CARRIER[$n]}" = 1 ] && continue
      expects_ip "$i" || continue
      add_fix "move-$n" 25 2 "Move $n's settings to ${live[0]} (that port has the cable)" fix_netplan_rename "$n" "${live[0]}"
    done
    for n in $(printf '%s\n' "${!NM_CFG_OF[@]}" | sort); do
      i=${NM_CFG_OF[$n]}
      [ "${IF_KIND[$n]}" = ether ] && [ "${NMC_TYPE[$i]}" = 802-3-ethernet ] || continue
      [ "${IF_CARRIER[$n]}" = 1 ] && continue
      nm_expects_ip "$i" || continue
      add_fix "nm-move-$n" 25 2 "Move NetworkManager profile '${NMC_NAME[$i]}' from $n to ${live[0]} (that port has the cable)" \
        fix_nm_rename "${NMC_UUID[$i]}" "${live[0]}"
    done
  fi

  if [ ${#CFG_OF[@]} -eq 0 ] && [ ${#NM_CFG_OF[@]} -eq 0 ] && [ ${#MISSING[@]} -eq 0 ] && [ ${#NM_MISSING[@]} -eq 0 ] && [ "$NM_ANY" = 0 ] && [ "$IFUPDOWN_ANY" = 0 ]; then
    if [ ${#live[@]} -gt 0 ]; then
      problem FAIL "No port is set up in any config" "${live[0]} has a cable."
      if [ "$NEED_NM" = 1 ] || ! have netplan || { [ "$(svc_active NetworkManager)" = active ] && [ "$NEED_ND" != 1 ]; }; then
        add_fix "nm-dhcp-${live[0]}" 40 2 "Set up ${live[0]} with DHCP in NetworkManager" fix_nm_add_dhcp "${live[0]}"
      else
        add_fix "dhcp-${live[0]}" 40 2 "Set up ${live[0]} with DHCP (new file 99-netfix-dhcp.yaml)" fix_add_dhcp "${live[0]}"
      fi
    elif [ ${#PHYS[@]} -gt 0 ]; then
      problem FAIL "No port is set up, and no port has a cable" "Plug in the network cable."
    fi
  elif [ ${#MISSING[@]} -eq 0 ] && [ ${#NM_MISSING[@]} -eq 0 ]; then
    for n in "${live[@]}"; do info "$n has a cable but no config (fine if it's unused)."; done
  fi
}

check_config() {
  section "Network config"
  if have netplan || svc_exists systemd-networkd.service; then
    info "systemd-networkd: $(svc_active systemd-networkd), NetworkManager: $(svc_active NetworkManager)"
  else
    info "NetworkManager: $(svc_active NetworkManager)"
  fi
  declare -gA CFG_OF=() NM_CFG_OF=() NM_STATE=() NM_ACT_UUID=()
  read_netplan
  read_nm
  if have netplan; then
    check_netplan
  elif [ "$IS_RHEL" != 1 ]; then
    info "netplan isn't installed."
  fi
  check_nm
  check_ifupdown
  check_services
  check_unconfigured
}

# ---------------------------------------------------------------- checks: addresses and routes

read_networkd_states() {
  declare -gA ND_SETUP=()
  have networkctl || return 0
  local name setup
  while read -r _ name _ _ setup _; do
    [ -n "$setup" ] && ND_SETUP[$name]=$setup
  done < <(networkctl list --no-legend --no-pager 2>/dev/null)
}

cable_hint() {
  local x other=""
  for x in "${PHYS[@]}"; do
    [ "$x" != "$1" ] && [ "${IF_CARRIER[$x]}" = 1 ] && other+="${other:+, }$x"
  done
  if [ -n "$other" ]; then echo "Check the cable and the switch port lights. Ports that do have a cable: $other."
  else echo "Check the cable and the switch port lights. Try another cable or switch port."; fi
}

check_one_iface() {
  local n=$1 i=$2 a gw inside sl
  if [ "${IF_UP[$n]}" != 1 ]; then
    problem FAIL "$n is turned off"
    add_fix "up-$n" 35 1 "Turn on $n" run ip link set dev "$n" up
    add_fix np-apply 50 1 "Apply the netplan config" fix_netplan_apply
    [ "${IF_CARRIER[$n]}" = 0 ] && problem FAIL "$n has no link either" "$(cable_hint "$n")"
    return
  fi
  if [ "${IF_KIND[$n]}" = bond ]; then
    sl=$(cat "$SYSNET/$n/bonding/slaves" 2>/dev/null)
    if [ -z "$sl" ]; then
      problem FAIL "$n has no ports in it" "Its ports in the config: ${D_MEM[$i]}."
      add_fix np-apply 50 1 "Apply the netplan config" fix_netplan_apply
      return
    fi
  fi
  if [ "${IF_CARRIER[$n]}" != 1 ]; then
    problem FAIL "$n has no link (cable, switch port or transceiver)" "$(cable_hint "$n")"
    return
  fi
  if [ -z "${IF_IP4[$n]}" ]; then
    if [ "${D_DHCP[$i]}" = yes ] && [ "${D_ADDR[$i]}" = - ]; then
      problem FAIL "$n has link, but DHCP gave it no address" "If applying the config doesn't help, the DHCP server or the switch port's VLAN is the problem."
    else
      problem FAIL "$n has link, but its IP (${D_ADDR[$i]}) isn't set" "The config isn't applied."
    fi
    [ "${ND_SETUP[$n]:-}" = failed ] && log_cmd "networkctl status $n" networkctl status "$n" --no-pager -n 20
    add_fix np-apply 50 1 "Apply the netplan config" fix_netplan_apply
    return
  fi
  ok "$n is up with ${IF_IP4[$n]}"
  if [ "${D_ADDR[$i]}" != - ]; then
    for a in ${D_ADDR[$i]//,/ }; do
      [[ $a == *:* ]] && continue
      [[ ",${IF_IP4[$n]}," == *",$a,"* ]] ||
        problem WARN "$n should have $a (from the config) but has ${IF_IP4[$n]}"
    done
  fi
  gw=${D_GW[$i]}
  if [ "$gw" != - ] && is_ipv4 "$gw"; then
    inside=0
    for a in ${IF_IP4[$n]//,/ }; do in_subnet "$gw" "$a" && inside=1; done
    [ $inside = 1 ] ||
      problem FAIL "Gateway $gw isn't inside $n's network (${IF_IP4[$n]})" "Typo in the address, the /prefix or the gateway in ${D_FILES[$i]}."
  fi
}

check_one_nm_iface() {
  local n=$1 i=$2 a gw inside uuid name
  uuid=${NMC_UUID[$i]}; name=${NMC_NAME[$i]}
  if [ "${IF_UP[$n]}" != 1 ]; then
    problem FAIL "$n is turned off"
    add_fix "up-$n" 35 1 "Turn on $n" run ip link set dev "$n" up
    add_fix "nm-up-$n" 45 1 "Activate NetworkManager profile '$name' on $n" fix_nm_up "$uuid" "$n"
    [ "${IF_CARRIER[$n]}" = 0 ] && problem FAIL "$n has no link either" "$(cable_hint "$n")"
    return
  fi
  if [ "${IF_CARRIER[$n]}" != 1 ]; then
    problem FAIL "$n has no link (cable, switch port or transceiver)" "$(cable_hint "$n")"
    return
  fi
  if [ -z "${IF_IP4[$n]}" ]; then
    if [ "${NMC_METHOD[$i]}" = auto ] && [ "${NMC_ADDR[$i]}" = - ]; then
      problem FAIL "$n has link, but DHCP gave it no address" "If reconnecting doesn't help, the DHCP server or the switch port's VLAN is the problem."
    else
      problem FAIL "$n has link, but its IP (${NMC_ADDR[$i]}) isn't set" "NetworkManager profile '$name' isn't active."
    fi
    add_fix "nm-up-$n" 45 1 "Activate NetworkManager profile '$name' on $n" fix_nm_up "$uuid" "$n"
    return
  fi
  ok "$n is up with ${IF_IP4[$n]}"
  if [ "${NMC_ADDR[$i]}" != - ]; then
    for a in ${NMC_ADDR[$i]//,/ }; do
      [[ $a == *:* ]] && continue
      if [[ ",${IF_IP4[$n]}," != *",$a,"* ]]; then
        problem WARN "$n should have $a (from NetworkManager profile '$name') but has ${IF_IP4[$n]}"
        add_fix "nm-up-$n" 45 2 "Reapply NetworkManager profile '$name' on $n" fix_nm_up "$uuid" "$n"
      fi
    done
  fi
  gw=${NMC_GW[$i]}
  if [ "$gw" != - ] && is_ipv4 "$gw"; then
    inside=0
    for a in ${IF_IP4[$n]//,/ }; do in_subnet "$gw" "$a" && inside=1; done
    [ $inside = 1 ] ||
      problem FAIL "Gateway $gw isn't inside $n's network (${IF_IP4[$n]})" "Typo in the address, the /prefix or the gateway in NetworkManager profile '$name'."
  fi
}

check_addressing() {
  section "Addresses"
  read_networkd_states
  local n i
  for n in $(printf '%s\n' "${!CFG_OF[@]}" | sort); do
    i=${CFG_OF[$n]}
    if expects_ip "$i"; then
      check_one_iface "$n" "$i"
    elif [ -n "${IF_MASTER[$n]}" ]; then
      if [ "${IF_CARRIER[$n]}" = 1 ]; then ok "$n (in ${IF_MASTER[$n]}) has link"
      else problem WARN "$n (in ${IF_MASTER[$n]}) has no link" "$(cable_hint "$n")"; fi
    fi
  done
  for n in $(printf '%s\n' "${!NM_CFG_OF[@]}" | sort); do
    [ -n "${CFG_OF[$n]:-}" ] && continue
    i=${NM_CFG_OF[$n]}
    if nm_expects_ip "$i"; then
      check_one_nm_iface "$n" "$i"
    elif [ -n "${IF_MASTER[$n]}" ]; then
      if [ "${IF_CARRIER[$n]}" = 1 ]; then ok "$n (in ${IF_MASTER[$n]}) has link"
      else problem WARN "$n (in ${IF_MASTER[$n]}) has no link" "$(cable_hint "$n")"; fi
    fi
  done
  # Ports run by ifupdown or wildcard NetworkManager connections
  for n in "${PHYS[@]}"; do
    [ -n "${CFG_OF[$n]:-}" ] && continue
    [ -n "${NM_CFG_OF[$n]:-}" ] && continue
    [ -n "${IF_MASTER[$n]}" ] && continue
    if [ -n "${IF_IP4[$n]}" ]; then
      ok "$n has ${IF_IP4[$n]}"
    elif [ "${IF_CARRIER[$n]}" = 1 ] && { [ -n "${IFUPDOWN_OF[$n]:-}" ] || [[ ${NM_STATE[$n]:-unmanaged} != unmanaged ]]; }; then
      problem FAIL "$n has a cable but no IP address"
      [[ ${NM_STATE[$n]:-unmanaged} != unmanaged ]] &&
        add_fix "nm-connect-$n" 45 1 "Connect $n (nmcli device connect)" run nmcli device connect "$n"
    fi
  done
  for n in "${IF_LIST[@]}"; do
    noise_if "$n" && continue
    [ -n "${IF_IP4[$n]}" ] && V_HAS_IP=1
  done
  [ "$V_HAS_IP" = 1 ] || problem FAIL "No port has an IP address"
}

# The gateway doesn't answer (or --deep was asked for). Work out whether the
# port hears anything, who else is on the wire, and what the switch says.
#   gateway_deep_dive GATEWAY PORT fail|ok
gateway_deep_dive() {
  local gw=$1 dev=$2 failing=$3 st rx0 rx1 d a ip len mask net bc i nb=0 nbl=""
  local cap="" vl="" mine=0 other="" lldp name port pvid found=0 askers=0
  info "Looking closer at $dev (about 15 seconds)..."
  st=$SYSNET/$dev/statistics
  rx0=$(cat "$st/rx_packets" 2>/dev/null)
  a=${IF_IP4[$dev]%%,*}; ip=${a%/*}; len=${a#*/}

  # Poke every address on this network so anything alive shows up in ARP.
  if is_ipv4 "$ip" && have ping; then
    if ! [[ $len =~ ^[0-9]+$ ]] || (( len < 24 || len > 30 )); then len=24; fi
    mask=$(( (0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF ))
    net=$(( $(ip2int "$ip") & mask )); bc=$(( net | (~mask & 0xFFFFFFFF) ))
    for (( i = net + 1; i < bc; i++ )); do
      ping -c 1 -W 1 -q "$(int2ip "$i")" >/dev/null 2>&1 &
    done
    wait
  fi
  while read -r d; do
    [ "$d" = "$ip" ] && continue
    nb=$((nb + 1)); (( nb <= 4 )) && nbl+="${nbl:+, }$d"
  done < <(ip -4 neigh show dev "$dev" 2>/dev/null | awk '/lladdr/ && /REACHABLE|DELAY|PROBE/ {print $1}')

  # Listen to what's on the cable.
  if have tcpdump; then
    cap=$(timeout 10 tcpdump -l -nn -e -c 80 -i "$dev" arp and not ether src "${IF_MAC[$dev]}" 2>/dev/null)
    log "--- tcpdump arp on $dev"; log "$cap"
    vl=$(grep -oE 'vlan [0-9]+' <<< "$cap" | sort | uniq -c | sort -rn | awk 'NR==1 {print $3}')
    while read -r d; do
      [ -n "$d" ] && [ "$d" != "$ip" ] || continue
      if in_subnet "$d" "$a"; then mine=$((mine + 1)); else other+="${other:+, }$d"; fi
    done < <(grep -oE 'tell [0-9.]+' <<< "$cap" | awk '{print $2}' | sort -u | head -n 10)
  fi
  rx1=$(cat "$st/rx_packets" 2>/dev/null)

  info "Machines that answered on $dev's network: $nb${nbl:+ ($nbl)}"
  [ -n "$other" ] && info "Other networks heard on this cable: $other"
  if [ -n "$vl" ]; then
    problem FAIL "Traffic on $dev's cable arrives tagged for VLAN $vl" "The switch port is a trunk. Make it a normal (access) port, or give this server a VLAN $vl interface."
    found=1
  elif [ "$failing" = fail ] && [ -n "$other" ] && [ $mine -eq 0 ] && [ $nb -eq 0 ]; then
    problem FAIL "This cable is on a different network than the server's settings ($a)" "Heard $other. The switch port moved to another VLAN, or the cable moved. Compare with the working machine."
    found=1
  fi
  # Are the neighbours hunting for the gateway too? Then this whole corner of
  # the network is cut off from the router, not just this server.
  askers=$(grep -F "who-has $gw tell" <<< "$cap" | grep -oE 'tell [0-9.]+' | sort -u | wc -l)
  askers=$((askers + 0))
  if [ "$failing" = fail ] && [ $found = 0 ] && (( askers >= 2 )); then
    problem FAIL "$askers other machines on this cable are also looking for the gateway" "This switch port, or the switch it's on, looks cut off from the router. Move the cable to a port next to a machine that works."
    found=1
  fi
  if [ "$failing" = fail ] && [ $found = 0 ]; then
    if [[ $rx0 =~ ^[0-9]+$ && $rx1 =~ ^[0-9]+$ ]] && (( rx1 == rx0 )) && [ -z "$cap" ]; then
      problem FAIL "$dev has link but hears nothing from the switch" "The switch port is blocked (port security, err-disabled, spanning tree) or the cable/transceiver is bad one way."
    elif [ $nb -gt 0 ]; then
      problem FAIL "Other machines answer ($nbl), but gateway $gw doesn't" "Either the gateway address is wrong, or this switch port can't reach the router. If a working machine uses the same gateway, it's the port: move the cable."
    else
      problem FAIL "Nothing on $dev's network answers at all" "The port is probably in the wrong VLAN, or blocked on the switch."
    fi
  fi

  if [ -r "/proc/net/bonding/$dev" ]; then
    log_cmd "/proc/net/bonding/$dev" cat "/proc/net/bonding/$dev"
    if grep -q '802.3ad' "/proc/net/bonding/$dev" && grep -qi 'partner mac address: 00:00:00:00:00:00' "/proc/net/bonding/$dev"; then
      problem FAIL "$dev uses LACP, but the switch isn't answering it" "The switch ports need a matching LACP port-channel."
    fi
  fi

  if have tcpdump; then
    info "Asking the switch to name itself (up to 35 seconds)..."
    lldp=$(timeout 35 tcpdump -l -nn -v -c 1 -i "$dev" ether proto 0x88cc 2>/dev/null)
    log "--- LLDP on $dev"; log "$lldp"
    name=$(sed -nE 's/.*System Name TLV[^:]*: (.*)/\1/p' <<< "$lldp" | head -n1)
    port=$(sed -nE 's/.*Port Description TLV[^:]*: (.*)/\1/p' <<< "$lldp" | head -n1)
    [ -n "$port" ] || port=$(sed -nE 's/.*Subtype Interface Name \([0-9]+\): (.*)/\1/p' <<< "$lldp" | head -n1)
    pvid=$(sed -nE 's/.*port vlan id \(PVID\): ([0-9]+).*/\1/p' <<< "$lldp" | head -n1)
    if [ -n "$name$port$pvid" ]; then
      info "Plugged into switch ${name:-?}, port ${port:-?}${pvid:+, VLAN $pvid}"
    else
      info "The switch didn't name itself (LLDP is off)."
    fi
  fi

  log_cmd "ip -s link show $dev" ip -s link show dev "$dev"
  log_cmd "ip neigh" ip neigh
  if have ethtool; then
    log_cmd "ethtool $dev" ethtool "$dev"
    log_cmd "ethtool -i $dev" ethtool -i "$dev"
    log_cmd "ethtool -S $dev (errors)" bash -c "ethtool -S '$dev' | grep -iE 'err|drop|crc|discard|miss' | grep -v ': 0\$'"
  fi

  if [ "$failing" = fail ]; then
    add_fix "bounce-$dev" 65 1 "Reset $dev (off, on, apply config again)" fix_bounce "$dev"
    ADVICE+=("Swap test: at the switch, swap this server's cable with the working machine's. If the problem moves to the other machine, the switch port is the cause. If it stays here, it's this server's cable or card.")
    ADVICE+=("Run 'sudo bash netfix.sh --deep' on the working machine too, and compare the switch, VLAN and gateway lines (or send both reports).")
  fi
}

# Things that let ping work but still break SSH: jumbo frames the switch
# drops, and another machine using the same IP.
check_path() {
  local gw=$1 dev=$2 mtu ip
  mtu=$(cat "$SYSNET/$dev/mtu" 2>/dev/null)
  if [[ $mtu =~ ^[0-9]+$ ]] && (( mtu > 1500 )) &&
     ! ping -M "do" -s $((mtu - 28)) -c 2 -W 2 -q "$gw" >/dev/null 2>&1; then
    problem WARN "Big packets (MTU $mtu on $dev) don't reach the gateway" "The switch port isn't set for jumbo frames. SSH connects and then hangs. Set MTU 1500 or fix the switch."
  fi
  ip=${IF_IP4[$dev]%%,*}; ip=${ip%/*}
  if have arping && [ -n "$ip" ]; then
    arping -D -q -c 2 -w 3 -I "$dev" "$ip" >/dev/null 2>&1
    if [ $? -eq 1 ]; then
      problem FAIL "Another machine is using this server's IP ($ip)" "Two machines on one IP makes connections drop at random. Find the other one, or change this IP."
    fi
  fi
}

check_routing() {
  section "Route out"
  local get gw dev via cfg_gw="" nm_gw="" nm_gw_dev="" nm_gw_uuid="" i n
  get=$(ip -4 route get 8.8.8.8 2>&1 | head -n1)
  log "--- ip route"; log "$(ip -4 route 2>&1)"; log "--- ip route get 8.8.8.8"; log "$get"
  if [ -z "$get" ] || [[ $get == *nreachable* || $get == *rror* || $get == *RTNETLINK* ]]; then
    problem FAIL "No route out (no default gateway)" "This is what makes ping say 'Network is unreachable'."
    for i in "${!D_ID[@]}"; do
      [ "${D_GW[$i]}" != - ] && cfg_gw+="${cfg_gw:+, }${D_GW[$i]} (${D_ID[$i]})"
    done
    for n in $(printf '%s\n' "${!NM_CFG_OF[@]}" | sort); do
      i=${NM_CFG_OF[$n]}
      if [ "${NMC_GW[$i]}" != - ]; then
        nm_gw+="${nm_gw:+, }${NMC_GW[$i]} (${NMC_NAME[$i]} on $n)"
        nm_gw_dev=$n; nm_gw_uuid=${NMC_UUID[$i]}
      fi
    done
    if [ "$V_HAS_IP" != 1 ]; then
      info "-> Nothing has an IP yet. Fix that first (above)."
    elif [ -n "$cfg_gw" ]; then
      info "-> The netplan config has gateway $cfg_gw, but it isn't active."
      add_fix np-apply 50 1 "Apply the netplan config" fix_netplan_apply
    elif [ -n "$nm_gw" ]; then
      info "-> NetworkManager has gateway $nm_gw, but it isn't active."
      add_fix "nm-up-$nm_gw_dev" 45 1 "Reapply NetworkManager config on $nm_gw_dev" fix_nm_up "$nm_gw_uuid" "$nm_gw_dev"
    else
      info "-> No gateway is set in the config, and DHCP didn't give one."
      for n in "${IF_LIST[@]}"; do
        noise_if "$n" && continue
        [ -n "${IF_IP4[$n]}" ] && [ "${IF_KIND[$n]}" != infiniband ] || continue
        add_fix "find-gw-$n" 70 2 "Look for a working gateway on $n and save it" fix_find_gateway "$n"
        break
      done
    fi
    return
  fi
  V_ROUTE=1
  gw=$(sed -nE 's/.* via ([0-9.]+).*/\1/p' <<< "$get")
  dev=$(sed -nE 's/.* dev ([^ ]+).*/\1/p' <<< "$get")
  GW_DEV=$dev
  if [ -z "$gw" ]; then
    ok "Traffic goes straight out $dev (no gateway)"
    V_GW_OK=1
    return
  fi
  GW=$gw
  ok "Default gateway is $gw on $dev"
  via=$(ip -4 route get "$gw" 2>/dev/null | sed -nE '1s/.* dev ([^ ]+).*/\1/p')
  if [ -n "$via" ] && [ "$via" != "$dev" ]; then
    problem FAIL "Traffic to the gateway goes out $via instead of $dev" "Another network (often Docker or a VM bridge) uses the same addresses."
  fi
  if can_ping "$gw"; then
    ok "Gateway $gw answers"
    V_GW_OK=1
    check_path "$gw" "$dev"
    [ "$DEEP" = 1 ] && gateway_deep_dive "$gw" "$dev" ok
  else
    have ping || can_tcp "$gw" 80
    if [[ $(ip neigh show "$gw" dev "$dev" 2>/dev/null) == *lladdr* ]]; then
      ok "Gateway $gw is there (it just ignores ping)"
      V_GW_OK=1
    else
      problem FAIL "Gateway $gw doesn't answer" "Wrong gateway or VLAN, or the switch or router is down."
      gateway_deep_dive "$gw" "$dev" fail
      return
    fi
  fi
}

dns_servers() {
  local s=""
  if have resolvectl && [ "$(svc_active systemd-resolved)" = active ]; then
    s=$(resolvectl dns 2>/dev/null | sed -E 's/^[^:]*:[[:space:]]*//' | tr ' ' '\n' | grep -E '^[0-9a-fA-F.:%]+$' | sort -u | paste -sd' ' -)
  fi
  [ -n "$s" ] || s=$(awk '$1=="nameserver" && $2!="127.0.0.53" {print $2}' "$RESOLV" 2>/dev/null | paste -sd' ' -)
  if [ -z "$s" ] && have nmcli && [ "$(svc_active NetworkManager)" = active ]; then
    s=$(nmcli -t -f IP4.DNS device show 2>/dev/null | cut -d: -f2- | tr ',| ' '\n' | grep -E '^[0-9.]+$' | sort -u | paste -sd' ' -)
  fi
  printf '%s' "$s"
}

uses_resolved() {
  local target
  target=$(readlink -f "$RESOLV" 2>/dev/null)
  [[ $target == */systemd/resolve/* ]] && return 0
  grep -qE '^[[:space:]]*nameserver[[:space:]]+127\.0\.0\.53\b' "$RESOLV" 2>/dev/null && return 0
  [ "$(systemctl is-enabled systemd-resolved 2>/dev/null)" = enabled ] && return 0
  return 1
}

check_dns() {
  local servers target
  servers=$(dns_servers)
  target=$(readlink -f "$RESOLV" 2>/dev/null)
  log "--- $RESOLV -> $target"; log "$(cat "$RESOLV" 2>&1)"
  info "DNS servers: ${servers:-none}"
  if timeout 8 getent ahostsv4 "$DNS_NAME" >/dev/null 2>&1; then
    ok "Name lookup works ($DNS_NAME)"
    V_DNS=1
    return
  fi
  if [ ! -s "$RESOLV" ]; then
    problem FAIL "/etc/resolv.conf is missing or empty"
    if svc_exists systemd-resolved.service && { uses_resolved || [ "$IS_RHEL" != 1 ]; }; then
      add_fix resolv-link 55 1 "Point /etc/resolv.conf back at systemd-resolved" fix_resolv_link
    elif have nmcli && [ "$(svc_active NetworkManager)" = active ]; then
      add_fix nm-resolv 55 1 "Ask NetworkManager to rebuild /etc/resolv.conf" run nmcli general reload
    fi
  fi
  if svc_exists systemd-resolved.service && uses_resolved && [ "$(svc_active systemd-resolved)" != active ]; then
    problem FAIL "systemd-resolved (DNS) isn't running"
    add_fix start-resolved 54 1 "Start systemd-resolved" fix_start_service systemd-resolved
  fi
  if [ "$V_ROUTE" != 1 ]; then
    info "Name lookup fails too. Expected until there's a route."
  elif [ -z "$servers" ]; then
    problem FAIL "No DNS servers are set" "Set DNS in NetworkManager or netplan, or get them from DHCP."
    if [ "$V_INET" = 1 ] && [ -n "$GW_DEV" ]; then
      if [ -n "${CFG_OF[$GW_DEV]:-}" ]; then
        add_fix dns-public 75 0 "Use public DNS (1.1.1.1, 8.8.8.8) on $GW_DEV" fix_add_dns "$GW_DEV"
      elif [ -n "${NM_CFG_OF[$GW_DEV]:-}" ] || [ -n "${NM_ACT_UUID[$GW_DEV]:-}" ]; then
        add_fix dns-public 75 0 "Use public DNS (1.1.1.1, 8.8.8.8) on $GW_DEV (NetworkManager)" fix_nm_add_dns "$GW_DEV"
      fi
    fi
  elif [ "$V_INET" = 1 ]; then
    problem FAIL "DNS servers ($servers) don't answer" "Use your site's DNS servers, or check the firewall."
  else
    problem WARN "Name lookup fails" "Could be the same block that stops the internet."
  fi
}

check_internet() {
  section "Internet and DNS"
  local h
  if [ "$V_ROUTE" != 1 ]; then
    info "Skipped the internet test: no route out."
  else
    have ping || info "ping isn't installed; testing with TCP instead."
    for h in $PING_HOSTS; do
      if can_ping "$h"; then ok "Ping $h works"; V_INET=1; break; fi
    done
    if [ "$V_INET" != 1 ]; then
      if can_tcp 1.1.1.1 443 || can_tcp 8.8.8.8 443; then
        ok "The internet works over TCP (ping is blocked)"
        V_INET=1
      elif [ "$V_GW_OK" = 1 ]; then
        problem FAIL "The gateway works, but the internet doesn't answer" "The block is past this machine: router, firewall or proxy. Many HPC networks block outside traffic on purpose."
      else
        info "No internet either. Fix the gateway first."
      fi
    fi
  fi
  check_dns
}

ssh_port() {
  local p=""
  if have sshd; then
    p=$(sshd -T 2>/dev/null | awk '$1=="port" {print $2; exit}')
  fi
  [ -n "$p" ] || p=$(grep -hiE '^[[:space:]]*Port[[:space:]]+[0-9]+' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | awk '{print $2; exit}')
  echo "${p:-22}"
}

ssh_banner() { timeout 5 bash -c "exec 3<>/dev/tcp/$1/$2 && head -c 4 <&3" 2>/dev/null; }

firewalld_zone_for_ssh() {
  local z=""
  if [ -n "${GW_DEV:-}" ]; then
    z=$(firewall-cmd --get-zone-of-interface="$GW_DEV" 2>/dev/null)
  fi
  [ -n "$z" ] || z=$(firewall-cmd --get-default-zone 2>/dev/null)
  printf '%s' "$z"
}

firewalld_allows_ssh() {
  local port=$1 z=$2
  local -a zarg=()
  [ -n "$z" ] && zarg=(--zone="$z")
  [ "$(firewall-cmd "${zarg[@]}" --get-target 2>/dev/null)" = ACCEPT ] && return 0
  firewall-cmd "${zarg[@]}" --query-port="$port/tcp" >/dev/null 2>&1 && return 0
  if firewall-cmd "${zarg[@]}" --query-service=ssh >/dev/null 2>&1; then
    if [ "$port" = 22 ] || firewall-cmd --info-service=ssh 2>/dev/null | grep -qw "${port}/tcp"; then
      return 0
    fi
  fi
  firewall-cmd "${zarg[@]}" --list-rich-rules 2>/dev/null | grep -qE "port=\"$port\"[[:space:]]+protocol=\"tcp\".*accept" && return 0
  return 1
}

selinux_ssh_port_allowed() {
  local port=$1 line tok lo hi
  [ "$port" = 22 ] && return 0
  have semanage || return 2
  line=$(semanage port -l -n 2>/dev/null | awk '$1=="ssh_port_t" && $2=="tcp" {for (i=3;i<=NF;i++) print $i}')
  [ -n "$line" ] || return 1
  for tok in ${line//,/ }; do
    if [[ $tok == *-* ]]; then
      lo=${tok%-*}; hi=${tok#*-}
      [[ $lo =~ ^[0-9]+$ && $hi =~ ^[0-9]+$ ]] && (( port >= lo && port <= hi )) && return 0
    elif [ "$tok" = "$port" ]; then
      return 0
    fi
  done
  return 1
}

# The less obvious reasons people can't get in over SSH.
check_ssh_more() {
  local port=$1 svc=$2 b ip="" n cfg la a f s st banned log cnt pub=0 seen=0
  if [ "$(systemctl is-enabled "$svc" 2>/dev/null)" = disabled ] && [ "$(systemctl is-enabled "${svc}.socket" 2>/dev/null)" != enabled ]; then
    problem WARN "SSH isn't set to start at boot"
    add_fix enable-ssh 81 1 "Start SSH at every boot" run systemctl enable "$svc"
  fi

  # Does it really answer? First on localhost, then on the real address.
  if [ "$V_SSH" = 1 ]; then
    b=$(ssh_banner 127.0.0.1 "$port")
    if [[ $b == SSH-* ]]; then
      ok "SSH answers on this machine (port $port)"
      for n in "${IF_LIST[@]}"; do
        noise_if "$n" && continue
        if [ -n "${IF_IP4[$n]}" ]; then ip=${IF_IP4[$n]%%,*}; ip=${ip%/*}; break; fi
      done
      if [ -n "$ip" ]; then
        b=$(ssh_banner "$ip" "$port")
        if [[ $b == SSH-* ]]; then ok "SSH answers on $ip too"
        else problem FAIL "SSH answers on localhost but not on $ip" "A ListenAddress line in /etc/ssh/sshd_config or a firewall rule is in the way."; fi
      fi
    else
      problem FAIL "SSH is running but doesn't answer on port $port" "Check the Port and ListenAddress lines in /etc/ssh/sshd_config."
      add_fix restart-ssh 80 2 "Restart the SSH server" fix_start_ssh
    fi
  fi

  if have sshd; then
    cfg=$(sshd -T 2>/dev/null)
    # shellcheck disable=SC2013
    for la in $(awk '$1=="listenaddress" {print $2}' <<< "$cfg"); do
      seen=1
      a=${la%:*}; a=${a#\[}; a=${a%\]}
      case $a in
        0.0.0.0|::|"") pub=1; continue ;;
        127.*|::1) continue ;;
      esac
      pub=1
      ip -o addr show 2>/dev/null | grep -qF " $a/" ||
        problem FAIL "sshd is told to listen on $a, but this machine doesn't have that address" "Fix or remove the ListenAddress line in /etc/ssh/sshd_config. Common after an IP change."
    done
    if [ $seen = 1 ] && [ $pub = 0 ]; then
      problem FAIL "sshd only listens on localhost" "Remove the ListenAddress line in /etc/ssh/sshd_config, then: sudo systemctl restart $svc"
    fi
    s=$(grep -E '^(allowusers|allowgroups|denyusers|denygroups) ' <<< "$cfg" | paste -sd';' -)
    [ -n "$s" ] && info "Login limits in sshd_config: $s"
    grep -q '^passwordauthentication no' <<< "$cfg" && info "Password logins are off (keys only)."
  fi

  for f in /etc/nologin /run/nologin; do
    [ -e "$f" ] || continue
    problem FAIL "Logins are blocked for everyone except root ($f exists)" "Left over from a shutdown, or the boot never finished (often a stuck mount). It says: $(head -c 100 "$f" 2>/dev/null | tr '\n' ' ')"
    add_fix "nologin-$f" 83 2 "Remove $f so users can log in" run rm -f "$f"
  done

  s=$(grep -vE '^[[:space:]]*(#|$)' /etc/hosts.deny 2>/dev/null | grep -iE 'sshd|ALL' | head -n 3 | paste -sd';' -)
  [ -n "$s" ] && problem WARN "/etc/hosts.deny blocks some SSH clients" "$s"

  if have fail2ban-client && [ "$(svc_active fail2ban)" = active ]; then
    banned=$(fail2ban-client status sshd 2>/dev/null | awk -F: '/Currently banned/ {gsub(/[^0-9]/, "", $2); print $2}')
    if [[ $banned =~ ^[0-9]+$ ]] && (( banned > 0 )); then
      problem WARN "fail2ban is blocking $banned address(es) from SSH" "A user who mistyped a password may be banned. List: sudo fail2ban-client status sshd   Unban: sudo fail2ban-client set sshd unbanip IP"
    fi
  fi

  if ! { have ufw && ufw status 2>/dev/null | grep -q '^Status: active'; } &&
     ! { have firewall-cmd && [ "$(svc_active firewalld)" = active ]; }; then
    if have iptables; then
      s=$(iptables -S 2>/dev/null)
      if grep -q '^-P INPUT DROP' <<< "$s" &&
         ! grep -E '^-A INPUT.*-j ACCEPT' <<< "$s" | grep -qE "dports? [0-9,:]*\b$port\b|^-A INPUT -j ACCEPT"; then
        problem WARN "iptables drops incoming traffic and has no rule for SSH (port $port)" "Allow it: sudo iptables -I INPUT -p tcp --dport $port -j ACCEPT"
      fi
      grep -q '^-P OUTPUT DROP' <<< "$s" &&
        problem WARN "iptables drops outgoing traffic by default" "That can block ping, DNS and updates. See: sudo iptables -S OUTPUT"
    fi
    if have nft && nft list ruleset 2>/dev/null | grep -q 'hook input.*policy drop'; then
      info "nftables drops incoming traffic by default. Check it allows port $port: sudo nft list ruleset"
    fi
  fi

  log=$(timeout 20 journalctl -u ssh -u sshd --since "-2 hours" --no-pager -o cat 2>/dev/null | tail -n 3000)
  if [ -n "$log" ]; then
    { echo "--- sshd log, last 2 hours (tail)"; tail -n 40 <<< "$log"; } >> "$REPORT"
    cnt=$(grep -cE 'Failed password|Invalid user' <<< "$log")
    if (( cnt > 200 )); then
      problem WARN "$cnt failed SSH logins in the last 2 hours" "Someone is guessing passwords. fail2ban or key-only logins stop this."
    fi
    grep -qE 'drop connection|MaxStartups' <<< "$log" &&
      problem WARN "SSH turned connections away because too many were waiting (MaxStartups)" "Often a password-guessing flood. Real users see 'connection reset'."
  fi

  for s in sssd nslcd winbind; do
    svc_exists "$s.service" || continue
    [ "$(systemctl is-enabled "$s" 2>/dev/null)" = enabled ] || continue
    st=$(svc_active "$s")
    [ "$st" = active ] && continue
    problem FAIL "$s (network user accounts) is ${st:-stopped}" "Users from LDAP or AD can't log in until it runs."
    add_fix "start-$s" 82 1 "Restart $s" run systemctl restart "$s"
  done
}

check_ssh() {
  section "SSH"
  local svc port listen out rc z se_rc
  svc=$(ssh_svc_name)
  if ! svc_exists "${svc}.service" && ! svc_exists "${svc}.socket"; then
    info "No SSH server is installed."
    return
  fi
  port=$(ssh_port)
  SSH_PORT_NOW=$port
  listen=$(ss -Hltn 2>/dev/null | awk '{print $4}' | grep -E ":$port\$" | head -n1)
  if [ "$(svc_active "$svc")" = active ] || [ "$(svc_active "${svc}.socket")" = active ]; then
    ok "SSH server ($svc) is running${listen:+ (listening on $listen)}"
  else
    V_SSH=0
    problem FAIL "SSH server ($svc) isn't running"
    add_fix start-ssh 80 1 "Start the SSH server ($svc)" fix_start_ssh
  fi
  if have sshd; then
    out=$(sshd -t 2>&1); rc=$?
    if [ $rc -ne 0 ] && [[ $out != *"privilege separation"* ]]; then
      problem FAIL "SSH config has an error" "$(head -n1 <<< "$out")"
      [[ $out == *"no hostkeys"* ]] && add_fix ssh-keys 78 1 "Make new SSH host keys" run ssh-keygen -A
    fi
  fi
  if have getenforce && [ "$(getenforce 2>/dev/null)" = Enforcing ] && [ "$port" != 22 ]; then
    selinux_ssh_port_allowed "$port"; se_rc=$?
    if [ $se_rc -eq 0 ]; then
      ok "SELinux allows SSH on port $port"
    elif [ $se_rc -eq 1 ]; then
      problem FAIL "SELinux blocks SSH on port $port (not labeled ssh_port_t)" "sshd can't bind to port $port while SELinux is Enforcing."
      add_fix "selinux-ssh-$port" 79 1 "Allow SSH on port $port in SELinux" fix_selinux_ssh_port "$port"
    else
      warn "SELinux is Enforcing and SSH uses non-standard port $port (install policycoreutils-python-utils to check/allow it with semanage)"
    fi
  fi
  if have firewall-cmd && [ "$(svc_active firewalld)" = active ]; then
    z=$(firewalld_zone_for_ssh)
    if firewalld_allows_ssh "$port" "$z"; then
      ok "Firewall (firewalld${z:+, zone $z}) allows SSH (port $port)"
    else
      problem WARN "Firewall (firewalld${z:+, zone $z}) is on and may block SSH (port $port)"
      add_fix firewalld-ssh 85 2 "Allow SSH (port $port) through the firewall (firewalld)" fix_firewalld_ssh "$port" "$z"
    fi
  elif have ufw && ufw status 2>/dev/null | grep -q '^Status: active'; then
    if ufw status 2>/dev/null | grep -qiE "^(22|$port|22/tcp|$port/tcp|openssh)[[:space:]].*ALLOW"; then
      ok "Firewall (ufw) allows SSH"
    else
      problem WARN "Firewall (ufw) is on and may block SSH"
      add_fix ufw-ssh 85 2 "Allow SSH through the firewall (ufw)" fix_ufw_ssh "$port"
    fi
  fi
  check_ssh_more "$port" "$svc"
}

# Is this disk a USB stick or other removable drive?
is_removable_disk() {
  local d=$1
  [ "$(cat "/sys/block/$d/removable" 2>/dev/null)" = 1 ] && return 0
  [[ $(readlink -f "/sys/block/$d" 2>/dev/null) == */usb* ]] && return 0
  dmesg 2>/dev/null | grep -qF "[$d] Attached SCSI removable disk"
}

# Prints "<errors on real disks> <errors on USB sticks>".
count_disk_errors() {
  local line d n=0 usb=0
  while IFS= read -r line; do
    d=$(grep -oE '(sd[a-z]+|vd[a-z]+|nvme[0-9]+n[0-9]+)' <<< "$line" | head -n1)
    case $d in nvme*) ;; *) d=${d%%[0-9]*} ;; esac
    if [ -n "$d" ] && is_removable_disk "$d"; then usb=$((usb + 1)); else n=$((n + 1)); fi
  done < <(dmesg 2>/dev/null | grep -E 'I/O error|EXT4-fs error|XFS .*(error|corrupt)|Medium Error')
  echo "$n $usb"
}

# Server trouble that looks like a network or SSH problem from outside.
check_health() {
  local s usb dev mp type opts lvl pct mnt tot avail load cpus
  if [ -r /proc/mounts ] && awk '$2=="/" {print $4}' /proc/mounts | tail -n1 | grep -qE '(^|,)ro(,|$)'; then
    problem FAIL "The main disk is read-only" "Linux does this after disk errors. Nothing can be saved, and logins break."
    ADVICE+=("Read-only disk: run 'dmesg | grep -i error', then reboot. It may run a disk check (fsck/xfs_repair). If the errors come back, the disk is failing.")
  fi
  while read -r pct mnt; do
    pct=${pct%\%}
    [[ $pct =~ ^[0-9]+$ ]] && (( pct >= 95 )) &&
      problem WARN "Disk $mnt has used ${pct}% of its file slots (inodes)" "Too many small files. New files can't be made even though space looks free."
  done < <(df -Pi / /var /tmp /home 2>/dev/null | awk 'NR>1 {print $5, $6}' | sort -u -k2)

  if have findmnt && [ -r /etc/fstab ]; then
    while read -r dev mp type opts _; do
      [[ -z $mp || $dev == \#* || $type == swap || $mp == none || $mp == swap || $opts == *noauto* ]] && continue
      findmnt -n "$mp" >/dev/null 2>&1 && continue
      lvl=WARN; [[ $mp == /home* ]] && lvl=FAIL
      problem $lvl "$mp is in /etc/fstab but isn't mounted ($type)" "If home folders live there, SSH keys stop working and users can't log in."
      add_fix "mount-$mp" 88 2 "Mount $mp" run mount "$mp"
    done < /etc/fstab
  fi

  s=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | head -n 8 | paste -sd' ' -)
  [ -n "$s" ] && problem WARN "Services that failed: $s" "Details: systemctl status NAME"

  s=$(dmesg 2>/dev/null | grep 'Out of memory: Killed process' | tail -n1)
  [ -n "$s" ] && problem WARN "The server ran out of memory and killed programs" "${s:0:140}"
  read -r s usb < <(count_disk_errors)
  if (( s > 0 )); then
    problem WARN "The kernel logged $s disk errors" "A disk may be failing. See: dmesg | grep -iE 'I/O error|EXT4-fs error|XFS'"
  fi
  (( usb > 0 )) && info "Ignored $usb disk errors from USB sticks (usually a stick pulled out without unmounting)."

  if [ -r /proc/meminfo ]; then
    tot=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo); avail=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
    if [[ $tot =~ ^[0-9]+$ && $avail =~ ^[0-9]+$ ]] && (( avail * 20 < tot )); then
      problem WARN "Almost out of memory ($((avail / 1024)) MB left)" "SSH logins can hang. See what uses it: top"
    fi
  fi
  if [ -r /proc/loadavg ]; then
    load=$(cut -d. -f1 /proc/loadavg); cpus=$(nproc 2>/dev/null || echo 1)
    if [[ $load =~ ^[0-9]+$ ]] && (( load > cpus * 4 )); then
      problem WARN "Very high load ($load on $cpus cores)" "The server is swamped, so SSH can time out. See what's running: top"
    fi
  fi
}

check_extras() {
  section "Other"
  local pct mnt line changes past n cur clean_cmd
  check_health
  if have dnf; then clean_cmd="sudo dnf clean all"; else clean_cmd="sudo apt clean"; fi
  while read -r pct mnt; do
    pct=${pct%\%}
    [[ $pct =~ ^[0-9]+$ ]] && (( pct >= 95 )) &&
      problem WARN "Disk $mnt is ${pct}% full" "Full disks break logins and services. To free space: sudo journalctl --vacuum-size=200M; $clean_cmd"
  done < <(df -P / /var /tmp /home 2>/dev/null | awk 'NR>1 {print $5, $6}' | sort -u -k2)

  changes=""
  if [ -r /var/log/dpkg.log ] || [ -r /var/log/dpkg.log.1 ]; then
    changes=$(zcat -f /var/log/dpkg.log.1 /var/log/dpkg.log 2>/dev/null |
      grep -E ' (install|upgrade|remove) ' |
      grep -E ' (linux-image|linux-modules|netplan|systemd:|network-manager|ifupdown|openssh-server|mlnx|dkms|linux-firmware)' |
      tail -n 6 | awk '{print $1, $3, $4, $6}')
  elif [ -r /var/log/dnf.rpm.log ] || [ -r /var/log/dnf.rpm.log.1 ]; then
    changes=$(cat /var/log/dnf.rpm.log.1 /var/log/dnf.rpm.log 2>/dev/null |
      grep -E ' (Installed|Upgraded|Reinstalled|Downgraded|Erase|Removed): ' |
      grep -iE ': (kernel|NetworkManager|systemd|openssh|firewalld|dkms|linux-firmware|kmod-|mlnx|selinux-policy)' |
      tail -n 6 | awk '{print substr($1,1,10), $3, $4}')
  elif have rpm; then
    changes=$(rpm -qa --last 2>/dev/null |
      grep -iE '^(kernel|NetworkManager|systemd|openssh|firewalld|dkms|linux-firmware|kmod-|mlnx|selinux-policy)' |
      head -n 6)
  fi
  if [ -n "$changes" ]; then
    info "Recent package changes:"
    while IFS= read -r line; do info "  $line"; done <<< "$changes"
  fi

  past=$(timeout 20 journalctl -u systemd-networkd --since "-30 days" -o cat --no-pager 2>/dev/null |
    grep -oE 'DHCPv4 address [0-9.]+/[0-9]+' | awk '{print $3}' | uniq | tail -n 4)
  if [ -z "$past" ] && svc_exists NetworkManager.service; then
    past=$(timeout 20 journalctl -u NetworkManager --since "-30 days" -o cat --no-pager 2>/dev/null |
      grep -oE 'dhcp4.*address[= ][0-9.]+' | sed -E 's/.*address[= ]//' | uniq | tail -n 4)
  fi
  if [ -n "$past" ]; then
    info "DHCP addresses seen lately: $(paste -sd' ' - <<< "$past")"
    cur=""; for n in "${IF_LIST[@]}"; do cur+=",${IF_IP4[$n]:-}"; done
    if ! ip -4 -o addr show scope global 2>/dev/null | grep -q dynamic; then
      info "That was before. This server uses a static IP now."
    elif [ "$(sort -u <<< "$past" | wc -l)" -gt 1 ]; then
      problem WARN "The DHCP address changed recently" "Users may be trying the old one. A DHCP reservation or a static IP stops this."
    elif [[ $cur != *",$(tail -n1 <<< "$past"),"* && $cur != *",$(tail -n1 <<< "$past")" && $cur != *",$(tail -n1 <<< "$past")/"* ]]; then
      info "Last DHCP address was $(tail -n1 <<< "$past"). Users probably connect to that."
    fi
  fi

  svc_exists systemd-networkd.service &&
    log_cmd "journal: networkd warnings this boot" journalctl -b -u systemd-networkd -p warning --no-pager -n 30
  log_cmd "journal: NetworkManager warnings this boot" journalctl -b -u NetworkManager -p warning --no-pager -n 30
  log_cmd "ip addr" ip addr
  log_cmd "ip -d link" ip -d link
  log_cmd "ip rule" ip rule
  log_cmd "lspci (network)" bash -c "lspci -nnk 2>/dev/null | grep -A3 -iE 'ethernet|network|infiniband'"
  have networkctl && log_cmd "networkctl" networkctl list --no-pager
  if have nmcli; then
    log_cmd "nmcli device status" nmcli device status
    log_cmd "nmcli connection show" nmcli connection show
  fi
  if have firewall-cmd && [ "$(svc_active firewalld)" = active ]; then
    log_cmd "firewalld active zones" firewall-cmd --get-active-zones
    log_cmd "firewalld list-all" firewall-cmd --list-all
  fi
  if have getenforce; then
    log_cmd "SELinux" getenforce
    have semanage && log_cmd "SELinux ssh_port_t" bash -c "semanage port -l 2>/dev/null | grep ssh_port_t"
  fi
}

# Remember the settings from the last run where everything worked, and say so
# when they drift (a changed SSH port or IP is easy to miss).
check_known_good() {
  local dev=$GW_DEV n ip gw k v was changed=0 fails=0 p
  if [ -z "$dev" ]; then
    for n in "${IF_LIST[@]}"; do
      noise_if "$n" && continue
      if [ -n "${IF_IP4[$n]}" ]; then dev=$n; break; fi
    done
  fi
  ip=""; gw=$GW
  if [ -n "$dev" ]; then
    ip=${IF_IP4[$dev]:-}; ip=${ip%%,*}
    if [ -z "$gw" ] && [ -n "${CFG_OF[$dev]:-}" ]; then gw=${D_GW[${CFG_OF[$dev]}]}; fi
    if [ -z "$gw" ] && [ -n "${NM_CFG_OF[$dev]:-}" ]; then gw=${NMC_GW[${NM_CFG_OF[$dev]}]}; fi
  fi
  [ "$gw" = - ] && gw=""
  if [ -r "$KNOWN" ]; then
    declare -A was=()
    while IFS='=' read -r k v; do [ -n "$k" ] && was[$k]=$v; done < "$KNOWN"
    if [ -n "${was[ssh_port]:-}" ] && [ -n "$SSH_PORT_NOW" ] && [ "${was[ssh_port]}" != "$SSH_PORT_NOW" ]; then
      problem WARN "The SSH port is $SSH_PORT_NOW. It was ${was[ssh_port]} when this server last passed (${was[date]:-?})" "If the router forwards ${was[ssh_port]}, people outside can't get in."
      changed=1
    fi
    if [ -n "${was[ip]:-}" ] && [ -n "$ip" ] && [ "${was[ip]}" != "$ip" ]; then
      problem WARN "The IP is $ip. It was ${was[ip]} when this server last passed (${was[date]:-?})" "Users and router port-forwards may still point at the old one."
      changed=1
    fi
    if [ -n "${was[gateway]:-}" ] && [ -n "$gw" ] && [ "${was[gateway]}" != "$gw" ]; then
      problem WARN "The gateway is $gw. It was ${was[gateway]} when this server last passed (${was[date]:-?})"
      changed=1
    fi
    [ $changed = 0 ] && info "Settings match the last good run (${was[date]:-?})."
  fi
  for p in "${PROBLEMS[@]}"; do [[ $p == FAIL* ]] && fails=$((fails + 1)); done
  if [ "$V_INET" = 1 ] && [ "$V_GW_OK" = 1 ] && [ $fails -eq 0 ] && [ -n "$ip" ]; then
    mkdir -p "${KNOWN%/*}" 2>/dev/null
    {
      echo "date=$(date '+%F %H:%M')"
      echo "port=$dev"
      echo "ip=$ip"
      echo "gateway=$gw"
      echo "ssh_port=$SSH_PORT_NOW"
    } > "$KNOWN" 2>/dev/null && info "Saved these as the known-good settings."
  fi
}

summary() {
  section "Summary"
  local p lvl txt n ips="" fails=0 warns=0
  if [ "$NP_BROKEN" = 1 ] && [ "$V_ROUTE" != 1 ]; then verdict "A netplan file has a typo, so the network config can't load."
  elif [ "$V_HAS_IP" != 1 ]; then verdict "No port has an IP address, so nothing can connect."
  elif [ "$V_ROUTE" != 1 ]; then verdict "There's an IP but no gateway. That's the 'Network is unreachable' error."
  elif [ "$V_GW_OK" != 1 ]; then verdict "The gateway ($GW) doesn't answer. Check the cable, switch port, VLAN or router."
  elif [ "$V_INET" != 1 ]; then verdict "The local network works, the internet doesn't. The block is past this machine."
  elif [ "$V_DNS" != 1 ]; then verdict "The internet works, but name lookups (DNS) don't."
  else verdict "The network works."; fi
  for n in "${IF_LIST[@]}"; do
    noise_if "$n" && continue
    [ -n "${IF_IP4[$n]}" ] && ips+="${ips:+   }$n ${IF_IP4[$n]}"
  done
  [ -n "$ips" ] && note "  IPs: $ips"
  [ "$V_SSH" = 0 ] && note "  The SSH server isn't running."
  note ""
  for p in "${PROBLEMS[@]}"; do
    IFS=$US read -r lvl txt _ <<< "$p"
    if [ "$lvl" = FAIL ]; then fails=$((fails + 1)); bad "$txt"; else warns=$((warns + 1)); warn "$txt"; fi
  done
  [ $((fails + warns)) -eq 0 ] && ok "No problems found"
  if [ ${#ADVICE[@]} -gt 0 ]; then
    note ""; note "  Do by hand:"
    for p in "${ADVICE[@]}"; do note "  - $p"; done
  fi
}

diagnose() {
  reset_findings
  V_HAS_IP=0 V_ROUTE=0 V_GW_OK=0 V_INET=0 V_DNS=0 V_SSH=1 GW="" GW_DEV=""
  NEED_OLD_KERNEL=0 NIC_NO_DRIVER=0 HW_FIX=0 NEED_ND=0 NEED_NM=0 NM_ANY=0 IFUPDOWN_ANY=0 NP_BROKEN=0
  ROUND=$((ROUND + 1))
  log ""; log "################ Check $ROUND at $(date '+%F %T')"
  section "System"
  info "$OS_PRETTY, up $(uptime -p 2>/dev/null | sed 's/^up //')"
  scan_ifaces
  check_hardware
  check_interfaces
  check_config
  check_addressing
  check_routing
  check_internet
  check_ssh
  check_extras
  check_known_good
  summary
}

# ---------------------------------------------------------------- fixes

backup_config() {
  [ -n "$BACKUP_DIR" ] && return 0
  BACKUP_DIR="$BACKUP_ROOT/$STAMP"
  mkdir -p "$BACKUP_DIR" || { bad "Can't make $BACKUP_DIR"; BACKUP_DIR=""; return 1; }
  if [ -d "$NP_DIR" ]; then
    mkdir -p "$BACKUP_DIR/netplan"
    cp -a "$NP_DIR"/. "$BACKUP_DIR/netplan/" 2>/dev/null
  fi
  if [ -d "$NM_CONN_DIR" ]; then
    mkdir -p "$BACKUP_DIR/nm-connections"
    cp -a "$NM_CONN_DIR"/. "$BACKUP_DIR/nm-connections/" 2>/dev/null
  fi
  if [ -d "$NM_CONF_DIR" ]; then
    mkdir -p "$BACKUP_DIR/nm-conf.d"
    cp -a "$NM_CONF_DIR"/. "$BACKUP_DIR/nm-conf.d/" 2>/dev/null
  fi
  if [ -d "$IFCFG_DIR" ]; then
    local f any=0
    for f in "$IFCFG_DIR"/ifcfg-* "$IFCFG_DIR"/route-*; do
      [ -f "$f" ] || continue
      [ "${f##*/}" = ifcfg-lo ] && continue
      [ $any = 0 ] && { mkdir -p "$BACKUP_DIR/network-scripts"; any=1; }
      cp -a "$f" "$BACKUP_DIR/network-scripts/" 2>/dev/null
    done
  fi
  cp -P "$RESOLV" "$BACKUP_DIR/resolv.conf" 2>/dev/null
  info "Saved the current config to $BACKUP_DIR"
}

snapshot_netplan() {
  SNAP=$(mktemp -d "${TMPDIR:-/tmp}/netfix-snap.XXXXXX") || return 1
  cp -a "$NP_DIR"/. "$SNAP"/ 2>/dev/null
  return 0
}

rollback_netplan() {
  [ -n "$SNAP" ] && [ -d "$SNAP" ] || return 1
  rm -f "$NP_DIR"/*.yaml
  cp -a "$SNAP"/. "$NP_DIR"/
  timeout 30 netplan generate >/dev/null 2>&1
  info "Put the old netplan files back."
}

wait_for_route() {
  local t
  for t in $(seq 1 "${1:-15}"); do
    ip -4 route show default 2>/dev/null | grep -q . && { info "Default route is up after ${t}s."; return 0; }
    sleep 1
  done
  info "Still no default route after ${1:-15}s."
  return 1
}

fix_netplan_apply() {
  have netplan || return 0
  if [ "$NP_APPLIED" = 1 ]; then info "Already applied."; return 0; fi
  run timeout 120 netplan apply
  local rc=$?
  NP_APPLIED=1
  wait_for_route 15
  return $rc
}

# Check a config edit before applying it. Undo it if netplan rejects it.
apply_netplan_checked() {
  local out
  if ! out=$(timeout 30 netplan generate 2>&1); then
    bad "netplan rejects the new config:"
    head -n 5 <<< "$out" | indent; log "$out"
    rollback_netplan
    return 1
  fi
  NP_APPLIED=0
  fix_netplan_apply
}

fix_netplan_rename() {
  local old=$1 new=$2 f hit=0
  backup_config || return 1
  snapshot_netplan
  for f in "$NP_DIR"/*.yaml; do
    OLD=$old perl -ne '$h = 1 if /(?<![\w.-])\Q$ENV{OLD}\E(?![\w.-])/; END { exit !$h }' "$f" || continue
    OLD=$old NEW=$new perl -pi -e 's/(?<![\w.-])\Q$ENV{OLD}\E(?![\w.-])/$ENV{NEW}/g' "$f" || continue
    hit=1; info "Changed $old to $new in $f"
  done
  [ $hit = 1 ] || { bad "Didn't find $old in $NP_DIR"; return 1; }
  apply_netplan_checked
}

fix_netplan_mac() {
  local old=$1 new=$2 f hit=0
  backup_config || return 1
  snapshot_netplan
  for f in "$NP_DIR"/*.yaml; do
    grep -qiF "$old" "$f" || continue
    OLD=$old NEW=$new perl -pi -e 's/\Q$ENV{OLD}\E/$ENV{NEW}/gi' "$f" || continue
    hit=1; info "Changed MAC $old to $new in $f"
  done
  [ $hit = 1 ] || { bad "Didn't find $old in $NP_DIR"; return 1; }
  apply_netplan_checked
  info "If the port name doesn't change to the config's name, reboot once."
}

pick_port() { # TEXT "PORT PORT..."
  local c items=() cab
  for c in $2; do
    if [ "${IF_CARRIER[$c]}" = 1 ]; then cab="cable: yes"; else cab="cable: no"; fi
    items+=("$c" "$cab   ${IF_MAC[$c]}   ${IF_DRV[$c]}")
  done
  ui_menu "Pick a port" "$1" "${items[@]}"
}

fix_rename_pick() {
  local p
  p=$(pick_port "Which port should get $1's settings?" "$2") || return 1
  fix_netplan_rename "$1" "$p"
}

fix_mac_pick() {
  local p
  p=$(pick_port "Which card should the config use?" "$2") || return 1
  fix_netplan_mac "$1" "${IF_MAC[$p]}"
}

fix_nm_up() {
  local uuid=$1 dev=${2:-} rc
  if [ -n "$dev" ] && [ "${IF_KIND[$dev]:-}" = ether ]; then
    run nmcli connection up uuid "$uuid" ifname "$dev"; rc=$?
  else
    run nmcli connection up uuid "$uuid"; rc=$?
  fi
  [ $rc -eq 0 ] && wait_for_route 15
  return $rc
}

fix_nm_rename() {
  local uuid=$1 new=$2
  backup_config || return 1
  run nmcli connection modify uuid "$uuid" connection.interface-name "$new" 802-3-ethernet.mac-address "" || return 1
  fix_nm_up "$uuid" "$new"
}

fix_nm_rename_pick() {
  local uuid=$1 name=$2 old=$3 ports=$4 p
  p=$(pick_port "Which port should get NetworkManager profile '$name' (was $old)?" "$ports") || return 1
  fix_nm_rename "$uuid" "$p"
}

fix_nm_mac() {
  local uuid=$1 newmac=$2 dev=$3
  backup_config || return 1
  run nmcli connection modify uuid "$uuid" 802-3-ethernet.mac-address "$newmac" connection.interface-name "$dev" || return 1
  fix_nm_up "$uuid" "$dev"
}

fix_nm_mac_pick() {
  local uuid=$1 name=$2 ports=$3 p
  p=$(pick_port "Which card should NetworkManager profile '$name' use?" "$ports") || return 1
  fix_nm_mac "$uuid" "${IF_MAC[$p]}" "$p"
}

fix_nm_add_dhcp() {
  local dev=$1
  backup_config || return 1
  if [ "${NM_STATE[$dev]:-}" = unmanaged ]; then
    mkdir -p "$NM_CONF_DIR"
    printf '[keyfile]\nunmanaged-devices=none\n' > "$NM_CONF_DIR/99-netfix-managed.conf"
    run nmcli general reload
    run nmcli device set "$dev" managed yes
  fi
  run nmcli connection add type ethernet con-name "netfix-dhcp-$dev" ifname "$dev" \
    connection.autoconnect yes ipv4.method auto || return 1
  run nmcli connection up "netfix-dhcp-$dev" ifname "$dev"
  local rc=$?
  [ $rc -eq 0 ] && wait_for_route 15
  return $rc
}

nm_uuid_for_dev() {
  local dev=$1 idx=${NM_CFG_OF[$1]:-}
  if [ -n "${NM_ACT_UUID[$dev]:-}" ]; then printf '%s' "${NM_ACT_UUID[$dev]}"
  elif [ -n "$idx" ]; then printf '%s' "${NMC_UUID[$idx]}"; fi
}

fix_nm_add_dns() {
  local dev=$1 uuid
  uuid=$(nm_uuid_for_dev "$dev")
  [ -n "$uuid" ] || { bad "Couldn't find a NetworkManager profile for $dev"; return 1; }
  backup_config || return 1
  run nmcli connection modify uuid "$uuid" ipv4.dns "1.1.1.1,8.8.8.8" ipv4.ignore-auto-dns yes || return 1
  run nmcli device reapply "$dev" || fix_nm_up "$uuid" "$dev"
}

fix_netplan_renderer() {
  local f
  backup_config || return 1
  snapshot_netplan
  for f in "$NP_DIR"/*.yaml; do
    grep -q 'renderer:[[:space:]]*NetworkManager' "$f" || continue
    perl -pi -e 's/renderer:\s*NetworkManager/renderer: networkd/g' "$f" && info "Changed the renderer to networkd in $f"
  done
  apply_netplan_checked
}

fix_netplan_perms() {
  local f
  for f in "$NP_DIR"/*.yaml; do run chmod 600 "$f"; done
}

# write_dropin NAME KIND ID BODY: add a small netplan file next to the others
write_dropin() {
  local f="$NP_DIR/99-netfix-$1.yaml"
  backup_config || return 1
  mkdir -p "$NP_DIR"
  snapshot_netplan
  {
    echo "# Added by netfix on $(date '+%F %T'). Delete this file to undo."
    echo "network:"
    echo "  version: 2"
    echo "  $2:"
    echo "    \"$3\":"
    printf '%s\n' "$4"
  } > "$f"
  chmod 600 "$f"
  info "Wrote $f"
  apply_netplan_checked
}

fix_add_dhcp() { write_dropin dhcp ethernets "$1" "      dhcp4: true"; }

# Open a broken netplan file at the bad line. The next check sees the result.
fix_edit_file() {
  local ed
  backup_config || return 1
  if have nano; then ed="nano"; elif have vi; then ed="vi"; else bad "No editor found (nano or vi)."; return 1; fi
  info "Opening $1 at line $2. Save and quit when done (nano: Ctrl+O, Enter, Ctrl+X)."
  sleep 2
  "$ed" "+$2" "$1" </dev/tty >/dev/tty
}

fix_add_dns() {
  local i=${CFG_OF[$1]}
  write_dropin dns "${D_KIND[$i]}" "${D_ID[$i]}" "      nameservers:
        addresses: [1.1.1.1, 8.8.8.8]"
}

# Try the usual gateway addresses on this port's network. Keep the first one
# that gets to the internet.
fix_find_gateway() {
  local n=$1 a c len mask net bc found="" body i uuid cands=()
  declare -A seen=()
  for a in ${IF_IP4[$n]//,/ }; do
    len=${a#*/}
    (( len <= 30 )) || continue
    mask=$(( (0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF ))
    net=$(( $(ip2int "${a%/*}") & mask )); bc=$(( net | (~mask & 0xFFFFFFFF) ))
    cands+=("$(int2ip $((net + 1)))" "$(int2ip $((bc - 1)))")
  done
  while read -r c; do cands+=("$c"); done < <(ip -4 neigh show dev "$n" 2>/dev/null | awk '/lladdr/ {print $1}')
  for c in "${cands[@]}"; do
    [ -n "${seen[$c]:-}" ] && continue; seen[$c]=1
    [[ ",${IF_IP4[$n]}," == *",$c/"* ]] && continue
    info "Trying $c..."
    ip route replace default via "$c" dev "$n" 2>/dev/null || continue
    if can_ping 8.8.8.8 || can_ping 1.1.1.1 || can_tcp 1.1.1.1 443; then found=$c; break; fi
    ip route del default via "$c" dev "$n" 2>/dev/null
  done
  if [ -z "$found" ]; then bad "No working gateway found on $n"; return 1; fi
  ok "Gateway $found works"
  i=${CFG_OF[$n]:-}
  if [ -n "$i" ]; then
    if [ "${D_ROUTES[$i]}" = yes ]; then
      body="      gateway4: $found"
    else
      body="      routes:
        - to: 0.0.0.0/0
          via: $found"
    fi
    write_dropin gateway "${D_KIND[$i]}" "${D_ID[$i]}" "$body"
    return
  fi
  uuid=$(nm_uuid_for_dev "$n")
  if [ -n "$uuid" ]; then
    backup_config || return 1
    run nmcli connection modify uuid "$uuid" ipv4.gateway "$found" ipv4.never-default no || return 1
    run nmcli device reapply "$n" || fix_nm_up "$uuid" "$n"
    return
  fi
  warn "It works until reboot. Add gateway $found to this port's config to keep it."
  return 0
}

fix_bounce() {
  local dev=$1 uuid
  run ip neigh flush dev "$dev"
  run ip link set dev "$dev" down
  sleep 2
  run ip link set dev "$dev" up
  sleep 6
  if [ -n "${CFG_OF[$dev]:-}" ]; then
    NP_APPLIED=0
    fix_netplan_apply
  elif have nmcli && [ "$(svc_active NetworkManager)" = active ]; then
    uuid=$(nm_uuid_for_dev "$dev")
    if [ -n "$uuid" ]; then fix_nm_up "$uuid" "$dev"
    else run nmcli device connect "$dev"; wait_for_route 15; fi
  else
    NP_APPLIED=0
    fix_netplan_apply
  fi
}

fix_start_service() {
  local s=$1
  [ "$(systemctl is-enabled "$s" 2>/dev/null)" = masked ] && run systemctl unmask "$s"
  run systemctl enable "$s"
  run systemctl restart "$s"
}

fix_start_ssh() {
  local svc
  svc=$(ssh_svc_name)
  if systemctl is-enabled "${svc}.socket" >/dev/null 2>&1; then run systemctl restart "${svc}.socket"
  else fix_start_service "$svc"; fi
}

fix_ufw_ssh() {
  if [ "$1" = 22 ]; then run ufw allow OpenSSH || run ufw allow 22/tcp
  else run ufw allow "$1/tcp"; fi
}

fix_firewalld_ssh() {
  local port=$1 z=${2:-}
  local -a zarg=()
  [ -n "$z" ] && zarg=(--zone="$z")
  if [ "$port" = 22 ]; then
    run firewall-cmd --permanent "${zarg[@]}" --add-service=ssh || return 1
  else
    run firewall-cmd --permanent "${zarg[@]}" --add-port="$port/tcp" || return 1
  fi
  run firewall-cmd --reload
}

fix_selinux_ssh_port() {
  local port=$1
  have semanage || { bad "semanage isn't installed (install policycoreutils-python-utils)"; return 1; }
  run semanage port -a -t ssh_port_t -p tcp "$port" ||
    run semanage port -m -t ssh_port_t -p tcp "$port"
}

fix_resolv_link() {
  backup_config || return 1
  [ "$(svc_active systemd-resolved)" = active ] || run systemctl restart systemd-resolved
  rm -f "$RESOLV"
  run ln -s ../run/systemd/resolve/stub-resolv.conf "$RESOLV"
}

fix_modprobe() {
  run modprobe "$1" || return 1
  sleep 3
  dmesg 2>/dev/null | grep -i "$1" | tail -n 3 | indent
}

fix_dkms() {
  info "This can take a few minutes."
  run dkms autoinstall -k "$(uname -r)"
}

fix_reload_driver() {
  run modprobe -r "$1" || { bad "Can't unload $1 (something else uses it)."; return 1; }
  run modprobe "$1"
  sleep 3
  if [ ${#NP_FILES[@]} -gt 0 ] && have netplan; then
    NP_APPLIED=0
    fix_netplan_apply
  elif have nmcli && [ "$(svc_active NetworkManager)" = active ]; then
    run nmcli networking on
    sleep 2
    wait_for_route 15
  fi
}

restore_backup() {
  local d=$1 restored_np=0 restored_nm=0 f
  [ -d "$d/netplan" ] || [ -d "$d/nm-connections" ] || [ -d "$d/network-scripts" ] || { bad "No network backup found in $d"; return 1; }
  section "Undo"
  [ "$d" = "$BACKUP_DIR" ] || backup_config
  if [ -d "$d/netplan" ]; then
    rm -f "$NP_DIR"/*.yaml
    mkdir -p "$NP_DIR"
    cp -a "$d/netplan/." "$NP_DIR/"
    info "Put back $NP_DIR from $d"
    restored_np=1
  fi
  if [ -d "$d/nm-connections" ]; then
    mkdir -p "$NM_CONN_DIR"
    find "$NM_CONN_DIR" -mindepth 1 -maxdepth 1 -type f -delete 2>/dev/null
    cp -a "$d/nm-connections/." "$NM_CONN_DIR/"
    chmod 600 "$NM_CONN_DIR"/* 2>/dev/null
    have restorecon && restorecon -RF "$NM_CONN_DIR" 2>/dev/null || true
    info "Put back $NM_CONN_DIR from $d"
    restored_nm=1
  fi
  if [ -d "$d/nm-conf.d" ]; then
    mkdir -p "$NM_CONF_DIR"
    find "$NM_CONF_DIR" -mindepth 1 -maxdepth 1 -type f -delete 2>/dev/null
    cp -a "$d/nm-conf.d/." "$NM_CONF_DIR/"
    have restorecon && restorecon -RF "$NM_CONF_DIR" 2>/dev/null || true
    info "Put back $NM_CONF_DIR from $d"
    restored_nm=1
  fi
  if [ -d "$d/network-scripts" ]; then
    mkdir -p "$IFCFG_DIR"
    for f in "$IFCFG_DIR"/ifcfg-* "$IFCFG_DIR"/route-*; do
      [ -f "$f" ] || continue
      [ "${f##*/}" = ifcfg-lo ] && continue
      rm -f "$f"
    done
    cp -a "$d/network-scripts/." "$IFCFG_DIR/"
    have restorecon && restorecon -RF "$IFCFG_DIR" 2>/dev/null || true
    info "Put back $IFCFG_DIR from $d"
    restored_nm=1
  fi
  if [ -L "$d/resolv.conf" ] || [ -f "$d/resolv.conf" ]; then
    rm -f "$RESOLV"
    cp -P "$d/resolv.conf" "$RESOLV" && info "Put back /etc/resolv.conf"
  fi
  if [ $restored_np = 1 ] && have netplan; then
    NP_APPLIED=0
    fix_netplan_apply
  fi
  if [ $restored_nm = 1 ] && have nmcli && [ "$(svc_active NetworkManager)" = active ]; then
    run nmcli general reload
    run nmcli connection reload
    wait_for_route 15
  fi
}

# ---------------------------------------------------------------- setup

# The static IP + SSH port setup tool, kept whole. run_setup writes it to a
# temp file and runs it, so it behaves exactly as it does on its own.
write_setup_script() {
  cat > "$1" <<'NETFIX_SETUP_EOF'
#!/usr/bin/env bash
# =============================================================================
#  static-ip-ssh-setup.sh
#
#  Gives an Ubuntu or Rocky Linux machine a static IPv4 address and moves SSH
#  to a port you choose, using NetworkManager (nmcli) or netplan (Ubuntu).
#  It asks a few plain-language questions, shows a summary, and changes nothing
#  until you confirm.
#
#  HOW TO RUN (best done on the machine's own screen and keyboard):
#      sudo bash static-ip-ssh-setup.sh
#      sudo bash static-ip-ssh-setup.sh --nm        # force NetworkManager
#      sudo bash static-ip-ssh-setup.sh --netplan   # force netplan (Ubuntu)
#
#  Safety features:
#    - Backs up the network and SSH settings to /root/static-ip-ssh-backup-<date>
#    - Tests the new IP. If the machine can't reach its gateway, it puts the old
#      network settings back.
#    - Handles firewalld (Rocky) / UFW (Ubuntu) and SELinux SSH port labels.
#    - Checks the SSH settings before restarting SSH, and undoes the change if
#      SSH doesn't come back up on the new port.
#    - Installs nothing except openssh-server (and policycoreutils-python-utils
#      on Rocky if SELinux needs a custom SSH port), and only if missing.
#    - Safe to run again (for example, to change only the SSH port).
# =============================================================================

# Suggested SSH port, offered as the default answer. Set to "" for no suggestion.
DEFAULT_SSH_PORT=""

LOG_FILE="/var/log/static-ip-ssh-setup.log"
SSH_DROPIN="/etc/ssh/sshd_config.d/10-ssh-port.conf"
CLOUD_INIT_OFF="/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg"
NM_CONN_DIR="/etc/NetworkManager/system-connections"
NM_CONF_DIR="/etc/NetworkManager/conf.d"
IFCFG_DIR="/etc/sysconfig/network-scripts"
NM_MANAGED_CONF="$NM_CONF_DIR/99-netfix-managed.conf"
NEW_NETPLAN_FILE="60-static-ip"   # only used if the network port has no netplan config yet

OS_ID=""
OS_LIKE=""
OS_VER=""
OS_PRETTY=""
IS_RHEL=0
IS_DEB=0
SSH_SVC="ssh"
SELINUX_MODE="Disabled"
SELINUX_PORT_ADDED=0
FW_KIND=""
FW_ZONE=""
FW_RULE_ADDED=""

REQ_BACKEND=""
HAS_NETPLAN=0
HAS_NM=0
NM_ACTIVE=0
NET_BACKEND=""
NP_STATUS=""
NP_TYPE=""
NP_ID=""
NP_RENDERER=""
NM_DEV_STATE=""
NM_ACT_UUID=""
NM_ACT_NAME=""
NM_ACT_FILE=""
NM_ACTION=""
NM_CON_UUID=""
NM_CON_NAME=""
NM_CON_TYPE="802-3-ethernet"
NM_OLD_ACT_UUID=""
NM_CREATED=0
NM_ROUTES_STR=""
NM_TAKEOVER_NETPLAN=0
NM_NEED_MANAGED_CONF=0
NM_CREATED_MANAGED_CONF=0
WILL_CREATE_CLOUD=0

set -u

# ------------------------------------------------------------------ output ---
if [[ -t 1 ]]; then
    BOLD=$'\e[1m' RED=$'\e[31m' GREEN=$'\e[32m' YELLOW=$'\e[33m' CYAN=$'\e[36m' RESET=$'\e[0m'
else
    BOLD='' RED='' GREEN='' YELLOW='' CYAN='' RESET=''
fi
DETACHED=0   # set to 1 when output is redirected to the log (remote/SSH runs)

log()  { (( DETACHED )) && return 0; printf '%s  %s\n' "$(date '+%F %T')" "$*" >>"$LOG_FILE" 2>/dev/null || true; }
say()  { printf '%s\n' "$*"; log "$*"; }
step() { printf '\n%s%s=== %s ===%s\n' "$BOLD" "$CYAN" "$*" "$RESET"; log "=== $* ==="; }
ok()   { printf '  %s[ OK ]%s %s\n' "$GREEN" "$RESET" "$*"; log "OK    $*"; }
warn() { printf '  %s[ !! ]%s %s\n' "$YELLOW" "$RESET" "$*"; log "WARN  $*"; }
bad()  { printf '  %s[FAIL]%s %s\n' "$RED" "$RESET" "$*"; log "FAIL  $*"; }
info() { printf '         %s\n' "$*"; log "      $*"; }
row()  { printf '    %-14s %s\n' "$1" "$2"; log "  $1 $2"; }
die()  {
    printf '\n'; bad "$1"
    [[ -n ${2-} ]] && info "$2"
    info "Details are in the log: $LOG_FILE"
    exit 1
}

trim() { local s=$1; s=${s#"${s%%[![:space:]]*}"}; s=${s%"${s##*[![:space:]]}"}; printf '%s' "$s"; }

# ask "Question" "default"  -> answer in $ANSWER (Enter = default)
ask() {
    local question=$1 default=${2-} prompt
    prompt="  ${BOLD}${question}${RESET}"
    [[ -n $default ]] && prompt+=" [${default}]"
    prompt+=": "
    if ! IFS= read -r -p "$prompt" ANSWER; then
        printf '\n'; die "No answer received, so nothing was changed."
    fi
    ANSWER=$(trim "$ANSWER")
    [[ -z $ANSWER ]] && ANSWER=$default
    log "Asked: $question -> '$ANSWER'"
}

# yes_no "Question" <y|n> [timeout-seconds]  -> returns 0 for yes, 1 for no.
# With no answer (timeout or no keyboard) the default is used.
yes_no() {
    local question=$1 default=$2 timeout=${3-} hint ans
    [[ $default == y ]] && hint="Y/n" || hint="y/N"
    while true; do
        if [[ -n $timeout ]]; then
            IFS= read -r -t "$timeout" -p "  ${BOLD}${question}${RESET} [${hint}]: " ans || { printf '\n'; ans=$default; }
        else
            IFS= read -r -p "  ${BOLD}${question}${RESET} [${hint}]: " ans || { printf '\n'; ans=$default; }
        fi
        ans=$(trim "${ans,,}")
        [[ -z $ans ]] && ans=$default
        case $ans in
            y|yes) log "Asked: $question -> yes"; return 0 ;;
            n|no)  log "Asked: $question -> no";  return 1 ;;
            *)     echo "  Please type y (yes) or n (no)." ;;
        esac
    done
}

# --------------------------------------------------------------- IP maths ---
# Prints the IP in normal form ("010.1.1.1" -> "10.1.1.1"); fails if invalid.
normalize_ipv4() {
    local o out=()
    [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    for o in "${BASH_REMATCH[@]:1}"; do
        (( 10#$o <= 255 )) || return 1
        out+=("$((10#$o))")
    done
    local IFS=.
    printf '%s' "${out[*]}"
}
ip2int()      { local a b c d; IFS=. read -r a b c d <<<"$1"; printf '%d' $(( (a<<24) | (b<<16) | (c<<8) | d )); }
int2ip()      { printf '%d.%d.%d.%d' $(( ($1>>24)&255 )) $(( ($1>>16)&255 )) $(( ($1>>8)&255 )) $(( $1&255 )); }
prefix2int()  { printf '%d' $(( $1 == 0 ? 0 : (0xFFFFFFFF << (32 - $1)) & 0xFFFFFFFF )); }
prefix2mask() { int2ip "$(prefix2int "$1")"; }
mask2prefix() {
    local m p=0
    m=$(ip2int "$1")
    while (( p < 32 && ((m >> (31 - p)) & 1) )); do p=$((p + 1)); done
    (( m == $(prefix2int "$p") )) || return 1      # mask must be contiguous ones
    printf '%d' "$p"
}
network_of()   { int2ip $(( $(ip2int "$1") & $(prefix2int "$2") )); }
broadcast_of() { int2ip $(( ($(ip2int "$1") & $(prefix2int "$2")) | (~$(prefix2int "$2") & 0xFFFFFFFF) )); }
same_subnet()  { local m; m=$(prefix2int "$3"); (( ($(ip2int "$1") & m) == ($(ip2int "$2") & m) )); }

# Accepts "255.255.255.0", "24" or "/24"; prints the prefix length (8-30).
parse_mask() {
    local m=${1#/} p
    if [[ $m =~ ^[0-9]{1,2}$ ]]; then
        p=$((10#$m))
    else
        m=$(normalize_ipv4 "$m") || return 1
        p=$(mask2prefix "$m") || return 1
    fi
    (( p >= 8 && p <= 30 )) || return 1
    printf '%d' "$p"
}

ip_is_usable() {
    local first=${1%%.*}
    if (( first == 0 || first == 127 || first >= 224 )) || [[ $1 == 169.254.* ]]; then
        warn "$1 is a special/reserved address and can't be used for a server."
        return 1
    fi
}

# ---------------------------------------------------------- system checks ---
default_route_iface() { ip -4 route show default 2>/dev/null | awk '{for (i=1;i<NF;i++) if ($i=="dev") {print $(i+1); exit}}'; }
iface_gateway()       { ip -4 route show default dev "$1" 2>/dev/null | awk '{for (i=1;i<NF;i++) if ($i=="via") {print $(i+1); exit}}'; }
iface_ipv4()          { ip -4 -o addr show dev "$1" scope global 2>/dev/null | awk '{print $4; exit}'; }
iface_is_dhcp()       { ip -4 -o addr show dev "$1" scope global 2>/dev/null | grep -q dynamic; }
has_cable()           { [[ $(cat "/sys/class/net/$1/carrier" 2>/dev/null) == 1 ]]; }
cable_status()        { has_cable "$1" && echo "cable connected" || echo "no cable / link down"; }

# Physical network ports, plus whatever currently has the default route.
list_interfaces() {
    local d n def
    def=$(default_route_iface)
    for d in /sys/class/net/*; do
        n=${d##*/}
        [[ $n == lo ]] && continue
        [[ -e $d/device || $n == "$def" ]] && printf '%s\n' "$n"
    done
}

iface_dns() {
    local raw="" w out=()
    declare -A seen=()
    if command -v resolvectl >/dev/null 2>&1 && systemctl is-active --quiet systemd-resolved 2>/dev/null; then
        raw=$(resolvectl dns "$1" 2>/dev/null | sed -E 's/^[^:]*:[[:space:]]*//')
        [[ -z $raw ]] && raw=$(resolvectl dns 2>/dev/null | sed -nE 's/^Global:[[:space:]]*//p')
    fi
    [[ -z $raw && -r /run/systemd/resolve/resolv.conf ]] && raw=$(awk '$1=="nameserver"{print $2}' /run/systemd/resolve/resolv.conf)
    if [[ -z $raw ]] && (( NM_ACTIVE )); then
        raw=$(nmcli -t -f IP4.DNS device show "$1" 2>/dev/null | cut -d: -f2- | tr ',|' '  ')
    fi
    if [[ -z $raw && -r /etc/resolv.conf ]]; then
        raw=$(awk '$1=="nameserver" && $2!="127.0.0.53" && $2!="127.0.0.1" {print $2}' /etc/resolv.conf)
    fi
    for w in $raw; do
        if w=$(normalize_ipv4 "$w") && [[ -z ${seen[$w]:-} ]]; then
            seen[$w]=1
            out+=("$w")
        fi
    done
    local IFS=,
    printf '%s' "${out[*]}"
}

ssh_installed() {
    if (( IS_RHEL )) && command -v rpm >/dev/null 2>&1; then
        rpm -q openssh-server >/dev/null 2>&1
    elif (( IS_DEB )) && command -v dpkg-query >/dev/null 2>&1; then
        dpkg-query -W -f='${Status}' openssh-server 2>/dev/null | grep -q 'install ok installed'
    else
        command -v sshd >/dev/null 2>&1 || [[ -x /usr/sbin/sshd ]]
    fi
}

# The SSH service is "sshd" on the RHEL family and "ssh" on Debian/Ubuntu.
# Trust the units that exist over the distro name.
detect_ssh_svc() {
    local s
    for s in sshd ssh; do
        if systemctl cat "$s.service" >/dev/null 2>&1 || systemctl cat "$s.socket" >/dev/null 2>&1; then
            # "sshd" is only an alias of ssh.service on Debian/Ubuntu.
            if [[ $s == sshd ]] && (( ! IS_RHEL )) && systemctl cat ssh.service >/dev/null 2>&1; then continue; fi
            SSH_SVC=$s; return 0
        fi
    done
    if (( IS_DEB )); then SSH_SVC=ssh; else SSH_SVC=sshd; fi
}

# Installs openssh-server with whichever package manager this machine has.
install_ssh_server() {
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update >>"$LOG_FILE" 2>&1
        DEBIAN_FRONTEND=noninteractive apt-get install -y openssh-server >>"$LOG_FILE" 2>&1
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y openssh-server >>"$LOG_FILE" 2>&1
    elif command -v yum >/dev/null 2>&1; then
        yum install -y openssh-server >>"$LOG_FILE" 2>&1
    elif command -v zypper >/dev/null 2>&1; then
        zypper --non-interactive install openssh >>"$LOG_FILE" 2>&1
    else
        return 1
    fi
}

current_ssh_ports() {
    ssh_installed || return 0
    (( ! IS_RHEL )) && install -d -m 0755 /run/sshd 2>/dev/null || true
    sshd -T 2>/dev/null | awk '$1=="port"{print $2}' | sort -un | xargs
}
port_listeners()     { ss -Htlnp "sport = :$1" 2>/dev/null; }
port_owner()         { port_listeners "$1" | grep -o 'users:(("[^"]*"' | head -1 | cut -d'"' -f2; }
wait_for_listen()    { local i; for i in 1 2 3 4 5 6 7 8; do port_listeners "$1" | grep -q . && return 0; sleep 1; done; return 1; }

selinux_port_allowed() {
    local port=$1 line tok lo hi
    [[ $port == 22 ]] && return 0
    command -v semanage >/dev/null 2>&1 || return 2
    line=$(semanage port -l -n 2>/dev/null | awk '$1=="ssh_port_t" && $2=="tcp" {for (i=3;i<=NF;i++) print $i}')
    [[ -n $line ]] || return 1
    for tok in ${line//,/ }; do
        if [[ $tok == *-* ]]; then
            lo=${tok%-*}; hi=${tok#*-}
            [[ $lo =~ ^[0-9]+$ && $hi =~ ^[0-9]+$ ]] && (( port >= lo && port <= hi )) && return 0
        elif [[ $tok == "$port" ]]; then
            return 0
        fi
    done
    return 1
}

# Send a little traffic to an IP so the server looks it up on the network.
poke() {
    if command -v ping >/dev/null 2>&1; then
        ping -c 2 -W 1 -I "$IFACE" "$1" >/dev/null 2>&1
    else
        timeout 2 bash -c 'exec 3<>"/dev/tcp/$1/22"' _ "$1" >/dev/null 2>&1
    fi
}

# Best-effort check whether another device already uses an IP.
# Returns 0 = in use, 1 = looks free, 2 = can't check from here.
ip_in_use() {
    local route
    route=$(ip -4 route get "$1" 2>/dev/null) || return 2
    [[ $route == *" via "* || $route != *"dev $IFACE "* ]] && return 2
    ip neigh flush to "$1" dev "$IFACE" 2>/dev/null
    poke "$1" && return 0
    ip neigh show to "$1" dev "$IFACE" 2>/dev/null | grep -q lladdr && return 0
    return 1
}

gateway_reachable() {
    local i
    ip neigh flush to "$1" dev "$IFACE" 2>/dev/null
    for i in $(seq 1 10); do
        poke "$1" && return 0
        ip neigh show to "$1" dev "$IFACE" 2>/dev/null | grep -q lladdr && return 0
        sleep 1
    done
    return 1
}

wait_for_ip() {
    local i
    for i in $(seq 1 20); do
        ip -4 -o addr show dev "$IFACE" 2>/dev/null | grep -q " inet $NEW_IP/$NEW_PREFIX " && return 0
        sleep 1
    done
    return 1
}

over_ssh() {   # is this script running inside an SSH session?
    [[ -n ${SSH_CONNECTION:-} || -n ${SSH_CLIENT:-} ]] && return 0
    local pid=$$ comm
    while [[ -n $pid ]] && (( pid > 1 )); do
        comm=$(ps -o comm= -p "$pid" 2>/dev/null) || return 1
        [[ $comm == sshd* ]] && return 0
        pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    done
    return 1
}

# --------------------------------------------------- netplan & NM tools ---
np_set()         { log "netplan set $*"; netplan set "$@" >>"$LOG_FILE" 2>&1; }
netplan_errors() { netplan get 2>&1 >/dev/null | grep -i 'error' | sort -u; }

restore_netplan_files() {
    [[ -d $BACKUP_DIR/netplan ]] || return 0
    rm -f /etc/netplan/*.yaml
    mkdir -p /etc/netplan
    cp -a "$BACKUP_DIR/netplan/." /etc/netplan/
    (( WILL_CREATE_CLOUD )) && rm -f "$CLOUD_INIT_OFF"
    log "netplan files restored from $BACKUP_DIR"
}

restore_nm_files() {
    local f
    if (( NM_CREATED )) && [[ -n $NM_CON_UUID ]]; then
        nmcli connection delete uuid "$NM_CON_UUID" >>"$LOG_FILE" 2>&1 || true
    fi
    if [[ -d $BACKUP_DIR/nm-connections ]]; then
        mkdir -p "$NM_CONN_DIR"
        find "$NM_CONN_DIR" -mindepth 1 -maxdepth 1 -type f -delete 2>/dev/null || true
        cp -a "$BACKUP_DIR/nm-connections/." "$NM_CONN_DIR/"
        chmod 600 "$NM_CONN_DIR"/* 2>/dev/null || true
        command -v restorecon >/dev/null 2>&1 && restorecon -RF "$NM_CONN_DIR" >>"$LOG_FILE" 2>&1 || true
    fi
    if [[ -d $BACKUP_DIR/nm-conf.d ]]; then
        mkdir -p "$NM_CONF_DIR"
        find "$NM_CONF_DIR" -mindepth 1 -maxdepth 1 -type f -delete 2>/dev/null || true
        cp -a "$BACKUP_DIR/nm-conf.d/." "$NM_CONF_DIR/"
        command -v restorecon >/dev/null 2>&1 && restorecon -RF "$NM_CONF_DIR" >>"$LOG_FILE" 2>&1 || true
    elif (( NM_CREATED_MANAGED_CONF )); then
        rm -f "$NM_MANAGED_CONF"
    fi
    if [[ -d $BACKUP_DIR/network-scripts ]]; then
        mkdir -p "$IFCFG_DIR"
        for f in "$IFCFG_DIR"/ifcfg-* "$IFCFG_DIR"/route-*; do
            [[ -f $f && ${f##*/} != ifcfg-lo ]] && rm -f "$f"
        done
        cp -a "$BACKUP_DIR/network-scripts/." "$IFCFG_DIR/"
        command -v restorecon >/dev/null 2>&1 && restorecon -RF "$IFCFG_DIR" >>"$LOG_FILE" 2>&1 || true
    fi
    restore_netplan_files
    log "NetworkManager files restored from $BACKUP_DIR"
}

rollback_network() {
    info "Putting the old network settings back..."
    if [[ $NET_BACKEND == nm ]]; then
        restore_nm_files
        local rc=0
        if (( HAS_NETPLAN )) && { (( NM_TAKEOVER_NETPLAN )) || compgen -G "$BACKUP_DIR/netplan/90-NM-*.yaml" >/dev/null 2>&1; }; then
            netplan apply >>"$LOG_FILE" 2>&1 || rc=1
        fi
        nmcli general reload >>"$LOG_FILE" 2>&1 || true
        nmcli connection reload >>"$LOG_FILE" 2>&1 || rc=1
        if (( ! NM_TAKEOVER_NETPLAN )); then
            if [[ -n $NM_OLD_ACT_UUID ]]; then
                nmcli connection up uuid "$NM_OLD_ACT_UUID" >>"$LOG_FILE" 2>&1 ||
                    nmcli device connect "$IFACE" >>"$LOG_FILE" 2>&1 || rc=1
            else
                nmcli device connect "$IFACE" >>"$LOG_FILE" 2>&1 || true
            fi
        fi
        if (( rc == 0 )); then
            ok "Old network settings restored"
        else
            bad "Couldn't re-apply all old settings cleanly. Rebooting the server will load them."
        fi
    else
        restore_netplan_files
        if netplan apply >>"$LOG_FILE" 2>&1; then
            ok "Old network settings restored"
        else
            bad "Couldn't re-apply the old settings. Rebooting the server will load them."
        fi
    fi
}

restore_ssh_files() {
    rm -f "$SSH_DROPIN"
    [[ -f $BACKUP_DIR/ssh/sshd_config ]] && cp -a "$BACKUP_DIR/ssh/sshd_config" /etc/ssh/sshd_config
    [[ -d $BACKUP_DIR/ssh/sshd_config.d ]] && cp -a "$BACKUP_DIR/ssh/sshd_config.d/." /etc/ssh/sshd_config.d/
    if command -v restorecon >/dev/null 2>&1; then
        restorecon -RF /etc/ssh/sshd_config /etc/ssh/sshd_config.d >>"$LOG_FILE" 2>&1 || true
    fi
    if (( SELINUX_PORT_ADDED )) && command -v semanage >/dev/null 2>&1; then
        semanage port -d -t ssh_port_t -p tcp "$NEW_PORT" >>"$LOG_FILE" 2>&1 || true
        SELINUX_PORT_ADDED=0
    fi
    log "SSH files restored from $BACKUP_DIR"
}

# Small Python helper that reads netplan and NetworkManager settings safely.
write_helper() {
    HELPER=$(mktemp --suffix=.py) || die "Couldn't create a temporary file." "Nothing was changed."
    trap 'rm -f "$HELPER"' EXIT
    cat >"$HELPER" <<'PY'
import fnmatch, ipaddress, json, os, re, subprocess, sys
try:
    import yaml
except ImportError:
    yaml = None

TYPES = ("ethernets", "bonds", "bridges", "vlans", "wifis", "vrfs", "tunnels",
         "dummy-devices", "virtual-ethernets", "modems", "nm-devices")

def netplan_get(key="all"):
    if yaml is None:
        sys.stderr.write("python3-yaml is missing\n")
        sys.exit(10)
    r = subprocess.run(["netplan", "get", key], capture_output=True, text=True)
    if r.returncode != 0:
        # With no network definitions at all, netplan errors on any specific key.
        if key != "all":
            net = (netplan_get() or {}).get("network") or {}
            if not any(net.get(t) for t in TYPES):
                return None
        sys.stderr.write(r.stderr)
        sys.exit(10)
    return yaml.safe_load(r.stdout)

def sysfs(iface, name):
    try:
        with open("/sys/class/net/%s/%s" % (iface, name)) as f:
            return f.read().strip()
    except OSError:
        return ""

def driver(iface):
    p = "/sys/class/net/%s/device/driver" % iface
    return os.path.basename(os.path.realpath(p)) if os.path.exists(p) else ""

def matches(m, iface):
    if not any(k in m for k in ("name", "macaddress", "driver")):
        return False
    if "name" in m and not fnmatch.fnmatchcase(iface, str(m["name"])):
        return False
    if "macaddress" in m and str(m["macaddress"]).lower() != sysfs(iface, "address").lower():
        return False
    if "driver" in m:
        pats = m["driver"] if isinstance(m["driver"], list) else [m["driver"]]
        if not any(fnmatch.fnmatchcase(driver(iface), str(p)) for p in pats):
            return False
    return True

def addr_key(a):
    return str(next(iter(a))) if isinstance(a, dict) else str(a)

def ip_version(s):
    try:
        return ipaddress.ip_interface(s).version
    except ValueError:
        return 0

def is_v4_default(r):
    return str(r.get("to", "")) in ("default", "0.0.0.0/0") and "." in str(r.get("via", ""))

def dhcp_on(v):
    return v is True or str(v).lower() in ("true", "yes", "on")

def cmd_find(iface):
    """Which netplan entry controls this network port?"""
    net = (netplan_get() or {}).get("network") or {}
    renderer = net.get("renderer") or "networkd"
    hits = []
    for typ in TYPES:
        section = net.get(typ) or {}
        if not isinstance(section, dict):
            continue
        for nid, nd in section.items():
            if not isinstance(nd, dict):
                continue
            m = nd.get("match") or {}
            if nd.get("set-name") == iface or (not m and nid == iface):
                hits.append((typ, nid, nd, False))
            elif m and matches(m, iface):
                hits.append((typ, nid, nd, True))
    if not hits:
        print("NONE"); print(renderer); return 0
    if len(hits) > 1:
        # Ignore nm-devices entries if a real netplan section doesn't conflict, or report MULTI.
        non_nm = [h for h in hits if h[0] != "nm-devices"]
        if not non_nm:
            print("FOUND"); print(hits[0][0]); print(hits[0][1]); print(hits[0][2].get("renderer") or "NetworkManager")
            return 0
        print("MULTI " + " ".join(str(h[1]) for h in hits)); return 0
    typ, nid, nd, by_match = hits[0]
    if by_match and not nd.get("set-name") and typ != "nm-devices":
        covered = [x for x in os.listdir("/sys/class/net") if x != "lo" and matches(nd["match"], x)]
        if len(covered) > 1:
            print("SHARED " + " ".join(sorted(covered))); return 0
    if typ != "nm-devices" and any(c in str(nid) for c in ". \t"):
        print("BADID " + str(nid)); return 0
    rend = nd.get("renderer") or ("NetworkManager" if typ == "nm-devices" else renderer)
    print("FOUND"); print(typ); print(nid); print(rend)
    return 0

def cmd_build(path, cidr, gw, dns_csv):
    """Work out the new values, keeping IPv6 settings and still-valid extra routes."""
    nd = netplan_get(path)
    if not isinstance(nd, dict):
        nd = {}
    new_net = ipaddress.ip_interface(cidr).network
    addrs, routes, notes = [cidr], [{"to": "default", "via": gw}], []
    for a in nd.get("addresses") or []:
        k = addr_key(a)
        if ip_version(k) == 6:
            addrs.append(a)
        elif k != cidr:
            notes.append("The old fixed address %s will be removed." % k)
    if nd.get("gateway4"):
        notes.append("The old gateway setting %s will be replaced." % nd["gateway4"])
    for r in nd.get("routes") or []:
        if not isinstance(r, dict):
            continue
        to, via = str(r.get("to", "")), str(r.get("via", ""))
        if is_v4_default(r):
            if via != gw:
                notes.append("The old default gateway %s will be replaced." % via)
            continue
        if "." in via and not r.get("on-link"):
            try:
                inside = ipaddress.ip_address(via) in new_net
            except ValueError:
                inside = False
            if not inside:
                notes.append("The extra route to %s via %s will be removed (that gateway isn't on the new network)." % (to, via))
                continue
        routes.append(r)
    print(json.dumps(addrs))
    print(json.dumps(routes))
    print(json.dumps([d for d in dns_csv.split(",") if d]))
    for n in notes:
        print("NOTE " + n)
    return 0

def cmd_verify(path, cidr, gw, dns_csv):
    """Does netplan's combined config now say exactly what we want?"""
    nd = netplan_get(path)
    if not isinstance(nd, dict):
        print("no settings found for this network port"); return 1
    problems = []
    if dhcp_on(nd.get("dhcp4")):
        problems.append("DHCP is still turned on")
    v4 = [addr_key(a) for a in nd.get("addresses") or [] if ip_version(addr_key(a)) == 4]
    if v4 != [cidr]:
        problems.append("IPv4 address is %s, expected %s" % (", ".join(v4) or "none", cidr))
    if nd.get("gateway4"):
        problems.append("an old gateway4 setting is still present")
    gws = [str(r.get("via")) for r in nd.get("routes") or [] if isinstance(r, dict) and is_v4_default(r)]
    if gws != [gw]:
        problems.append("default gateway is %s, expected %s" % (", ".join(gws) or "none", gw))
    ns = [str(x) for x in ((nd.get("nameservers") or {}).get("addresses") or [])]
    want = [d for d in dns_csv.split(",") if d]
    if ns != want:
        problems.append("DNS servers are %s, expected %s" % (", ".join(ns) or "none", ", ".join(want)))
    for p in problems:
        print(p)
    return 1 if problems else 0

# ---- NetworkManager helpers ----

def nm_run(*args):
    r = subprocess.run(["nmcli", *args], capture_output=True, text=True)
    return r.returncode, r.stdout, r.stderr

def split_terse(line):
    out, cur, esc = [], [], False
    for ch in line:
        if esc:
            cur.append(ch); esc = False
        elif ch == "\\":
            esc = True
        elif ch == ":":
            out.append("".join(cur)); cur = []
        else:
            cur.append(ch)
    out.append("".join(cur))
    return out

def split_nm_list(v):
    if not v or v == "--":
        return []
    return [x.strip() for x in re.split(r"[,|\s]+", v) if x.strip() and x.strip() != "--"]

def nm_props(uuid, fields):
    rc, out, _ = nm_run("-t", "-f", fields, "connection", "show", "uuid", uuid)
    if rc != 0:
        return None
    props = {}
    for line in out.splitlines():
        k, sep, v = line.partition(":")
        if not sep:
            continue
        if k in props and props[k]:
            props[k] += "\n" + v
        else:
            props[k] = v
    return props

def is_readonly_netplan_nm(fname):
    base = os.path.basename(fname or "")
    return (fname or "").startswith("/run/NetworkManager/system-connections/netplan-") and not base.startswith("netplan-NM-")

def cmd_nm_info(iface):
    """Report NetworkManager's live state and active connection on this port."""
    state = "unknown"
    rc, out, _ = nm_run("-t", "-f", "DEVICE,STATE", "device")
    if rc == 0:
        for line in out.splitlines():
            p = split_terse(line)
            if len(p) >= 2 and p[0] == iface:
                state = p[1]; break
    act_uuid = act_name = act_file = ""
    rc, out, _ = nm_run("-t", "-f", "DEVICE,UUID,NAME", "connection", "show", "--active")
    if rc == 0:
        for line in out.splitlines():
            p = split_terse(line)
            if len(p) >= 3 and p[0] == iface:
                act_uuid, act_name = p[1], p[2]; break
    if act_uuid:
        pr = nm_props(act_uuid, "connection.filename") or {}
        act_file = pr.get("connection.filename", "").strip()
    print(state)
    print(act_uuid)
    print(act_name)
    print(act_file)
    return 0

def cmd_nm_find(iface):
    """Find writable NetworkManager profile(s) targeting this port."""
    mac = sysfs(iface, "address").lower()
    active_devs = {}
    rc, out, _ = nm_run("-t", "-f", "UUID,DEVICE", "connection", "show", "--active")
    if rc == 0:
        for line in out.splitlines():
            p = split_terse(line)
            if len(p) >= 2 and p[0] and p[1]:
                active_devs.setdefault(p[0], []).append(p[1])

    rc, out, _ = nm_run("-t", "-f", "UUID,NAME,TYPE,DEVICE", "connection", "show")
    if rc != 0:
        print("NONE"); return 0

    fields = "connection.interface-name,connection.filename,connection.multi-connect,802-3-ethernet.mac-address"
    active_hit = None
    saved_hits = []
    for line in out.splitlines():
        p = split_terse(line)
        if len(p) < 4:
            continue
        uuid, name, typ, dev = p[0], p[1], p[2], p[3]
        if typ not in ("802-3-ethernet", "bond", "bridge", "vlan"):
            continue
        pr = nm_props(uuid, fields)
        if not pr:
            continue
        fname = pr.get("connection.filename", "").strip()
        if is_readonly_netplan_nm(fname):
            continue
        mc = pr.get("connection.multi-connect", "").strip().lower()
        devs = active_devs.get(uuid, [])
        if iface in devs:
            # Don't mutate a profile shared across multiple active devices.
            if len(devs) == 1 and mc not in ("3", "multiple"):
                active_hit = (uuid, name, typ)
            continue
        ifname = pr.get("connection.interface-name", "").strip()
        cmac = pr.get("802-3-ethernet.mac-address", "").replace("\\:", ":").strip().lower()
        if ifname == "--":
            ifname = ""
        if cmac == "--":
            cmac = ""
        if ifname == iface or (not ifname and mac and cmac == mac):
            saved_hits.append((uuid, name, typ))

    if active_hit:
        print("ACTIVE\t%s\t%s\t%s" % active_hit)
        return 0
    if not saved_hits:
        print("NONE")
        return 0
    for h in saved_hits:
        print("SAVED\t%s\t%s\t%s" % h)
    return 0

def cmd_nm_build(uuid, cidr, gw, dns_csv):
    """Work out kept IPv4 extra routes and notes for a NetworkManager profile."""
    if not uuid:
        print("")
        return 0
    pr = nm_props(uuid, "ipv4.addresses,ipv4.gateway,ipv4.routes")
    if pr is None:
        sys.stderr.write("couldn't read NetworkManager profile %s\n" % uuid)
        return 1
    new_net = ipaddress.ip_interface(cidr).network
    notes = []
    for a in split_nm_list(pr.get("ipv4.addresses", "")):
        if a != cidr:
            notes.append("The old fixed address %s will be removed." % a)
    old_gw = pr.get("ipv4.gateway", "").strip()
    if old_gw and old_gw != "--" and old_gw != gw:
        notes.append("The old default gateway %s will be replaced." % old_gw)

    kept_routes = []
    raw_routes = pr.get("ipv4.routes", "")
    for blk in re.findall(r"\{([^}]*)\}", raw_routes):
        kv = {}
        for part in blk.split(","):
            if "=" in part:
                k, v = part.split("=", 1)
                kv[k.strip()] = v.strip()
        dst = kv.get("ip", "")
        nh = kv.get("nh", "")
        mt = kv.get("mt", "")
        if not dst or dst in ("0.0.0.0/0", "default"):
            continue
        if nh and nh != "0.0.0.0":
            try:
                inside = ipaddress.ip_address(nh) in new_net
            except ValueError:
                inside = False
            if not inside:
                notes.append("The extra route to %s via %s will be removed (that gateway isn't on the new network)." % (dst, nh))
                continue
            entry = "%s %s" % (dst, nh)
            if mt and mt != "-1":
                entry += " %s" % mt
            kept_routes.append(entry)
        else:
            entry = "%s 0.0.0.0" % dst if (mt and mt != "-1") else dst
            if mt and mt != "-1":
                entry += " %s" % mt
            kept_routes.append(entry)

    print(", ".join(kept_routes))
    for n in notes:
        print("NOTE " + n)
    return 0

def cmd_nm_verify(uuid, iface, cidr, gw, dns_csv, check_auto="yes"):
    """Does the NetworkManager profile now say exactly what we want?"""
    pr = nm_props(uuid, "ipv4.method,ipv4.addresses,ipv4.gateway,ipv4.dns,connection.autoconnect,connection.interface-name")
    if pr is None:
        print("no NetworkManager profile found"); return 1
    problems = []
    method = pr.get("ipv4.method", "").strip()
    if method != "manual":
        problems.append("IPv4 method is %s, expected manual" % (method or "none"))
    addrs = split_nm_list(pr.get("ipv4.addresses", ""))
    if addrs != [cidr]:
        problems.append("IPv4 address is %s, expected %s" % (", ".join(addrs) or "none", cidr))
    got_gw = pr.get("ipv4.gateway", "").strip()
    if got_gw == "--":
        got_gw = ""
    if got_gw != gw:
        problems.append("default gateway is %s, expected %s" % (got_gw or "none", gw))
    dns = split_nm_list(pr.get("ipv4.dns", ""))
    want_dns = [d for d in dns_csv.split(",") if d]
    if dns != want_dns:
        problems.append("DNS servers are %s, expected %s" % (", ".join(dns) or "none", ", ".join(want_dns)))
    if check_auto == "yes":
        auto = pr.get("connection.autoconnect", "").strip().lower()
        if auto not in ("yes", "true", "1"):
            problems.append("autoconnect is turned off")
    ifname = pr.get("connection.interface-name", "").strip()
    if ifname == "--":
        ifname = ""
    if ifname != iface:
        problems.append("bound interface is %s, expected %s" % (ifname or "none", iface))
    for p in problems:
        print(p)
    return 1 if problems else 0

if __name__ == "__main__":
    cmd, args = sys.argv[1], sys.argv[2:]
    cmds = {
        "find": cmd_find, "build": cmd_build, "verify": cmd_verify,
        "nm_info": cmd_nm_info, "nm_find": cmd_nm_find,
        "nm_build": cmd_nm_build, "nm_verify": cmd_nm_verify,
    }
    sys.exit(cmds[cmd](*args))
PY
}

# ================================================================== steps ===
parse_args() {
    while (( $# > 0 )); do
        case $1 in
            --nm|--networkmanager) REQ_BACKEND="nm" ;;
            --netplan)             REQ_BACKEND="netplan" ;;
            -h|--help)
                echo "Usage: sudo bash $0 [--nm | --netplan]"
                exit 0 ;;
            *)
                die "Unknown option: $1" "Valid options: --nm, --netplan" ;;
        esac
        shift
    done
}

preflight() {
    [[ -t 0 ]] || { echo "Please run this script from a terminal - it needs to ask you questions."; exit 1; }
    if ! { touch "$LOG_FILE" && chmod 600 "$LOG_FILE"; } 2>/dev/null; then
        LOG_FILE=$(mktemp /tmp/static-ip-ssh-setup.XXXXXX.log)
    fi
    log "----- started by ${SUDO_USER:-root} (backend=${REQ_BACKEND:-auto}) -----"

    if [[ -r /etc/os-release ]]; then
        OS_ID=$(. /etc/os-release; echo "${ID-}")
        OS_LIKE=$(. /etc/os-release; echo "${ID_LIKE-}")
        OS_VER=$(. /etc/os-release; echo "${VERSION_ID-}")
        OS_PRETTY=$(. /etc/os-release; echo "${PRETTY_NAME-}")
    fi
    case " $OS_ID $OS_LIKE " in
        *" rocky "*|*" rhel "*|*" centos "*|*" almalinux "*|*" fedora "*) IS_RHEL=1 ;;
    esac

    case " $OS_ID $OS_LIKE " in
        *" debian "*|*" ubuntu "*) IS_DEB=1 ;;
    esac

    local major=${OS_VER%%.*}
    [[ $major =~ ^[0-9]+$ ]] || major=0
    if [[ $OS_ID == ubuntu ]]; then
        if (( major < 20 )); then
            warn "This script was made for Ubuntu 20.04 and newer, but this machine runs ${OS_PRETTY:-an unknown version}."
            yes_no "Continue anyway?" n || exit 0
        fi
    elif [[ $OS_ID == rocky || $OS_ID == rhel || $OS_ID == almalinux || $OS_ID == centos || $OS_ID == ol ]]; then
        if (( major < 8 || major > 10 )); then
            warn "This script was made for RHEL, Rocky, AlmaLinux and CentOS Stream 8-10, but this machine runs ${OS_PRETTY:-an unknown version}."
            yes_no "Continue anyway?" n || exit 0
        fi
    elif (( IS_RHEL || IS_DEB )); then
        # A relative of a supported system (Debian, Mint, Pop!_OS, Fedora, ...).
        warn "This script was made for Ubuntu and the RHEL family. This machine runs ${OS_PRETTY:-an unknown Linux}, a close relative."
        yes_no "Continue?" y || exit 0
    else
        warn "This script hasn't been tried on ${OS_PRETTY:-this Linux}."
        info "It can work if the machine uses NetworkManager or netplan. Settings are backed up first."
        yes_no "Continue anyway?" n || exit 0
    fi

    detect_ssh_svc
    if command -v getenforce >/dev/null 2>&1; then
        SELINUX_MODE=$(getenforce 2>/dev/null || echo Disabled)
    fi

    local c
    for c in ip ss python3 systemctl; do
        command -v "$c" >/dev/null 2>&1 || die "A required program is missing: $c" "Nothing was changed."
    done
    if (( IS_RHEL )); then
        command -v rpm >/dev/null 2>&1 || die "A required program is missing: rpm" "Nothing was changed."
    elif (( IS_DEB )); then
        command -v dpkg-query >/dev/null 2>&1 || die "A required program is missing: dpkg-query" "Nothing was changed."
    fi

    if command -v netplan >/dev/null 2>&1 && python3 -c 'import yaml' 2>/dev/null; then
        HAS_NETPLAN=1
    fi
    if command -v nmcli >/dev/null 2>&1; then
        HAS_NM=1
        systemctl is-active --quiet NetworkManager 2>/dev/null && NM_ACTIVE=1
    fi
    if (( ! HAS_NETPLAN && ! HAS_NM )); then
        die "Neither NetworkManager (nmcli) nor netplan (with python3-yaml) is available." \
            "Nothing was changed. Install NetworkManager (or netplan + python3-yaml on Ubuntu) first."
    fi
    (( HAS_NETPLAN )) && mkdir -p /etc/netplan
    write_helper
}

intro() {
    printf '\n%s==============================================================%s\n' "$BOLD" "$RESET"
    printf '%s  Static IP + SSH setup%s\n' "$BOLD" "$RESET"
    printf '%s==============================================================%s\n' "$BOLD" "$RESET"
    cat <<EOF
  This will:
    1. Give this machine a fixed (static) IP address
    2. Turn on SSH (remote login) on the port you choose

  Works with NetworkManager (Rocky Linux / Ubuntu) and netplan (Ubuntu).
  You'll be asked a few questions. A suggested answer is shown in
  [brackets] - press Enter to accept it, or type your own.

  Nothing is changed until you say yes at the end.
  Press Ctrl+C at any time before then to quit.
EOF
}

check_remote() {
    REMOTE=0
    over_ssh || return 0
    REMOTE=1
    say ""
    warn "You're connected to this machine over SSH (remotely)."
    info "Changing the IP address and SSH port WILL disconnect you. If something goes"
    info "wrong, someone may need to fix it at the machine's own screen and keyboard."
    info "Running this at the machine itself is much safer."
    yes_no "Continue anyway?" n || { say "  OK - nothing was changed."; exit 0; }
    trap '' HUP   # keep going even after the SSH session drops
}

ensure_nm_running() {
    (( HAS_NM )) || die "NetworkManager (nmcli) isn't installed on this machine." "Nothing was changed."
    (( NM_ACTIVE )) && return 0
    warn "NetworkManager is installed, but it isn't running right now."
    yes_no "Start NetworkManager now so it can manage $IFACE?" y || { say "  OK - nothing was changed."; exit 0; }
    systemctl unmask NetworkManager >>"$LOG_FILE" 2>&1 || true
    systemctl enable --now NetworkManager >>"$LOG_FILE" 2>&1 \
        || die "Couldn't start NetworkManager." "Check: systemctl status NetworkManager"
    NM_ACTIVE=1
    sleep 2
    ok "NetworkManager started"
}

select_nm_profile() {
    local out kind uuid name typ i
    local -a uuids=() names=() types=()
    out=$(python3 "$HELPER" nm_find "$IFACE" 2>>"$LOG_FILE") || die "Couldn't read NetworkManager profiles." "Nothing was changed."
    while IFS=$'\t' read -r kind uuid name typ; do
        [[ -z $kind ]] && continue
        case $kind in
            ACTIVE)
                NM_ACTION=modify; NM_CON_UUID=$uuid; NM_CON_NAME=$name; NM_CON_TYPE=$typ
                return 0 ;;
            SAVED)
                uuids+=("$uuid"); names+=("$name"); types+=("$typ") ;;
            NONE)
                NM_ACTION=create; NM_CON_UUID=""; NM_CON_NAME="static-$IFACE"; NM_CON_TYPE="802-3-ethernet"
                return 0 ;;
        esac
    done <<<"$out"

    if (( ${#uuids[@]} == 1 )); then
        NM_ACTION=modify; NM_CON_UUID=${uuids[0]}; NM_CON_NAME=${names[0]}; NM_CON_TYPE=${types[0]}
        return 0
    fi
    say ""
    say "  NetworkManager has more than one saved profile for $IFACE:"
    for i in "${!uuids[@]}"; do
        printf '    %d) Update "%s" (%s)\n' $((i + 1)) "${names[$i]}" "${uuids[$i]:0:8}"
    done
    local new_idx=$(( ${#uuids[@]} + 1 ))
    printf '    %d) Create a new profile ("static-%s")\n' "$new_idx" "$IFACE"
    while true; do
        ask "Which profile should be used? (type the number)" "1"
        if [[ $ANSWER =~ ^[0-9]+$ ]]; then
            if (( 10#$ANSWER >= 1 && 10#$ANSWER <= ${#uuids[@]} )); then
                i=$((10#$ANSWER - 1))
                NM_ACTION=modify; NM_CON_UUID=${uuids[$i]}; NM_CON_NAME=${names[$i]}; NM_CON_TYPE=${types[$i]}
                return 0
            elif (( 10#$ANSWER == new_idx )); then
                NM_ACTION=create; NM_CON_UUID=""; NM_CON_NAME="static-$IFACE"; NM_CON_TYPE="802-3-ethernet"
                return 0
            fi
        fi
        warn "\"$ANSWER\" isn't one of the choices above."
    done
}

choose_backend() {
    # Inspect netplan if available
    if (( HAS_NETPLAN )); then
        local out; local -a f
        out=$(python3 "$HELPER" find "$IFACE" 2>>"$LOG_FILE") || die "Couldn't read this machine's netplan settings." "Nothing was changed."
        mapfile -t f <<<"$out"
        case ${f[0]} in
            FOUND) NP_STATUS=FOUND; NP_TYPE=${f[1]}; NP_ID=${f[2]}; NP_RENDERER=${f[3]} ;;
            NONE)  NP_STATUS=NONE;  NP_TYPE=ethernets; NP_ID=$IFACE; NP_RENDERER=${f[1]} ;;
            *)     NP_STATUS=${f[0]}; NP_TYPE=""; NP_ID=""; NP_RENDERER="" ;;
        esac
        log "netplan entry: $NP_STATUS ${NP_TYPE:+$NP_TYPE.$NP_ID} (renderer: ${NP_RENDERER:-none})"
    fi

    # Inspect NetworkManager if active
    if (( NM_ACTIVE )); then
        local nmout; local -a nmf
        nmout=$(python3 "$HELPER" nm_info "$IFACE" 2>>"$LOG_FILE") || true
        mapfile -t nmf <<<"$nmout"
        NM_DEV_STATE=${nmf[0]:-unknown}
        NM_ACT_UUID=${nmf[1]:-}
        NM_ACT_NAME=${nmf[2]:-}
        NM_ACT_FILE=${nmf[3]:-}
        NM_OLD_ACT_UUID=$NM_ACT_UUID
        log "NM state: $NM_DEV_STATE (active: ${NM_ACT_NAME:-none} ${NM_ACT_UUID:-} ${NM_ACT_FILE:-})"
    fi

    if [[ $REQ_BACKEND == nm ]]; then
        ensure_nm_running
        NET_BACKEND="nm"
    elif [[ $REQ_BACKEND == netplan ]]; then
        (( HAS_NETPLAN )) || die "Netplan (with python3-yaml) isn't available on this machine." "Nothing was changed."
        NET_BACKEND="netplan"
    elif (( ! HAS_NETPLAN )); then
        ensure_nm_running
        NET_BACKEND="nm"
    elif [[ ${NP_RENDERER,,} == networkmanager ]]; then
        if [[ $NP_STATUS == NONE || $NP_TYPE == nm-devices ]]; then
            ensure_nm_running
            NET_BACKEND="nm"
        elif [[ $NP_STATUS == FOUND ]]; then
            # Explicit netplan entry rendered by NetworkManager.
            if (( HAS_NM )); then
                say ""
                say "  $IFACE is defined in netplan (with NetworkManager as renderer):"
                printf '    1) Update the existing netplan config (NetworkManager applies it)\n'
                printf '    2) Switch %s to a native NetworkManager profile (nmcli)\n' "$IFACE"
                while true; do
                    ask "How should $IFACE be configured?" "1"
                    case $ANSWER in
                        1) NET_BACKEND="netplan"; break ;;
                        2) ensure_nm_running; NET_BACKEND="nm"; break ;;
                        *) warn "Please enter 1 or 2." ;;
                    esac
                done
            else
                NET_BACKEND="netplan"
            fi
        else
            die "This machine's netplan setup is more customised than this script can safely handle ($NP_STATUS)." \
                "Nothing was changed. Ask IT to set the static IP by hand."
        fi
    elif (( NM_ACTIVE )); then
        if [[ $NP_STATUS == NONE && $NM_DEV_STATE != unmanaged && $NM_DEV_STATE != *externally* ]]; then
            NET_BACKEND="nm"
        else
            say ""
            say "  Both netplan (systemd-networkd) and NetworkManager are available:"
            printf '    1) Netplan / systemd-networkd (current for %s)\n' "$IFACE"
            printf '    2) NetworkManager (nmcli)\n'
            while true; do
                ask "Which one should manage $IFACE?" "1"
                case $ANSWER in
                    1) NET_BACKEND="netplan"; break ;;
                    2) NET_BACKEND="nm"; break ;;
                    *) warn "Please enter 1 or 2." ;;
                esac
            done
        fi
    else
        NET_BACKEND="netplan"
    fi

    if [[ $NET_BACKEND == netplan ]]; then
        if [[ $NP_STATUS != FOUND && $NP_STATUS != NONE ]]; then
            die "This machine's netplan setup is more customised than this script can safely handle ($NP_STATUS)." \
                "Nothing was changed. Ask IT to set the static IP by hand."
        fi
        if [[ $NP_TYPE == nm-devices ]]; then
            die "$IFACE is owned by NetworkManager's netplan backend ($NP_ID). Use --nm instead." "Nothing was changed."
        fi
        if [[ ${NP_RENDERER,,} == networkmanager ]]; then
            ensure_nm_running
        fi
        row "Managed by:" "netplan (${NP_RENDERER:-networkd})"
    else
        # Refresh NM info if we just started NetworkManager.
        if [[ -z $NM_DEV_STATE ]]; then
            local nmout; local -a nmf
            nmout=$(python3 "$HELPER" nm_info "$IFACE" 2>>"$LOG_FILE") || true
            mapfile -t nmf <<<"$nmout"
            NM_DEV_STATE=${nmf[0]:-unknown}
            NM_ACT_UUID=${nmf[1]:-}
            NM_ACT_NAME=${nmf[2]:-}
            NM_ACT_FILE=${nmf[3]:-}
            NM_OLD_ACT_UUID=$NM_ACT_UUID
        fi
        if (( HAS_NETPLAN )) && [[ $NP_STATUS == FOUND && $NP_TYPE != nm-devices ]]; then
            NM_TAKEOVER_NETPLAN=1
        fi
        if [[ $NM_DEV_STATE == unmanaged || $NM_DEV_STATE == *externally* ]]; then
            NM_NEED_MANAGED_CONF=1
        fi
        select_nm_profile
        local tag="existing profile: $NM_CON_NAME"
        [[ $NM_ACTION == create ]] && tag="new profile: $NM_CON_NAME"
        row "Managed by:" "NetworkManager ($tag)"
    fi
}

choose_interface() {
    step "Step 1 of 4: Checking this machine's current network"
    local -a ifaces
    mapfile -t ifaces < <(list_interfaces)
    (( ${#ifaces[@]} > 0 )) || die "No network ports were found on this machine." "Nothing was changed."

    if (( ${#ifaces[@]} == 1 )); then
        IFACE=${ifaces[0]}
    else
        local def i n cidr
        def=$(default_route_iface)
        if [[ -z $def ]]; then
            def=${ifaces[0]}
            for n in "${ifaces[@]}"; do has_cable "$n" && { def=$n; break; }; done
        fi
        say "  This machine has more than one network port:"
        for i in "${!ifaces[@]}"; do
            n=${ifaces[$i]}; cidr=$(iface_ipv4 "$n")
            printf '    %d) %-12s %-24s current IP: %s\n' $((i + 1)) "$n" "($(cable_status "$n"))" "${cidr:-none}"
        done
        while true; do
            ask "Which one should get the static IP? (type the number or the name)" "$def"
            if [[ $ANSWER =~ ^[0-9]+$ ]] && (( 10#$ANSWER >= 1 && 10#$ANSWER <= ${#ifaces[@]} )); then
                IFACE=${ifaces[10#$ANSWER - 1]}; break
            fi
            for n in "${ifaces[@]}"; do [[ $n == "$ANSWER" ]] && { IFACE=$n; break 2; }; done
            warn "\"$ANSWER\" isn't one of the choices above."
        done
    fi

    local cidr; cidr=$(iface_ipv4 "$IFACE")
    CUR_IP=${cidr%/*}; CUR_PREFIX=${cidr#*/}
    [[ -z $cidr ]] && { CUR_IP=""; CUR_PREFIX=""; }
    iface_is_dhcp "$IFACE" && CUR_DHCP=1 || CUR_DHCP=0
    CUR_GW=$(iface_gateway "$IFACE")
    CUR_DNS_CSV=$(iface_dns "$IFACE")
    if ssh_installed; then CUR_SSH_PORTS=$(current_ssh_ports); else CUR_SSH_PORTS=""; fi

    local how="set by hand (static)"
    (( CUR_DHCP )) && how="assigned automatically (DHCP)"
    say ""
    row "Network port:" "$IFACE ($(cable_status "$IFACE"))"
    if [[ -n $cidr ]]; then
        row "IP address:"  "$CUR_IP, $how"
        row "Subnet mask:" "$(prefix2mask "$CUR_PREFIX")"
    else
        row "IP address:"  "none"
    fi
    row "Gateway:"      "${CUR_GW:-none}"
    row "DNS servers:"  "${CUR_DNS_CSV:-none}"
    if ssh_installed; then row "SSH:" "installed, port ${CUR_SSH_PORTS:-unknown}"
    else row "SSH:" "not installed yet (will be installed)"; fi

    choose_backend
}

ask_settings() {
    step "Step 2 of 4: Your new settings"
    local def_ip="" def_mask def_gw def_dns def_port p n rc w
    (( CUR_DHCP == 0 )) && def_ip=$CUR_IP

    # --- IP address + subnet mask
    while true; do
        ask "New static IP address for this machine (example: 172.16.10.43)" "$def_ip"
        if ! NEW_IP=$(normalize_ipv4 "$ANSWER"); then
            warn "\"$ANSWER\" isn't a valid IP address. It should look like 172.16.10.43"; continue
        fi
        ip_is_usable "$NEW_IP" || continue
        def_ip=$NEW_IP

        def_mask=$(prefix2mask "${CUR_PREFIX:-24}")
        while true; do
            ask "Subnet mask (most networks use 255.255.255.0)" "$def_mask"
            NEW_PREFIX=$(parse_mask "$ANSWER") && break
            warn "\"$ANSWER\" isn't a valid subnet mask. Example: 255.255.255.0"
        done
        if [[ $NEW_IP == "$(network_of "$NEW_IP" "$NEW_PREFIX")" || $NEW_IP == "$(broadcast_of "$NEW_IP" "$NEW_PREFIX")" ]]; then
            warn "$NEW_IP is a reserved address on that network and can't be used. Pick a different IP."
            def_ip=""; continue
        fi

        if [[ $NEW_IP != "$CUR_IP" ]]; then
            info "Checking whether another device is already using $NEW_IP ..."
            ip_in_use "$NEW_IP"; rc=$?
            if (( rc == 0 )); then
                warn "Another device on the network answered at $NEW_IP."
                info "If two devices share an IP, both will have connection problems."
                yes_no "Use $NEW_IP anyway?" n || { def_ip=""; continue; }
            elif (( rc == 1 )); then
                ok "Nothing answered at $NEW_IP - it looks free"
            else
                info "(Couldn't check from here - this machine isn't on that network yet.)"
            fi
        fi
        break
    done

    # --- Gateway
    if [[ -n $CUR_GW ]] && same_subnet "$CUR_GW" "$NEW_IP" "$NEW_PREFIX"; then
        def_gw=$CUR_GW
    else
        def_gw=$(int2ip $(( $(ip2int "$(network_of "$NEW_IP" "$NEW_PREFIX")") + 1 )))
        [[ $def_gw == "$NEW_IP" ]] && def_gw=""
    fi
    while true; do
        ask "Gateway (router) address - ask IT if unsure" "$def_gw"
        if ! NEW_GW=$(normalize_ipv4 "$ANSWER"); then
            warn "\"$ANSWER\" isn't a valid IP address."; continue
        fi
        if ! same_subnet "$NEW_GW" "$NEW_IP" "$NEW_PREFIX"; then
            warn "$NEW_GW isn't on the same network as $NEW_IP (mask $(prefix2mask "$NEW_PREFIX"))."
            info "Double-check the gateway and the subnet mask. (Ctrl+C quits without changes.)"
            continue
        fi
        if [[ $NEW_GW == "$NEW_IP" ]]; then
            warn "The gateway can't be the same as this machine's own IP."; continue
        fi
        if [[ $NEW_GW == "$(network_of "$NEW_IP" "$NEW_PREFIX")" || $NEW_GW == "$(broadcast_of "$NEW_IP" "$NEW_PREFIX")" ]]; then
            warn "$NEW_GW is a reserved address on that network and can't be the gateway."; continue
        fi
        break
    done

    # --- DNS
    def_dns=${CUR_DNS_CSV:-$NEW_GW}
    def_dns=${def_dns//,/, }
    while true; do
        ask "DNS server(s), separated by commas" "$def_dns"
        local -a raw=() list=()
        read -ra raw <<<"${ANSWER//,/ }"
        local bad_entry=""
        for w in "${raw[@]}"; do
            if n=$(normalize_ipv4 "$w"); then list+=("$n"); else bad_entry=$w; break; fi
        done
        [[ -n $bad_entry ]] && { warn "\"$bad_entry\" isn't a valid IP address."; continue; }
        (( ${#list[@]} )) || { warn "Please enter at least one DNS server."; continue; }
        NEW_DNS_CSV=$(IFS=,; printf '%s' "${list[*]}")
        break
    done

    # --- SSH port
    def_port=${DEFAULT_SSH_PORT:-${CUR_SSH_PORTS%% *}}
    def_port=${def_port:-22}
    while true; do
        ask "SSH port (22 is standard; any number from 1024 to 65535 works)" "$def_port"
        p=0; [[ $ANSWER =~ ^[0-9]{1,5}$ ]] && p=$((10#$ANSWER))
        if ! (( p == 22 || (p >= 1024 && p <= 65535) )); then
            warn "Please enter 22, or a number from 1024 to 65535."; continue
        fi
        if port_listeners "$p" | grep -q . && [[ " $CUR_SSH_PORTS " != *" $p "* ]]; then
            n=$(port_owner "$p")
            warn "Port $p is already used by another program${n:+ ($n)}. Pick a different one."; continue
        fi
        NEW_PORT=$p
        break
    done
}

review() {
    local out l; local -a lines
    NOTES=()
    NET_ALREADY=0
    if [[ $NET_BACKEND == netplan ]]; then
        out=$(python3 "$HELPER" build "$NP_TYPE.$NP_ID" "$NEW_IP/$NEW_PREFIX" "$NEW_GW" "$NEW_DNS_CSV" 2>>"$LOG_FILE") \
            || die "Couldn't read the current network settings." "Nothing was changed."
        mapfile -t lines <<<"$out"
        (( ${#lines[@]} >= 3 )) || die "Couldn't work out the new network settings." "Nothing was changed."
        ADDR_JSON=${lines[0]}; ROUTES_JSON=${lines[1]}; DNS_JSON=${lines[2]}
        for l in "${lines[@]:3}"; do [[ $l == "NOTE "* ]] && NOTES+=("${l#NOTE }"); done
        if [[ $NP_STATUS == FOUND && $CUR_IP == "$NEW_IP" ]] &&
           python3 "$HELPER" verify "$NP_TYPE.$NP_ID" "$NEW_IP/$NEW_PREFIX" "$NEW_GW" "$NEW_DNS_CSV" >/dev/null 2>&1; then
            NET_ALREADY=1
        fi
    else
        out=$(python3 "$HELPER" nm_build "$NM_CON_UUID" "$NEW_IP/$NEW_PREFIX" "$NEW_GW" "$NEW_DNS_CSV" 2>>"$LOG_FILE") \
            || die "Couldn't read the current NetworkManager settings." "Nothing was changed."
        mapfile -t lines <<<"$out"
        NM_ROUTES_STR=${lines[0]:-}
        for l in "${lines[@]:1}"; do [[ $l == "NOTE "* ]] && NOTES+=("${l#NOTE }"); done
        (( NM_TAKEOVER_NETPLAN )) && NOTES+=("The existing netplan entry ($NP_TYPE.$NP_ID) will be removed so NetworkManager manages $IFACE without conflicts.")
        (( NM_NEED_MANAGED_CONF )) && NOTES+=("NetworkManager will be configured to manage wired devices ($NM_MANAGED_CONF).")
        if [[ $NM_ACTION == modify && $CUR_IP == "$NEW_IP" && $NM_OLD_ACT_UUID == "$NM_CON_UUID" && $NM_TAKEOVER_NETPLAN == 0 && $NM_NEED_MANAGED_CONF == 0 ]] &&
           python3 "$HELPER" nm_verify "$NM_CON_UUID" "$IFACE" "$NEW_IP/$NEW_PREFIX" "$NEW_GW" "$NEW_DNS_CSV" yes >/dev/null 2>&1; then
            NET_ALREADY=1
        fi
    fi

    SSH_ALREADY=0
    if ssh_installed && [[ $CUR_SSH_PORTS == "$NEW_PORT" ]] && port_listeners "$NEW_PORT" | grep -q .; then
        SSH_ALREADY=1
    fi

    change() { if [[ $1 == "$2" ]]; then printf '%s  (no change)' "$2"; else printf '%s  ->  %s' "${1:-none}" "$2"; fi; }
    step "Please check these settings"
    row "Network port:" "$IFACE"
    if [[ $NET_BACKEND == nm ]]; then
        row "Managed by:" "NetworkManager ($NM_CON_NAME)"
    else
        row "Managed by:" "netplan (${NP_RENDERER:-networkd})"
    fi
    row "IP address:"   "$(change "$CUR_IP" "$NEW_IP")"
    row "Subnet mask:"  "$(change "${CUR_PREFIX:+$(prefix2mask "$CUR_PREFIX")}" "$(prefix2mask "$NEW_PREFIX")")"
    row "Gateway:"      "$(change "$CUR_GW" "$NEW_GW")"
    row "DNS servers:"  "$(change "${CUR_DNS_CSV//,/, }" "${NEW_DNS_CSV//,/, }")"
    row "SSH port:"     "$(change "$CUR_SSH_PORTS" "$NEW_PORT")"
    ssh_installed || info "The SSH server (openssh-server) will be installed - this needs internet access."
    if [[ $SELINUX_MODE != Disabled && $NEW_PORT != 22 ]] && ! command -v semanage >/dev/null 2>&1; then
        info "SELinux is $SELINUX_MODE; policycoreutils-python-utils will be installed (if online) to allow SSH on port $NEW_PORT."
    fi
    for l in "${NOTES[@]}"; do info "Note: $l"; done
    has_cable "$IFACE" || warn "$IFACE shows no network link (unplugged cable?). The new IP can't be tested without one."

    if (( NET_ALREADY && SSH_ALREADY )); then
        say ""; ok "This machine is already set up exactly like this. Nothing to do."; exit 0
    fi
    say ""
    yes_no "Apply these settings now?" n || { say "  OK - nothing was changed."; exit 0; }
}

make_backup() {
    local f any=0
    BACKUP_DIR="/root/static-ip-ssh-backup-$(date +%Y%m%d-%H%M%S)"
    { mkdir -p "$BACKUP_DIR/ssh" && chmod 700 "$BACKUP_DIR"; } >>"$LOG_FILE" 2>&1 \
        || die "Couldn't make a backup in $BACKUP_DIR." "Nothing was changed."
    if [[ -d /etc/netplan ]]; then
        cp -a /etc/netplan "$BACKUP_DIR/netplan" >>"$LOG_FILE" 2>&1 \
            || die "Couldn't back up /etc/netplan." "Nothing was changed."
    fi
    if [[ -d $NM_CONN_DIR ]]; then
        cp -a "$NM_CONN_DIR" "$BACKUP_DIR/nm-connections" >>"$LOG_FILE" 2>&1 \
            || die "Couldn't back up $NM_CONN_DIR." "Nothing was changed."
    fi
    if [[ -d $NM_CONF_DIR ]]; then
        cp -a "$NM_CONF_DIR" "$BACKUP_DIR/nm-conf.d" >>"$LOG_FILE" 2>&1 \
            || die "Couldn't back up $NM_CONF_DIR." "Nothing was changed."
    fi
    if [[ -d $IFCFG_DIR ]]; then
        for f in "$IFCFG_DIR"/ifcfg-* "$IFCFG_DIR"/route-*; do
            [[ -f $f && ${f##*/} != ifcfg-lo ]] || continue
            (( any == 0 )) && { mkdir -p "$BACKUP_DIR/network-scripts"; any=1; }
            cp -a "$f" "$BACKUP_DIR/network-scripts/" >>"$LOG_FILE" 2>&1 \
                || die "Couldn't back up $IFCFG_DIR." "Nothing was changed."
        done
    fi
    [[ -f /etc/ssh/sshd_config ]]   && cp -a /etc/ssh/sshd_config "$BACKUP_DIR/ssh/"
    [[ -d /etc/ssh/sshd_config.d ]] && cp -a /etc/ssh/sshd_config.d "$BACKUP_DIR/ssh/"
    WILL_CREATE_CLOUD=0
    [[ -d ${CLOUD_INIT_OFF%/*} && ! -e $CLOUD_INIT_OFF ]] && WILL_CREATE_CLOUD=1

    write_undo_instructions
    say ""
    ok "Backed up the current settings to $BACKUP_DIR"
}

write_undo_instructions() {
    {
        echo "Backup made by static-ip-ssh-setup.sh on $(date)"
        echo
        echo "To undo the network change (run at the machine's own screen):"
        if [[ -d $BACKUP_DIR/netplan ]]; then
            echo "  sudo rm -f /etc/netplan/*.yaml"
            echo "  sudo cp -a $BACKUP_DIR/netplan/. /etc/netplan/"
        fi
        if [[ -d $BACKUP_DIR/nm-connections ]]; then
            echo "  sudo rm -f $NM_CONN_DIR/*"
            echo "  sudo cp -a $BACKUP_DIR/nm-connections/. $NM_CONN_DIR/"
            echo "  sudo chmod 600 $NM_CONN_DIR/*"
        fi
        if [[ -d $BACKUP_DIR/nm-conf.d ]]; then
            echo "  sudo rm -f $NM_CONF_DIR/*"
            echo "  sudo cp -a $BACKUP_DIR/nm-conf.d/. $NM_CONF_DIR/"
        fi
        if [[ -d $BACKUP_DIR/network-scripts ]]; then
            echo "  sudo cp -a $BACKUP_DIR/network-scripts/. $IFCFG_DIR/"
        fi
        (( WILL_CREATE_CLOUD )) && echo "  sudo rm -f $CLOUD_INIT_OFF"
        [[ -d $BACKUP_DIR/netplan ]] && echo "  sudo netplan apply"
        if [[ $NET_BACKEND == nm ]]; then
            echo "  sudo nmcli general reload"
            echo "  sudo nmcli connection reload"
            [[ -n $NM_OLD_ACT_UUID ]] && echo "  sudo nmcli connection up uuid $NM_OLD_ACT_UUID"
        fi
        echo
        echo "To undo the SSH port change:"
        echo "  sudo rm -f $SSH_DROPIN"
        echo "  sudo cp -a $BACKUP_DIR/ssh/sshd_config /etc/ssh/sshd_config"
        [[ -d $BACKUP_DIR/ssh/sshd_config.d ]] && echo "  sudo cp -a $BACKUP_DIR/ssh/sshd_config.d/. /etc/ssh/sshd_config.d/"
        if (( SELINUX_PORT_ADDED )); then
            echo "  sudo semanage port -d -t ssh_port_t -p tcp $NEW_PORT"
        fi
        if [[ $FW_KIND == firewalld && -n $FW_RULE_ADDED ]]; then
            echo "  sudo firewall-cmd --permanent ${FW_ZONE:+--zone=$FW_ZONE }--remove-$FW_RULE_ADDED && sudo firewall-cmd --reload"
        fi
        echo "  sudo systemctl daemon-reload"
        if (( IS_RHEL )); then
            echo "  sudo systemctl restart ${SSH_SVC}.service"
        else
            echo "  sudo systemctl restart ${SSH_SVC}.socket     (or: sudo systemctl restart $SSH_SVC)"
        fi
    } >"$BACKUP_DIR/HOW-TO-UNDO.txt"
}

detach_if_remote() {
    (( REMOTE )) || return 0
    warn "Your SSH connection will drop now. In about a minute, reconnect with:"
    info "    ssh -p $NEW_PORT ${SUDO_USER:-your-username}@$NEW_IP"
    info "If the new settings don't work, this machine puts the old ones back by itself."
    info "Everything that happens next is written to $LOG_FILE"
    exec </dev/null >>"$LOG_FILE" 2>&1
    DETACHED=1 BOLD='' RED='' GREEN='' YELLOW='' CYAN='' RESET=''
}

verify_live_network() {
    local extra
    if wait_for_ip && gateway_reachable "$NEW_GW"; then
        ok "This machine is now $NEW_IP and can reach its gateway ($NEW_GW)"
        NET_RESULT=ok
    else
        bad "With the new settings, this machine can't reach the gateway ($NEW_GW)."
        info "Usual causes: wrong gateway or subnet mask, an unplugged cable, or the IP"
        info "belongs to a different network/VLAN than this port is plugged into."
        if yes_no "Put the old network settings back? (recommended - automatic in 60 seconds)" y 60; then
            rollback_network
            die "The static IP was NOT set. Your old network settings are back." \
                "SSH was not changed either. Check the IP, mask and gateway with IT, then run this again."
        fi
        warn "Keeping the new settings even though the gateway didn't answer."
        NET_RESULT=unverified
    fi

    extra=$(ip -4 -o addr show dev "$IFACE" scope global 2>/dev/null | awk -v keep="$NEW_IP/$NEW_PREFIX" '$4!=keep{print $4}' | xargs)
    [[ -n $extra ]] && info "The old address ($extra) is still attached for now; it goes away after a reboot."
}

apply_network_netplan() {
    local p="$NP_TYPE.$NP_ID" kv errs_before errs_after new_errs problems
    local -a hint=()
    [[ $NP_STATUS == NONE ]] && hint=(--origin-hint "$NEW_NETPLAN_FILE")
    local fail_msg="Your old settings were put back. Nothing was applied."

    errs_before=$(netplan_errors)
    # netplan adds to lists rather than replacing them, so clear the old values first.
    if [[ $NP_STATUS == FOUND ]]; then
        for kv in "$p.gateway4=null" "$p.addresses=null" "$p.routes=null" "$p.nameservers.addresses=null"; do
            np_set "$kv" || { restore_netplan_files; die "Couldn't update the network settings." "$fail_msg"; }
        done
    fi
    for kv in "$p.dhcp4=false" "$p.addresses=$ADDR_JSON" "$p.routes=$ROUTES_JSON" "$p.nameservers.addresses=$DNS_JSON"; do
        np_set "${hint[@]}" "$kv" || { restore_netplan_files; die "Couldn't update the network settings." "$fail_msg"; }
    done
    chmod 600 /etc/netplan/*.yaml 2>/dev/null

    # Double-check the result before touching the live network.
    if ! problems=$(python3 "$HELPER" verify "$p" "$NEW_IP/$NEW_PREFIX" "$NEW_GW" "$NEW_DNS_CSV" 2>&1); then
        log "verify failed: $problems"
        restore_netplan_files
        die "The new network settings didn't come out as expected: ${problems//$'\n'/; }" "$fail_msg"
    fi
    errs_after=$(netplan_errors)
    new_errs=$(comm -13 <(printf '%s\n' "$errs_before") <(printf '%s\n' "$errs_after") | grep .)
    if [[ -n $new_errs ]]; then
        log "netplan errors: $new_errs"
        restore_netplan_files
        die "netplan reported a problem with the new settings: ${new_errs//$'\n'/; }" "$fail_msg"
    fi
    ok "New network settings written and checked"

    detach_if_remote

    info "Applying the new network settings (this can take up to 30 seconds)..."
    if ! netplan apply >>"$LOG_FILE" 2>&1; then
        bad "netplan reported an error while applying the settings."
        rollback_network
        die "The static IP was NOT set. Your old network settings are back." "SSH was not changed."
    fi

    verify_live_network
}

apply_network_nm() {
    local fail_msg="Your old settings were put back. Nothing was applied."
    local out problems

    if (( NM_TAKEOVER_NETPLAN )); then
        np_set "$NP_TYPE.$NP_ID=null" || { restore_nm_files; die "Couldn't remove the old netplan entry for $IFACE." "$fail_msg"; }
    fi
    if (( NM_NEED_MANAGED_CONF )); then
        mkdir -p "$NM_CONF_DIR"
        printf '[keyfile]\nunmanaged-devices=none\n' >"$NM_MANAGED_CONF"
        NM_CREATED_MANAGED_CONF=1
    fi

    if [[ $NM_ACTION == create ]]; then
        # Start with autoconnect=no so NM doesn't activate before we finish checking.
        if ! out=$(nmcli connection add \
            type ethernet \
            con-name "$NM_CON_NAME" \
            ifname "$IFACE" \
            connection.autoconnect no \
            connection.autoconnect-priority 100 \
            ipv4.method manual \
            ipv4.addresses "$NEW_IP/$NEW_PREFIX" \
            ipv4.gateway "$NEW_GW" \
            ipv4.dns "$NEW_DNS_CSV" \
            ipv4.ignore-auto-dns yes \
            ipv4.never-default no 2>&1); then
            log "nmcli add failed: $out"
            restore_nm_files
            die "Couldn't create the NetworkManager profile." "$fail_msg"
        fi
        log "nmcli add: $out"
        if [[ $out =~ \(([0-9a-fA-F-]{36})\) ]]; then
            NM_CON_UUID=${BASH_REMATCH[1]}
        else
            NM_CON_UUID=$(nmcli -t -f NAME,UUID connection show 2>/dev/null | awk -F: -v n="$NM_CON_NAME" '$1==n {print $2; exit}')
        fi
        [[ -n $NM_CON_UUID ]] || { restore_nm_files; die "Couldn't find the UUID of the new NetworkManager profile." "$fail_msg"; }
        NM_CREATED=1
        if [[ -n $NM_ROUTES_STR ]]; then
            nmcli connection modify uuid "$NM_CON_UUID" ipv4.routes "$NM_ROUTES_STR" >>"$LOG_FILE" 2>&1 \
                || { restore_nm_files; die "Couldn't save extra routes on the NetworkManager profile." "$fail_msg"; }
        fi
        if ! problems=$(python3 "$HELPER" nm_verify "$NM_CON_UUID" "$IFACE" "$NEW_IP/$NEW_PREFIX" "$NEW_GW" "$NEW_DNS_CSV" no 2>&1); then
            log "nm_verify failed: $problems"
            restore_nm_files
            nmcli connection reload >>"$LOG_FILE" 2>&1 || true
            die "The new NetworkManager settings didn't come out as expected: ${problems//$'\n'/; }" "$fail_msg"
        fi
    else
        if ! nmcli connection modify uuid "$NM_CON_UUID" \
            connection.interface-name "$IFACE" \
            connection.autoconnect yes \
            ipv4.method manual \
            ipv4.addresses "$NEW_IP/$NEW_PREFIX" \
            ipv4.gateway "$NEW_GW" \
            ipv4.dns "$NEW_DNS_CSV" \
            ipv4.ignore-auto-dns yes \
            ipv4.never-default no \
            ipv4.routes "$NM_ROUTES_STR" >>"$LOG_FILE" 2>&1; then
            restore_nm_files
            nmcli connection reload >>"$LOG_FILE" 2>&1 || true
            die "Couldn't update the NetworkManager profile." "$fail_msg"
        fi
        if ! problems=$(python3 "$HELPER" nm_verify "$NM_CON_UUID" "$IFACE" "$NEW_IP/$NEW_PREFIX" "$NEW_GW" "$NEW_DNS_CSV" yes 2>&1); then
            log "nm_verify failed: $problems"
            restore_nm_files
            nmcli connection reload >>"$LOG_FILE" 2>&1 || true
            die "The new NetworkManager settings didn't come out as expected: ${problems//$'\n'/; }" "$fail_msg"
        fi
    fi
    ok "New NetworkManager settings written and checked"

    detach_if_remote

    info "Applying the new NetworkManager settings (this can take up to 30 seconds)..."
    if (( NM_TAKEOVER_NETPLAN )); then
        netplan apply >>"$LOG_FILE" 2>&1 || true
    fi
    if (( NM_NEED_MANAGED_CONF )); then
        nmcli general reload >>"$LOG_FILE" 2>&1 || true
        nmcli device set "$IFACE" managed yes >>"$LOG_FILE" 2>&1 || true
        sleep 1
    fi
    if (( NM_CREATED )); then
        nmcli connection modify uuid "$NM_CON_UUID" connection.autoconnect yes >>"$LOG_FILE" 2>&1 || true
    fi
    local up_rc=0
    if [[ $NM_CON_TYPE == 802-3-ethernet ]]; then
        nmcli connection up uuid "$NM_CON_UUID" ifname "$IFACE" >>"$LOG_FILE" 2>&1 || up_rc=$?
    else
        nmcli connection up uuid "$NM_CON_UUID" >>"$LOG_FILE" 2>&1 || up_rc=$?
    fi
    if (( up_rc != 0 )); then
        bad "NetworkManager reported an error while activating the new profile."
        rollback_network
        die "The static IP was NOT set. Your old network settings are back." "SSH was not changed."
    fi

    verify_live_network
}

apply_network() {
    step "Step 3 of 4: Setting the static IP"
    NET_RESULT=failed
    if (( WILL_CREATE_CLOUD )); then
        echo 'network: {config: disabled}' >"$CLOUD_INIT_OFF" \
            && ok "Stopped cloud-init from overwriting the network settings at boot"
    fi
    if (( NET_ALREADY )); then
        ok "The network is already set up this way - no change needed"
        NET_RESULT=unchanged; return 0
    fi
    if [[ $NET_BACKEND == nm ]]; then
        apply_network_nm
    else
        apply_network_netplan
    fi
}

configure_selinux_ssh() {
    [[ $SELINUX_MODE != Disabled && $NEW_PORT != 22 ]] || return 0
    if ! command -v semanage >/dev/null 2>&1; then
        local pkgmgr=""
        if command -v dnf >/dev/null 2>&1; then pkgmgr=dnf
        elif command -v yum >/dev/null 2>&1; then pkgmgr=yum; fi
        if [[ -n $pkgmgr ]]; then
            info "Installing policycoreutils-python-utils so SELinux can allow SSH on port $NEW_PORT..."
            "$pkgmgr" install -y policycoreutils-python-utils >>"$LOG_FILE" 2>&1 || true
        fi
    fi
    if ! command -v semanage >/dev/null 2>&1; then
        if [[ $SELINUX_MODE == Enforcing ]]; then
            bad "SELinux is Enforcing and semanage isn't installed, so SELinux will block SSH on port $NEW_PORT."
            info "Install policycoreutils-python-utils and run: sudo semanage port -a -t ssh_port_t -p tcp $NEW_PORT"
            return 1
        fi
        warn "SELinux is $SELINUX_MODE and semanage isn't installed; skipping SELinux port label."
        return 0
    fi
    if selinux_port_allowed "$NEW_PORT"; then
        ok "SELinux already allows SSH on port $NEW_PORT"
        return 0
    fi
    if semanage port -a -t ssh_port_t -p tcp "$NEW_PORT" >>"$LOG_FILE" 2>&1 ||
       semanage port -m -t ssh_port_t -p tcp "$NEW_PORT" >>"$LOG_FILE" 2>&1; then
        SELINUX_PORT_ADDED=1
        ok "Allowed port $NEW_PORT for SSH in SELinux"
        write_undo_instructions
        return 0
    fi
    if [[ $SELINUX_MODE == Enforcing ]]; then
        bad "Couldn't allow port $NEW_PORT in SELinux."
        info "Try by hand: sudo semanage port -a -t ssh_port_t -p tcp $NEW_PORT"
        return 1
    fi
    warn "Couldn't label port $NEW_PORT in SELinux (SELinux is $SELINUX_MODE)."
    return 0
}

open_firewall() {
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        FW_KIND=firewalld
        local z
        z=$(firewall-cmd --get-zone-of-interface="$IFACE" 2>/dev/null || true)
        [[ -z $z ]] && z=$(firewall-cmd --get-default-zone 2>/dev/null || true)
        FW_ZONE=$z
        local -a zarg=()
        [[ -n $z ]] && zarg=(--zone="$z")
        local ok_fw=0
        if [[ $NEW_PORT == 22 ]]; then
            if firewall-cmd --permanent "${zarg[@]}" --add-service=ssh >>"$LOG_FILE" 2>&1 &&
               firewall-cmd --reload >>"$LOG_FILE" 2>&1; then
                FW_RULE_ADDED="service=ssh"
                ok_fw=1
            fi
        else
            if firewall-cmd --permanent "${zarg[@]}" --add-port="$NEW_PORT/tcp" >>"$LOG_FILE" 2>&1 &&
               firewall-cmd --reload >>"$LOG_FILE" 2>&1; then
                FW_RULE_ADDED="port=$NEW_PORT/tcp"
                ok_fw=1
            fi
        fi
        if (( ok_fw )); then
            ok "Firewall (firewalld${z:+, zone $z}) is on - opened port $NEW_PORT for SSH"
            write_undo_instructions
        else
            warn "Couldn't add a firewalld rule for port $NEW_PORT. Run: sudo firewall-cmd --permanent --add-port=$NEW_PORT/tcp && sudo firewall-cmd --reload"
        fi
        return 0
    fi
    if command -v firewall-offline-cmd >/dev/null 2>&1 && systemctl list-unit-files firewalld.service --no-legend 2>/dev/null | grep -q .; then
        FW_KIND=firewalld
        if [[ $NEW_PORT == 22 ]]; then
            firewall-offline-cmd --add-service=ssh >>"$LOG_FILE" 2>&1 && FW_RULE_ADDED="service=ssh" || true
        else
            firewall-offline-cmd --add-port="$NEW_PORT/tcp" >>"$LOG_FILE" 2>&1 && FW_RULE_ADDED="port=$NEW_PORT/tcp" || true
        fi
        ok "Firewall (firewalld) is off. Added a rule for port $NEW_PORT anyway, so SSH keeps working if it's turned on later."
        write_undo_instructions
        return 0
    fi
    if command -v ufw >/dev/null 2>&1; then
        FW_KIND=ufw
        if ufw allow "$NEW_PORT/tcp" comment 'SSH' >>"$LOG_FILE" 2>&1; then
            if ufw status 2>/dev/null | grep -q '^Status: active'; then
                ok "Firewall (UFW) is on - opened port $NEW_PORT for SSH"
            else
                ok "Firewall (UFW) is off. Added a rule for port $NEW_PORT anyway, so SSH keeps working if it's turned on later."
            fi
        else
            warn "Couldn't add a firewall rule for port $NEW_PORT. If UFW is turned on, run: sudo ufw allow $NEW_PORT/tcp"
        fi
        return 0
    fi
    info "No firewalld or UFW firewall installed - nothing to open."
}

restart_ssh() {
    systemctl daemon-reload >>"$LOG_FILE" 2>&1
    # Ubuntu 24.04 normally starts SSH through "ssh.socket"; Rocky Linux uses "sshd.service".
    if systemctl is-enabled --quiet "${SSH_SVC}.socket" 2>/dev/null; then SSH_MODE=socket
    elif systemctl is-enabled --quiet "${SSH_SVC}.service" 2>/dev/null; then SSH_MODE=service
    elif (( ! IS_RHEL )) && systemctl cat "${SSH_SVC}.socket" >/dev/null 2>&1; then SSH_MODE=socket
    else SSH_MODE=service; fi
    log "ssh start mode: ${SSH_SVC}.${SSH_MODE}"
    systemctl enable "${SSH_SVC}.${SSH_MODE}" >>"$LOG_FILE" 2>&1
    systemctl restart "${SSH_SVC}.${SSH_MODE}" >>"$LOG_FILE" 2>&1
}

apply_ssh() {
    step "Step 4 of 4: Turning on SSH (port $NEW_PORT)"
    SSH_RESULT=failed

    if ! ssh_installed; then
        info "Installing the SSH server (openssh-server)..."
        local inst_ok=0
        install_ssh_server && ssh_installed && inst_ok=1
        if (( inst_ok )); then
            ok "Installed the SSH server"
            detect_ssh_svc
            [[ -f $BACKUP_DIR/ssh/sshd_config ]]   || cp -a /etc/ssh/sshd_config "$BACKUP_DIR/ssh/"
            [[ -d $BACKUP_DIR/ssh/sshd_config.d || ! -d /etc/ssh/sshd_config.d ]] || cp -a /etc/ssh/sshd_config.d "$BACKUP_DIR/ssh/"
        else
            bad "Couldn't install the SSH server."
            if (( IS_RHEL )); then
                info "Check that this machine has internet access, run:  sudo dnf install openssh-server"
            else
                info "Check that this machine has internet access, run:  sudo apt install openssh-server"
            fi
            info "and then run this script again (the IP part will be skipped automatically)."
            return 1
        fi
    fi

    if (( SSH_ALREADY )); then
        ok "SSH is already on port $NEW_PORT - no change needed"
        open_firewall
        SSH_RESULT=unchanged; return 0
    fi

    # Turn off any existing "Port" lines, then set ours in its own small file.
    (( ! IS_RHEL )) && install -d -m 0755 /run/sshd 2>/dev/null || true
    local f
    for f in /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf; do
        [[ -f $f && $f != "$SSH_DROPIN" ]] || continue
        if grep -qiE '^[[:space:]]*Port([[:space:]]|=)' "$f"; then
            sed -i -E 's/^([[:space:]]*[Pp][Oo][Rr][Tt]([[:space:]]|=).*)$/#\1   # turned off by static-ip-ssh-setup.sh/' "$f"
            info "Turned off the old 'Port' line in $f"
        fi
    done
    if grep -qiE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config; then
        mkdir -p /etc/ssh/sshd_config.d
        printf '# SSH port - set by static-ip-ssh-setup.sh on %s\nPort %s\n' "$(date '+%F')" "$NEW_PORT" >"$SSH_DROPIN"
        chmod 600 "$SSH_DROPIN"
        command -v restorecon >/dev/null 2>&1 && restorecon "$SSH_DROPIN" >>"$LOG_FILE" 2>&1 || true
    else
        sed -i "1i Port $NEW_PORT" /etc/ssh/sshd_config
        command -v restorecon >/dev/null 2>&1 && restorecon /etc/ssh/sshd_config >>"$LOG_FILE" 2>&1 || true
    fi

    # Check the SSH settings before restarting anything.
    local ports
    if ! sshd -t >>"$LOG_FILE" 2>&1; then
        bad "The new SSH settings failed SSH's own safety check, so they were undone."
        restore_ssh_files; return 1
    fi
    ports=$(sshd -T 2>>"$LOG_FILE" | awk '$1=="port"{print $2}' | sort -un | xargs)
    if [[ $ports != "$NEW_PORT" ]]; then
        bad "SSH would use port(s) '$ports' instead of $NEW_PORT (another setting overrides it), so the change was undone."
        restore_ssh_files; return 1
    fi
    ok "SSH settings written and checked"

    if ! configure_selinux_ssh; then
        restore_ssh_files; return 1
    fi
    open_firewall
    restart_ssh
    if ! wait_for_listen "$NEW_PORT" && [[ $SSH_MODE == socket ]]; then
        log "port $NEW_PORT not listening yet; retrying with ${SSH_SVC}.service stopped"
        systemctl stop "${SSH_SVC}.service" >>"$LOG_FILE" 2>&1
        systemctl restart "${SSH_SVC}.socket" >>"$LOG_FILE" 2>&1
    fi
    if ! wait_for_listen "$NEW_PORT"; then
        bad "SSH didn't start on port $NEW_PORT, so the old SSH settings were put back."
        restore_ssh_files; restart_ssh
        info "To investigate:  systemctl status ${SSH_SVC}.service"
        return 1
    fi

    local target=127.0.0.1 banner
    [[ $NET_RESULT == ok || $NET_RESULT == unchanged ]] && target=$NEW_IP
    banner=$(timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2" && head -c 7 <&3' _ "$target" "$NEW_PORT" 2>/dev/null)
    if [[ $banner == SSH-2.0 ]]; then
        ok "SSH is answering on $target port $NEW_PORT"
    else
        warn "SSH is listening on port $NEW_PORT but didn't answer a test connection. Try connecting from another computer."
    fi
    if [[ $NEW_PORT != 22 ]] && port_listeners 22 | grep -q .; then
        warn "Something is still listening on the old port 22 ($(port_owner 22)). Ask IT to check."
    fi
    SSH_RESULT=ok
}

final_report() {
    local user=${SUDO_USER:-your-username} portarg=""
    [[ $NEW_PORT != 22 ]] && portarg="-p $NEW_PORT "
    printf '\n%s==============================================================%s\n' "$BOLD" "$RESET"
    if [[ $SSH_RESULT != failed && $NET_RESULT != failed ]]; then
        printf '%s  All done!%s\n\n' "$BOLD$GREEN" "$RESET"
    else
        printf '%s  Finished, but with problems - see the [FAIL] lines above.%s\n\n' "$BOLD$YELLOW" "$RESET"
    fi
    printf '    IP address        : %s\n' "$NEW_IP"
    if [[ $NET_BACKEND == nm ]]; then
        printf '    Managed by        : NetworkManager (%s)\n' "$NM_CON_NAME"
    else
        printf '    Managed by        : netplan (%s)\n' "${NP_RENDERER:-networkd}"
    fi
    printf '    SSH port          : %s\n' "$NEW_PORT"
    if [[ $SSH_RESULT != failed ]]; then
        printf '\n    To connect from another computer:\n'
        printf '        %sssh %s%s@%s%s\n' "$BOLD" "$portarg" "$user" "$NEW_IP" "$RESET"
        [[ $NEW_PORT != 22 ]] && printf '    (The standard port 22 is no longer used on this machine.)\n'
    fi
    printf '\n    Old settings backed up to: %s\n' "$BACKUP_DIR"
    printf '    Log file: %s\n' "$LOG_FILE"
    printf '%s==============================================================%s\n\n' "$BOLD" "$RESET"
    log "finished: backend=$NET_BACKEND network=$NET_RESULT ssh=$SSH_RESULT"
    [[ $SSH_RESULT != failed && $NET_RESULT != failed ]]
}

main() {
    parse_args "$@"
    if [[ $EUID -ne 0 ]]; then
        echo "This needs administrator (sudo) rights - you may be asked for your password."
        exec sudo -- bash "$(readlink -f -- "$0")" "$@"
    fi
    preflight
    intro
    check_remote
    choose_interface
    ask_settings
    review
    trap '' INT          # don't allow a half-finished change from here on
    make_backup
    apply_network
    apply_ssh
    final_report
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
NETFIX_SETUP_EOF
}

run_setup() {
  local t rc
  t=$(mktemp "${TMPDIR:-/tmp}/netfix-setup.XXXXXX") || return 1
  write_setup_script "$t"
  log ""; log "################ Setup (static IP + SSH port) at $(date '+%F %T')"
  bash "$t" "${SETUP_ARGS[@]}"; rc=$?
  rm -f "$t"
  log "setup exit code: $rc"
  if [ -r /var/log/static-ip-ssh-setup.log ]; then
    { echo "--- setup log (tail)"; tail -n 60 /var/log/static-ip-ssh-setup.log; } >> "$REPORT"
  fi
  return $rc
}

# Set up, then check the result with the full set of checks.
setup_flow() {
  run_setup || { note ""; note "Setup stopped. See above."; return 1; }
  note ""; note "Checking the result..."
  sleep 2
  diagnose
  list_fixes
}

# ---------------------------------------------------------------- quick check

fetch_public_ip() {
  local u ip
  for u in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
    if have curl; then ip=$(curl -4 -fsS --max-time 5 "$u" 2>/dev/null)
    elif have wget; then ip=$(wget -4 -qO- --timeout=5 "$u" 2>/dev/null)
    else return 1; fi
    ip=$(tr -d '[:space:]' <<< "$ip")
    if is_ipv4 "$ip"; then printf '%s' "$ip"; return 0; fi
  done
  return 1
}

# Checks whether IP on DEV is saved as static in netplan, NetworkManager, or ifcfg.
# Prints "netplan" or "NetworkManager" and returns 0 if persisted.
static_ip_source() {
  local dev=$1 ip=$2 uuid method addrs
  if [ -d "$NP_DIR" ] && grep -rqF -- "$ip/" "$NP_DIR" 2>/dev/null; then
    echo "netplan"; return 0
  fi
  if have nmcli && [ "$(svc_active NetworkManager)" = active ]; then
    uuid=$(nmcli -t -f DEVICE,UUID connection show --active 2>/dev/null | awk -F: -v d="$dev" '$1==d {print $2; exit}')
    if [ -n "$uuid" ]; then
      method=$(nmcli -g ipv4.method connection show uuid "$uuid" 2>/dev/null)
      addrs=$(nmcli -g ipv4.addresses connection show uuid "$uuid" 2>/dev/null)
      if [ "$method" = manual ] && [[ $addrs == *"$ip/"* ]]; then
        echo "NetworkManager"; return 0
      fi
    fi
  fi
  if [ -d "$NM_CONN_DIR" ] && grep -rqF -- "$ip/" "$NM_CONN_DIR" 2>/dev/null; then
    echo "NetworkManager"; return 0
  fi
  if [ -d "$IFCFG_DIR" ] && grep -rqE "^[[:space:]]*IPADDR[0-9]*=[\"']?${ip}[\"']?([[:space:]]|$)" "$IFCFG_DIR"/ifcfg-* 2>/dev/null; then
    echo "NetworkManager (ifcfg)"; return 0
  fi
  return 1
}

# The four things that matter: SSH on, network works, IPs, IP is static.
# Prints one line per item and one summary line, and adds that line to
# netfix-status.txt next to the script, so one stick collects every server.
quick_check() {
  local dev gw cidr ip="" port pub="" n k v f line status=OK fails=0 src svc
  local ssh_ok=0 net_ok=0 dns_ok=0 gw_ok=0 static=0 boot=0
  declare -A was=()
  section "Quick check: $HOST"

  dev=$(ip -4 route show default 2>/dev/null | awk '{for (i=1;i<NF;i++) if ($i=="dev") {print $(i+1); exit}}')
  gw=$(ip -4 route show default 2>/dev/null | awk '{for (i=1;i<NF;i++) if ($i=="via") {print $(i+1); exit}}')
  if [ -z "$dev" ]; then
    for f in "$SYSNET"/*; do
      n=${f##*/}; noise_if "$n" && continue
      if ip -4 -o addr show dev "$n" scope global 2>/dev/null | grep -q inet; then dev=$n; break; fi
    done
  fi
  [ -n "$dev" ] && cidr=$(ip -4 -o addr show dev "$dev" scope global 2>/dev/null | awk '{print $4; exit}')
  ip=${cidr%/*}

  # SSH
  svc=$(ssh_svc_name)
  port=$(ssh_port)
  if systemctl is-enabled "$svc" >/dev/null 2>&1 || systemctl is-enabled "${svc}.socket" >/dev/null 2>&1; then boot=1; fi
  if [ "$(svc_active "$svc")" = active ] || [ "$(svc_active "${svc}.socket")" = active ]; then
    if [[ $(ssh_banner "${ip:-127.0.0.1}" "$port") == SSH-* ]]; then
      ssh_ok=1
      if [ $boot = 1 ]; then ok "SSH        on, answering on port $port"
      else warn "SSH        on, port $port, but it won't start after a reboot"; info "           Fix: sudo systemctl enable $svc"; fi
    else
      bad "SSH        running, but nothing answers on port $port"
    fi
  else
    bad "SSH        not running"; info "           Fix: sudo systemctl start $svc"
  fi

  # Network
  if [ -z "$cidr" ]; then
    bad "Network    no IP address"
  elif [ -z "$gw" ]; then
    bad "Network    no gateway set ('Network is unreachable')"
  else
    if can_ping "$gw" || [[ $(ip neigh show "$gw" 2>/dev/null) == *lladdr* ]]; then gw_ok=1; fi
    if can_ping 8.8.8.8 || can_ping 1.1.1.1 || can_tcp 1.1.1.1 443; then net_ok=1; fi
    timeout 6 getent ahostsv4 "$DNS_NAME" >/dev/null 2>&1 && dns_ok=1
    if [ $net_ok = 1 ] && [ $dns_ok = 1 ]; then ok "Network    internet and DNS work (gateway $gw)"
    elif [ $net_ok = 1 ]; then warn "Network    internet works, DNS (name lookup) doesn't"
    elif [ $gw_ok = 1 ]; then bad "Network    gateway $gw answers, but the internet doesn't"
    else bad "Network    gateway $gw doesn't answer"; info "           Run the full check: sudo bash $SELF --deep"; fi
  fi

  # Static IP: not from DHCP now, and saved in netplan or NetworkManager so it survives a reboot
  if [ -n "$cidr" ]; then
    if ip -4 -o addr show dev "$dev" scope global 2>/dev/null | grep -q dynamic; then
      bad "Static IP  no. $cidr on $dev comes from DHCP and can change"
      info "           Fix: sudo bash $SELF --setup"
    elif ! src=$(static_ip_source "$dev" "$ip"); then
      warn "Static IP  $cidr is set, but not saved in NetworkManager or netplan. It goes away after a reboot"
      info "           Fix: sudo bash $SELF --setup"
    else
      ok "Static IP  $cidr on $dev ($src)"; static=1
    fi
  fi

  [ $net_ok = 1 ] && pub=$(fetch_public_ip)
  info "Private IP ${ip:-none}"
  info "Public IP  ${pub:-unknown}"

  # Same as the last time everything worked?
  if [ -r "$KNOWN" ]; then
    while IFS='=' read -r k v; do [ -n "$k" ] && was[$k]=$v; done < "$KNOWN"
    if [ -n "${was[ssh_port]:-}" ] && [ "${was[ssh_port]}" != "$port" ]; then
      warn "SSH port changed: ${was[ssh_port]} -> $port (since ${was[date]:-?}). Check the router's port forward."
      fails=$((fails + 1))
    fi
    if [ -n "${was[ip]:-}" ] && [ -n "$cidr" ] && [ "${was[ip]}" != "$cidr" ]; then
      warn "IP changed: ${was[ip]} -> $cidr (since ${was[date]:-?}). Check the router's port forward."
      fails=$((fails + 1))
    fi
  fi

  [ $ssh_ok = 1 ] && [ $boot = 1 ] && [ $net_ok = 1 ] && [ $dns_ok = 1 ] && [ $static = 1 ] && [ $fails = 0 ] || status=PROBLEM
  if [ $status = OK ]; then
    mkdir -p "${KNOWN%/*}" 2>/dev/null
    printf 'date=%s\nport=%s\nip=%s\ngateway=%s\nssh_port=%s\n' "$(date '+%F %H:%M')" "$dev" "$cidr" "$gw" "$port" > "$KNOWN" 2>/dev/null
  fi

  line="$(date '+%F %H:%M')  $HOST  $status  ssh:$port $([ $ssh_ok = 1 ] && echo up || echo DOWN)  private:${ip:-none}  public:${pub:-?}  $([ $static = 1 ] && echo static || echo NOT-STATIC)  internet:$([ $net_ok = 1 ] && echo ok || echo NO)"
  note ""
  if [ $status = OK ]; then printf '  %s%s%s\n' "$G" "$line" "$N"; else printf '  %s%s%s\n' "$R" "$line" "$N"; fi
  STATUS_FILE=""
  for f in "$SCRIPT_DIR" /var/log/netfix; do
    mkdir -p "$f" 2>/dev/null
    if printf '%s\n' "$line" >> "$f/netfix-status.txt" 2>/dev/null; then STATUS_FILE="$f/netfix-status.txt"; break; fi
  done
  [ -n "$STATUS_FILE" ] && info "Added to $STATUS_FILE"
  [ $status = OK ]
}

# ---------------------------------------------------------------- users

USER_NAME=""
USER_ADMIN=0
USER_KEY=""
USER_KEEP_HOME=0
ASSUME_YES=0

uid_min() {
  local v
  v=$(awk '$1=="UID_MIN" {print $2; exit}' /etc/login.defs 2>/dev/null)
  echo "${v:-1000}"
}

valid_username() { [[ $1 =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; }

# Ordinary login accounts: not system accounts, and with a real shell.
human_users() {
  getent passwd | awk -F: -v min="$(uid_min)" \
    '$3 >= min && $3 < 60000 && $7 !~ /(nologin|false|sync|halt|shutdown)$/ {print $1}'
}

# The group that grants sudo here: "wheel" on the RHEL family, "sudo" on Debian/Ubuntu.
admin_group() {
  local g order="sudo wheel"
  [ "$IS_RHEL" = 1 ] && order="wheel sudo"
  for g in $order; do getent group "$g" >/dev/null 2>&1 && { echo "$g"; return 0; }; done
  return 1
}

is_admin() { id -nG "$1" 2>/dev/null | tr ' ' '\n' | grep -qxE 'sudo|wheel|admin'; }

# P = has a password, L = locked, NP = no password.
passwd_state() { passwd -S "$1" 2>/dev/null | awk '{print $2; exit}'; }

user_home() { getent passwd "$1" | cut -d: -f6; }

# sshd's settings as they apply to USER (Match blocks included).
sshd_settings_for() {
  have sshd || [ -x /usr/sbin/sshd ] || return 1
  [ -d /run/sshd ] || mkdir -p /run/sshd 2>/dev/null
  sshd -T -C "user=$1,host=localhost,addr=127.0.0.1" 2>/dev/null
}

# sshd_list KEY: the values of a list setting from "sshd -T" output, on one line.
sshd_list() {
  awk -v k="$1" '$1==k {for (i = 2; i <= NF; i++) out = out (out == "" ? "" : " ") $i} END {print out}'
}

# Prints one line per reason USER can't log in over SSH. Nothing = no obstacle found.
ssh_login_blockers() {
  local name=$1 cfg list p g hit home state
  cfg=$(sshd_settings_for "$name") || return 0
  [ -n "$cfg" ] || return 0
  list=$(sshd_list allowusers <<< "$cfg")
  if [ -n "$list" ]; then
    hit=0
    # shellcheck disable=SC2254
    for p in $list; do case $name in ${p%%@*}) hit=1 ;; esac; done
    [ $hit = 1 ] || echo "allowusers:SSH only lets these users in: $list"
  fi
  list=$(sshd_list allowgroups <<< "$cfg")
  if [ -n "$list" ]; then
    hit=0
    for g in $list; do id -nG "$name" 2>/dev/null | tr ' ' '\n' | grep -qxF "$g" && hit=1; done
    [ $hit = 1 ] || echo "allowgroups:SSH only lets these groups in: $list"
  fi
  list=$(sshd_list denyusers <<< "$cfg")
  # shellcheck disable=SC2254
  for p in $list; do case $name in ${p%%@*}) echo "denyusers:SSH is set to refuse $name (DenyUsers)" ;; esac; done
  home=$(user_home "$name"); state=$(passwd_state "$name")
  if grep -q '^passwordauthentication no' <<< "$cfg"; then
    [ -s "$home/.ssh/authorized_keys" ] ||
      echo "nokey:Password logins are off on this machine and $name has no SSH key"
  elif [ "$state" != P ] && [ ! -s "$home/.ssh/authorized_keys" ]; then
    echo "nopass:$name has no password and no SSH key yet"
  fi
}

# Adds USER to the existing AllowUsers line, keeping a copy of the file first.
ssh_allow_user() {
  local name=$1 f target="" svc
  for f in /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf; do
    [ -f "$f" ] || continue
    grep -qiE '^[[:space:]]*AllowUsers[[:space:]]' "$f" && { target=$f; break; }
  done
  [ -n "$target" ] || { warn "Couldn't find the AllowUsers line. Add $name to it by hand."; return 1; }
  mkdir -p "$BACKUP_ROOT/$STAMP/ssh" && cp -a "$target" "$BACKUP_ROOT/$STAMP/ssh/" || return 1
  sed -i -E "0,/^[[:space:]]*AllowUsers[[:space:]]/I s/^([[:space:]]*AllowUsers[[:space:]].*)$/\1 $name/I" "$target"
  if ! sshd -t 2>/dev/null; then
    cp -a "$BACKUP_ROOT/$STAMP/ssh/${target##*/}" "$target"
    bad "That edit made the SSH config invalid, so it was put back."
    return 1
  fi
  svc=$(ssh_svc_name)
  systemctl reload "$svc" 2>/dev/null || systemctl restart "$svc" 2>/dev/null
  ok "Added $name to AllowUsers in $target (old copy in $BACKUP_ROOT/$STAMP/ssh)"
}

users_list() {
  local name uid adm state now ssh why
  section "Users on $HOST"
  printf '  %s%-18s %-6s %-6s %-12s %-10s %s%s\n' "$B" USER UID SUDO PASSWORD "LOGGED IN" SSH "$N"
  log "  USER UID SUDO PASSWORD LOGGED-IN SSH"
  while read -r name; do
    [ -n "$name" ] || continue
    uid=$(id -u "$name" 2>/dev/null)
    if is_admin "$name"; then adm=yes; else adm=no; fi
    case $(passwd_state "$name") in P) state="set" ;; L|LK) state="locked" ;; NP) state="none" ;; *) state="?" ;; esac
    if who 2>/dev/null | awk '{print $1}' | grep -qxF "$name"; then now=yes; else now=no; fi
    why=$(ssh_login_blockers "$name" | head -n1)
    if [ -z "$why" ]; then ssh=ok; else ssh="no: ${why#*:}"; fi
    printf '  %-18s %-6s %-6s %-12s %-10s %s\n' "$name" "$uid" "$adm" "$state" "$now" "$ssh"
    log "  $name $uid $adm $state $now $ssh"
  done < <(human_users)
  note ""
  case $(passwd_state root) in
    P) info "root has a password." ;;
    *) info "root has no usable password (normal on Ubuntu). Keep at least one sudo user." ;;
  esac
}

# user_add NAME: uses USER_ADMIN, USER_KEY (file with public keys).
user_add() {
  local name=$1 shell=/bin/bash grp home line added=0 blockers b
  if ! valid_username "$name"; then
    bad "\"$name\" isn't a usable user name. Use lowercase letters, digits, - and _, starting with a letter."
    return 1
  fi
  if getent passwd "$name" >/dev/null 2>&1; then bad "User $name already exists."; return 1; fi
  if [ -n "$USER_KEY" ] && [ ! -r "$USER_KEY" ]; then bad "Can't read the key file $USER_KEY"; return 1; fi
  [ -x /bin/bash ] || shell=/bin/sh

  step "Adding user $name"
  if ! useradd -m -s "$shell" "$name" 2>>"$REPORT"; then bad "useradd failed."; return 1; fi
  home=$(user_home "$name")
  ok "Created $name (home: $home)"

  if [ "$USER_ADMIN" = 1 ]; then
    if grp=$(admin_group) && usermod -aG "$grp" "$name" 2>>"$REPORT"; then ok "$name can use sudo (group: $grp)"
    else warn "Couldn't give $name sudo: no sudo or wheel group on this machine."; fi
  fi

  if [ -n "$USER_KEY" ]; then
    install -d -m 700 -o "$name" -g "$(id -gn "$name")" "$home/.ssh"
    while IFS= read -r line || [ -n "$line" ]; do
      line=${line%$'\r'}
      [[ $line =~ ^(ssh-|ecdsa-|sk-) ]] || continue
      printf '%s\n' "$line" >> "$home/.ssh/authorized_keys"; added=$((added + 1))
    done < "$USER_KEY"
    if [ $added -gt 0 ]; then
      chown "$name:$(id -gn "$name")" "$home/.ssh/authorized_keys"; chmod 600 "$home/.ssh/authorized_keys"
      have restorecon && restorecon -R "$home/.ssh" 2>/dev/null
      ok "Installed $added SSH key(s) for $name"
    else
      warn "No public keys found in $USER_KEY (expected lines starting with ssh-ed25519, ssh-rsa, ...)."
    fi
  fi

  if [ -t 0 ] && [ -t 1 ]; then
    note ""; note "  Set a password for $name:"
    if passwd "$name" </dev/tty; then ok "Password set"
    else warn "No password set. Set one later with: sudo passwd $name"; fi
  else
    warn "No password set (not running in a terminal). Set one with: sudo passwd $name"
  fi

  blockers=$(ssh_login_blockers "$name")
  if [ -z "$blockers" ]; then
    ok "$name can log in over SSH (port $(ssh_port))"
  else
    while IFS= read -r b; do
      [ -n "$b" ] || continue
      warn "${b#*:}"
      case ${b%%:*} in
        allowusers)
          if [ "$ASSUME_YES" = 1 ] || { [ -t 0 ] && ui_yesno "SSH access" "Add $name to the AllowUsers list so they can log in over SSH?"; }; then
            ssh_allow_user "$name"
          else
            info "To allow it later, add $name to the AllowUsers line in /etc/ssh/sshd_config."
          fi ;;
        allowgroups) info "Add $name to one of those groups: sudo usermod -aG GROUP $name" ;;
        nokey)       info "Give them a key: sudo bash $SELF --adduser NAME --key FILE  (or add it to $home/.ssh/authorized_keys)" ;;
      esac
    done <<< "$blockers"
  fi
  log "user added: $name sudo=$USER_ADMIN keys=$added by ${SUDO_USER:-root}"
}

# user_del NAME: uses USER_KEEP_HOME, ASSUME_YES.
user_del() {
  local name=$1 uid home me others=0 u nproc size="" rm_home=1 f
  if ! getent passwd "$name" >/dev/null 2>&1; then bad "There is no user called $name."; return 1; fi
  uid=$(id -u "$name"); home=$(user_home "$name")
  me=${SUDO_USER:-$(logname 2>/dev/null || true)}
  if [ "$uid" = 0 ]; then bad "Not removing root."; return 1; fi
  if [ "$uid" -lt "$(uid_min)" ]; then bad "$name is a system account (UID $uid). Not removing it."; return 1; fi
  if [ "$name" = "$me" ]; then bad "$name is the account you're logged in with. Log in as someone else to remove it."; return 1; fi
  if is_admin "$name" && [ "$(passwd_state root)" != P ]; then
    while read -r u; do [ "$u" != "$name" ] && is_admin "$u" && others=$((others + 1)); done < <(human_users)
    if [ $others = 0 ]; then
      bad "$name is the only user with sudo and root has no password. Removing it would lock everyone out."
      info "Add another sudo user first: sudo bash $SELF --adduser NAME --admin"
      return 1
    fi
  fi

  [ "$USER_KEEP_HOME" = 1 ] && rm_home=0
  nproc=$(pgrep -c -u "$name" 2>/dev/null || true)
  [ -d "$home" ] && size=$(du -sh "$home" 2>/dev/null | awk '{print $1}')
  step "Removing user $name"
  info "Home: $home${size:+ ($size)}    Running programs: ${nproc:-0}"
  if [ "$ASSUME_YES" != 1 ]; then
    if ! { [ -t 0 ] && [ -t 1 ]; }; then bad "Not in a terminal, so nothing was removed. Add --yes to confirm."; return 1; fi
    ui_yesno "Remove user" "Remove the user $name from $HOST? Anything they have running is stopped." || { note "  Left alone."; return 1; }
    if [ $rm_home = 1 ] && [ -d "$home" ]; then
      ui_yesno "Remove user" "Also delete their files in $home${size:+ ($size)}? No = keep the files." || rm_home=0
    fi
  fi

  have loginctl && loginctl terminate-user "$name" >/dev/null 2>&1
  pkill -KILL -u "$name" 2>/dev/null; sleep 1
  have crontab && crontab -r -u "$name" 2>/dev/null
  if [ $rm_home = 1 ]; then userdel -r "$name" 2>>"$REPORT"; else userdel "$name" 2>>"$REPORT"; fi
  if getent passwd "$name" >/dev/null 2>&1; then bad "userdel failed. See $REPORT"; return 1; fi
  if [ $rm_home = 1 ]; then ok "Removed $name and their home directory"
  else ok "Removed $name (files kept in $home)"; fi

  for f in /etc/sudoers.d/*; do
    [ -f "$f" ] && grep -qw -- "$name" "$f" 2>/dev/null && warn "$f still mentions $name. Check and remove it."
  done
  if grep -rqiE "^[[:space:]]*AllowUsers[[:space:]].*\b$name\b" /etc/ssh/sshd_config /etc/ssh/sshd_config.d 2>/dev/null; then
    info "$name is still named on the SSH AllowUsers line. Harmless, but you may want to tidy it."
  fi
  log "user removed: $name home_removed=$rm_home by ${SUDO_USER:-root}"
}

users_menu() {
  local c name items=() u
  while :; do
    c=$(ui_menu "Users on $HOST" "Pick one:" \
      1 "List users" \
      2 "Add a user" \
      3 "Remove a user" \
      4 "Back") || break
    case $c in
      1) clear; users_list; pause ;;
      2) clear
         read -r -p "New user name: " name </dev/tty || continue
         [ -n "$name" ] || continue
         USER_ADMIN=0; USER_KEY=""
         ui_yesno "Add user" "Should $name be allowed to use sudo (administrator)?" && USER_ADMIN=1
         user_add "$name"; pause ;;
      3) items=()
         while read -r u; do [ -n "$u" ] && items+=("$u" "UID $(id -u "$u")$(is_admin "$u" && echo ', sudo')"); done < <(human_users)
         if [ ${#items[@]} -eq 0 ]; then ui_msg "Users" "No ordinary users on this machine."; continue; fi
         name=$(ui_menu "Remove a user" "Which user?" "${items[@]}") || continue
         clear; USER_KEEP_HOME=0; user_del "$name"; pause ;;
      *) break ;;
    esac
  done
}

# ---------------------------------------------------------------- flows

list_fixes() {
  [ ${#FIX_ID[@]} -gt 0 ] || return 0
  section "Fixes netfix can do"
  local i t
  for i in $(fix_order); do
    case ${FIX_SAFE[$i]} in 1) t="safe" ;; 2) t="asks first" ;; *) t="optional" ;; esac
    note "  - ${FIX_DESC[$i]}  ($t)"
  done
  [ "${1:-}" = footer ] && note "  To apply them: sudo bash $SELF   then pick 'Find and fix'."
}

choose_fixes() {
  CHOSEN=()
  local i sel order=() items=()
  mapfile -t order < <(fix_order)
  [ ${#order[@]} -gt 0 ] || return 1
  if [ "$1" = auto ]; then
    for i in "${order[@]}"; do [ "${FIX_SAFE[$i]}" = 1 ] && CHOSEN+=("$i"); done
    return 0
  fi
  for i in "${order[@]}"; do
    if [ "${FIX_SAFE[$i]}" -ge 1 ]; then items+=("$i" "${FIX_DESC[$i]}" ON)
    else items+=("$i" "${FIX_DESC[$i]}" OFF); fi
  done
  if [ "$UI" = whiptail ]; then echo; read -r -p "Press Enter to pick fixes..." _ </dev/tty; fi
  sel=$(ui_checklist "Fixes" "Space ticks or unticks. Enter runs the ticked ones. Esc = none." "${items[@]}") || return 1
  while read -r i; do [ -n "$i" ] && CHOSEN+=("$i"); done <<< "$sel"
  return 0
}

apply_fixes() {
  local i
  section "Fixing"
  NP_APPLIED=0
  for i in "$@"; do
    step "${FIX_DESC[$i]}"
    APPLIED+=("${FIX_ID[$i]}")
    if eval "${FIX_CMD[$i]}"; then ok "Done"; else bad "That didn't work"; fi
  done
}

fix_loop() {
  local mode=$1 rounds=0
  if [ "$mode" = ask ] && on_ssh; then
    ui_yesno "netfix" "You're connected over SSH. Network fixes can cut this connection. Keep going?" || return 0
  fi
  while :; do
    diagnose
    [ ${#FIX_ID[@]} -gt 0 ] || break
    [ $rounds -lt 3 ] || break
    choose_fixes "$mode" || break
    [ ${#CHOSEN[@]} -gt 0 ] || break
    apply_fixes "${CHOSEN[@]}"
    rounds=$((rounds + 1))
    sleep 2
    section "Checking again"
  done
  if [ $rounds -gt 0 ]; then
    note ""
    if [ "$V_INET" = 1 ] || { [ "$V_ROUTE" = 1 ] && [ "$V_GW_OK" = 1 ]; }; then
      ok "Fixed. Reboot once to make sure it comes back on its own."
    else
      bad "Not fixed yet. See 'Do by hand' above, or send the report."
    fi
    [ -n "$BACKUP_DIR" ] && info "Old config is in $BACKUP_DIR (menu > Undo puts it back)."
  fi
  if [ "$mode" = auto ]; then list_fixes footer; else list_fixes; fi
}

show_status() {
  local gw
  section "Network status"
  scan_ifaces
  print_iface_table
  note ""; note "  Routes:"
  ip -4 route 2>&1 | indent | tee -a "$REPORT"
  note "  DNS servers: $(dns_servers)"
  note ""
  gw=$(ip -4 route show default 2>/dev/null | awk '{print $3; exit}')
  if [ -n "$gw" ]; then
    if can_ping "$gw"; then ok "Gateway $gw answers"; else bad "Gateway $gw doesn't answer ping"; fi
  else
    bad "No default gateway"
  fi
  if can_ping 8.8.8.8; then ok "Ping 8.8.8.8 works"
  else bad "Ping 8.8.8.8 fails: $(ping -c1 -W2 8.8.8.8 2>&1 | tail -n1)"; fi
  if timeout 6 getent ahostsv4 "$DNS_NAME" >/dev/null 2>&1; then ok "Name lookup works"
  else bad "Name lookup fails"; fi
}

undo_menu() {
  local d s pick dirs=() items=()
  for d in "$BACKUP_ROOT"/*/; do dirs=("${d%/}" "${dirs[@]}"); done
  if [ ${#dirs[@]} -eq 0 ]; then ui_msg "Undo" "No netfix backups in $BACKUP_ROOT yet."; return; fi
  for d in "${dirs[@]}"; do
    s=${d##*/}
    items+=("$s" "config from before the run at ${s:0:4}-${s:4:2}-${s:6:2} ${s:9:2}:${s:11:2}")
  done
  pick=$(ui_menu "Undo" "Put the network config back the way it was:" "${items[@]}") || return
  ui_yesno "Undo" "Restore the config saved in $BACKUP_ROOT/$pick and apply it now?" || return
  clear
  restore_backup "$BACKUP_ROOT/$pick"
  pause
}

view_report() {
  if [ "$UI" = whiptail ]; then ui_size; whiptail --title "Report: $REPORT" --scrolltext --textbox "$REPORT" "$UI_H" "$UI_W"
  else less "$REPORT" 2>/dev/null || cat "$REPORT"; fi
}

menu_loop() {
  local c
  while :; do
    c=$(ui_menu "netfix $VERSION on $HOST" "Pick one:" \
      1 "Quick check (SSH, network, IPs)" \
      2 "Find and fix network problems" \
      3 "Check only (change nothing)" \
      4 "Show network status" \
      5 "Undo netfix changes" \
      6 "View the report" \
      7 "Set a static IP and SSH port" \
      8 "Users: list, add, remove" \
      9 "Quit") || break
    case $c in
      1) clear; quick_check; pause ;;
      2) clear; fix_loop ask; pause ;;
      3) clear; diagnose; list_fixes; pause ;;
      4) clear; show_status; pause ;;
      5) undo_menu ;;
      6) view_report ;;
      7) clear; setup_flow; pause ;;
      8) users_menu ;;
      *) break ;;
    esac
  done
  [ "$UI" = whiptail ] && clear
}

usage() { sed -n '4,21p' "$SELF" | sed 's/^# \{0,1\}//'; }

main() {
  local mode=menu rc=0
  while [ $# -gt 0 ]; do
    case "$1" in
      -c|--check) mode=check ;;
      -a|--auto) mode=auto ;;
      -d|--deep) mode=check; DEEP=1 ;;
      -s|--setup) mode=setup ;;
      -q|--quick) mode=quick ;;
      --nm|--networkmanager) SETUP_ARGS+=(--nm) ;;
      --netplan) SETUP_ARGS+=(--netplan) ;;
      -u|--users) mode=users ;;
      --adduser|--deluser)
        [ -n "${2:-}" ] || { echo "$1 needs a user name."; exit 1; }
        mode=${1#--}; USER_NAME=$2; shift ;;
      --admin|--sudo) USER_ADMIN=1 ;;
      --key)
        [ -n "${2:-}" ] || { echo "--key needs a file with public keys."; exit 1; }
        USER_KEY=$2; shift ;;
      --keep-home) USER_KEEP_HOME=1 ;;
      -y|--yes) ASSUME_YES=1 ;;
      -h|--help) usage; exit 0 ;;
      *) echo "Unknown option: $1"; usage; exit 1 ;;
    esac
    shift
  done
  [ "$(uname -s)" = Linux ] || { echo "Run this on the Linux server."; exit 1; }
  [ "$(id -u)" = 0 ] || { echo "Needs root. Run: sudo bash $SELF"; exit 1; }
  if [ $mode = quick ]; then
    quick_check; rc=$?
    exit $rc
  fi
  init_report
  case $mode in
    check) diagnose; list_fixes footer ;;
    auto) fix_loop auto ;;
    setup) setup_flow ;;
    users) if [ -t 0 ] && [ -t 1 ]; then users_menu; else users_list; fi ;;
    adduser) user_add "$USER_NAME" || rc=1 ;;
    deluser) user_del "$USER_NAME" || rc=1 ;;
    menu)
      if [ -t 0 ] && [ -t 1 ]; then menu_loop
      else diagnose; list_fixes footer; fi ;;
  esac
  echo
  echo "Report saved: $REPORT"
  return $rc
}

# Run main unless this file is sourced (for testing).
[ "${BASH_SOURCE[0]}" = "$0" ] && main "$@"
