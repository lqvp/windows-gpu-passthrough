#!/bin/bash
# windows-vm-passthrough.sh — single-GPU passthrough switch for a bare-metal
# Windows installation on a physical NVMe disk.
#
# What it does:
#   1. Stops the Linux display stack (this intentionally kills your GUI session)
#   2. Detaches the GPU/HDMI-audio from the host drivers, re-BARs them smaller
#   3. Binds them to vfio-pci and boots QEMU with the physical Windows disk
#   4. When Windows shuts down, QEMU exits and the EXIT trap restores the host:
#      amdgpu/snd_hda_intel, BAR sizes, USB input, vtconsole, display manager
#
# Verified shape for Navi33 (RX 7600M XT) — see docs/03-navi33-code43-analysis.md:
#   - pc-q35-6.2 machine type
#   - GPU and HDMI audio behind separate pcie-root-ports, each at function 0
#   - x-vga=off, dummy zero-filled ROM (never a small valid sysfs vBIOS dump)
#   - BAR0 resized to 256MB, BAR2 to 8MB for the VM, restored on exit
#   - 2048MB OVMF MMIO64 aperture
#   - host CPU hiding (-svm, kvm=off) + Hyper-V enlightenments + vmport=off
#
# Run as root, ideally via systemd-run or the windows.sh launcher so the script
# survives the death of the graphical session it started from.

set -u

# ---------------------------------------------------------------------------
# Configuration — edit this block for your machine.
# ---------------------------------------------------------------------------

# PCI addresses of the GPU and its HDMI/DP audio function (lspci -nn).
GPU_PCI=${GPU_PCI:-0000:03:00.0}
AUDIO_PCI=${AUDIO_PCI:-0000:03:00.1}

# Physical disk with the bare-metal Windows install. Never mount this on the
# host while the VM uses it, and never boot two VMs on it at once.
WINDOWS_DISK=${WINDOWS_DISK:-/dev/nvme1n1}

# Desktop user whose session will be torn down and later restored.
# Defaults to the uid-1000 user, override if yours differs.
DESKTOP_UID=${DESKTOP_UID:-1000}
DESKTOP_USER=${DESKTOP_USER:-$(id -nu "$DESKTOP_UID" 2>/dev/null || echo user)}

# USB devices handed to Windows with usb-host, as vendor:product pairs
# (lsusb). Keep this list narrow: input devices and what you actually need
# inside Windows. Passing every USB device on the host makes things unstable.
# Example below: HHKB keyboard, Razer mouse, Sony INZONE Buds dongle.
USB_IDS=("04fe:0021" "1532:00b9" "054c:0ec2")

# BAR sizes while passed through, expressed as bit numbers written to
# resourceN_resize. Check yours with:
#   cat /sys/bus/pci/devices/$GPU_PCI/resource0_resize (supported sizes)
# and read the current size with stat -c %s resource0.
# Navi33 example: resource0 bit8=256MB / bit13=8GB, resource2 bit3=8MB / bit8=256MB
REBAR0_TEST_BIT=${REBAR0_TEST_BIT:-8}        # 256MB
REBAR0_RESTORE_BIT=${REBAR0_RESTORE_BIT:-13} # 8GB
REBAR2_TEST_BIT=${REBAR2_TEST_BIT:-3}        # 8MB
REBAR2_RESTORE_BIT=${REBAR2_RESTORE_BIT:-8}  # 256MB

MACHINE=${MACHINE:-pc-q35-6.2}
MMIO64_MB=${MMIO64_MB:-2048}
VM_MEMORY_MB=${VM_MEMORY_MB:-12288}
VM_SMP=${VM_SMP:-8,sockets=1,cores=8,threads=1}

STATE_DIR=${STATE_DIR:-/var/lib/windows-vm}
ROM=${ROM:-$STATE_DIR/dummy.rom}
VARS=${VARS:-$STATE_DIR/OVMF_VARS.fd}
OVMF_CODE=${OVMF_CODE:-/usr/share/edk2/x64/OVMF_CODE.4m.fd}
OVMF_VARS_TEMPLATE=${OVMF_VARS_TEMPLATE:-/usr/share/edk2/x64/OVMF_VARS.4m.fd}
LOG=${LOG:-/var/log/windows-vm-passthrough.log}
MONITOR_SOCKET=${MONITOR_SOCKET:-/tmp/windows-vm-monitor}

