#!/bin/sh
# Kernel snap detection utilities for the kdump snap

# Source logging if not already loaded
if [ -z "${LOG_FILE:-}" ]; then
    SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
    if [ -f "${SCRIPT_DIR}/logging.sh" ]; then
        . "${SCRIPT_DIR}/logging.sh"
    elif [ -f "${SNAP}/scripts/lib/logging.sh" ]; then
        . "${SNAP}/scripts/lib/logging.sh"
    fi
fi

# Cache file for detected kernel snap
KERNEL_SNAP_CACHE="${SNAP_COMMON:-/tmp}/kernel-snap-cache"
KERNEL_SNAP_STATE="${SNAP_COMMON:-/tmp}/kernel-snap-state"

# Detect kernel snap by checking for kernel image files
# Returns the snap name on stdout, exits with error if not found
detect_kernel_snap() {
    local snap_name=""
    local kernel_path=""

    log_info "Auto-detecting kernel snap..."

    # Method 1: Check /proc/cmdline for snap_kernel parameter (UC20+)
    if [ -r /proc/cmdline ]; then
        snap_name=$(cat /proc/cmdline | tr ' ' '\n' | grep '^snap_kernel=' | cut -d= -f2 | head -1)
        if [ -n "$snap_name" ]; then
            log_info "Found kernel snap from cmdline: ${snap_name}"
            echo "$snap_name"
            return 0
        fi
    fi

    # Method 2: Check snapd seed for kernel snap type
    # On Ubuntu Core, the kernel snap is defined in the model assertion
    if [ -d /var/lib/snapd/seed/snaps ]; then
        # Try to find kernel snap from seed.yaml or assertions
        if [ -f /var/lib/snapd/seed/seed.yaml ]; then
            # Parse seed.yaml for kernel snap (simplified parsing)
            snap_name=$(grep -A5 'name:' /var/lib/snapd/seed/seed.yaml 2>/dev/null | \
                        grep -B1 'type: kernel' | grep 'name:' | head -1 | \
                        sed 's/.*name:[[:space:]]*//' | tr -d ' ')
            if [ -n "$snap_name" ]; then
                log_info "Found kernel snap from seed.yaml: ${snap_name}"
                echo "$snap_name"
                return 0
            fi
        fi
    fi

    # Method 3: Scan /snap for snaps containing kernel images
    log_debug "Scanning /snap for kernel image files..."
    for snap_dir in /snap/*/current; do
        [ -d "$snap_dir" ] || continue
        local name=$(echo "$snap_dir" | cut -d/ -f3)

        # Skip well-known non-kernel snaps
        case "$name" in
            snapd|core*|bare|kdump) continue ;;
        esac

        # Check for kernel image files (FIT image, raw Image, or vmlinuz)
        if [ -f "${snap_dir}/kernel.img" ] || \
           [ -f "${snap_dir}/Image" ] || \
           [ -f "${snap_dir}/vmlinuz" ] || \
           [ -f "${snap_dir}/bzImage" ]; then
            log_info "Found kernel snap by image file: ${name}"
            echo "$name"
            return 0
        fi
    done

    # Method 4: Check for snaps with 'kernel' in the name as fallback
    log_debug "Checking for snaps with 'kernel' in name..."
    for snap_dir in /snap/*kernel*/current /snap/*-kernel/current; do
        [ -d "$snap_dir" ] || continue
        local name=$(echo "$snap_dir" | cut -d/ -f3)
        if [ -d "/snap/${name}/current" ]; then
            log_info "Found kernel snap by name pattern: ${name}"
            echo "$name"
            return 0
        fi
    done

    log_error "Could not auto-detect kernel snap"
    return 1
}

# Get kernel snap with caching
# Uses cache file to avoid repeated detection
get_kernel_snap() {
    local force_refresh="${1:-false}"

    # Check if user has configured a specific kernel snap
    if [ -n "${KDUMP_KERNEL_SNAP:-}" ]; then
        log_debug "Using configured kernel snap: ${KDUMP_KERNEL_SNAP}"
        echo "${KDUMP_KERNEL_SNAP}"
        return 0
    fi

    # Check cache unless force refresh
    if [ "$force_refresh" != "true" ] && [ -f "${KERNEL_SNAP_CACHE}" ]; then
        local cached_snap=$(cat "${KERNEL_SNAP_CACHE}")
        # Verify cached snap still exists
        if [ -d "/snap/${cached_snap}/current" ]; then
            log_debug "Using cached kernel snap: ${cached_snap}"
            echo "${cached_snap}"
            return 0
        else
            log_warn "Cached kernel snap '${cached_snap}' no longer exists, re-detecting..."
        fi
    fi

    # Detect and cache
    local detected_snap
    detected_snap=$(detect_kernel_snap) || return 1

    # Save to cache
    echo "${detected_snap}" > "${KERNEL_SNAP_CACHE}"
    echo "${detected_snap}"
    return 0
}

# Detect kernel image type and path
# Returns: fit|image|bzimage and the path
detect_kernel_type() {
    local kernel_snap="$1"
    local snap_path="/snap/${kernel_snap}/current"

    if [ ! -d "$snap_path" ]; then
        log_error "Kernel snap path not found: ${snap_path}"
        return 1
    fi

    # Check for FIT image (common on ARM embedded)
    if [ -f "${snap_path}/kernel.img" ]; then
        # Verify it's actually a FIT image
        if command -v dumpimage >/dev/null 2>&1; then
            if dumpimage -l "${snap_path}/kernel.img" >/dev/null 2>&1; then
                echo "fit:${snap_path}/kernel.img"
                return 0
            fi
        fi
        # Assume FIT if dumpimage not available
        echo "fit:${snap_path}/kernel.img"
        return 0
    fi

    # Check for raw ARM64 Image
    if [ -f "${snap_path}/Image" ]; then
        echo "image:${snap_path}/Image"
        return 0
    fi

    # Check for x86 bzImage/vmlinuz
    if [ -f "${snap_path}/kernel.efi" ]; then
        echo "bzimage:${snap_path}/kernel.efi"
        return 0
    fi

    if [ -f "${snap_path}/vmlinuz" ]; then
        echo "bzimage:${snap_path}/vmlinuz"
        return 0
    fi

    if [ -f "${snap_path}/bzImage" ]; then
        echo "bzimage:${snap_path}/bzImage"
        return 0
    fi

    log_error "Could not detect kernel image type in ${snap_path}"
    return 1
}

# Find device tree blob for ARM platforms
find_dtb() {
    local kernel_snap="$1"
    local snap_path="/snap/${kernel_snap}/current"

    # For FIT images, DTB is usually embedded (extracted separately)
    # For raw Image, look for separate DTB files

    # Check for dtbs directory
    if [ -d "${snap_path}/dtbs" ]; then
        # Try to match current hardware
        # This is platform-specific and may need customization
        local dtb_file
        for dtb_file in "${snap_path}/dtbs"/*.dtb; do
            [ -f "$dtb_file" ] || continue
            echo "$dtb_file"
            return 0
        done
    fi

    # Check for single dtb file
    if [ -f "${snap_path}/dtb" ]; then
        echo "${snap_path}/dtb"
        return 0
    fi

    # No separate DTB found (might be in FIT image)
    return 1
}

# Get the current kernel snap revision
get_kernel_snap_revision() {
    local kernel_snap="$1"

    if [ ! -d "/snap/${kernel_snap}" ]; then
        return 1
    fi

    # The 'current' symlink points to the active revision
    local current_link="/snap/${kernel_snap}/current"
    if [ -L "$current_link" ]; then
        readlink "$current_link" | xargs basename
    else
        echo "unknown"
    fi
}

# Save current kernel snap state for change detection
save_kernel_state() {
    local kernel_snap="$1"
    local revision

    revision=$(get_kernel_snap_revision "$kernel_snap") || revision="unknown"

    cat > "${KERNEL_SNAP_STATE}" << EOF
KERNEL_SNAP=${kernel_snap}
KERNEL_REVISION=${revision}
SAVED_AT=$(date -Iseconds 2>/dev/null || date)
EOF

    log_debug "Saved kernel state: ${kernel_snap} rev ${revision}"
}

# Check if kernel snap has changed since last state save
check_kernel_changed() {
    local kernel_snap="$1"

    if [ ! -f "${KERNEL_SNAP_STATE}" ]; then
        log_debug "No previous kernel state, assuming changed"
        return 0  # Changed (no previous state)
    fi

    # Load previous state
    . "${KERNEL_SNAP_STATE}"

    local current_revision
    current_revision=$(get_kernel_snap_revision "$kernel_snap") || current_revision="unknown"

    if [ "${KERNEL_SNAP}" != "$kernel_snap" ]; then
        log_info "Kernel snap changed: ${KERNEL_SNAP} -> ${kernel_snap}"
        return 0  # Changed
    fi

    if [ "${KERNEL_REVISION}" != "$current_revision" ]; then
        log_info "Kernel revision changed: ${KERNEL_REVISION} -> ${current_revision}"
        return 0  # Changed
    fi

    log_debug "Kernel snap unchanged: ${kernel_snap} rev ${current_revision}"
    return 1  # Not changed
}
