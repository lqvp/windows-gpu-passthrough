# 04 — Host restore pitfalls

Getting the GPU back is the harder half of single-GPU passthrough. These are the failure modes actually hit and how the script handles them.

## 1. USB input devices come back root-only

After QEMU `usb-host` returns devices, the kernel re-enumerates them and `usbhid`/`input` attach — but udev sometimes fails to finish permissioning the new `/dev/input/event*` nodes (missing `ID_INPUT` tagging, nodes left root:root 0600). A rootless display manager then can't open any input device: you get a perfectly fine login screen you cannot type into.

Mitigations in the script:

- re-authorize every passed-through USB device (`authorized` 0→1) on restore
- explicitly `chgrp input` + `chmod 660` on the event nodes whose sysfs path matches the passed-through USB IDs, before starting the display manager

## 2. The user manager stuck in `deactivating`

The teardown uses `loginctl terminate-user`. If applications linger, `user@UID.service` gets stuck in `deactivating` instead of becoming `inactive`. The next graphical login then starts inside a user manager that is itself shutting down — you log in and get a black screen with no desktop, indefinitely.

Note that `systemctl is-active` does not report `deactivating` as active — checking state with `systemctl show -p ActiveState --value` is required.

The script stops and `reset-failed`s `user@UID` before starting the display manager.

## 3. `KWIN_DRM_DEVICES` pinning

If the host environment pins the compositor to a specific card (e.g. `/etc/environment.d/*.conf` with `KWIN_DRM_DEVICES=/dev/dri/card1`), that pin can silently break after a passthrough round trip because the GPU's card index changes (`card1` ↔ `card0` depending on probe order). Symptom: login succeeds, monitor on, black screen.

Do not persist card-index pinning on a machine used for passthrough — or re-verify it after every restore.

## 4. Other GPU grabbers

Anything else touching the GPU must be stopped before vfio binding and restarted after restore. Observed example: `lactd` (LACT GPU control daemon). Configure `GPU_GRAB_SERVICES` in the script.

## 5. vtconsole ordering

Unbind `vtcon0`/`vtcon1` *before* touching amdgpu. If the framebuffer console still owns the device, unbind/probe operations can hang.

## 6. Control the machine as root, not as the desktop user

SSH'ing in as the desktop user can restart their pipewire/wireplumber (systemd user services), which re-grabs HDMI audio through `snd_hda_intel` and makes the GPU teardown fail or hang. Control and monitor the switch as root.

## 7. The reboot fallback

The script ends restore with a check: if `/dev/dri/card*` exists, start the display manager; otherwise reboot. Note the asymmetry for Navi 33: a **cold** boot reliably resets the card, a warm reboot does not. The reboot fallback is a convenience, not a guarantee — if you find yourself needing it regularly, look into the PCI `remove`+`rescan` mitigation mentioned in the Code 43 analysis.

## 8. AMD driver probe failure after forced QEMU termination

If QEMU is killed (`quit` from the monitor, SIGKILL) while the guest firmware is mid-POST, the card can be left in a state where amdgpu fails to probe afterwards. Always prefer a normal Windows shutdown, then ACPI `system_powerdown`, and only use forced termination when nothing else is left.
