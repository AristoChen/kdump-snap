#!/bin/sh
# kdump: Load crash kernel for kernel panic capture
# This script auto-detects the kernel snap and loads the crash kernel via kexec
set -eu

# kexec requires root. Refuse early so user-invoked `kdump.reload` gives
# a clean error instead of failing partway through.
if [ "$(id -u)" != "0" ]; then
    echo "Error: $(basename "$0") must be run as root. Use: sudo kdump.reload" >&2
    exit 1
fi

# Determine script location and load libraries
if [ -n "${SNAP:-}" ]; then
    LIB_DIR="${SNAP}/scripts/lib"
    KDUMP_INITRD="${SNAP}/kdump/kdump-initrd.img"
else
    SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
    LIB_DIR="${SCRIPT_DIR}/lib"
    KDUMP_INITRD="${SCRIPT_DIR}/../kdump/kdump-initrd.img"
fi

# Load libraries
. "${LIB_DIR}/logging.sh"
. "${LIB_DIR}/kernel-detect.sh"

# Configuration (can be overridden via environment or config file)
KDUMP_WORK_DIR="${SNAP_COMMON:-/tmp}/kdump"
KDUMP_CONFIG="${SNAP_COMMON:-/etc}/kdump.conf"
# Created by the configure and post-refresh hooks: settings or the initrd
# changed, so the loaded crash kernel is stale even if the kernel snap is not.
KDUMP_RELOAD_MARKER="${SNAP_COMMON:-/tmp}/reload-requested"

# Load config file if exists
load_config() {
    if [ -f "${KDUMP_CONFIG}" ]; then
        log_debug "Loading config from ${KDUMP_CONFIG}"
        . "${KDUMP_CONFIG}"
    fi
}

# Check prerequisites
check_prerequisites() {
    # Check crashkernel memory reservation
    local crash_size
    crash_size=$(cat /sys/kernel/kexec_crash_size 2>/dev/null || echo 0)

    if [ "$crash_size" = "0" ]; then
        die "No crashkernel memory reserved. Add 'crashkernel=256M' to kernel cmdline in gadget snap."
    fi

    log_info "Crashkernel memory reserved: ${crash_size} bytes"

    # Check kexec is available
    if ! command -v kexec >/dev/null 2>&1; then
        die "kexec command not found"
    fi

    # Check initrd exists
    if [ ! -f "${KDUMP_INITRD}" ]; then
        die "kdump initrd not found: ${KDUMP_INITRD}"
    fi
}

# Print the little-endian unsigned integer of $3 bytes at offset $2 of file $1
read_le() {
    od -An -tu"$3" --endian=little -j "$2" -N "$3" "$1" | tr -d ' '
}

# Copy the kernel out of a unified kernel image (UKI) such as pc-kernel's
# kernel.efi. kexec-tools only reads UKIs from 2.0.31 (core24 ships 2.0.28),
# but the kernel sits unchanged in the UKI's PE section ".linux". On arm64, it
# can be packed with zstd (EFI zboot), like Ubuntu's 7.0 kernel, which
# kexec-tools also only unpacks from 2.0.31.
extract_uki_kernel() {
    local uki="$1"
    local out="$2"
    local pe sections section i name size offset

    log_info "Extracting kernel from UKI: ${uki}"

    # The PE header offset is at 0x3c; the section table follows the
    # optional header, whose size is in the COFF header.
    pe=$(read_le "$uki" 60 4)
    sections=$(read_le "$uki" $((pe + 6)) 2)
    section=$((pe + 24 + $(read_le "$uki" $((pe + 20)) 2)))

    i=0
    while [ "$i" -lt "$sections" ]; do
        name=$(dd if="$uki" bs=1 skip="$section" count=8 2>/dev/null | tr -d '\0')
        if [ "$name" = ".linux" ]; then
            # VirtualSize is the exact length; SizeOfRawData can be padded,
            # and trailing bytes would break the kernel's signature check.
            size=$(read_le "$uki" $((section + 8)) 4)
            offset=$(read_le "$uki" $((section + 20)) 4)
            # EFI zboot header: "MZ", "zimg", offset, size, 8 empty bytes, format
            case "$(dd if="$uki" bs=1 skip="$offset" count=28 2>/dev/null | tr -dc a-z)" in
                zimg*zstd)
                    size=$(read_le "$uki" $((offset + 12)) 4)
                    offset=$((offset + $(read_le "$uki" $((offset + 8)) 4)))
                    dd if="$uki" bs=1M iflag=skip_bytes,count_bytes \
                        skip="$offset" count="$size" 2>/dev/null | zstd -dqc > "$out" ||
                        die "Failed to unpack kernel from UKI"
                    return 0
                    ;;
            esac
            dd if="$uki" of="$out" bs=1M iflag=skip_bytes,count_bytes \
                skip="$offset" count="$size" 2>/dev/null ||
                die "Failed to extract kernel from UKI"
            return 0
        fi
        section=$((section + 40))
        i=$((i + 1))
    done

    die "No .linux section in UKI: ${uki}"
}

