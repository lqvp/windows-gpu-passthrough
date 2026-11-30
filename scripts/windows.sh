#!/bin/bash
# windows.sh — one-command launcher for the GPU passthrough switch.
#
# Run it from a graphical terminal:
#   ./windows.sh
#
# The heavy script runs in a root systemd unit, so it survives the teardown of
# the very GUI session it is started from. When you shut down Windows normally,
# the EXIT trap in the main script restores GPU, USB input and the desktop.
#
# Install: copy windows-vm-passthrough.sh to /usr/local/sbin/ (or point TARGET
# below at wherever you keep it) and this file anywhere in your PATH or home.

set -u

TARGET=${TARGET:-/usr/local/sbin/windows-vm-passthrough.sh}
UNIT=${UNIT:-windows-vm-passthrough}

fail() {
  echo "[windows.sh] $*" >&2
  exit 1
}

[ -x "$TARGET" ] || fail "missing executable: $TARGET (set \$TARGET or edit this script)"

if systemctl is-active --quiet "$UNIT" 2>/dev/null; then
  fail "systemd unit $UNIT is already active"
fi

if sudo -n systemctl is-active --quiet "$UNIT" 2>/dev/null; then
  fail "systemd unit $UNIT is already active"
fi

# Refuse to start if another VM already uses the disk (e.g. a windowed-mode
# libvirt domain). Adjust the domain name or remove the check if you do not
# use libvirt.
if command -v virsh >/dev/null 2>&1; then
  state=$(sudo -n virsh domstate win11 2>/dev/null || true)
  case "$state" in
    running|paused|"in shutdown")
      fail "libvirt win11 is $state; shut it down first (same physical disk)"
      ;;
  esac
fi

echo "[windows.sh] starting Windows GPU passthrough in systemd unit $UNIT"
echo "[windows.sh] the Linux GUI will disappear; shut down Windows normally to return"
sudo systemd-run --unit="$UNIT" --collect "$TARGET" || fail "failed to start systemd unit"

echo "[windows.sh] started"
echo "[windows.sh] log: sudo tail -f /var/log/windows-vm-passthrough.log"
