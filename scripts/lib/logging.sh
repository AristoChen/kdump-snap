#!/bin/sh
# Logging utilities for the kdump snap

# Log directory setup
LOG_DIR="${SNAP_COMMON:-/tmp}/logs"
LOG_FILE="${LOG_DIR}/kdump.log"

# Ensure log directory exists
mkdir -p "${LOG_DIR}" 2>/dev/null || true

# Log levels
LOG_LEVEL_DEBUG=0
LOG_LEVEL_INFO=1
LOG_LEVEL_WARN=2
LOG_LEVEL_ERROR=3

# Current log level (can be overridden)
CURRENT_LOG_LEVEL="${CURRENT_LOG_LEVEL:-$LOG_LEVEL_INFO}"

# Get timestamp
_timestamp() {
    date '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null || echo "unknown"
}

# Internal log function
_log() {
    local level="$1"
    local level_num="$2"
    shift 2

    # Check if we should log this level
    if [ "$level_num" -lt "$CURRENT_LOG_LEVEL" ]; then
        return 0
    fi

    local msg="[$(_timestamp)] [$level] $*"

    # Best-effort log-file write. Group-redirect so a failed `>>` open
    # (e.g., LOG_FILE not writable for the calling user) is suppressed.
    # Writing `>> file 2>/dev/null` does NOT suppress it, because the
    # `>>` is processed before fd 2 is redirected.
    { echo "$msg" >> "${LOG_FILE}"; } 2>/dev/null || true

    # Also output to stderr for daemon logging
    echo "$msg" >&2

    # Try to use system logger if available
    if command -v logger >/dev/null 2>&1; then
        logger -t kdump -p "daemon.${level}" "$*" 2>/dev/null || true
    fi
}

log_debug() {
    _log "DEBUG" "$LOG_LEVEL_DEBUG" "$@"
}

log_info() {
    _log "INFO" "$LOG_LEVEL_INFO" "$@"
}

log_warn() {
    _log "WARN" "$LOG_LEVEL_WARN" "$@"
}

log_error() {
    _log "ERROR" "$LOG_LEVEL_ERROR" "$@"
}

# Log and exit with error
die() {
    log_error "$@"
    exit 1
}
