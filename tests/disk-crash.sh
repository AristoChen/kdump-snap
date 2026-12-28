#!/bin/sh
# Crash test of the kdump snap on different kinds of disks, in QEMU.
# For each disk setup at the end of this script, a small VM boots the kernel
# of a pc-kernel snap with the core24 snap as its root, runs the kdump snap's
# configure hook and loader, and panics. The crash kernel must then save a
# complete dump with the right date on the right disk, and leave free memory
# out of it. If an encrypted disk is open, it must save only the kernel log.
# All setups run at the same time, in about a minute. On arm64, QEMU emulates
# the CPU, so only two of them run there, in a few minutes.
#
# This covers what depends on the disk: the modules and the partition name
# that the loader gives the crash kernel. There is no snapd, udev, gadget or
# Secure Boot here; qemu-crash.sh has them all, but only one disk.
#
# usage: tests/disk-crash.sh KDUMP_SNAP PC_KERNEL_SNAP CORE24_SNAP
#
#   KDUMP_SNAP      the kdump snap to test.
#   PC_KERNEL_SNAP  the kernel to crash, for example from
#                   snap download --channel=24/stable pc-kernel
#   CORE24_SNAP     the base of the kdump snap, from snap download core24
#
# The snaps must be for the architecture of this machine, amd64 or arm64.
#
# Needs qemu-system-x86 (amd64) or qemu-system-arm and qemu-efi-aarch64
# (arm64), squashfs-tools, binutils, fdisk, dosfstools, mtools and
# makedumpfile, and runs as a normal user. Without access to /dev/kvm it
# works too, but takes several times longer. Exits 0 only if every setup
# saved its dump.
set -eu

[ $# -eq 3 ] && [ -f "$1" ] && [ -f "$2" ] && [ -f "$3" ] || {
    echo "usage: $0 KDUMP_SNAP PC_KERNEL_SNAP CORE24_SNAP (details at the top of this script)" >&2
    exit 2
}
KDUMP=$(realpath "$1") KERNEL=$(realpath "$2") CORE24=$(realpath "$3")
case $(uname -m) in
    x86_64)
        # Without no_timer_check, a kernel that is emulated on a slow machine can
        # panic at boot: "IO-APIC + timer doesn't work!"
        qemu="qemu-system-x86_64 -accel kvm -accel tcg -machine q35 -cpu max"
        args="console=ttyS0,115200 no_timer_check" ;;
    aarch64)
        # Ubuntu 24.04's QEMU cannot unpack 7.0 kernels, but under UEFI they do it
        # themselves.
        qemu="qemu-system-aarch64 -accel tcg,thread=multi -machine virt -cpu max,pauth-impdef=on
            -bios /usr/share/qemu-efi-aarch64/QEMU_EFI.fd"
        args=console=ttyAMA0,115200 only=" nvme encrypted " ;;
esac

WORK=$(mktemp -d -t kdump-disks.XXXXXX) pids=
trap 'rm -rf "$WORK/tmp"; echo "VM logs kept in $WORK"' EXIT
trap '{ kill $pids $(cat "$WORK"/tmp/*.pid); } 2>/dev/null; exit 1' INT TERM
mkdir "$WORK/tmp"
cd "$WORK/tmp"

unsquashfs -q -n -d kernel "$KERNEL" kernel.efi >/dev/null
objcopy -O binary -j .linux kernel/kernel.efi vmlinuz

# The disk for the dump: ubuntu-seed is its only partition, 1 MiB in
truncate -s 1G seed.img
echo 2048 | sfdisk -q seed.img
mkfs.vfat -n ubuntu-seed --offset=2048 seed.img >/dev/null

# PID 1 of the VMs, which read it from /dev/vdb. Its snapctl stands in for
# snapd's, and the variables come from the kernel command line.
cat >init <<'EOF'
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t tmpfs tmpfs /snap
mount -t tmpfs tmpfs /var/snap
mkdir -p /snap/bin /snap/kdump /snap/pc-kernel/current
mount -r /dev/vdc /snap/kdump
mount -r /dev/vdd /snap/pc-kernel/current
mount --bind /snap/pc-kernel/current/modules /lib/modules
cat >/snap/bin/snapctl <<'EOS'
#!/bin/sh
case "$1 $2" in
    "get dump-partition") echo "$DUMP_PARTITION" ;;
    "get extra-cmdline") echo "$ARGS" ;;
    "get vmcore-if-encrypted") echo "$VMCORE_IF_ENCRYPTED" ;;
