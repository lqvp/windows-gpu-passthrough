# 01 — Prerequisites and host preparation

## Hardware layout this project assumes

- One GPU total (single-GPU passthrough — the host loses its display while Windows runs). Tested card: AMD Radeon RX 7600M XT (Navi 33, `1002:7480` + HDMI audio `1002:ab30`).
- Two NVMe disks: one for Linux, a separate one with a **bare-metal Windows install**. The same Windows boots both natively and inside the VM.
- Keyboard/mouse/(optionally) other USB devices you want inside Windows.

## Firmware / BIOS

- Enable IOMMU (AMD: IOMMU; Intel: VT-d).
- Above 4G decoding: can be enabled — this recipe does not depend on disabling it, because BARs are resized at runtime instead.
- Resizable BAR: no need to disable it in firmware. The script shrinks the BARs for the VM and restores them afterwards.
- No boot-time vfio binding is needed — and none should be configured. The entire switch happens dynamically at runtime.

## Kernel parameters

```
pci=realloc
```

plus whatever your platform needs for IOMMU (`amd_iommu=on iommu=pt` is typical on AMD; many distros enable it by default).

`pci=realloc` matters because the kernel must be able to re-enumerate/resize BARs; runtime resizing is done through sysfs `resourceN_resize` and fails on some systems without it.

Do **not** add `vfio-pci.ids=` or `video=efifb:off` style boot parameters for the daily workflow. They were tried here and rejected: they make every boot fragile without solving the actual problem.

## Verify your GPU's IOMMU groups

```bash
lspci -nn | grep -Ei 'vga|3d|display'
for d in /sys/bus/pci/devices/0000:03:00.*; do
  echo "$d -> group $(basename $(readlink -f $d/iommu_group))"
done
```

On the test machine the GPU (`03:00.0`) and its HDMI audio (`03:00.1`) were alone in their own groups (18 and 19) — no group splitting or ACS override needed. Adjust `GPU_PCI`/`AUDIO_PCI` in the script for your layout.

## BAR resize capabilities

Runtime resizing is done by writing a bit number to `resourceN_resize` while the device is unbound. Inspect what your card supports:

```bash
# supported sizes (as bit positions)
cat /sys/bus/pci/devices/0000:03:00.0/resource0_resize
cat /sys/bus/pci/devices/0000:03:00.0/resource2_resize
# current sizes in bytes
stat -c %s /sys/bus/pci/devices/0000:03:00.0/resource0
stat -c %s /sys/bus/pci/devices/0000:03:00.0/resource2
```

Navi 33 example:

| BAR | default | supported | test bit | restore bit |
|---|---|---|---|---|
| BAR0 (VRAM) | 8GB | 256MB–8GB | bit 8 = 256MB | bit 13 = 8GB |
| BAR2 | 256MB | 2MB–256MB | bit 3 = 8MB | bit 8 = 256MB |

Set `REBAR*_TEST_BIT`/`REBAR*_RESTORE_BIT` in the script accordingly. Why BAR2 must be 8MB is covered in [03-navi33-code43-analysis.md](03-navi33-code43-analysis.md).

## Software

- QEMU/KVM with OVMF firmware (`edk2-ovmf` on Arch). Tested with QEMU 11.1.x.
- The scripts use systemd (`systemd-run`, `loginctl`, `systemctl`).
- A display manager (tested with sddm + KDE Plasma; the scripts also try gdm/lightdm on restore).

## The Windows disk

Any working bare-metal Windows 10/11 install on its own disk should boot in the VM. Notes:

- The VM presents the disk as a **NVMe device** (`-device nvme`), same as the physical machine — Windows does not see a different storage controller, which avoids boot/reactivation problems.
- BitLocker: if the Windows disk is BitLocker-encrypted, expect the TPM measurement chain to differ between native and VM boots. Either keep BitLocker off for this disk or be prepared to enter the recovery key.
- Windows activation may treat native and VM boots as different hardware. Passing through host SMBIOS data (the script does this automatically) minimizes drift.
