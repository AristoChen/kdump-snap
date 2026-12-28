# kdump

A kernel crash dump (kdump) snap for Ubuntu Core. Captures kernel memory dumps when the system crashes, enabling post-mortem debugging and analysis.

## Features

- **Auto-detection**: Automatically detects the kernel snap (no hardcoded kernel names)
- **Refresh handling**: Loads the crash kernel at every boot, so it follows kernel snap updates
- **Multi-platform**: Built for amd64, arm64 and armhf. Loads pc-kernel's `kernel.efi`, FIT images and raw `Image`, zImage or bzImage kernels (see [Supported Platforms](#supported-platforms))
- **FDE compatible**: Writes crash dumps to ubuntu-seed (unencrypted) partition, so the crash kernel needs no encryption keys. With disk encryption, it saves only the kernel log by default (see [Encrypted Devices](#encrypted-devices)). Not yet usable with TPM-backed encryption, which needs Secure Boot (see [Supported Platforms](#supported-platforms))
- **Minimal footprint**: Uses a tiny initrd with busybox and makedumpfile for efficient capture
- **Compressed dumps**: Uses makedumpfile with filtering and compression to minimize dump size

## How It Works

```
┌─────────────────────────────────────────────────────────────────┐
│                      Normal Operation                           │
│  kdump.daemon loads crash kernel via kexec -p at every boot     │
└─────────────────────────────────────────────────────────────────┘
                              │
                              ▼ (kernel panic occurs)
┌─────────────────────────────────────────────────────────────────┐
│                      Crash Capture                              │
│  1. Hardware switches to pre-loaded crash kernel                │
│  2. Minimal initrd boots (busybox + makedumpfile)               │
│  3. Mounts ubuntu-seed partition                                │
│  4. Captures filtered/compressed vmcore                         │
│  5. Extracts kernel dmesg                                       │
│  6. Reboots system                                              │
└─────────────────────────────────────────────────────────────────┘
                              │
                              ▼
┌─────────────────────────────────────────────────────────────────┐
│                      After Reboot                               │
│  Crash dumps available at: ubuntu-seed:/kdump/<crash-id>/       │
│  - vmcore.dump (compressed kernel memory dump)                  │
│  - dmesg.log (kernel log at time of crash)                      │
│  - crash.info (metadata)                                        │
└─────────────────────────────────────────────────────────────────┘
```

## Prerequisites

### Crashkernel Memory Reservation

You must reserve memory for the crash kernel by adding `crashkernel=` to the kernel command line. This is typically done in the gadget snap.

**For gadget snap (grub-based systems):**
```yaml
# In gadget.yaml
kernel-cmdline:
  append:
    - crashkernel=256M
```

If the gadget has a `cmdline.extra` or `cmdline.full` file, add `crashkernel=256M` to that file instead: snapd ignores the file once `gadget.yaml` has an `append` or `remove` list.

**For gadget snap (u-boot-based systems):**
Add `crashkernel=256M` to the bootargs in your boot script or environment.

**Recommended values:**
- `256M` - Suitable for most systems
- `512M` - For systems with large memory or complex drivers
- `128M` - Minimum for constrained embedded systems

## Installation

### From the Snap Store
```bash
sudo snap install kdump --edge --devmode
```

The snap needs devmode confinement, so the store's search does not show it, and devices do not update it automatically. To update it:
```bash
sudo snap refresh kdump --devmode
```

### Build from Source
```bash
git clone https://github.com/AristoChen/kdump-snap.git
cd kdump-snap
snapcraft
sudo snap install kdump_*.snap --devmode
```

The snap can only be built on the architecture that it is for. Without an armhf machine, build it on Launchpad with `snapcraft remote-build --build-for=armhf`. This uploads the whole directory to Launchpad, with files that are not committed, and it is public there by default.

## Usage

### Check Status
```bash
sudo kdump.status
```

Output shows:
- Crashkernel memory reservation status
- Crash kernel loaded status
- Detected kernel snap and revision
- kdump initrd location

### Force Reload
```bash
sudo kdump.reload
```

### Configuration

The `configure` hook seeds default values on install, so every setting is
visible right away — there is nothing to set before the snap can be used.

Inspect the current configuration:

```bash
sudo snap get kdump
```

Override any value with `snap set`. The configure hook re-runs on each change
and restarts the daemon so the new value takes effect:

```bash
# Override auto-detected kernel snap
sudo snap set kdump kernel-snap=my-custom-kernel

# Set makedumpfile dump level (0-31, higher = smaller dump)
sudo snap set kdump dump-level=31

# Add extra kernel parameters for crash kernel
sudo snap set kdump extra-cmdline="debug"

# Set the target partition for crash dumps (default: LABEL=ubuntu-seed)
# Accepts: LABEL=<name>  UUID=<uuid>  /dev/<device>
sudo snap set kdump dump-partition=LABEL=ubuntu-seed
sudo snap set kdump dump-partition=UUID=xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
sudo snap set kdump dump-partition=/dev/sdb1

# Set the path within the partition (default: /kdump)
sudo snap set kdump dump-path=/kdump

# Save a vmcore even if disk encryption is active (default: false). It contains
# the key of the encrypted disk, see "Encrypted Devices" below.
sudo snap set kdump vmcore-if-encrypted=true

# Retention policy (applied at every boot, snap refresh and "snap set"). It also
# deletes the oldest dumps if there is no room for another one (a quarter more
# than the largest), but never the newest complete vmcore.
sudo snap set kdump retention.max-count=5        # keep at most 5 dumps
sudo snap set kdump retention.max-age-days=30    # delete dumps older than 30 days, even the newest
sudo snap set kdump retention.max-size-mb=1024   # cap total dump storage at 1 GB, but keep the newest vmcore
```

### View Logs
```bash
# Loader logs
sudo cat /var/snap/kdump/common/logs/kdump.log

# Check daemon status
sudo snap logs kdump.daemon
```

## Crash Dump Location

After a crash, dumps are saved to the configured partition and path (default: `ubuntu-seed:/kdump`):

```
<dump-partition>:<dump-path>/<crash-id>/
├── vmcore.dump      # Compressed kernel memory dump (by default not on encrypted devices)
├── dmesg.log        # Kernel log extracted from vmcore
├── crash.info       # Crash metadata (ID, time, kernel version)
└── makedumpfile.log # makedumpfile output (for debugging)
```

The `<crash-id>` is derived from the boot_id at crash time.

### Encrypted Devices

The kernel's memory holds the key of every encrypted disk that is open, and no `dump-level` leaves it out. The dump partition is not encrypted, so with a `vmcore.dump` on it, anyone who gets the device or a copy of that file could decrypt the disk. So if such a disk is open when kdump loads the crash kernel, a crash saves only the kernel log and no `vmcore.dump`. If you open one later, run `sudo kdump.reload`.

kdump finds disks that are encrypted with dm-crypt, such as LUKS, which Ubuntu Core uses. It does not find file systems with their own encryption, such as fscrypt, eCryptfs or ZFS.

If you need the vmcore, for example on a test device, use `sudo snap set kdump vmcore-if-encrypted=true`, and keep the file as secret as the key itself. The same goes for each `vmcore.dump` that an older version of this snap saved on an encrypted device.

## Analyzing Crash Dumps

### Using the crash utility

```bash
# Install crash utility
sudo apt install crash

# Analyze the dump (requires matching vmlinux with debug symbols)
crash /path/to/vmlinux /path/to/vmcore.dump
```

Dumps of 7.0 kernels (Ubuntu Core 26 and pc-kernel's 24-hwe track) need the `crash` of Ubuntu 26.04, or version 9.0.2 or later. Ubuntu 24.04's 8.0.4 stops with `invalid structure member offset: kmem_cache_s_num`.

Dumps of armhf devices need the armhf `crash` of Ubuntu 24.04 or later, for example on a board with classic Ubuntu. The one for PCs cannot open them, even if you build it for ARM.

### Using dmesg

The extracted `dmesg.log` often contains enough information to diagnose the crash:

```bash
# View the kernel log from the crash
cat /path/to/dmesg.log | less
```

## Supported Platforms

The snap is built for amd64, arm64 and armhf (32-bit ARM).

| Platform | Kernel Format | Status |
|----------|---------------|--------|
| amd64 (pc-kernel) | kernel.efi (UKI) | ✅ Tested without Secure Boot, ❌ blocked by Secure Boot |
| arm64 (generic pc-kernel) | kernel.efi (UKI) | ✅ Tested without Secure Boot, ❌ blocked by Secure Boot |
| arm64 (FIT image) | kernel.img | ✅ Tested |
| arm64 (raw Image, such as the Raspberry Pi) | Image or kernel.img | Untested |
| armhf (such as i.MX6 boards) | kernel.img (zImage or FIT image) | ✅ Tested on an i.MX6ULL EVK with classic Ubuntu 24.04 (zImage), otherwise in QEMU only |
| amd64 (other kernel snaps) | vmlinuz/bzImage | Untested |

The pc-kernel rows were tested with `tests/qemu-crash.sh`: a full crash capture in QEMU, with cdimage's dangerous-stable images of Ubuntu Core 24 (pc-kernel revision 1803 on amd64, 1804 on arm64) and Ubuntu Core 26 (revision 4051 on amd64, 4054 on arm64).

Secure Boot blocks kdump on both pc-kernel platforms today. Under Secure Boot the kernel only loads signed crash kernels, and the kernel inside pc-kernel's `kernel.efi` is unsigned. `kdump.log` then shows `Failed to load crash kernel: kexec_file_load failed: ...`. Ubuntu Core only encrypts the disk with the TPM when Secure Boot is on, so this also rules out every device that uses that encryption.

Fixing it needs a signed kernel in pc-kernel. On arm64, the signature has to be on the unpacked `Image`: the 7.0 kernels are packed with zstd (EFI zboot), and the kernel does not accept a packed crash kernel, signed or not. arm64 kernels also need `CONFIG_KEXEC_IMAGE_VERIFY_SIG`, which current pc-kernels have, but older ones such as revision 1804 do not.

An armhf kernel needs `CONFIG_KEXEC`, `CONFIG_CRASH_DUMP` and `CONFIG_PROC_VMCORE`. The Raspberry Pi kernels of Ubuntu Core 22 on armhf and Ubuntu Core 24 on arm64 have no kexec, so kdump cannot work with them.

For i.MX6 boards, also:

- Enable the watchdog driver (`CONFIG_IMX2_WDT`): without OP-TEE, these boards can only reboot through it. Also turn the watchdog on with `sudo snap set system watchdog.runtime-timeout=60s`, so that the board reboots even if the crash kernel panics or hangs while it starts.
- Turn off NXP's `busfreq` driver by adding `initcall_blacklist=busfreq_init` to the kernel command line and to kdump's `extra-cmdline`. It slows down the CPU and the memory when the system is idle, and the crash kernel hangs if it starts in that state. In some kernels, the driver itself also crashes then and blocks the disk.
- On the i.MX6 Quad and Dual, add [this patch](https://lore.kernel.org/all/20241107112750.3590720-1-xiaolei.wang@windriver.com/) to the kernel. Without it, the crash kernel can switch off its own CPU clock and hang if the CPU ran at 396 MHz, its idle speed, when the system crashed.

## Architecture

```
kdump/
├── scripts/
│   ├── load-crash-kernel.sh   # Main loader daemon
│   ├── kdump-status           # Status command
│   └── lib/
│       ├── logging.sh         # Logging utilities
│       └── kernel-detect.sh   # Kernel snap detection
├── initrd/
│   └── init                   # Crash capture init script
└── snap/
    ├── snapcraft.yaml         # Snap build definition
    └── hooks/                 # Snap lifecycle hooks
```

## Troubleshooting

### "No crashkernel memory reserved"

The kernel command line doesn't include `crashkernel=`. Add it to your gadget snap configuration and reboot.

```bash
# Verify current command line
cat /proc/cmdline | grep crashkernel
```

### No dump after crash

If the system crashed but no dump was saved:
1. Check if ubuntu-seed was mountable (filesystem corruption?)
2. Check if there's enough space on ubuntu-seed
3. The crash may have been too severe for the crash kernel to boot
4. A dump that takes longer than half an hour is cut off, for example with `dump-level` 0, a lot of memory and a slow disk

### Testing

```bash
# Install locally
sudo snap install kdump_*.snap --devmode

# Check status
sudo kdump.status

# Trigger a test crash (WARNING: will crash the system!)
echo c | sudo tee /proc/sysrq-trigger
```

## Roadmap

- [ ] USB dump target support
- [ ] Network dump targets (NFS/SSH)
- [ ] Strict snap confinement
- [ ] Crash dump analysis tools (separate snap)
- [ ] Automatic crash report generation
