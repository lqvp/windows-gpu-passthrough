# 03 — Navi 33 / RX 7000 Code 43: investigation and working recipe

This is the documented path from "VM boots but the GPU shows **Code 43** in Windows Device Manager with no physical output" to a fully working configuration, on an **AMD Radeon RX 7600M XT (Navi 33)**.

## Final verified result

With the recipe below, inside the Windows guest:

- Device Manager: `AMD Radeon RX 7600M XT` — status **"This device is working properly"** (ConfigManagerErrorCode 0)
- AMD driver `32.0.31041.1004` loaded, physical monitor live at 1920x1080
- Normal Windows shutdown exits QEMU and the host GPU comes back (see [04-host-restore-pitfalls.md](04-host-restore-pitfalls.md))

Physical output does **not** appear immediately at boot — the screen stays black until the Windows AMD driver initializes. That is normal with a dummy ROM. Wait for the desktop instead of assuming failure.

## The working recipe (all of it together)

| Component | Value | Why |
|---|---|---|
| machine type | `pc-q35-6.2` | newer machine types have Code 43 reports on AMD passthrough; unproven but cheap to pin |
| GPU topology | behind its own `pcie-root-port`, single function at `addr=00.0`, no multifunction | QEMU only mirrors the host's **AtomicOps completer capability** onto the emulated root port for single-function endpoints at function 0 — AMD drivers may check this |
| HDMI audio | behind a *separate* root port, also `addr=00.0` | same reasoning; bundling them as multifunction disables the AtomicOps mirror |
| `x-vga` | **off** | OVMF is legacy-free; x-vga only enables legacy VGA MMIO routing and old ATI quirks, irrelevant to the Windows driver, and dangerous combined with a real vBIOS |
| ROM | 1MB zero-filled dummy ROM | see "The vBIOS trap" below |
| BAR0 | resized to 256MB for the VM | reduces the MMIO footprint; part of the working combination |
| BAR2 | resized to **8MB** for the VM | **critical** — see below |
| OVMF MMIO64 | 2048MB | with small BARs there is no reason for a huge aperture |
| CPU | `host,-svm,topoext,kvm=off` + Hyper-V enlightenments + `hv_vendor_id=AuthenticAMD` | hypervisor hiding |
| machine hiding | `vmport=off` | part of standard hiding |
| SMBIOS | host's real DMI values passed through | the guest looks like the physical machine |

## Critical finding 1: BAR2 must be small

A reported RX 7900 XTX case found that **BAR2 larger than 8MB causes Code 43** on RX 7000 cards, and resizing it to 8MB with sysfs `resource2_resize` fixed it. Earlier attempts here resized only BAR0 (the large VRAM BAR) and still got Code 43. Shrinking both BARs — BAR0 to 256MB and **BAR2 to 8MB** — was part of the first successful configuration.

Runtime resizing requires:

- `pci=realloc` on the kernel command line
- the device fully unbound (write sizes **before** `vfio-pci/new_id`, because `new_id` can auto-bind instantly)

Restore the original sizes when the VM exits.

## Critical finding 2: the vBIOS trap — a *working* VGA ROM is the problem

This is the most counterintuitive part, and it inverts what many older guides say.

Per gnif's RX 7000 VFIO writeup: the host BIOS already POSTs the card once. For the VM to initialize cleanly, the guest firmware must **not** POST it again.

- A **full firmware dump** (>1MB, e.g. 2MB) does not start with a valid VGA ROM header — OVMF treats it as an invalid ROM and ignores it. Effectively the same as no ROM. ✅ safe
- A **small, correct VGA ROM** (~100–200KB, exactly what `cat /sys/bus/pci/devices/.../rom` gives you) is a valid ROM image — OVMF **executes** it, the card is POSTed a second time, and its internal state (PSP/SMU/ATOM firmware state) is corrupted. ❌ causes exactly the failures we chased

The sysfs ROM dump of this card is 112,128 bytes — a proper valid image. When passed to the VM it produced a low-resolution picture early in boot, which *looked* like progress, but the AMD driver never initialized (Code 43) — consistent with a dirty double-POST state. The low-res picture was not the Windows driver at all; it was the ROM's GOP executing in the wrong context.