esac
EOS
chmod +x /snap/bin/snapctl
export SNAP=/snap/kdump SNAP_NAME=kdump SNAP_COMMON=/var/snap/kdump/common SNAP_DATA=/var/snap/kdump/current
export PATH="$SNAP/usr/sbin:$SNAP/usr/bin:$SNAP/sbin:$SNAP/bin:/usr/sbin:/usr/bin:/snap/bin"
modprobe -a ahci nvme sdhci-pci mmc_block xhci-pci usb-storage
# Free memory that is not empty, and must not be in the dump
head -c 200M /dev/urandom >/var/snap/junk; rm /var/snap/junk
until findfs LABEL=ubuntu-seed 2>/dev/null; do sleep 1; done
# Not encrypted, although cryptsetup gives such devices the prefix CRYPT- too
dmsetup create --readonly plain --uuid CRYPT-VERITY-plain --table "0 1 linear /dev/vdb 0"
# Open any disk as an encrypted one, so that its key is in the kernel's memory.
# Without cryptsetup, its UUID does not show that it is one.
[ -z "${ENCRYPTED:-}" ] || dmsetup create --readonly secret --table \
    "0 1 crypt aes-xts-plain64 $(od -An -v -tx1 -N64 /dev/urandom | tr -d ' \n') 0 /dev/vdb 0"
$SNAP/meta/hooks/configure && $SNAP/bin/load-crash-kernel.sh
# The dump must get this date, not the one of the crash kernel's clock
date -s 2026-06-01
# Overwrite the partition's UUID, as formatting it would
[ -z "${NEW_UUID:-}" ] || printf 1234 | dd of="$DUMP_PARTITION" bs=1 seek=67 conv=notrunc 2>/dev/null
# PID 1 exits, so the kernel panics: on the same CPU in every run, and after a
# second, so that everything above is on the console.
exec taskset -c 1 sleep 1
EOF

# Crash a VM with the dump-partition setting $2 and the QEMU options $3...
crash() {
    local name="$1" partition="$2" log="$WORK/$1.log" start
    shift 2
    start=$(date +%s)
    cp seed.img "$name.img"
    mkdir "$name"
    if (
        set -x
        timeout --foreground 1200 $qemu -smp 2 -m 1024 \
            -kernel vmlinuz -append "root=/dev/vda init=/bin/sh $args quiet panic=-1 \
                crashkernel=256M ARGS=\"$args\" DUMP_PARTITION=$partition -- /dev/vdb" \
            -drive if=virtio,format=raw,readonly=on,file="$CORE24" \
            -drive if=virtio,format=raw,readonly=on,file=init \
            -drive if=virtio,format=raw,readonly=on,file="$KDUMP" \
            -drive if=virtio,format=raw,readonly=on,file="$KERNEL" \
            -drive if=none,id=seed,format=raw,file="$name.img" "$@" -pidfile "$name.pid" \
            -no-reboot -nic none -display none -monitor none -serial stdio </dev/null &&
            mcopy -m -i "$name.img@@1M" "::/kdump/*/*" "$name" &&
            [ "$(date -r "$name/crash.info" +%F)" = 2026-06-01 ] &&
            grep -q "Kernel panic - not syncing" "$name/dmesg.log" &&
            if [ "$name" = encrypted ]; then
                # It would contain the key of the encrypted disk
                [ ! -e "$name/vmcore.dump" ] && grep -q vmcore-if-encrypted "$name/makedumpfile.log"
            else
                # With the 200 MB of free memory, it would be larger
                [ "$(stat -c %s "$name/vmcore.dump")" -lt 150000000 ] &&
                    # This reads all of the dump, so it fails if some of it is missing.
                    makedumpfile --dry-run "$name/vmcore.dump" unused
            fi
    ) >"$log" 2>&1; then
        echo "PASS $name ($(($(date +%s) - start)) s)"
    else
        # The log, without the kernels' own messages except for panics
        printf 'FAIL %s (%s s)\n%s\n' "$name" "$(($(date +%s) - start))" \
            "$(sed -E '/Kernel panic/!{/^\[ *[0-9]+\.[0-9]+\]/d}; s/^/    /' "$log")"
        return 1
    fi
}
start() { case "${only:- $1 }" in *" $1 "*) crash "$@" & pids="$pids $!" ;; esac; }

start nvme LABEL=ubuntu-seed -device nvme,serial=1,drive=seed
start nvme-2-controllers LABEL=ubuntu-seed -device nvme-subsys,id=nvm \
    -device nvme,serial=1,subsys=nvm -device nvme,serial=1,subsys=nvm -device nvme-ns,drive=seed
start sata LABEL=ubuntu-seed -device ide-hd,drive=seed
start sd-card LABEL=ubuntu-seed -device sdhci-pci -device sd-card,drive=seed
# The empty SATA disk is sda, because init loads ahci first. The crash kernel
# has no driver for it, so the USB disk is sda there.
start usb-as-sdb1 /dev/sdb1 -blockdev null-co,node-name=sata,size=1048576,read-zeroes=on \
    -device ide-hd,drive=sata -device qemu-xhci -device usb-storage,drive=seed

# init cannot find the UUID that the loader saw, and has to use the name.
start nvme-new-uuid "/dev/nvme0n1p1 NEW_UUID=1" -device nvme,serial=1,drive=seed

start encrypted "LABEL=ubuntu-seed ENCRYPTED=1" -device nvme,serial=1,drive=seed
start encrypted-with-vmcore "LABEL=ubuntu-seed ENCRYPTED=1 VMCORE_IF_ENCRYPTED=true" \
    -device nvme,serial=1,drive=seed

status=0
for pid in $pids; do wait "$pid" || status=1; done
exit "$status"