# Extract the kernel from a FIT image. The device trees in it are for several
# boards, but kexec uses the one of the running system.
extract_fit_image() {
    local fit_path="$1"
    local work_dir="$2"

    log_info "Extracting kernel from FIT image: ${fit_path}"

    if ! command -v dumpimage >/dev/null 2>&1; then
        die "dumpimage command not found (install u-boot-tools)"
    fi

    # Extract kernel (usually index 0)
    if ! dumpimage -T flat_dt -p 0 "${fit_path}" -o "${work_dir}/Image" 2>/dev/null; then
        die "Failed to extract kernel from FIT image"
    fi
}

# Ubuntu kernels build most storage drivers (NVMe, AHCI, USB, eMMC) as
# modules, and the crash kernel has nowhere to load them from. Write to $3 the
# kdump initrd with a second archive appended: the modules from kernel snap $1
# that the disk with dump partition $2 needs, and their dependencies. init
# loads them in the order of modules/order.
add_storage_modules() {
    local kernel_snap="$1"
    local partition="$2"
    local out="$3"
    local root="${KDUMP_WORK_DIR}/initrd-modules"
    local dev p f m depfile names="" seen="" loaded=""

    case "$partition" in
        /dev/*) dev="$partition" ;;
        *) dev=$(findfs "$partition" 2>/dev/null) || dev="" ;;
    esac
    # Many 32-bit ARM boards, such as those with an i.MX6, can only reboot through
    # their watchdog. It goes first: if it is already running, it resets the board
    # unless its driver loads in time.
    set --
    case "$(uname -m)" in armv*) set -- /sys/class/watchdog/*/device ;; esac
    if [ -b "$dev" ]; then
        # sysfs has no link to these modules, which eMMC and SD cards can need:
        # the block driver, the power sequencer (before Linux 7.0) and, on Intel
        # chips, the pin controller that detects the card.
        case "$dev" in /dev/mmcblk*) names=$(cd /sys/module && echo mmc_block pwrseq_* pinctrl_*) ;; esac
        # The file system can be a module too, and vfat also needs a code page.
        names="$names $(blkid -o value -s TYPE "$dev" || true) nls_cp437"
        set -- "$@" "/sys/class/block/${dev##*/}"
    else
        log_warn "Dump partition ${partition} not found, so the crash kernel gets no storage modules"
    fi
    # Go from each device to its parent, to its suppliers (such as the
    # regulator of an SD slot) and to the controllers of an NVMe disk, which
    # is a virtual device if it can have more than one.
    while [ $# -gt 0 ]; do
        p="$1"
        shift
        # A PCI supplier only matters for power saving, and the Thunderbolt
        # driver can cut the connection to the disks behind it.
        case "$p" in */supplier:pci:*) continue ;; esac
        p=$(readlink -e "$p") || continue
        case "$seen " in *" $p "*) continue ;; esac
        seen="$seen $p"
        set -- "$@" "${p%/*}" "$p"/nvme[0-9]*
        # Suppliers only matter to a device that has a driver.
        [ -e "$p/driver" ] || continue
        # Some suppliers, like many power management chips, leave the work
        # to a child device with its own driver. Skip symlinks: a regulator
        # has one to each device it powers.
        for m in "$p"/driver/module "$p"/supplier:*/supplier/*/driver/module; do
            [ ! -L "${m%/driver/module}" ] && m=$(readlink -e "$m") && names="$names ${m##*/}"
        done
        set -- "$@" "$p"/supplier:*/supplier
    done

    # Built-in drivers are not in modules.dep. A module's line there lists all
    # of its dependencies, which load in reverse order.
    set -- "/snap/${kernel_snap}/current/modules/"*/modules.dep
    depfile="$1"
    [ -f "$depfile" ] || depfile=/dev/null
    rm -rf "$root"
    mkdir -p "$root/modules"
    for f in $(awk -v names="$names" '
        function emit(x) { if (!(x in seen)) { seen[x] = 1; print x } }
        { m = $1; sub(/:$/, "", m); sub(/.*\//, "", m); sub(/\.ko.*/, "", m); gsub(/-/, "_", m); dep[m] = $0 }
        END {
            n = split(names, want, " ")
            for (i = 1; i <= n; i++) if (want[i] in dep) {
                k = split(dep[want[i]], f, " "); sub(/:$/, "", f[1])
                for (j = k; j > 1; j--) emit(f[j])
                emit(f[1])
            }
        }' "$depfile"); do
        # busybox insmod cannot read zstd-compressed modules
        m=$(basename "${f%.zst}")
        case "$f" in
            *.zst) zstd -dqc "${depfile%/*}/$f" ;;
            *) cat "${depfile%/*}/$f" ;;
        esac > "$root/modules/$m" || die "Failed to copy module ${f}"
        echo "$m" >> "$root/modules/order"
        loaded="$loaded $m"
    done
    log_info "Storage modules for ${partition}:${loaded:- none}"

    (cd "$root" && find modules | cpio -o -H newc --quiet) | gzip | cat "${KDUMP_INITRD}" - > "$out"
}