# Optional services that grab the GPU and must be stopped/started around the
# VM. LACT (lactd) is a common one; leave empty if unused.
GPU_GRAB_SERVICES=${GPU_GRAB_SERVICES:-lactd}

# OVMF is legacy-free. x-vga is kept only for old experiments and must stay
# off for the normal root-port path.
XVGA=${XVGA:-off}

# ---------------------------------------------------------------------------

GPU_SYS=/sys/bus/pci/devices/$GPU_PCI
GPU_RESOURCE0=$GPU_SYS/resource0
GPU_RESIZE0=$GPU_SYS/resource0_resize
GPU_RESOURCE2=$GPU_SYS/resource2
GPU_RESIZE2=$GPU_SYS/resource2_resize

log() {
  echo "[*] $*" | tee -a "$LOG"
}

warn() {
  echo "[!] $*" | tee -a "$LOG"
}

syswrite() {
  { printf '%s\n' "$1" > "$2"; } 2>/dev/null || true
}

pci_vendor_device() {
  # Prints "vendor device" in the bare hex form vfio-pci new_id expects.
  printf '%s %s' "$(cat "$1/vendor" 2>/dev/null | sed 's/^0x//')" "$(cat "$1/device" 2>/dev/null | sed 's/^0x//')"
}

iommu_group_of() {
  basename "$(readlink -f "/sys/bus/pci/devices/$1/iommu_group" 2>/dev/null)" 2>/dev/null
}

is_passthrough_usb_id() {
  local needle=$1 id
  for id in "${USB_IDS[@]}"; do
    [ "$id" = "$needle" ] && return 0
  done
  return 1
}

usb_sysfs_id() {
  printf '%s:%s' "$(cat "$1/idVendor" 2>/dev/null)" "$(cat "$1/idProduct" 2>/dev/null)"
}