Consequences:

- **Never use a small valid vBIOS dump for normal switching.** A zero-filled dummy ROM is correct.
- If you see physical output *immediately* at VM power-on with a passed ROM file, treat it as a warning sign, not success.
- One 2026 report on Navi 31 fixed Code 43 simply by setting the ROM BAR off — consistent with the same mechanism.
- Boot-time output is black with a dummy ROM. Wait (up to a few minutes) for the Windows driver to bring up the physical display.

## Critical finding 3: worst failure mode — `x-vga=on` + root port + real vBIOS

The combination `pcie-root-port` + `x-vga=on` + sysfs vBIOS was the worst observed outcome: black screen with Windows never starting, and afterwards the host AMD driver failed to probe even after QEMU exited, requiring recovery. Do not repeat it.

## Hypervisor hiding — needed for output, probably not for Code 43

Per gnif: when Adrenalin detects a hypervisor it may treat the GPU as an SR-IOV VF — then it initializes *without errors* but produces no physical output (fake/virtual monitor). That is a different failure mode from Code 43. Hiding is still required for physical output, so the recipe keeps:

- `kvm=off`, Hyper-V enlightenments, `hv_vendor_id=AuthenticAMD`
- `vmport=off`
- host SMBIOS identity

Notably, in the verified success Windows had VBS/HVCI enabled and hiding still worked.

## What did not help (tested, negative results)

| Attempt | Result |
|---|---|
| MMIO64 aperture alone (64GB) | still Code 43 |
| kernel_irqchip=on, multifunction GPU+audio bundling | still Code 43 |
| sysfs vBIOS in various topologies | low-res output at best, always Code 43 |
| Windows driver disable/re-enable, reinstall | no change — the problem is initialization-time state, not the driver installation |
| boot-time vfio binding (`vfio-pci.ids`, initramfs, `video=efifb:off`) | fragile boot experience; doesn't address dynamic switching; rejected as a workflow |
| QEMU monitor `quit` mid-boot | left GPU dirty; host probe failed afterwards — always shut down Windows cleanly |

## The reset gap and host reprobe trick

AMD's VFIO reset often doesn't fully reset the card — firmware state (PSP sOS / SMU / ATOM) survives. The script mitigates this dynamically: after tearing down the desktop it **probes amdgpu once** (letting the kernel driver run the card's native reset path), waits, then unloads it before binding vfio. No boot-time binding needed.

If host restore fails after VM shutdown, candidate mitigations found in research (not needed in the final verified flow, but documented for other cards):

- Windows-side: disable the GPU in the guest before shutdown (RadeonResetBugFix approach)
- host-side: PCI function `remove` + `/sys/bus/pci/rescan` before reprobing
- last resort: cold boot (a warm reboot does not reliably reset Navi 33)

## Sources

- gnif, *The state of AMD RX 7000 Series VFIO Passthrough* — https://forum.level1techs.com/t/the-state-of-amd-rx-7000-series-vfio-passthrough-april-2024/210242
- QEMU vfio AtomicOps root-port patch — https://lists.libreplanet.org/archive/html/qemu-devel/2023-07/msg01912.html
- OpenNebula AMD GPU passthrough (AtomicOps) — https://docs.opennebula.io/7.4/product/cluster_configuration/pci_passthrough_sriov/amd_gpu_passthrough/
- VFIO/OVMF legacy-free graphics assignment — http://vfio.blogspot.com/2014/08/primary-graphics-assignment-without-vga.html
- lando07/AMD-7000-Series-VFIO — https://github.com/lando07/AMD-7000-Series-VFIO
- 7900 XTX Code 43 / BAR2 thread — https://forum.level1techs.com/t/solved-7900-xtx-code-43-or-how-to-get-7900-xtx-to-work-on-vfio/194395
- 9070XT VFIO thread (remove/rescan reports) — https://forum.level1techs.com/t/vfio-pass-through-working-on-9070xt/227194?page=3
- AMD reset bug explainer — https://www.kstrlworks.com/blog/amd-gpu-reset-bug-vendor-reset/
- RadeonResetBugFix (guest-side disable service) — https://github.com/inga-lovinde/RadeonResetBugFix
