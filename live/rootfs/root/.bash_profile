# fieldkit live system: the consoles log in as root and open the test menu.

# Catppuccin Mocha on the Linux console: redefine its 16 colours, so the menu,
# the dashboard, btop and nvtop all use the palette. (Serial and SSH sessions
# keep the colours of the terminal at the other end.)
if [ "$TERM" = linux ]; then
  i=0
  for c in 1e1e2e f38ba8 a6e3a1 f9e2af 89b4fa cba6f7 94e2d5 cdd6f4 \
           585b70 f38ba8 a6e3a1 f9e2af 89b4fa f5c2e7 89dceb b4befe; do
    printf '\033]P%X%s' "$i" "$c"; i=$((i + 1))
  done
  unset i c
  clear
fi

case $(tty) in
  /dev/tty1|/dev/ttyS*)
    if ! grep -qw fieldkit.selftest /proc/cmdline; then
      setterm --blank 0 2>/dev/null
      hwtest
      echo "Type 'hwtest' for the menu."
    fi ;;
esac