unbind_passthrough_usb_interfaces() {
  # QEMU can expose a usb-host device while the host kernel still owns its
  # interfaces; Windows drivers may not recognize the device in that state.
  # Explicitly unbind usbhid/snd-usb-audio before starting QEMU.
  local d usb_id iface iface_name
  for d in /sys/bus/usb/devices/*; do
    [ -f "$d/idVendor" ] || continue
    usb_id=$(usb_sysfs_id "$d")
    is_passthrough_usb_id "$usb_id" || continue

    for iface in "$d":*; do
      [ -e "$iface/driver/unbind" ] || continue
      iface_name=$(basename "$iface")
      syswrite "$iface_name" "$iface/driver/unbind"
      log "unbound host USB interface $iface_name ($usb_id)"
    done
  done
  sleep 2
}

resize_bar() {
  local name=$1 resource=$2 resize=$3 bit=$4 success=$5 failure=$6 size_before size_after err
  [ -w "$resize" ] || return 0

  size_before=$(stat -c %s "$resource" 2>/dev/null)
  log "$name size before resize: $size_before"
  err=$(mktemp)
  if { printf '%s\n' "$bit" > "$resize"; } 2>"$err"; then
    size_after=$(stat -c %s "$resource" 2>/dev/null)
    log "$success: $size_after"
  else
    warn "$failure: $(cat "$err")"
  fi
  rm -f "$err"
}

stop_display_stack() {
  echo "[*] stopping display manager and vtconsole" | tee "$LOG"
  systemctl stop sddm gdm gdm3 lightdm 2>/dev/null

  # Kill the desktop session and every process holding DRM. Control this
  # machine over SSH as root, not as the desktop user: user-level SSH can
  # restart pipewire and re-grab HDMI audio.
  loginctl terminate-user "$DESKTOP_USER" 2>/dev/null
  sleep 3
  for _ in 1 2 3 4; do
    fuser -k /dev/dri/card* /dev/dri/renderD* 2>/dev/null
    sleep 2
    fuser /dev/dri/renderD128 2>/dev/null || break
  done

  for svc in $GPU_GRAB_SERVICES; do
    systemctl stop "$svc" 2>/dev/null
  done
  sleep 6

  # vtconsole unbind must happen before touching amdgpu; the framebuffer
  # console otherwise holds the GPU and unbind/probe can hang.
  syswrite 0 /sys/class/vtconsole/vtcon0/bind
  syswrite 0 /sys/class/vtconsole/vtcon1/bind
  syswrite efi-framebuffer.0 /sys/bus/platform/drivers/efi-framebuffer/unbind
  sleep 3
}

unbind_host_gpu() {
  log "removing amdgpu/snd_hda_intel modules"
  modprobe -r snd_hda_intel 2>/dev/null
  for _ in 1 2 3; do
    modprobe -r amdgpu 2>/dev/null && break
    sleep 2
  done

  # snd_hda_intel is usually shared with onboard audio, so explicit
  # HDMI-audio unbind is the reliable path. Same for amdgpu as a fallback.
  syswrite "$AUDIO_PCI" /sys/bus/pci/drivers/snd_hda_intel/unbind
  syswrite "$GPU_PCI" /sys/bus/pci/drivers/amdgpu/unbind

  # If a previous experiment left vfio ownership, drop it temporarily because
  # PCI BAR resizing requires an unbound device.
  syswrite "$AUDIO_PCI" /sys/bus/pci/drivers/vfio-pci/unbind
  syswrite "$GPU_PCI" /sys/bus/pci/drivers/vfio-pci/unbind
  sleep 3

  if lsmod | grep -q '^amdgpu'; then
    warn "amdgpu still loaded before reset, aborting"
    exit 1
  fi
}

reprobe_amdgpu_once() {
  # Dynamic reset-gap mitigation: probe amdgpu once while the desktop is
  # stopped, let the native reset/firmware path initialize the card, then
  # unload it before handing the device to vfio.
  log "reprobing amdgpu once for native reset"
  modprobe amdgpu 2>/dev/null || true
  syswrite "$GPU_PCI" /sys/bus/pci/drivers/amdgpu/bind
  for _ in 1 2 3 4 5 6 7 8; do
    [ -e "$GPU_SYS/driver" ] && break
    sleep 1
  done
  sleep 8

  modprobe -r snd_hda_intel 2>/dev/null
  syswrite "$AUDIO_PCI" /sys/bus/pci/drivers/snd_hda_intel/unbind
  modprobe -r amdgpu 2>/dev/null
  syswrite "$GPU_PCI" /sys/bus/pci/drivers/amdgpu/unbind
  sleep 5

  if lsmod | grep -q '^amdgpu'; then
    warn "amdgpu still loaded after reset, aborting"
    exit 1
  fi
}

resize_bars_for_vm() {
  # Resize before vfio-pci new_id: new_id can auto-bind immediately, and BAR
  # resizing requires every driver to be unbound.
  resize_bar BAR0 "$GPU_RESOURCE0" "$GPU_RESIZE0" "$REBAR0_TEST_BIT" \
    "BAR0 resized for passthrough" "BAR0 resize failed"
  resize_bar BAR2 "$GPU_RESOURCE2" "$GPU_RESIZE2" "$REBAR2_TEST_BIT" \
    "BAR2 resized for passthrough" "BAR2 resize failed"
}

bind_vfio() {
  local gpu_vd audio_vd gpu_group audio_group
  modprobe vfio
  modprobe vfio_pci
  modprobe vfio_iommu_type1

  gpu_vd=$(pci_vendor_device "$GPU_SYS")
  audio_vd=$(pci_vendor_device "/sys/bus/pci/devices/$AUDIO_PCI")
  gpu_group=$(iommu_group_of "$GPU_PCI")
  audio_group=$(iommu_group_of "$AUDIO_PCI")
  log "binding vfio: GPU $gpu_vd group $gpu_group, audio $audio_vd group $audio_group"

  syswrite "$gpu_vd" /sys/bus/pci/drivers/vfio-pci/new_id
  syswrite "$audio_vd" /sys/bus/pci/drivers/vfio-pci/new_id
  for _ in 1 2 3 4 5; do
    syswrite "$GPU_PCI" /sys/bus/pci/drivers/vfio-pci/bind
    syswrite "$AUDIO_PCI" /sys/bus/pci/drivers/vfio-pci/bind
    [ -e "/dev/vfio/$gpu_group" ] && break
    sleep 2
  done

  ls /dev/vfio/ | tee -a "$LOG"
  if [ ! -e "/dev/vfio/$gpu_group" ]; then
    warn "vfio bind failed, aborting"
    exit 1
  fi

  log "vfio bind complete; settling before qemu"
  sleep 5
}

restore_bars() {
  resize_bar BAR2 "$GPU_RESOURCE2" "$GPU_RESIZE2" "$REBAR2_RESTORE_BIT" \
    "BAR2 size after restore attempt" "BAR2 restore failed"
  resize_bar BAR0 "$GPU_RESOURCE0" "$GPU_RESIZE0" "$REBAR0_RESTORE_BIT" \
    "BAR0 size after restore attempt" "BAR0 restore failed"
}

restore_usb_input() {
  # QEMU usb-host can leave input devices enumerated but not useful to the
  # returning desktop. Re-authorize them so usbhid/input attach afresh.
  local d usb_id ev input_path evname pattern
  for d in /sys/bus/usb/devices/*; do
    [ -f "$d/idVendor" ] || continue
    usb_id=$(usb_sysfs_id "$d")
    if is_passthrough_usb_id "$usb_id"; then
      log "resetting passed-through USB device $(basename "$d") $usb_id"
      syswrite 0 "$d/authorized"
      sleep 1
      syswrite 1 "$d/authorized"
    fi
  done
  sleep 3

  # udev sometimes does not finish permissioning recreated input devices, so a
  # rootless display manager cannot open them. Fix matching event nodes
  # directly. Input sysfs paths for USB HID look like 0003:VID:PID.NNNN.
  for ev in /sys/class/input/event*; do
    [ -e "$ev" ] || continue
    input_path=$(readlink -f "$ev/device" 2>/dev/null)
    for usb_id in "${USB_IDS[@]}"; do
      pattern="0003:$(echo "${usb_id%:*}" | tr 'a-f' 'A-F'):$(echo "${usb_id#*:}" | tr 'a-f' 'A-F')."
      case "$input_path" in
        *"$pattern"*)
          evname=$(basename "$ev")
          chgrp input "/dev/input/$evname" 2>/dev/null
          chmod 660 "/dev/input/$evname" 2>/dev/null
          log "fixed input permissions for /dev/input/$evname"
          ;;
      esac
    done
  done
}

reset_user_manager_before_sddm() {
  # terminate-user can leave user@UID deactivating if applications linger. A
  # new graphical login then starts inside a shutting-down user manager and
  # the desktop never appears. Ensure it is fully stopped first.
  local unit="user@$DESKTOP_UID" user_manager_state
  user_manager_state=$(systemctl show -p ActiveState --value "$unit" 2>/dev/null)
  if [ -n "$user_manager_state" ] && [ "$user_manager_state" != inactive ]; then
    timeout 10 systemctl stop "$unit" 2>/dev/null || true
    for _ in 1 2 3 4 5; do
      user_manager_state=$(systemctl show -p ActiveState --value "$unit" 2>/dev/null)
      [ "$user_manager_state" = inactive ] && break
      sleep 1
    done
    [ "$user_manager_state" = inactive ] || warn "$unit is still $user_manager_state before display manager start"
  fi
  systemctl reset-failed "$unit" 2>/dev/null
}

guard_windows_disk() {
  # The physical Windows disk must never be opened by two VMs at once.
  local domain_state
  if command -v virsh >/dev/null 2>&1; then
    domain_state=$(virsh domstate win11 2>/dev/null || true)
    case "$domain_state" in
      running|paused|"in shutdown")
        warn "libvirt win11 is $domain_state; shut it down before GPU passthrough"
        exit 1
        ;;
    esac
  fi
  if fuser "$WINDOWS_DISK" >/dev/null 2>&1; then
    warn "$WINDOWS_DISK is already in use; refusing to start a second Windows VM"
    exit 1
  fi
}

restore() {
  local gpu_vd audio_vd
  gpu_vd=$(pci_vendor_device "$GPU_SYS")
  audio_vd=$(pci_vendor_device "/sys/bus/pci/devices/$AUDIO_PCI")

  log "restoring host GPU"
  syswrite "$gpu_vd" /sys/bus/pci/drivers/vfio-pci/remove_id
  syswrite "$audio_vd" /sys/bus/pci/drivers/vfio-pci/remove_id
  syswrite "$GPU_PCI" /sys/bus/pci/drivers/vfio-pci/unbind
  syswrite "$AUDIO_PCI" /sys/bus/pci/drivers/vfio-pci/unbind
  sleep 2

  modprobe -r vfio_pci 2>/dev/null
  modprobe -r vfio_iommu_type1 2>/dev/null
  modprobe -r vfio 2>/dev/null
  sleep 2

  restore_bars

  modprobe amdgpu
  for svc in $GPU_GRAB_SERVICES; do
    systemctl start "$svc" 2>/dev/null
  done
  modprobe snd_hda_intel
  sleep 4

  restore_usb_input

  syswrite 1 /sys/class/vtconsole/vtcon0/bind
  syswrite 1 /sys/class/vtconsole/vtcon1/bind
  reset_user_manager_before_sddm

  if ls /dev/dri/card* >/dev/null 2>&1; then
    systemctl start sddm 2>/dev/null || systemctl start gdm 2>/dev/null || systemctl start lightdm 2>/dev/null
    log "GPU restored, display manager started"
  else
    warn "GPU restore FAILED — cold boot recommended (warm reboot does NOT reliably reset Navi33)"
    systemctl reboot
  fi
}

guard_windows_disk

trap restore EXIT

mkdir -p "$STATE_DIR"
[ -f "$ROM" ] || dd if=/dev/zero of="$ROM" bs=1M count=1
[ -f "$VARS" ] || cp "$OVMF_VARS_TEMPLATE" "$VARS"

stop_display_stack
unbind_host_gpu
reprobe_amdgpu_once
resize_bars_for_vm
bind_vfio
unbind_passthrough_usb_interfaces

XVGA_OPT=
[ "$XVGA" = on ] && XVGA_OPT=,x-vga=on

USB_QEMU_ARGS=()
for usb_id in "${USB_IDS[@]}"; do
  USB_QEMU_ARGS+=(
    -device "usb-host,vendorid=0x${usb_id%:*},productid=0x${usb_id#*:}"
  )
done

# Pass through the host's real DMI/SMBIOS identity so the guest looks like the
# physical machine rather than a QEMU box.
DMI_MANUFACTURER=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || echo QEMU)
DMI_PRODUCT=$(cat /sys/class/dmi/id/product_name 2>/dev/null || echo VM)
DMI_BIOS_VENDOR=$(cat /sys/class/dmi/id/bios_vendor 2>/dev/null || echo QEMU)

log "starting qemu"
qemu-system-x86_64 \
  -enable-kvm \
  -m "$VM_MEMORY_MB" -smp "$VM_SMP" \
  -cpu host,-svm,topoext,kvm=off,hv_relaxed,hv_vapic,hv_spinlocks=0x1fff,hv_vpindex,hv_runtime,hv_synic,hv_time,hv_stimer,hv_reset,hv_frequencies,hv_tlbflush,hv_ipi,hv_vendor_id=AuthenticAMD \
  -machine type=$MACHINE,accel=kvm,kernel_irqchip=on,vmport=off \
  -fw_cfg opt/ovmf/X-PciMmio64Mb,string=$MMIO64_MB \
  -smbios type=1,manufacturer="$DMI_MANUFACTURER",product="$DMI_PRODUCT",version=1.0 \
  -smbios type=0,vendor="$DMI_BIOS_VENDOR",version=1.0 \
  -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
  -drive if=pflash,format=raw,file="$VARS" \
  -drive file="$WINDOWS_DISK",if=none,id=disk0,format=raw,cache=none,aio=native \
  -device nvme,drive=disk0,serial=win11nvme0,bootindex=0 \
  -vga none \
  -display none \
  -device pcie-root-port,id=gpu_rp,chassis=1,slot=1,addr=04.0,x-speed=16,x-width=8 \
  -device vfio-pci,host=$GPU_PCI,bus=gpu_rp,addr=00.0,rombar=1,romfile=$ROM$XVGA_OPT \
  -device pcie-root-port,id=audio_rp,chassis=2,slot=2,addr=05.0 \
  -device vfio-pci,host=$AUDIO_PCI,bus=audio_rp,addr=00.0 \
  -usb "${USB_QEMU_ARGS[@]}" \
  -netdev user,id=n0,hostfwd=tcp:127.0.0.1:13389-:3389 -device e1000e,netdev=n0 \
  -monitor unix:"$MONITOR_SOCKET",server,nowait \
  >> "$LOG" 2>&1 &

QPID=$!
log "qemu pid=$QPID"
wait "$QPID"
log "qemu exited"
