#!/usr/bin/env bash
# Runs netfix's user management and basic checks inside a container of each
# supported distro. Containers have no systemd or real network, so this does
# not cover the static-IP setup; it covers parsing, help, and users.
#
#   sudo bash tests/distro-test.sh [image ...]
#
# Needs: podman

set -uo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
IMAGES=("$@")
[ ${#IMAGES[@]} -gt 0 ] || IMAGES=(
  docker.io/library/ubuntu:20.04
  docker.io/library/ubuntu:22.04
  docker.io/library/ubuntu:24.04
  docker.io/library/debian:12
  docker.io/library/rockylinux:8
  docker.io/library/rockylinux:9
  docker.io/library/almalinux:9
)

# Runs inside the container. Prints PASS/FAIL lines.
read -r -d '' INNER <<'EOF' || true
set -u
if command -v apt-get >/dev/null; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq >/dev/null 2>&1
  apt-get install -y -qq openssh-server sudo procps iproute2 >/dev/null 2>&1
else
  dnf install -y -q openssh-server sudo procps-ng iproute passwd shadow-utils >/dev/null 2>&1
fi
if [ ! -x /usr/sbin/sshd ]; then
  # Package mirrors hiccup now and then; try once more before giving up.
  sleep 5
  if command -v apt-get >/dev/null; then
    apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq openssh-server sudo procps iproute2 >/dev/null 2>&1
  else
    dnf install -y -q openssh-server sudo procps-ng iproute passwd shadow-utils >/dev/null 2>&1
  fi
fi
[ -x /usr/sbin/sshd ] || { echo "  SETUP FAILED: could not install openssh-server in this container"; exit 99; }
[ -f /etc/ssh/ssh_host_ed25519_key ] || ssh-keygen -A >/dev/null 2>&1
# Some images ship a ready-made admin user; start from a clean slate.
userdel -r ubuntu >/dev/null 2>&1
N=/kit/netfix.sh
fails=0
t() { # DESC then a command that must succeed
  local d=$1; shift
  if "$@" >/tmp/out 2>&1; then echo "  PASS $d"; else echo "  FAIL $d"; sed 's/^/       | /' /tmp/out | tail -n 6; fails=$((fails+1)); fi
}
no() { ! "$@"; }
echo 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeFakeFakeFakeFakeFakeFakeFakeFakeFakeFake test@fieldkit' > /tmp/k.pub

t "script parses"                 bash -n $N
t "--help works"                  bash -c "bash $N --help | grep -q adduser"
t "add admin user with key"       bash $N --adduser tkone --admin --key /tmp/k.pub
t "user exists"                   id tkone
t "user is in sudo/wheel"         bash -c "id -nG tkone | tr ' ' '\n' | grep -qxE 'sudo|wheel'"
t "key installed, mode 600"       bash -c "[ \"\$(stat -c %a /home/tkone/.ssh/authorized_keys)\" = 600 ] && grep -q fieldkit /home/tkone/.ssh/authorized_keys"
t "key file owned by user"        bash -c "[ \"\$(stat -c %U /home/tkone/.ssh/authorized_keys)\" = tkone ]"
t "--users lists the user"        bash -c "bash $N --users | grep -q '^  tkone '"
t "duplicate add is refused"      no bash $N --adduser tkone
t "bad name is refused"           no bash $N --adduser 'Bad Name'
echo 'AllowUsers someoneelse' >> /etc/ssh/sshd_config
t "add user under AllowUsers"     bash $N --adduser tktwo --yes
t "added to AllowUsers line"      grep -qE '^AllowUsers someoneelse tktwo$' /etc/ssh/sshd_config
t "sshd config still valid"       /usr/sbin/sshd -t
t "refuses to remove root"        no bash $N --deluser root --yes
t "refuses system account"        no bash $N --deluser daemon --yes
t "refuses without --yes (no tty)" no bash $N --deluser tktwo
t "user survived the refusal"     id tktwo
t "remove user, keep home"        bash $N --deluser tktwo --yes --keep-home
t "user gone, home kept"          bash -c "! id tktwo 2>/dev/null && [ -d /home/tktwo ]"
t "refuses to remove last admin"  no bash $N --deluser tkone --yes
t "add a second admin"            bash $N --adduser tkthree --admin
t "remove user and home"          bash $N --deluser tkone --yes
t "user and home gone"            bash -c "! id tkone 2>/dev/null && [ ! -d /home/tkone ]"
t "unknown user is refused"       no bash $N --deluser nosuchuser --yes
exit $fails
EOF

total=0
for img in "${IMAGES[@]}"; do
  echo "== $img"
  if podman run --rm -v "$REPO/toolkit:/kit:ro" "$img" bash -c "$INNER"; then
    echo "  => ok"
  else
    echo "  => FAILED"; total=$((total + 1))
  fi
done
echo
[ $total = 0 ] && echo "All distros passed." || echo "$total distro(s) failed."
exit $total
