# kdump

A kernel crash dump (kdump) snap for Ubuntu Core. Captures kernel memory dumps when the system crashes, enabling post-mortem debugging and analysis.

## Features

- **Auto-detection**: Automatically detects the kernel snap (no hardcoded kernel names)
- **Refresh handling**: Loads the crash kernel at every boot, so it follows kernel snap updates
- **Multi-platform**: Built for amd64 and arm64. Loads pc-kernel's `kernel.efi`, FIT images and raw `Image` or bzImage kernels (see [Supported Platforms](#supported-platforms))
- **FDE compatible**: Writes crash dumps to ubuntu-seed (unencrypted) partition, so the crash kernel needs no encryption keys. Not yet usable with TPM-backed encryption, which needs Secure Boot (see [Supported Platforms](#supported-platforms))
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

### From Snap Store (when available)
```bash
sudo snap install kdump --devmode
```

### Build from Source
```bash
git clone https://github.com/canonical/kdump-tools.git
cd kdump-tools
snapcraft
sudo snap install kdump_*.snap --devmode
```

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
├── vmcore.dump      # Compressed kernel memory dump
├── dmesg.log        # Kernel log extracted from vmcore
├── crash.info       # Crash metadata (ID, time, kernel version)
└── makedumpfile.log # makedumpfile output (for debugging)
```

The `<crash-id>` is derived from the boot_id at crash time.

## Analyzing Crash Dumps

### Using the crash utility

```bash
# Install crash utility
sudo apt install crash

# Analyze the dump (requires matching vmlinux with debug symbols)
crash /path/to/vmlinux /path/to/vmcore.dump
```

Dumps of 7.0 kernels (Ubuntu Core 26 and pc-kernel's 24-hwe track) need the `crash` of Ubuntu 26.04, or version 9.0.2 or later. Ubuntu 24.04's 8.0.4 stops with `invalid structure member offset: kmem_cache_s_num`.

### Using dmesg

The extracted `dmesg.log` often contains enough information to diagnose the crash:

```bash
# View the kernel log from the crash
cat /path/to/dmesg.log | less
```

## Supported Platforms

The snap is built for amd64 and arm64.

| Platform | Kernel Format | Status |
|----------|---------------|--------|
| amd64 (pc-kernel) | kernel.efi (UKI) | ✅ Tested without Secure Boot, ❌ blocked by Secure Boot |
| arm64 (generic pc-kernel) | kernel.efi (UKI) | ✅ Tested without Secure Boot, ❌ blocked by Secure Boot |
| arm64 (FIT image) | kernel.img | ✅ Tested |
| arm64 (raw Image, such as the Raspberry Pi) | Image or kernel.img | Untested |
| amd64 (other kernel snaps) | vmlinuz/bzImage | Untested |

The pc-kernel rows were tested with `tests/qemu-crash.sh`: a full crash capture on Ubuntu Core 24 in QEMU, with cdimage's dangerous-stable images (pc-kernel revision 1803 on amd64, 1804 on arm64).

Secure Boot blocks kdump on both pc-kernel platforms today. Under Secure Boot the kernel only loads signed crash kernels, and the kernel inside pc-kernel's `kernel.efi` is unsigned. On arm64 the kernel is also built without `CONFIG_KEXEC_IMAGE_VERIFY_SIG`, so it refuses signed ones too. `kdump.log` then shows `Failed to load crash kernel: kexec_file_load failed: ...`. Ubuntu Core only encrypts the disk with the TPM when Secure Boot is on, so this also rules out every device that uses that encryption. Fixing it needs a signed kernel in pc-kernel and, on arm64, that kernel option.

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
