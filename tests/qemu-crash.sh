#!/bin/sh
# End-to-end crash test of the kdump snap on Ubuntu Core 24 (amd64 or arm64)
# in QEMU, with Secure Boot, a software TPM (so the install uses full disk
# encryption) and an NVMe disk. It installs the snap, reserves crash memory,
# panics the VM and checks that a vmcore lands on ubuntu-seed or, if the disk
# is encrypted, only the kernel log.
#
# usage: tests/qemu-crash.sh IMAGE SNAP USER
#
#   IMAGE  a UC24 image built from a dangerous-grade model, such as
#          ubuntu-core-24-amd64.img or ubuntu-core-24-arm64.img from
#          https://cdimage.ubuntu.com/ubuntu-core/24/dangerous-stable/.
#          The stock pc gadget has no kernel-cmdline allow list, so
#          crashkernel= can only be added with
#          system.kernel.dangerous-cmdline-append. The image is never
#          modified: each run boots a fresh overlay of it.
#   SNAP   the kdump snap to test.
#   USER   a sudo user that can log in over SSH on first boot, without
#          console-conf. On a dangerous-grade image, snapd installs the
#          .cfg files in ubuntu-seed's data/etc/cloud/cloud.cfg.d/ for
#          cloud-init. So save this as user.cfg:
#
#            #cloud-config
#            datasource_list: [NoCloud, None]
#            users:
#              - name: USER
#                sudo: "ALL=(ALL) NOPASSWD:ALL"
#                ssh_authorized_keys:
#                  - <your SSH public key>
#
#          and add it to the image, whose ubuntu-seed starts 2 MiB in
#          (1 MiB on arm64, so use @@1M there):
#
#            mmd -i IMAGE@@2M ::/data ::/data/etc ::/data/etc/cloud \
#                ::/data/etc/cloud/cloud.cfg.d
#            mcopy -i IMAGE@@2M user.cfg ::/data/etc/cloud/cloud.cfg.d/
#
#          ssh uses your default keys.
#
#   DISK=virtio    boot from virtio instead of NVMe. Ubuntu kernels build
#                  virtio's disk driver in, but NVMe's as a module that the
#                  loader must add to the crash initrd, as on real hardware.
#   SSH_PORT=8022  host port (on 127.0.0.1) forwarded to the VM's SSH.
#   ARCH=arm64     test an arm64 image. QEMU emulates its CPU, even on an
#                  arm64 host, so the run takes several times longer.
#   FIRMWARE=DIR   where the UEFI firmware is, if not /usr/share/OVMF (amd64)
#                  or /usr/share/AAVMF (arm64).
#   SECURE_BOOT=0  boot without Secure Boot, which also means no disk
#                  encryption. Secure Boot locks the kernel down, and then
#                  it refuses pc-kernel's unsigned crash kernel, so this is
#                  how to test the rest of the crash path.
#
# Needs qemu-utils, swtpm, and qemu-system-x86 and ovmf (amd64) or
# qemu-system-arm and qemu-efi-aarch64 (arm64); runs as a normal user, in
# the kvm group for amd64. Exits 0 only if the right file was written.
set -eu

[ $# -eq 3 ] && [ -f "$1" ] && [ -f "$2" ] || {
    echo "usage: $0 IMAGE SNAP USER (details at the top of this script)" >&2
    exit 2
}
IMAGE=$(realpath "$1") SNAP=$2 VM_USER=$3
DISK=${DISK:-nvme} SSH_PORT=${SSH_PORT:-8022}
ARCH=${ARCH:-amd64} SECURE_BOOT=${SECURE_BOOT:-1}
SSH_OPTS="-o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=3 -o ServerAliveCountMax=3
          -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"

log() { echo "== $*"; }
die() { echo "FAIL: $*" >&2; exit 1; }
vm() { ssh -p "$SSH_PORT" $SSH_OPTS "$VM_USER@127.0.0.1" "$@"; }

case $ARCH in
    amd64)
        qemu=qemu-system-x86_64 FIRMWARE=${FIRMWARE:-/usr/share/OVMF}
        machine="-enable-kvm -machine q35 -cpu host -smp 2 -global ICH9-LPC.disable_s3=1"
        code=OVMF_CODE_4M.fd vars=OVMF_VARS_4M.fd
        [ "$SECURE_BOOT" = 0 ] || code=OVMF_CODE_4M.secboot.fd vars=OVMF_VARS_4M.ms.fd
        tpm=tpm-tis console=ttyS0 slow=1 ;;
    arm64)
        # Emulated, so every wait below is four times as long.
        qemu=qemu-system-aarch64 FIRMWARE=${FIRMWARE:-/usr/share/AAVMF}
        machine="-machine virt -cpu max,pauth-impdef=on -accel tcg,thread=multi -smp 4"
        code=AAVMF_CODE.no-secboot.fd vars=AAVMF_VARS.fd
        [ "$SECURE_BOOT" = 0 ] || code=AAVMF_CODE.secboot.fd vars=AAVMF_VARS.ms.fd
        tpm=tpm-tis-device console=ttyAMA0 slow=4 ;;
    *) die "ARCH must be amd64 or arm64" ;;
esac
for cmd in "$qemu" qemu-img swtpm ssh scp; do
    command -v "$cmd" >/dev/null || die "$cmd not found"
done
[ -f "$FIRMWARE/$code" ] || die "no $code in $FIRMWARE (see the top of this script)"
case $DISK in
    nvme) disk_dev=nvme,serial=kdump ;;
    virtio) disk_dev=virtio-blk-pci ;;
    *) die "DISK must be nvme or virtio" ;;
