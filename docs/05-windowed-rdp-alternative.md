# 05 — Windowed mode alternative (same disk, no GPU passthrough)

GPU passthrough is an exclusive mode: while Windows runs, Linux has no display at all. For everyday quick access to the same Windows installation, a complementary **windowed mode** works well: boot the same physical disk in a plain libvirt/QEMU VM without GPU passthrough and connect over RDP, displayed as a window inside the Linux desktop.

## Setup sketch

1. Define a libvirt domain booting the physical disk as its raw device (`/dev/nvmeXnY`, bus `nvme` or virtio — matching the native controller family as closely as possible). No vfio devices.
2. In Windows, enable Remote Desktop.
3. Connect with your RDP client of choice. `xfreerdp` example:

```bash
xfreerdp /v:<vm-ip> /u:<user> /size:1920x1080 +dynamic-resolution /sound
```

## Rules for coexistence

- **The two modes share the same physical disk — never run them at the same time.** Shut one down completely before starting the other. `windows.sh` and the passthrough script both check `virsh domstate` and refuse to start while a libvirt domain is up.
- Both modes boot the same Windows activation/machine identity, so SMBIOS passthrough in the GPU VM helps keep hardware drift small.
- USB passthrough in windowed mode works with libvirt hostdev entries, but note the host-driver-ownership pitfall: a device can appear inside the guest while the host kernel still owns its interfaces (symptom: device visible, vendor software doesn't recognize it). Detach or unbind host drivers (`usbhid`, `snd-usb-audio`) for the device first.

## When to use which

| Mode | Use for |
|---|---|
| Windowed (RDP) | quick apps, browser tests, anything latency-insensitive; Linux stays usable alongside |
| GPU passthrough | gaming, GPU compute, display-color-critical work, anything needing real GPU performance or physical monitor output |
