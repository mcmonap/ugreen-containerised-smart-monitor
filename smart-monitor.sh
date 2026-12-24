#!/usr/bin/env bash
# NAS SMART monitor: sequential ATA HDD self-tests, NVMe health snapshots, RAID report.
# Run with 'scheduled' to begin or 'resume' after reboot. Bind /state to persistent storage.
set -Eeuo pipefail

STATE_DIR=${STATE_DIR:-/state}
INCLUDE_HDD=${INCLUDE_HDD:-true}
INCLUDE_NVME=${INCLUDE_NVME:-true}
INCLUDE_USB=${INCLUDE_USB:-false}
INCLUDE_RAID=${INCLUDE_RAID:-true}
SMART_TEST_TYPE=${SMART_TEST_TYPE:-long}
POLL_INTERVAL=${POLL_INTERVAL:-900}
MAX_TEST_SECONDS=${MAX_TEST_SECONDS:-259200}
SMTP_HOST=${SMTP_HOST:-smtp.host.com}
SMTP_PORT=${SMTP_PORT:-25}
SMTP_TLS=${SMTP_TLS:-on}
MAIL_FROM=${MAIL_FROM:-nas@home.com}
MAIL_TO=${MAIL_TO:-admin@home.com}
MODE=${1:-scheduled}
HOST_LABEL=${HOST_LABEL:-$(hostname)}

log() { printf '%s [SMART] %s\n' "$(date -Is)" "$*"; }
die() { log "ERROR: $*"; exit 1; }
[[ $MODE == scheduled || $MODE == resume ]] || die 'Usage: smart-monitor.sh [scheduled|resume]'
[[ $SMART_TEST_TYPE == long || $SMART_TEST_TYPE == short || $SMART_TEST_TYPE == none ]] || die 'SMART_TEST_TYPE must be long, short or none'
[[ $POLL_INTERVAL =~ ^[0-9]+$ && $POLL_INTERVAL -gt 0 ]] || die 'Invalid POLL_INTERVAL'
mkdir -p "$STATE_DIR"
RUN="$STATE_DIR/run"
QUEUE="$STATE_DIR/queue"
CURRENT="$STATE_DIR/current"
DONE="$STATE_DIR/done"

