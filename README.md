# Fixing MediaTek MT7902 WiFi on Linux (Kernel 6.15+)

Patches and workarounds for the [hmtheboy154/mt7902](https://github.com/hmtheboy154/mt7902) backport driver on **kernel 6.15–6.19** (tested on **Fedora 44, SELinux enforcing**).

The upstream MT7902 patches by Sean Wang target **Linux 7.1**. Until your distro ships that kernel, the community backport driver has **three bugs** that prevent WiFi from working, plus an SELinux issue on Fedora that can brick module loading entirely.

**Hardware tested:** ASUS Vivobook K3504VA, MediaTek MT7902 (PCI `14c3:7902`), AzureWave subsystem, Intel Alder Lake (12th Gen).

## Bugs and Fixes

### Bug 1: IRQ routing — firmware loads but times out

**File:** `src/mt7902/pci.c`  
**Patch:** [`0001-fix-irq-routing.patch`](0001-fix-irq-routing.patch)

**Symptom:**
```
mt7921e 0000:03:00.0: Message 00000010 (seq 2) timeout
mt7921e 0000:03:00.0: Failed to get patch semaphore
```

**Root cause:** `pci_alloc_irq_vectors()` allocates an MSI vector (e.g. Linux IRQ 146), but `pdev->irq` stays **0** on some hardware/kernel combinations. The driver registers its interrupt handler on IRQ 0 (IO-APIC legacy) instead of the actual MSI IRQ. The MCU responds (MSI Pending bit is set in PCI config space), but the interrupt never reaches the handler.

**Fix:** Replace all `pdev->irq` references with `pci_irq_vector(pdev, 0)` — in `devm_request_irq`, `devm_free_irq`, and `synchronize_irq`. Also clear MSI mask register bit 0 after IRQ setup to ensure MSI delivery is unmasked:

```c
// Before (broken):
ret = devm_request_irq(mdev->dev, pdev->irq, mt792x_irq_handler, ...);

// After (fixed):
irq = pci_irq_vector(pdev, 0);
ret = devm_request_irq(mdev->dev, irq, mt792x_irq_handler, ...);

// Clear MSI mask bit 0
int msi_cap = pci_find_capability(pdev, PCI_CAP_ID_MSI);
if (msi_cap) {
    u32 mask_val;
    pci_read_config_dword(pdev, msi_cap + 0x10, &mask_val);
    pci_write_config_dword(pdev, msi_cap + 0x10, mask_val & ~BIT(0));
}
```

### Bug 2: STA insertion fails with -EINVAL

**File:** `src/mac80211.c`  
**Patch:** [`0004-fix-vif-phy-null.patch`](0004-fix-vif-phy-null.patch)

**Symptom:**
```
wlo1: failed to insert STA entry for the AP (error -22)
```
WiFi scans networks but cannot connect.

**Root cause:** On kernel ≥ 6.15, `mt76_vif_phy()` checks `hw->wiphy->n_radio` and `mlink->ctx`. For single-radio MT7902, the channel context isn't assigned during STA addition, so `mt76_vif_phy()` returns NULL, and `mt76_sta_state()` returns `-EINVAL` before the driver's `sta_add` callback is ever called.

**Fix:** Fall back to `hw->priv` for single-radio devices:

```c
phy = mt76_vif_phy(hw, vif);
if (!phy)
    phy = hw->priv;  // Single-radio fallback
```

### Bug 3: Wrong connection state for new STAs

**File:** `src/mt76_connac_mcu.c`  
**Patch:** [`0003-fix-conn-state.patch`](0003-fix-conn-state.patch)

**Root cause:** The driver sends `CONN_STATE_PORT_SECURE` (2) for newly added STAs, but the firmware expects `CONN_STATE_CONNECT` (1) first. Sending the wrong state causes the firmware to silently reject the STA.

**Fix:**
```c
// Before:
conn_state = info->enable ? CONN_STATE_PORT_SECURE : CONN_STATE_DISCONNECT;

// After:
if (!info->enable)
    conn_state = CONN_STATE_DISCONNECT;
else if (info->newly)
    conn_state = CONN_STATE_CONNECT;      // New STA → CONNECT first
else
    conn_state = CONN_STATE_PORT_SECURE;  // Subsequent updates → PORT_SECURE
```

### Bug 4 (reliability): MCU response polling fallback

**File:** `src/mcu.c`  
**Patch:** [`0002-fix-mcu-polling-fallback.patch`](0002-fix-mcu-polling-fallback.patch)

Even with the IRQ fix, some MCU responses can be missed under load. This patch adds a polling fallback in `mt76_mcu_get_response()` — if `wait_event_timeout` expires with an empty response queue, it schedules the IRQ tasklet up to 10 times to drain the RX DMA ring before giving up.

## SELinux Issue (Fedora-specific)

This is **not a driver bug**, but it will break your system if you install any out-of-tree module on Fedora with SELinux enforcing.

### The problem

`depmod` (run by DKMS after module installation) recreates `modules.dep` and related index files. The new files get SELinux type `modules_object_t` instead of the correct `modules_dep_t`:

```
# Before depmod (correct — set by RPM):
modules.dep → system_u:object_r:modules_dep_t:s0

# After depmod (broken):
modules.dep → unconfined_u:object_r:modules_object_t:s0
```

SELinux enforcing blocks `modprobe` from reading `modules.dep` with the wrong type. **Result: NO kernel modules load on next boot** — no display driver (i915), no USB, no networking, no WiFi. GNOME is broken.

### The fix

Run `restorecon` after every `depmod`:

```bash
sudo restorecon -Rv /lib/modules/$(uname -r)/modules.*
```

### Automated prevention

Install the kernel install hook [`51-restorecon-modules.install`](51-restorecon-modules.install) to run `restorecon` automatically after `depmod` on every kernel update:

```bash
sudo cp 51-restorecon-modules.install /usr/lib/kernel/install.d/
sudo chmod 755 /usr/lib/kernel/install.d/51-restorecon-modules.install
```

This runs after `50-depmod.install` and restores correct SELinux contexts.

## Installation (Step by Step)

### Prerequisites

```bash
# Fedora
sudo dnf install dkms kernel-devel-$(uname -r) git

# Verify kernel-devel matches exactly
cat /usr/src/kernels/$(uname -r)/include/generated/utsrelease.h
# Should show your exact kernel version
```

> **Important:** If `kernel-devel` for your running kernel is not yet in repos (e.g. kernel 6.19.11 ships but only 6.19.10-devel exists), DKMS will build the module with the wrong vermagic and `modprobe` will fail with "Exec format error". See [kernel-devel mismatch workaround](#kernel-devel-version-mismatch) below.

### Build and install

```bash
# Clone the base driver
git clone https://github.com/hmtheboy154/mt7902
cd mt7902

# Apply patches (from this repo)
git apply /path/to/mt7902-fix/0001-fix-irq-routing.patch
git apply /path/to/mt7902-fix/0002-fix-mcu-polling-fallback.patch
git apply /path/to/mt7902-fix/0003-fix-conn-state.patch
git apply /path/to/mt7902-fix/0004-fix-vif-phy-null.patch
git apply /path/to/mt7902-fix/0005-fix-dkms-config.patch

# Register with DKMS
sudo ln -sf $(pwd) /usr/src/mt7902e-git
sudo dkms add mt7902e/git
sudo dkms build mt7902e/git -k $(uname -r)
sudo dkms install mt7902e/git -k $(uname -r)

# Fix SELinux contexts (critical on Fedora!)
sudo restorecon -Rv /lib/modules/$(uname -r)/modules.*

# Install the kernel hook to prevent future breakage
sudo cp /path/to/mt7902-fix/51-restorecon-modules.install /usr/lib/kernel/install.d/
sudo chmod 755 /usr/lib/kernel/install.d/51-restorecon-modules.install

# Reboot
sudo reboot
```

### Verify after reboot

```bash
ip link show wlo1              # Should show state UP
lsmod | grep mt7902            # Should show mt7902e
dkms status                    # Should show mt7902e/git: installed
nmcli dev wifi list            # Should list nearby networks
ls -Z /lib/modules/$(uname -r)/modules.dep  # Should show modules_dep_t
```

## Rescue Script

[`wifi-rescue.sh`](wifi-rescue.sh) is an offline recovery script that fixes all known issues in one run. No internet required.

```bash
# On a running system
sudo bash wifi-rescue.sh

# For a specific kernel version
sudo bash wifi-rescue.sh 6.19.12

# From a Fedora Live USB (if the system won't boot)
sudo mount /dev/nvme0n1p3 /mnt
sudo bash /mnt/home/arseniy/wifi-rescue.sh --chroot /mnt
```

The script:
- Fixes SELinux contexts on `modules.dep`
- Checks and rebuilds the WiFi driver via DKMS (including kernel-devel mismatch workaround)
- Runs `depmod` + `restorecon`
- Installs the kernel hook if missing
- Verifies the module loads and `wlo1` appears

## Kernel-devel Version Mismatch

When Fedora updates the kernel but `kernel-devel` for the new version isn't in repos yet, DKMS builds the module against an older kernel source. The module gets the wrong `vermagic` string and `modprobe` rejects it with "Exec format error".

**Manual workaround:**
```bash
KVER=$(uname -r)
AVAILABLE=$(ls -1d /usr/src/kernels/6.* | sort -V | tail -1)
AVAILABLE_VER=$(basename $AVAILABLE)

# Symlink so DKMS finds "kernel source"
sudo ln -sf $AVAILABLE /usr/src/kernels/$KVER

# Patch UTS_RELEASE to match
sudo sed -i "s/$AVAILABLE_VER/$KVER/" $AVAILABLE/include/generated/utsrelease.h

# Rebuild
sudo dkms build mt7902e/git -k $KVER
sudo dkms install mt7902e/git -k $KVER
sudo restorecon -Rv /lib/modules/$KVER/modules.*

# Revert UTS_RELEASE
sudo sed -i "s/$KVER/$AVAILABLE_VER/" $AVAILABLE/include/generated/utsrelease.h
```

The rescue script (`wifi-rescue.sh`) handles this automatically.

## Bluetooth — Why It Doesn't Work (and Why You Shouldn't Patch It Carelessly)

The MT7902 Bluetooth uses USB (not PCIe) with device ID `13d3:3579`. Two things are missing from the stock kernel:

1. **`btusb.c`** — The USB ID `13d3:3579` is not in the MediaTek quirks table, so `btusb` doesn't set `BTUSB_MEDIATEK` → `btmtk` firmware loading never runs → HCI Reset times out
2. **`btmtk.c`** — Chip ID `0x7902` is not in the firmware path switch → even if btusb recognizes the device, btmtk doesn't know which firmware to load

The fix is straightforward (add the USB ID to btusb, add the chip case to btmtk), but **installing patched btusb/btmtk is dangerous:**

- `btusb` and `btmtk` must be compiled from your **distro's kernel source** (e.g. Fedora SRPM), not upstream `git.kernel.org`. Distro kernels carry patches that change `struct module` layout. Using upstream source causes "`.gnu.linkonce.this_module` section size mismatch" at load time
- **Never replace** stock modules in `kernel/drivers/bluetooth/`. If the ABI doesn't match, `modprobe` crashes and you can't load any Bluetooth module. Install patched modules in `/lib/modules/.../updates/` instead — `depmod` prefers `updates/` over `kernel/`, and stock modules remain as fallback
- **Never hot-reload btusb** via `rmmod` + `modprobe` — causes kernel oops (NULL deref in `btusb_suspend`) due to a race with USB autosuspend. Always test via clean reboot

Upstream Bluetooth support for MT7902 is expected in **Linux 7.1** alongside the WiFi patches.

## When This Becomes Unnecessary

MediaTek's official MT7902 patch series (11 patches by Sean Wang) targets **Linux 7.1**. Once your distro ships kernel 7.1+, built-in support should work out of the box. To clean up:

```bash
# Remove WiFi driver and DKMS
sudo dkms remove mt7902e/git --all
sudo rm -f /usr/src/mt7902e-git

# Remove kernel install hook
sudo rm -f /usr/lib/kernel/install.d/51-restorecon-modules.install

# Remove patched BT modules if installed
sudo rm -f /lib/modules/$(uname -r)/updates/btusb.ko.xz
sudo rm -f /lib/modules/$(uname -r)/updates/btmtk.ko.xz
sudo depmod -a
```

## References

- [hmtheboy154/mt7902](https://github.com/hmtheboy154/mt7902) — Base WiFi backport driver
- [quiloos39/mt76-mt7927-fix](https://github.com/quiloos39/mt76-mt7927-fix) — conn_state fix reference
- [LKML: btusb MT7902 patch](https://lkml.org/lkml/2026/2/14/122) — Upstream BT device ID patch
- [Phoronix: MT7902 Linux patches](https://www.phoronix.com/news/Mediatek-MT7902-Linux-Patches) — Official MediaTek patch series info
- [User compatibility spreadsheet](https://docs.google.com/spreadsheets/d/1G2mQEeLQAu4oB85G-y4A9OduA1ZP0rUcY-b6MRnZhFU/) — Community hardware reports

## License

The patches modify GPL-licensed kernel code. All patches are provided under the same license as the original source (GPL-2.0).
