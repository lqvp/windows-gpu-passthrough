# 02 — How the switch works

## Architecture

```
┌───────────────────────────── Linux host ─────────────────────────────┐
│                                                                      │
│  windows.sh  ──►  systemd-run windows-vm-passthrough.sh  (as root)   │
│                          │                                           │
│                          ▼                                           │
│                   stop display manager, kill desktop session         │
│                   unbind vtconsole                                   │
│                   remove amdgpu / snd_hda_intel                      │
│                   reprobe amdgpu once (native reset) ──► unbind      │
│                   shrink BAR0/BAR2 (resourceN_resize)                │
│                   bind GPU + HDMI audio to vfio-pci                  │
│                   unbind host drivers from passed-through USB iface  │
│                          │                                           │
│                          ▼                                           │
│              qemu-system-x86_64  (physical NVMe + GPU + USB)         │
│                          │                                           │
│              Windows runs, GPU native driver, physical monitor       │
│                          │                                           │
│              user shuts down Windows ──► qemu exits                  │
│                          │                                           │
│                   EXIT trap: unbind vfio, restore BARs,              │
│                   modprobe amdgpu/snd_hda_intel,                     │
│                   re-authorize USB, fix input permissions,           │
│                   reset user manager, start display manager          │
│                          │                                           │
│                          ▼                                           │
│                    Linux login screen is back                        │
└──────────────────────────────────────────────────────────────────────┘
```

## Why a systemd unit

The script necessarily kills the graphical session it is invoked from — if it ran as a child of your terminal emulator, it would die with its own session halfway through. `windows.sh` is a thin launcher that starts the real script with:

```bash
sudo systemd-run --unit=windows-vm-passthrough --collect /usr/local/sbin/windows-vm-passthrough.sh
```

The unit is root-owned and survives the GUI teardown. `--collect` cleans up the transient unit when it finishes. Everything is logged to `/var/log/windows-vm-passthrough.log`.

## Key QEMU arguments (and why)

| Argument | Purpose |
|---|---|
| `-machine type=pc-q35-6.2,kernel_irqchip=on,vmport=off` | q35-6.2 is part of the verified Code-43-free combination; `vmport=off` hides VMware-style backdoor channels |
| `-cpu host,-svm,topoext,kvm=off,hv_*...,hv_vendor_id=AuthenticAMD` | `kvm=off` + Hyper-V enlightenments hide the hypervisor from the guest; `-svm` drops nested virtualization because it is part of many working AMD hiding recipes; `topoext` exposes correct AMD topology |
| `-fw_cfg opt/ovmf/X-PciMmio64Mb,string=2048` | shrinks the OVMF 64-bit MMIO aperture to 2GB; the huge default aperture is unnecessary once BARs are small and only complicates the ACPI resource layout |
| `-device pcie-root-port ... -device vfio-pci,bus=gpu_rp` | places the GPU behind an emulated root port as a single-function endpoint — required for QEMU to expose the host's AtomicOps completer capability, and more natural topology for the Windows driver |
| `romfile=<dummy zero-filled ROM>` | prevents OVMF from executing a real VGA ROM and re-POSTing the card (see the Code 43 analysis) |
| `-device nvme,drive=disk0` | presents the physical Windows disk as NVMe, same controller family as native boot |
| `-device usb-host,vendorid=...,productid=...` | passes selected USB devices (keyboard/mouse/...) into the guest |
| `-monitor unix:...,server,nowait` | QEMU monitor socket for emergency input injection and clean shutdown (`system_powerdown`) |

## Emergency shutdown ordering

If Windows does not shut down normally:

1. `echo system_powerdown | sudo socat - UNIX-CONNECT:/tmp/windows-vm-monitor` — ACPI power button
2. If that fails, inject input through the monitor (`sendkey meta_l-r`, type `shutdown /s /t 3`, `sendkey ret`)
3. `quit` is the **last resort** — it is a hard power cut with the physical disk attached

## What is deliberately not done

- **No boot-time vfio binding or kernel-parameter tricks.** They make every boot fragile and don't address the actual dynamic-switching problem.
- **No `x-vga=on`.** OVMF is legacy-free; with UEFI Windows there is no legacy VGA path to benefit from, and combined with a real vBIOS it was part of the worst failure mode observed.
- **No vendor-reset.** It does not support Navi 33.