# Avoid fragile device names in persistent state: the serial is the identity.
# Lines: serial<TAB>device<TAB>transport<TAB>rotational<TAB>model.
discover() {
    local sys name dev transport rotational json serial model
    for sys in /sys/block/sd* /sys/block/nvme*n1; do
        [[ -e $sys/device ]] || continue
        name=${sys##*/}; dev=/dev/$name
        [[ -b $dev ]] || continue
        if [[ $name == nvme* ]]; then
            [[ $INCLUDE_NVME == true ]] || continue
            transport=nvme
        elif [[ $(readlink -f "$sys/device") == *'/usb'* ]]; then
            [[ $INCLUDE_USB == true ]] || continue
            transport=usb
        else
            transport=sata
        fi
        rotational=$(cat "$sys/queue/rotational")
        json=$(smartctl -j -i "$dev" 2>/dev/null) || true
        [[ -n ${json:-} ]] || { log "Cannot identify $dev" >&2; continue; }
        serial=$(jq -r '.serial_number // empty' <<< "$json")
        model=$(jq -r '.model_name // .model_family // "unknown"' <<< "$json")
        [[ -n $serial ]] || { log "No serial for $dev" >&2; continue; }
        printf '%s\t%s\t%s\t%s\t%s\n' "$serial" "$dev" "$transport" "$rotational" "$model"
    done | sort -k1,1 -u
}
resolve() {
    local wanted=$1 serial dev transport rota model
    while IFS=$'\t' read -r serial dev transport rota model; do
        if [[ $serial == "$wanted" ]]; then printf '%s' "$dev"; return 0; fi
    done < <(discover)
    return 1
}

raid_report() {
    [[ $INCLUDE_RAID == true ]] || return 0
    printf '\n=== Linux software RAID ===\n'
    cat /proc/mdstat 2>&1 || true
    local dir
    for dir in /sys/block/md*/md; do
        [[ -d $dir ]] || continue
        mdadm --detail "/dev/$(basename "${dir%/md}")" 2>&1 || true
    done
}

# Summarise current SMART and RAID status without hiding the detailed report.
# This is a health snapshot, not a guarantee that the device is fault-free.
health_summary() {
    local dev=$1 json health critical media spare threshold pending realloc uncorrected raidbad=0
    json=$(smartctl -j -a "$dev" 2>/dev/null) || true
    if [[ -z $json ]] || ! jq -e . >/dev/null 2>&1 <<< "$json"; then
        printf 'WARNING|Unable to read SMART health data'
        return
    fi
    health=$(jq -r 'if .smart_status.passed == null then "unknown" else .smart_status.passed end' <<< "$json")
    if [[ $health == false ]]; then
        printf 'CRITICAL|Drive reports failing SMART health'
        return
    fi
    if [[ $health != true ]]; then
        printf 'WARNING|SMART overall health status unavailable'
        return
    fi
    if [[ $dev == /dev/nvme* ]]; then
        critical=$(jq -r '.nvme_smart_health_information_log.critical_warning // 0' <<< "$json")
        media=$(jq -r '.nvme_smart_health_information_log.media_errors // 0' <<< "$json")
        spare=$(jq -r '.nvme_smart_health_information_log.available_spare // 100' <<< "$json")
        threshold=$(jq -r '.nvme_smart_health_information_log.available_spare_threshold // 0' <<< "$json")
        if (( critical > 0 || media > 0 || spare <= threshold )); then
            printf 'WARNING|NVMe health warning, media errors or low spare capacity'
            return
        fi
    else
        realloc=$(jq -r '[.ata_smart_attributes.table[]? | select(.id == 5) | .raw.value] | .[0] // 0' <<< "$json")
        pending=$(jq -r '[.ata_smart_attributes.table[]? | select(.id == 197) | .raw.value] | .[0] // 0' <<< "$json")
        uncorrected=$(jq -r '[.ata_smart_attributes.table[]? | select(.id == 198) | .raw.value] | .[0] // 0' <<< "$json")
        if (( realloc > 0 || pending > 0 || uncorrected > 0 )); then
            printf 'WARNING|HDD reports reallocated, pending or uncorrectable sectors'
            return
        fi
    fi
    printf 'OK|No immediate SMART warnings detected'

}

send_raid_report() {
    [[ $INCLUDE_RAID == true ]] || return 0
    local dir value status=OK message='All discovered RAID arrays report no degradation' tmp
    local found=0
    for dir in /sys/block/md*/md/degraded; do
        [[ -f $dir ]] || continue
        found=1
        value=$(cat "$dir" 2>/dev/null || echo unknown)
        if [[ ! $value =~ ^[0-9]+$ ]]; then
            status=WARNING; message='Unable to read an MD degraded counter'
        elif (( value > 0 )); then
            status=CRITICAL; message='One or more RAID arrays are degraded'
            break
        fi
    done
    if (( ! found )); then
        status=WARNING; message='No Linux MD arrays discovered'
    fi
    tmp=$(mktemp)
    {
        printf 'SUMMARY: %s - %s\n\nHost: %s\nDate: %s\n' "$status" "$message" "$HOST_LABEL" "$(date -Is)"
        raid_report
    } > "$tmp"
    if { printf 'From: %s\nTo: %s\nSubject: [NAS RAID] %s - %s\nContent-Type: text/plain; charset=UTF-8\n\n' \
        "$MAIL_FROM" "$MAIL_TO" "$status" "$HOST_LABEL"; cat "$tmp"; } |
        msmtp --host="$SMTP_HOST" --port="$SMTP_PORT" --auth=off \
          --tls="$SMTP_TLS" --tls-starttls=on --from="$MAIL_FROM" "$MAIL_TO"; then
        log "RAID report emailed ($status)"
    else
        log 'WARNING: RAID email delivery failed'
    fi
    rm -f "$tmp"
}

send_report() {
    local serial=$1 dev=$2 verdict=$3 detail=$4 tmp summary level message
    summary=$(health_summary "$dev")
    level=${summary%%|*}
    message=${summary#*|}
    case "$verdict" in
        FAIL) level=CRITICAL; message="SMART self-test failed: $detail" ;;
        INCOMPLETE|SKIPPED) level=WARNING; message="SMART test $verdict: $detail" ;;
        PASS) message="SMART self-test passed. $message" ;;
        SNAPSHOT) message="Health snapshot only. $message" ;;
    esac
    tmp=$(mktemp)
    {
        printf 'SUMMARY: %s - %s\n\n' "$level" "$message"
        printf 'Host: %s\nDrive: %s\nSerial: %s\nResult: %s\nDetails: %s\nTime: %s\n' \
            "$HOST_LABEL" "$dev" "$serial" "$verdict" "$detail" "$(date -Is)"
        printf '\n=== SMART details ===\n'
        smartctl -a "$dev" 2>&1 || true
    } > "$tmp"
    if { printf 'From: %s\nTo: %s\nSubject: [NAS SMART] %s - %s\nContent-Type: text/plain; charset=UTF-8\n\n' \
        "$MAIL_FROM" "$MAIL_TO" "$level" "$serial"; cat "$tmp"; } |
        msmtp --host="$SMTP_HOST" --port="$SMTP_PORT" --auth=off \
          --tls="$SMTP_TLS" --tls-starttls=on --from="$MAIL_FROM" "$MAIL_TO"; then
        log "Email sent: $serial ($verdict)"
    else
        log "WARNING: Email failed: $serial ($verdict)"
    fi
    rm -f "$tmp"
}

