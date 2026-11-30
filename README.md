# windows-gpu-passthrough

One script to switch a Linux desktop into a **bare-metal Windows installation** running with full single-GPU passthrough — and automatically restore Linux when Windows shuts down.

```
./windows.sh   →   Linux GUI teardown   →   Windows on the physical monitor
                                            (native GPU driver, no Code 43)
Windows shut down   →   GPU/BAR/USB/desktop auto-restore   →   back at your Linux login
```

The Windows installation is a normal bare-metal install on its own physical NVMe disk, so the same Windows can boot natively or inside the VM. Tested with an AMD Navi 33 card (RX 7600M XT), which is one of the harder cases: stock passthrough hits **Code 43** and no physical output. The working recipe is documented in [docs/03-navi33-code43-analysis.md](docs/03-navi33-code43-analysis.md).

## Why this exists

Most single-GPU passthrough guides assume a VM disk image and end at "the VM boots". This project covers the full round trip as a daily-driver workflow:

- boots Windows **straight off the physical NVMe** it was natively installed on
- hands keyboard/mouse/other USB devices to the guest and cleanly gets them back
- survives the fact that the script necessarily kills the graphical session it was launched from (the heavy lifting runs in a root systemd unit)
- restores the host GPU, display manager, input permissions and user session without a reboot — no boot-time vfio binding, no permanent kernel-parameter hacks

## Requirements

- Linux host with IOMMU enabled (`amd_iommu`/`intel_iommu` as appropriate) and `pci=realloc` for runtime BAR resizing
- QEMU/KVM with OVMF (tested on QEMU 11.x, Arch Linux)
- A second physical disk with a bare-metal Windows 10/11 install you own
- Root access (the script must unbind drivers, resize BARs, run QEMU)

## Quick start

```bash
# 1. Edit the configuration block at the top of scripts/windows-vm-passthrough.sh:
#    GPU_PCI / AUDIO_PCI / WINDOWS_DISK / USB_IDS / BAR resize bits for your card.
sudo install -m755 scripts/windows-vm-passthrough.sh /usr/local/sbin/
install -m755 scripts/windows.sh ~/windows.sh

# 2. Check your BAR resize capabilities:
#    cat /sys/bus/pci/devices/0000:03:00.0/resource0_resize
#    (pick bit numbers matching the sizes described in docs/03)

# 3. From a graphical terminal:
cd ~ && ./windows.sh
```

Linux's GUI disappears, Windows boots on the physical monitor. Shut Windows down normally and the Linux login screen comes back on its own.

## Documentation

| File | Contents |
|---|---|
| [docs/01-prerequisites.md](docs/01-prerequisites.md) | Host preparation: IOMMU, kernel parameters, disk layout |
| [docs/02-how-it-works.md](docs/02-how-it-works.md) | Architecture of the switch and restore sequence |
| [docs/03-navi33-code43-analysis.md](docs/03-navi33-code43-analysis.md) | The RX 7000 / Navi33 Code 43 investigation: what failed, what worked, and why |
| [docs/04-host-restore-pitfalls.md](docs/04-host-restore-pitfalls.md) | Host restoration pitfalls: input permissions, user manager, display manager black screens |
| [docs/05-windowed-rdp-alternative.md](docs/05-windowed-rdp-alternative.md) | Complementary windowed-mode (RDP) setup for the same Windows disk |

## Warnings

1. **Never mount the Windows disk on the host while a VM uses it, and never boot two VMs on it at once** — filesystem corruption. The script refuses to start if the disk is busy.
2. Everything here is provided as-is. Single-GPU passthrough means your Linux GUI *will* be torn down; keep a way to reach the machine over SSH while experimenting.
3. Prefer normal Windows shutdown. Killing QEMU from its monitor (`quit`) can corrupt the Windows disk and leaves the GPU in a dirty state.

## License

MIT — see [LICENSE](LICENSE).