# Load crash kernel using kexec
load_crash_kernel() {
    local kernel_path="$1"
    local initrd_path="$2"
    local cmdline="$3"

    log_info "Loading crash kernel..."
    log_debug "  Kernel: ${kernel_path}"
    log_debug "  Initrd: ${initrd_path}"
    log_debug "  Cmdline: ${cmdline}"

    # Build the kexec invocation via positional parameters so that
    # --command-line is a single argument even when it contains spaces.
    # Concatenating into one variable and relying on word-splitting breaks
    # because tokens like "irqpoll" then look like a separate kernel image.
    set -- -p --initrd="${initrd_path}" --command-line="${cmdline}"
    # Some 32-bit ARM kernels start up to 3 MB into memory. kexec does not know,
    # so without this it puts the initrd where such a kernel unpacks itself.
    case "$(uname -m)" in armv*) set -- "$@" --image-size=0x4000000 ;; esac

    # Keep kexec's own error, which says why the kernel refused the load
    # (for example Secure Boot), in kdump.log and not only in the journal.
    local out
    if out=$(kexec "$@" "${kernel_path}" 2>&1); then
        log_info "Crash kernel loaded successfully"
        return 0
    else
        log_error "Failed to load crash kernel${out:+: $out}"
        return 1
    fi
}

# Unload current crash kernel
unload_crash_kernel() {
    log_info "Unloading current crash kernel..."
    if kexec -p -u 2>/dev/null; then
        log_info "Crash kernel unloaded"
        return 0
    else
        log_warn "Failed to unload crash kernel (may not be loaded)"
        return 1
    fi
}

# Check if crash kernel is already loaded
is_crash_kernel_loaded() {
    local loaded
    loaded=$(cat /sys/kernel/kexec_crash_loaded 2>/dev/null || echo 0)
    [ "$loaded" = "1" ]
}