# Returns a compact representation of the newest ATA self-test entry, if any.
latest_entry() {
    smartctl -j -l selftest "$1" 2>/dev/null |
        jq -c '.ata_smart_self_test_log.standard.table[0] // empty' || true
}
# Some devices return the last completed test status even after a new test starts.
# Therefore we only declare completion when a NEW log entry is visible.
active_test() {
    local status
    status=$(smartctl -j -c "$1" 2>/dev/null | jq -r '.ata_smart_data.self_test.status.string // "unknown"' || true)
    [[ ${status,,} == *'in progress'* ]]
}

# NVMe controller tests are optional. The OACS bit 4 advertises support.
# We use nvme-cli for the NVMe-specific self-test log, not ATA SMART fields.
nvme_controller() { printf '%s' "${1%n1}"; }
nvme_supported() {
    local controller oacs
    controller=$(nvme_controller "$1")
    oacs=$(nvme id-ctrl "$controller" -o json 2>/dev/null | jq -r '.oacs // 0' || true)
    [[ $oacs =~ ^[0-9]+$ ]] && (( (oacs & 16) != 0 ))
}
nvme_log() { nvme self-test-log "$(nvme_controller "$1")" -o json 2>/dev/null || true; }
nvme_active() {
    local operation
    operation=$(nvme_log "$1" | jq -r '.current_operation // 0' || true)
    [[ $operation =~ ^[0-9]+$ ]] && (( operation != 0 ))
}
nvme_latest() {
    nvme_log "$1" | jq -c '.result[0] // empty' || true
}

# Current state: serial on line 1, baseline self-test entry on line 2,
# start epoch on line 3, and phase ('pending' or 'started') on line 4.
# 'pending' deliberately errs on the side of caution after a crash between
# writing state and launching the test: it never blindly launches twice.
process_hdd() {
    local serial=$1 dev baseline start phase entry type result elapsed transport status_code test_code
    if [[ -f $CURRENT ]]; then
        mapfile -t state < "$CURRENT"
        [[ ${state[0]:-} == "$serial" ]] || die 'Current state belongs to another drive'
        baseline=${state[1]:-}; start=${state[2]:-0}; phase=${state[3]:-pending}; transport=${state[4]:-ata}
        log "Resuming $serial ($phase)"
    else
        dev=$(resolve "$serial") || { log "Missing $serial"; return 1; }
        transport=ata
        [[ $dev == /dev/nvme* ]] && transport=nvme
        if [[ $transport == nvme ]]; then
            if ! nvme_supported "$dev"; then
                send_report "$serial" "$dev" SKIPPED 'NVMe controller does not advertise self-test support'
                return 0
            fi
            if nvme_active "$dev"; then
                log "Existing NVMe self-test active on $serial"
                return 2
            fi
            baseline=$(nvme_latest "$dev")
        else
            if active_test "$dev"; then
                log "Existing ATA self-test active on $serial"
                return 2
            fi
            baseline=$(latest_entry "$dev")
        fi
        start=$(date +%s)
        printf '%s\n%s\n%s\npending\n%s\n' "$serial" "$baseline" "$start" "$transport" > "$CURRENT.tmp"
        mv "$CURRENT.tmp" "$CURRENT"
        # Persist 'pending' before issuing a device command.
        if [[ $transport == nvme ]]; then
            test_code=2
            [[ $SMART_TEST_TYPE == short ]] && test_code=1
            if nvme device-self-test "$(nvme_controller "$dev")" --self-test-code="$test_code"; then
                started_ok=true
            else
                started_ok=false
            fi
        elif smartctl -t "$SMART_TEST_TYPE" "$dev"; then
            started_ok=true
        else
            started_ok=false
        fi
        if [[ $started_ok != true ]]; then
            log "Unable to start test on $serial"
            send_report "$serial" "$dev" SKIPPED 'SMART test request rejected or unsupported; see SMART details'
            rm -f "$CURRENT"
            return 1
        fi
        printf '%s\n%s\n%s\nstarted\n%s\n' "$serial" "$baseline" "$start" "$transport" > "$CURRENT.tmp"
        mv "$CURRENT.tmp" "$CURRENT"
        phase=started
        log "Started $SMART_TEST_TYPE test on $serial"
    fi

    while :; do
        dev=$(resolve "$serial") || { log "Drive $serial is missing; preserving state"; return 2; }
        if [[ $transport == nvme ]]; then
            entry=$(nvme_latest "$dev")
            if nvme_active "$dev"; then entry=$baseline; fi
        else
            entry=$(latest_entry "$dev")
            if active_test "$dev"; then entry=$baseline; fi
        fi
        if [[ -n $entry && $entry != "$baseline" ]]; then
            if [[ $transport == nvme ]]; then
                # NVMe dsts: low nibble = result (0 means completed without error),
                # bits 4-7 = test code (1 short, 2 extended).
                status_code=$(jq -r '.dsts // -1' <<< "$entry")
                [[ $status_code =~ ^[0-9]+$ ]] || { log "Unknown NVMe result format"; return 2; }
                test_code=$(( (status_code >> 4) & 15 ))
                result=$(( status_code & 15 ))
                if [[ $SMART_TEST_TYPE == short && $test_code -ne 1 ]] ||
                   [[ $SMART_TEST_TYPE == long && $test_code -ne 2 ]]; then
                    log "Unexpected NVMe test type for $serial"
                    return 2
                fi
                type="NVMe $SMART_TEST_TYPE"
                if (( result == 0 )); then result="Completed without error"; else result="NVMe status code $result"; fi
                passed=false
                [[ $result == 'Completed without error' ]] && passed=true
            else
                type=$(jq -r '.type.string // ""' <<< "$entry")
                result=$(jq -r '.status.string // "unknown"' <<< "$entry")
                if [[ $SMART_TEST_TYPE == long && ${type,,} != *extended* && ${type,,} != *long* ]] ||
                   [[ $SMART_TEST_TYPE == short && ${type,,} != *short* ]]; then
                    log "Unexpected ATA self-test type on $serial: $type"
                    return 2
                fi
                passed=$(jq -r '.status.passed // false' <<< "$entry")
            fi
            if [[ $passed == true ]]; then
                send_report "$serial" "$dev" PASS "$type: $result"
            else
                send_report "$serial" "$dev" FAIL "$type: $result"
            fi
            rm -f "$CURRENT"
            return 0
        fi
        elapsed=$(( $(date +%s) - start ))
        if (( elapsed > MAX_TEST_SECONDS )); then
            if { [[ $transport == nvme ]] && nvme_active "$dev"; } ||
               { [[ $transport != nvme ]] && active_test "$dev"; }; then
                log "Test still running after timeout on $serial; preserving state"
                return 2
            fi
            send_report "$serial" "$dev" INCOMPLETE 'No new self-test log entry before timeout'
            rm -f "$CURRENT"
            return 1
        fi
        # A reboot may have interrupted the firmware test. We don't restart it
        # automatically because that could overlap another test or hide a fault.
        log "Waiting for new $SMART_TEST_TYPE result: $serial ($elapsed seconds elapsed)"
        sleep "$POLL_INTERVAL"
    done
}