esac

WORK=$(mktemp -d -t kdump-qemu.XXXXXX)
cleanup() {
    if [ -f "$WORK/qemu.pid" ]; then kill "$(cat "$WORK/qemu.pid")" 2>/dev/null || true; fi
    if [ -n "${TPM_PID:-}" ]; then kill "$TPM_PID" 2>/dev/null || true; fi
    echo "VM disk and logs kept in $WORK"
}
trap cleanup EXIT
trap 'exit 1' INT TERM
log "work dir: $WORK"

# A fresh TPM, firmware variable store and disk overlay make every run a
# first boot, including the encrypted install.
mkdir "$WORK/tpm"
swtpm socket --tpm2 --tpmstate dir="$WORK/tpm" --ctrl type=unixio,path="$WORK/swtpm.sock" \
    >"$WORK/swtpm.log" 2>&1 &
TPM_PID=$!
i=0
until [ -S "$WORK/swtpm.sock" ]; do
    i=$((i + 1))
    [ "$i" -le 10 ] || die "swtpm did not start, see $WORK/swtpm.log"
    sleep 1
done
cp "$FIRMWARE/$vars" "$WORK/vars.fd"
qemu-img create -q -f qcow2 -F raw -b "$IMAGE" "$WORK/disk.qcow2" 8G

log "booting $IMAGE ($ARCH) from $DISK, SECURE_BOOT=$SECURE_BOOT"
"$qemu" $machine -m 2048 \
    -drive if=pflash,format=raw,unit=0,readonly=on,file="$FIRMWARE/$code" \
    -drive if=pflash,format=raw,unit=1,file="$WORK/vars.fd" \
    -chardev socket,id=chrtpm,path="$WORK/swtpm.sock" \
    -tpmdev emulator,id=tpm0,chardev=chrtpm -device "$tpm",tpmdev=tpm0 \
    -drive if=none,id=disk0,format=qcow2,file="$WORK/disk.qcow2" \
    -device "$disk_dev",drive=disk0,bootindex=1 \
    -netdev user,id=net0,hostfwd=tcp:127.0.0.1:"$SSH_PORT"-:22 \
    -device virtio-net-pci,netdev=net0 \
    -display none -serial file:"$WORK/serial.log" \
    -daemonize -pidfile "$WORK/qemu.pid"

# Wait until SSH answers from a boot other than $BOOT, then record it.
BOOT=none
wait_boot() {
    local end id
    end=$(($(date +%s) + 900 * slow))
    until id=$(vm cat /proc/sys/kernel/random/boot_id 2>/dev/null) &&
        [ -n "$id" ] && [ "$id" != "$BOOT" ]; do
        [ "$(date +%s)" -lt "$end" ] || die "no SSH within $((15 * slow)) minutes, see $WORK/serial.log"
        sleep 5
    done
    BOOT=$id
}

log "waiting for the first boot (the install takes a few minutes)"
wait_boot

log "reserving crash memory and installing $SNAP"
vm sudo snap wait system seed.loaded
# The image's snaps can be months old, and refreshing the kernel, base or
# snapd would reboot the VM in the middle of the test.
vm sudo snap refresh --hold
vm sudo snap set system system.kernel.dangerous-cmdline-append=crashkernel=256M ||
    die "cannot append crashkernel=, is the model grade dangerous?"
scp -P "$SSH_PORT" $SSH_OPTS "$SNAP" "$VM_USER@127.0.0.1:kdump.snap"
vm sudo snap install --devmode kdump.snap
# Send the crash kernel's console to serial.log.
vm sudo snap set kdump extra-cmdline=console="$console",115200
vm sudo reboot || true
wait_boot

log "checking that the crash kernel is loaded"
vm cat /proc/cmdline | grep -q crashkernel= || die "crashkernel= is not on the kernel command line"
i=0
until [ "$(vm cat /sys/kernel/kexec_crash_loaded)" = 1 ]; do
    i=$((i + 1))
    if [ "$i" -gt $((12 * slow)) ]; then
        vm sudo tail -n 20 /var/snap/kdump/common/logs/kdump.log || true
        vm sudo dmesg | grep -iE 'lockdown|kexec_file' || true
        die "crash kernel not loaded $slow minute(s) after boot"
    fi
    sleep 5
done

log "panicking the VM"
vm "sudo sh -c 'echo c > /proc/sysrq-trigger'" || true
wait_boot

log "crash kernel output:"
grep -a 'kdump:' "$WORK/serial.log" || true
dir=/run/mnt/ubuntu-seed/kdump
id=$(vm sudo cat "$dir/last_crash_id") || die "nothing written to $dir"
vm sudo ls -l "$dir/$id"
file=vmcore.dump
if [ "$SECURE_BOOT" != 0 ]; then
    # The disk is encrypted, and a vmcore would contain its key.
    file=dmesg.log
    vm sudo test ! -e "$dir/$id/vmcore.dump" || die "vmcore in $dir/$id, although the disk is encrypted"
    vm sudo grep -q vmcore-if-encrypted "$dir/$id/makedumpfile.log" || die "no reason in makedumpfile.log"
fi
vm sudo test -s "$dir/$id/$file" || {
    vm sudo cat "$dir/$id/makedumpfile.log" "$dir/$id/error" 2>/dev/null || true
    die "no $file in $dir/$id"
}
echo "PASS: $file written to $dir/$id"