# Main function
main() {
    local force_reload="${1:-false}"

    log_info "kdump starting..."

    # Rename the marker before reading the settings. If they change after that,
    # the configure hook creates it again, for the next run. The renamed one
    # stays until the crash kernel is loaded.
    [ ! -e "${KDUMP_RELOAD_MARKER}" ] || mv "${KDUMP_RELOAD_MARKER}" "${KDUMP_RELOAD_MARKER}.running"

    # Load configuration
    load_config

    # Check prerequisites
    check_prerequisites

    # Auto-detect kernel snap
    local kernel_snap
    kernel_snap=$(get_kernel_snap) || die "Failed to detect kernel snap"
    log_info "Using kernel snap: ${kernel_snap}"

    # Detect kernel type and path
    local kernel_info
    kernel_info=$(detect_kernel_type "$kernel_snap") || die "Failed to detect kernel type"

    local kernel_type="${kernel_info%%:*}"
    local kernel_path="${kernel_info#*:}"

    log_info "Kernel type: ${kernel_type}, path: ${kernel_path}"

    if [ -e "${KDUMP_RELOAD_MARKER}.running" ]; then
        log_info "Reload requested (settings changed or kdump snap refreshed)"
        force_reload="true"
    fi

    # Check if kernel snap has changed
    if [ "$force_reload" != "true" ]; then
        if ! check_kernel_changed "$kernel_snap"; then
            if is_crash_kernel_loaded; then
                log_info "Crash kernel already loaded and kernel snap unchanged, skipping"
                exit 0
            fi
        fi
    fi

    # If crash kernel is loaded and we need to reload, unload first
    if is_crash_kernel_loaded; then
        log_info "Crash kernel already loaded, unloading for reload..."
        unload_crash_kernel || true
    fi

    # Setup work directory
    mkdir -p "${KDUMP_WORK_DIR}"

    # Process based on kernel type
    local final_kernel="${kernel_path}"

    case "$kernel_type" in
        fit)
            extract_fit_image "$kernel_path" "${KDUMP_WORK_DIR}"
            final_kernel="${KDUMP_WORK_DIR}/Image"
            ;;
        uki)
            extract_uki_kernel "$kernel_path" "${KDUMP_WORK_DIR}/vmlinuz"
            final_kernel="${KDUMP_WORK_DIR}/vmlinuz"
            ;;
        image|bzimage)
            ;;
        *)
            die "Unknown kernel type: ${kernel_type}"
            ;;
    esac

    # Append dump parameters so the initrd knows where and how to write the dump.
    # These are passed via the crash kernel cmdline since the initrd is a sealed
    # environment with no access to snap config at crash time.
    local dump_partition="${KDUMP_DUMP_PARTITION:-LABEL=ubuntu-seed}"
    # Disks can have other /dev names in the crash kernel, so also pass the UUID
    # of a /dev partition, unless another partition has it too. Not for RAID or
    # device mapper: init could find it on one half of a mirror. lsblk asks udev
    # for the UUIDs: blkid would read every disk, and hang on a broken one.
    local uuid=""
    case "$dump_partition" in
        /dev/md*|/dev/dm-*) ;;
        /dev/*)
            uuid=$(blkid -o value -s UUID "$dump_partition") || uuid=""
            [ "$(lsblk -lno UUID | grep -cx "$uuid")" -le 1 ] || uuid=""
            ;;
    esac
    local dump_path="${KDUMP_DUMP_PATH:-/kdump}"
    local dump_level="${KDUMP_DUMP_LEVEL:-31}"
    # At every dump level, a vmcore contains the key of each open encrypted disk,
    # and the dump partition is not encrypted. So by default, init then saves only
    # the kernel log. dmsetup finds the disks that Linux encrypts, whatever tool
    # opened them. cryptsetup's UUIDs also show disks that encrypt themselves
    # (OPAL), but its VERITY and INTEGRITY devices are not encrypted.
    local vmcore=""
    if [ "${KDUMP_VMCORE_IF_ENCRYPTED:-false}" != "true" ] && {
        dmsetup ls --target crypt 2>/dev/null | grep -q '(' ||
            grep -qs '^CRYPT-[^VI]' /sys/class/block/dm-*/dm/uuid
    }; then
        vmcore=no
    fi
    # irqpoll also calls the interrupt handlers of devices whose clock is off,
    # which freezes an i.MX6ULL. The kernel's documentation has it only for x86.
    local irqpoll=""
    case "$(uname -m)" in x86_64) irqpoll=irqpoll ;; esac
    # The base options are not in kdump.conf: on a refresh this runs before the
    # configure hook, so it would load the options of the old snap.
    local cmdline_with_target="nr_cpus=1 ${irqpoll} reset_devices panic=-1 ${KDUMP_EXTRA_CMDLINE:-} kdump.partition=${dump_partition} kdump.uuid=${uuid} kdump.path=${dump_path} kdump.level=${dump_level} kdump.vmcore=${vmcore}"
    log_info "Dump target: partition=${dump_partition}${uuid:+ uuid=$uuid} path=${dump_path} level=${dump_level}"
    [ -z "$vmcore" ] || log_warn "Disk encryption is active, so a crash saves only the kernel log: a vmcore would contain the disk's key (see vmcore-if-encrypted in the README)"

    add_storage_modules "$kernel_snap" "$dump_partition" "${KDUMP_WORK_DIR}/initrd.img"

    # Load the crash kernel
    load_crash_kernel "$final_kernel" "${KDUMP_WORK_DIR}/initrd.img" "${cmdline_with_target}"

    # Save kernel state for change detection
    save_kernel_state "$kernel_snap"
    rm -f "${KDUMP_RELOAD_MARKER}.running"

    log_info "kdump completed successfully"
}

# Handle command line arguments
case "${1:-}" in
    --reload|-r)
        main "true"
        ;;
    --status|-s)
        if is_crash_kernel_loaded; then
            echo "Crash kernel: loaded"
            cat /sys/kernel/kexec_crash_size 2>/dev/null && \
                echo "Crash memory: $(cat /sys/kernel/kexec_crash_size) bytes"
            exit 0
        else
            echo "Crash kernel: not loaded"
            exit 1
        fi
        ;;
    --unload|-u)
        unload_crash_kernel
        ;;
    --help|-h)
        cat << EOF
Usage: $(basename "$0") [OPTIONS]

Load crash kernel for kernel panic capture.

Options:
  --reload, -r    Force reload crash kernel even if unchanged
  --status, -s    Show crash kernel status
  --unload, -u    Unload crash kernel
  --help, -h      Show this help

Environment variables:
  KDUMP_KERNEL_SNAP   Override auto-detected kernel snap name

EOF
        exit 0
        ;;
    *)
        main "false"
        ;;
esac