if [[ $MODE == resume && ! -f $RUN ]]; then
    log 'No interrupted run to resume'
    exit 0
fi
if [[ $MODE == scheduled && ! -f $RUN ]]; then
    log 'Starting monthly SMART run'
    # Build the queue BEFORE marking the run active.
    : > "$QUEUE.tmp"
    while IFS=$'\t' read -r serial dev transport rotational model; do
        if [[ $transport != nvme && $INCLUDE_HDD != true ]]; then
            continue
        fi
        if [[ $SMART_TEST_TYPE == none ]]; then
            send_report "$serial" "$dev" SNAPSHOT 'SMART health snapshot (no self-test)'
        elif [[ $transport == nvme ]]; then
            printf '%s\n' "$serial" >> "$QUEUE.tmp"
        elif [[ $INCLUDE_HDD == true && $rotational == 1 ]]; then
            printf '%s\n' "$serial" >> "$QUEUE.tmp"
        fi
    done < <(discover)
    mv "$QUEUE.tmp" "$QUEUE"
    : > "$DONE"
    date -Is > "$RUN"
fi

[[ -f $QUEUE && -f $DONE ]] || die 'Incomplete state files; inspect /state before retrying'
# Complete the interrupted test first. This also prevents skipping it when
# device names change after a reboot.
if [[ -f $CURRENT ]]; then
    serial=$(head -n 1 "$CURRENT")
    process_hdd "$serial" || rc=$?
    if [[ -f $CURRENT ]]; then die "Unresolved test on $serial; will retry after reboot"; fi
    grep -Fxq "$serial" "$DONE" || printf '%s\n' "$serial" >> "$DONE"
fi
while IFS= read -r serial; do
    [[ -n $serial ]] || continue
    grep -Fxq "$serial" "$DONE" && continue
    rc=0
    process_hdd "$serial" || rc=$?
    if [[ -f $CURRENT || $rc -eq 2 ]]; then
        die "Cannot safely advance past $serial; state retained"
    fi
    printf '%s\n' "$serial" >> "$DONE"
done < "$QUEUE"
send_raid_report
rm -f "$RUN" "$QUEUE" "$DONE" "$CURRENT"
log 'Monthly SMART run complete'
