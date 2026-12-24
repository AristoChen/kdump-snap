#!/bin/sh
# Test which dumps scripts/kdump-cleanup deletes. Takes seconds, needs root:
#
#   sudo tests/cleanup.sh
#
# The dumps are fake. Everything is on a tmpfs over /run, in a mount namespace
# of its own, so nothing stays behind, and no log message reaches the syslog.
set -eu

[ "${1:-}" = "in-namespace" ] || exec unshare -m "$0" in-namespace

cd "$(dirname "$0")/.."
mount -t tmpfs tmpfs /run
mkdir /run/common /run/ro /run/etc /run/rw

# On Ubuntu Core, the first mount of the dump partition can be a read-only one
# (ubuntu-seed) or show only a subdirectory (ubuntu-data)
mount -t tmpfs -o size=40m dump-partition /run/ro
mkdir /run/ro/etc /run/ro/kdump
mount --bind /run/ro/etc /run/etc
mount --bind /run/ro /run/rw
mount -o remount,bind,ro /run/ro

# limits COUNT DAYS MB
limits() {
    cat > /run/common/kdump.conf <<EOC
KDUMP_DUMP_PARTITION=dump-partition
KDUMP_RETENTION_MAX_COUNT=$1
KDUMP_RETENTION_MAX_AGE_DAYS=$2
KDUMP_RETENTION_MAX_SIZE_MB=$3
EOC
}

# dump NUMBER MB DATE: like init, this also names the dump in last_crash_id
dump() {
    id=$(printf %032x "$1")
    dir=/run/rw/kdump/$id
    mkdir "$dir"
    head -c "$2M" /dev/zero > "$dir/vmcore.dump"
    echo test | tee "$dir/crash.info" > "$dir/dmesg.log"
    touch -d "$3" "$dir"/* "$dir"
    echo "$id" > /run/rw/kdump/last_crash_id
}

cleanup() {
    SNAP=$PWD SNAP_COMMON=/run/common scripts/kdump-cleanup "$@" > /run/log 2>&1
}

# check TITLE NUMBER...: a dry run must list these dumps, and cleanup must
# delete them and nothing else
check() {
    title=$1
    shift
    printf '%032x\n' "$@" > /run/expected
    ls /run/rw/kdump > /run/before
    cleanup --dry-run
    sed -n 's/.*would remove \([^ ]*\) .*/\1/p' /run/log | sort -u | diff /run/expected -
    cleanup --dryrun && exit 1 # mistyped, so it must not delete anything
    ls /run/rw/kdump | diff /run/before -
    cleanup
    ls /run/rw/kdump | sort - /run/expected | diff /run/before -
    echo "PASS: $title"
}

mkdir /run/rw/kdump/not-a-dump
head -c 8M /dev/zero > /run/rw/kdump/not-a-dump/data # leaves 32 MB for dumps
dump 1 1 "1 day ago"
dump 2 1 "40 days ago"
dump 3 1 "1980-01-01" # from a crash kernel without a clock
dump 4 1 "2022-01-01" # the clock's battery was empty

# A dry run, because a broken script would look for a real ubuntu-seed here
title="no settings yet"
trap '[ $? = 0 ] || { cat /run/log; echo "FAIL: $title"; }' EXIT
cleanup --dry-run
tail -n 1 /run/log | grep -q "$title"
echo "PASS: $title"

limits 5 30 1024
check "max-age-days" 2

# Dump 8 is the newest, whatever its date says
for n in 5 6 7 8; do dump "$n" 1 "$n days ago"; done
rm "/run/rw/kdump/$(printf %032x 7)/crash.info" # left by an interrupted cleanup
check "max-count" 6 7

rm /run/rw/kdump/last_crash_id # now the dates decide, so 8 is the oldest
limits 5 30 4
check "max-size-mb" 5 8

dump 9 5 "2 days ago"
check "newest dump larger than max-size-mb" 1 3 4

dump 10 1 "3 days ago"; rm "$dir/dmesg.log" # cut off by a reset
limits 0 30 1024
check "max-count=0 keeps the newest dump" 9

# A quarter more than the size of the largest dump must stay free: 14 MB for 11.
# But 11, 12 and 13 leave only 13 of the 32 MB, so 11 and the older 10 must go.
limits 5 30 1024
dump 11 11 "3 hours ago"
dump 12 4 "2 hours ago"
dump 13 4 "1 hour ago"
check "room for another dump" 10 11

# Without the large old dump, there is enough room for the others
dump 14 13 "1 day ago"; mv "$dir/vmcore.dump" "$dir/vmcore.raw"
dump 15 10 "1 minute ago"
check "no more than needed" 14

# 16 has no vmcore, only a kernel log. A reset has cut off the vmcore of 17, so
# 15 is the newest complete one. All three stay, although that leaves no room.
dump 16 1 "9 days ago"; rm "$dir/vmcore.dump"
dump 17 12 "now"; rm "$dir/dmesg.log"
limits 9 30 2
check "the newest dump, the newest complete vmcore and kernel logs stay" 12 13

# 17 is not the newest dump any more, and there is no room for it next to 15
dump 18 1 "now"; rm "$dir/vmcore.dump"
limits 9 30 1024
check "a cut-off vmcore does not stay" 17
