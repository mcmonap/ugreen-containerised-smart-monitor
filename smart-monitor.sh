#!/usr/bin/env bash
set -Eeuo pipefail

STATE_DIR=${STATE_DIR:-/state}
INCLUDE_HDD=${INCLUDE_HDD:-true}
INCLUDE_NVME=${INCLUDE_NVME:-true}
INCLUDE_USB=${INCLUDE_USB:-false}
INCLUDE_RAID=${INCLUDE_RAID:-true}
HDD_TEST_TYPE=${HDD_TEST_TYPE:-long}
POLL_INTERVAL=${POLL_INTERVAL:-900}
SMTP_HOST=${SMTP_HOST:-smtp.host.com}
SMTP_PORT=${SMTP_PORT:-25}
MAIL_FROM=${MAIL_FROM:-nas@home.com}
MAIL_TO=${MAIL_TO:-admin@home.com}
SMTP_TLS=${SMTP_TLS:-on}
MODE=${1:-scheduled}
HOST_LABEL=${HOST_LABEL:-$(hostname)}

log() { printf '%s [SMART] %s\n' "$(date -Is)" "$*"; }
fail() { log "ERROR: $*"; exit 1; }

# State directory
# For persistence across container restarts, map this directory
# to persistent host storage using a Podman volume/bind mount.
#   Example Quadlet configuration:
#   Volume=/var/mnt/SMART:/state:rw
# Without a persistent volume, execution state will be lost
# when the container is removed or recreated.

mkdir -p "$STATE_DIR"

# Prevent simultaneous monitoring instances.
exec 9>"$STATE_DIR/monitor.lock"
flock -n 9 || {
    log "Another monitoring instance is already running; exiting"
    exit 0
}

RUN_FILE="$STATE_DIR/run"
QUEUE_FILE="$STATE_DIR/queue"
CURRENT_FILE="$STATE_DIR/current"
DONE_FILE="$STATE_DIR/done"

mail_report() {
    local subject=$1 body=$2
    if { printf 'From: %s\nTo: %s\nSubject: %s\nContent-Type: text/plain; charset=UTF-8\n\n' "$MAIL_FROM" "$MAIL_TO" "$subject"; cat "$body"; } |
        msmtp --host="$SMTP_HOST" --port="$SMTP_PORT" --auth=off --tls="$SMTP_TLS" --tls-starttls=on --from="$MAIL_FROM" "$MAIL_TO"; then
        log "Email accepted: $subject"
    else
        log "WARNING: Email delivery failed: $subject"
        return 1
    fi
}

# Enumerate host sysfs disk entries.  USB drives are optional; NVMe health is read-only.
discover() {
    local sys name dev transport model serial rotational
    for sys in /sys/block/sd* /sys/block/nvme*n1; do
        [[ -e $sys/device ]] || continue
        name=${sys##*/}; dev="/dev/$name"
        [[ -b $dev ]] || continue
        if [[ $name == nvme* ]]; then
            [[ $INCLUDE_NVME == true ]] || continue
            transport=nvme
        else
            if readlink -f "$sys/device" | grep -q '/usb'; then
                [[ $INCLUDE_USB == true ]] || continue
                transport=usb
            else
                transport=sata
            fi
        fi
        model=$(smartctl -j -i "$dev" 2>/dev/null | jq -r '.model_name // .model_family // empty' || true)
        serial=$(smartctl -j -i "$dev" 2>/dev/null | jq -r '.serial_number // empty' || true)
        [[ -n $serial ]] || { log "Skipping $dev: no SMART serial"; continue; }
        rotational=$(cat "$sys/queue/rotational")
        printf '%s\t%s\t%s\t%s\t%s\n' "$serial" "$dev" "$transport" "$rotational" "$model"
    done | sort -u -k1,1
}

resolve_serial() {
    local serial=$1 line
    while IFS=$'\t' read -r s dev transport rotational model; do
        if [[ $s == "$serial" ]]; then printf '%s' "$dev"; return 0; fi
    done < <(discover)
    return 1
}

raid_report() {
    [[ $INCLUDE_RAID == true ]] || return 0
    printf '\n=== Linux MD RAID ===\n'
    cat /proc/mdstat 2>&1 || true
    local sys
    for sys in /sys/block/md*/md; do
        [[ -d $sys ]] || continue
        printf '\n%s\n' "${sys%/md}"
        mdadm --detail "/dev/$(basename "${sys%/md}")" 2>&1 || true
    done
}

# SMART's newest ATA self-test entry is used only when it changes from the
# baseline saved before starting; an old PASS cannot be mistaken for a new one.
newest_test() {
    smartctl -j -l selftest "$1" 2>/dev/null | jq -c '.ata_smart_self_test_log.standard.table[0] // empty' || true
}
test_status() {
    smartctl -j -c "$1" 2>/dev/null | jq -r '.ata_smart_data.self_test.status.string // empty' || true
}

report_disk() {
    local serial=$1 dev=$2 verdict=$3 kind=$4 tmp
    tmp=$(mktemp)
    {
        printf 'Host: %s\nSerial: %s\nDevice: %s\nResult: %s\nMode: %s\nDate: %s\n' "$HOST_LABEL" "$serial" "$dev" "$verdict" "$kind" "$(date -Is)"
        printf '\n=== SMART information ===\n'
        smartctl -a "$dev" 2>&1 || true
        raid_report
    } > "$tmp"
    mail_report "[NAS SMART] $verdict - $serial" "$tmp" || true
    rm -f "$tmp"
}

# State format: serial, pre-test newest log entry, start epoch, drive power-on hours.
# Save BEFORE issuing the test command. If interrupted during launch, do not
# start a second test automatically: report uncertainty instead.
run_hdd() {
    local serial=$1 dev baseline started hours current status newest verdict elapsed
    dev=$(resolve_serial "$serial") || { log "Missing drive $serial"; return 1; }
    if [[ -s $CURRENT_FILE ]]; then
        IFS=$'\t' read -r serial baseline started hours < "$CURRENT_FILE"
        dev=$(resolve_serial "$serial") || { log "Drive missing on resume: $serial"; return 1; }
        log "Resuming inspection of $serial ($dev)"
    else
        status=$(test_status "$dev")
        if [[ ${status,,} == *progress* || ${status,,} == *remaining* ]]; then
            log "Existing test active on $serial; not starting another"
            report_disk "$serial" "$dev" INCOMPLETE 'Pre-existing test' || true
            return 1
        fi
        baseline=$(newest_test "$dev")
        started=$(date +%s)
        hours=$(smartctl -j -a "$dev" 2>/dev/null | jq -r '.power_on_time.hours // 0' || true)
        printf '%s\t%s\t%s\t%s\n' "$serial" "$baseline" "$started" "$hours" > "$CURRENT_FILE.tmp"
        mv "$CURRENT_FILE.tmp" "$CURRENT_FILE"
        if ! smartctl -t "$HDD_TEST_TYPE" "$dev"; then
            log "Test launch failed for $serial"
            report_disk "$serial" "$dev" FAIL 'Test launch' || true
            rm -f "$CURRENT_FILE"
            return 1
        fi
        log "Started $HDD_TEST_TYPE test on $serial"
    fi
    while :; do
        dev=$(resolve_serial "$serial") || { log "Drive disappeared: $serial"; return 1; }
        status=$(test_status "$dev")
        newest=$(newest_test "$dev")
        elapsed=$(( $(date +%s) - started ))
        if [[ ${status,,} == *progress* || ${status,,} == *remaining* ]]; then
            if (( elapsed > 259200 )); then
                log "Test timed out after 72 hours: $serial"
                report_disk "$serial" "$dev" INCOMPLETE 'Timeout' || true
                rm -f "$CURRENT_FILE"
                return 1
            fi
            log "$serial: $status"
            sleep "$POLL_INTERVAL"
            continue
        fi
        if [[ -n $newest && $newest != "$baseline" ]]; then
            verdict=$(jq -r '.status.string // "Unknown"' <<< "$newest")
            if [[ ${verdict,,} == *"completed without error"* ]]; then verdict=PASS; else verdict=FAIL; fi
        else
            verdict=INCOMPLETE
        fi
        report_disk "$serial" "$dev" "$verdict" 'Extended HDD self-test'
        rm -f "$CURRENT_FILE"
        [[ $verdict == PASS ]]
        return
    done
}

[[ $MODE == scheduled || $MODE == resume ]] || fail "Use scheduled or resume"
if [[ $MODE == resume && ! -f $RUN_FILE ]]; then log 'Nothing to resume'; exit 0; fi
if [[ $MODE == scheduled && ! -f $RUN_FILE ]]; then
    log 'Starting monthly monitoring'
    date -Is > "$RUN_FILE"
    : > "$DONE_FILE"
    : > "$QUEUE_FILE"
    while IFS=$'\t' read -r serial dev transport rotational model; do
        if [[ $transport == nvme ]]; then
            report_disk "$serial" "$dev" HEALTH 'NVMe SMART health snapshot'
            continue
        fi
        [[ $INCLUDE_HDD == true && $rotational == 1 ]] || continue
        printf '%s\n' "$serial" >> "$QUEUE_FILE"
    done < <(discover)
fi

# The current test must be handled first after a reboot, even if it is no
# longer present in the queue file.
if [[ -s $CURRENT_FILE ]]; then
    IFS=$'\t' read -r serial _ < "$CURRENT_FILE"
    run_hdd "$serial" || true
    if [[ -s $CURRENT_FILE ]]; then fail "Cannot safely advance past $serial"; fi
    grep -Fxq "$serial" "$DONE_FILE" || printf '%s\n' "$serial" >> "$DONE_FILE"
fi
while IFS= read -r serial; do
    [[ -n $serial ]] || continue
    grep -Fxq "$serial" "$DONE_FILE" && continue
    run_hdd "$serial" || true
    [[ ! -s $CURRENT_FILE ]] || fail "Unresolved test on $serial"
    printf '%s\n' "$serial" >> "$DONE_FILE"
done < "$QUEUE_FILE"
rm -f "$RUN_FILE" "$QUEUE_FILE" "$CURRENT_FILE" "$DONE_FILE"
log 'Monthly monitoring complete'
