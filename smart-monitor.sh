#!/usr/bin/env bash
# SMART monitor: sequential tests, one report per drive, one RAID report.
set -Eeuo pipefail

STATE_DIR=${STATE_DIR:-/state}
SMART_TEST_TYPE=${SMART_TEST_TYPE:-long}  # long | short | none
INCLUDE_HDD=${INCLUDE_HDD:-true}
INCLUDE_NVME=${INCLUDE_NVME:-true}
INCLUDE_USB=${INCLUDE_USB:-false}
INCLUDE_RAID=${INCLUDE_RAID:-true}
POLL_INTERVAL=${POLL_INTERVAL:-60}
SMTP_HOST=${SMTP_HOST:-smtp.host.com}
SMTP_PORT=${SMTP_PORT:-25}
MAIL_FROM=${MAIL_FROM:-nas@home.com}
MAIL_TO=${MAIL_TO:-admin@home.com}
MODE=${1:-scheduled}

log() { printf '%s [SMART] %s\n' "$(date -Is)" "$*"; }
fail() { log "ERROR: $*" >&2; exit 1; }
[[ $SMART_TEST_TYPE == long || $SMART_TEST_TYPE == short || $SMART_TEST_TYPE == none ]] || fail 'SMART_TEST_TYPE must be long, short or none'
[[ $MODE == scheduled || $MODE == resume ]] || fail 'Mode must be scheduled or resume'
[[ $POLL_INTERVAL =~ ^[0-9]+$ ]] && (( POLL_INTERVAL >= 10 )) || fail 'POLL_INTERVAL must be at least 10 seconds'
# Bind /state to persistent host storage to enable reboot recovery.
mkdir -p "$STATE_DIR"
QUEUE="$STATE_DIR/queue"
ACTIVE="$STATE_DIR/active"

# Atomic state writes. A queue entry is: kind|serial|test_type.
write_state() { local target=$1; shift; printf '%s\n' "$@" > "${target}.tmp"; mv -f "${target}.tmp" "$target"; }

# Resolve by serial at every step: /dev/sdX and NVMe indices can change.
discover() {
  local sys name path kind json serial transport rotational
  for sys in /sys/block/sd* /sys/block/nvme*n*; do
    [[ -e $sys/device ]] || continue
    name=${sys##*/}; path=$(readlink -f "$sys/device")
    [[ $path == *'/usb'* ]] && [[ $INCLUDE_USB != true ]] && continue
    if [[ $name == nvme* ]]; then
      [[ $INCLUDE_NVME == true ]] || continue
      kind=nvme
    else
      [[ $INCLUDE_HDD == true ]] || continue
      rotational=$(cat "$sys/queue/rotational" 2>/dev/null || echo 0)
      [[ $rotational == 1 ]] || continue
      kind=ata
    fi
    json=$(smartctl -j -i "/dev/$name" 2>/dev/null || true)
    serial=$(jq -r '.serial_number // empty' <<< "$json" 2>/dev/null || true)
    [[ -n $serial ]] || { log "Skipping /dev/$name: no serial" >&2; continue; }
    printf '%s|%s|%s\n' "$kind" "$serial" "/dev/$name"
  done
}

resolve_device() {
  local kind=$1 serial=$2 row
  while IFS='|' read -r k s d; do
    if [[ $k == "$kind" && $s == "$serial" ]]; then printf '%s' "$d"; return 0; fi
  done < <(discover)
  return 1
}

# msmtp takes the message from stdin; --tls-starttls=on uses STARTTLS.
mail_report() {
  local subject=$1 body=$2
  { printf 'From: %s\nTo: %s\nSubject: %s\nContent-Type: text/plain; charset=UTF-8\n\n' "$MAIL_FROM" "$MAIL_TO" "$subject"
    printf '%s\n' "$body"; } | msmtp --host="$SMTP_HOST" --port="$SMTP_PORT" --auth=off --tls=on --tls-starttls=on --from="$MAIL_FROM" "$MAIL_TO"
}

health_summary() {
  local kind=$1 data=$2 status=OK reason='No immediate SMART warnings detected.'
  if [[ $(jq -r '.smart_status.passed == false' <<< "$data" 2>/dev/null) == true ]]; then
    status=CRITICAL; reason='SMART overall health assessment failed.'
  elif [[ $kind == nvme ]]; then
    if jq -e '(.nvme_smart_health_information_log.critical_warning // 0) != 0 or (.nvme_smart_health_information_log.media_errors // 0) != 0 or ((.nvme_smart_health_information_log.available_spare // 100) < (.nvme_smart_health_information_log.available_spare_threshold // 0))' <<< "$data" >/dev/null 2>&1; then
      status=WARNING; reason='NVMe health counters require attention.'
    fi
  else
    if jq -e '[.ata_smart_attributes.table[]? | select(.id == 5 or .id == 197 or .id == 198) | (.raw.value // 0)] | any(. > 0)' <<< "$data" >/dev/null 2>&1; then
      status=WARNING; reason='HDD reports reallocated, pending or uncorrectable sectors.'
    fi
  fi
  printf '%s|%s' "$status" "$reason"
}

# Return current operation and newest valid record from the standard NVMe log.
# nvme-cli 2.x emits descriptive JSON keys, not .result[0].dsts.
nvme_log() { nvme self-test-log "$1" -o json 2>/dev/null; }
nvme_operation() { jq -r '."Current Device Self-Test Operation" // .current_operation // empty' <<< "$1"; }
nvme_record() {
  jq -c '(."List of Valid Reports" // .result // []) | map(select((."Self test code" // .stc // 0) != 0)) | .[0] // empty' <<< "$1"
}
nvme_supported() {
  local id oacs
  id=$(nvme id-ctrl "$1" -o json 2>/dev/null) || return 1
  oacs=$(jq -r '.oacs // empty' <<< "$id")
  [[ $oacs =~ ^[0-9]+$ ]] && (( (oacs & 16) != 0 ))
}

# Only call this after the test-start command succeeded. If completion cannot
# be established, do NOT treat an old success as a new PASS.
wait_ata() {
  local dev=$1 started=$2 expected=$3 status json record type outcome hours
  while :; do
    json=$(smartctl -j -a "$dev" 2>/dev/null || true)
    status=$(jq -r '.ata_smart_data.self_test.status.string // "unknown"' <<< "$json" 2>/dev/null || echo unknown)
    if [[ ${status,,} == *'in progress'* ]]; then sleep "$POLL_INTERVAL"; continue; fi
    record=$(jq -c '.ata_smart_self_test_log.standard.table[0] // empty' <<< "$json" 2>/dev/null || true)
    type=$(jq -r '.type.string // ""' <<< "$record" 2>/dev/null || true)
    outcome=$(jq -r '.status.passed // false' <<< "$record" 2>/dev/null || true)
    hours=$(jq -r '.lifetime_hours // -1' <<< "$record" 2>/dev/null || true)
    # Firmware lifetime hours are coarse; this guard only excludes older hours.
    if [[ -n $record && ( ( $expected == long && ( $type == *Extended* || $type == *Long* ) ) || ( $expected == short && $type == *Short* ) ) && $hours =~ ^[0-9]+$ && $hours -ge $started ]]; then
      [[ $outcome == true ]] && echo PASS || echo FAIL
    else echo INCOMPLETE; fi
    return
  done
}

wait_nvme() {
  local dev=$1 expected=$2 saw_running=$3 raw op rec code result
  while :; do
    raw=$(nvme_log "$dev") || { echo INCOMPLETE; return; }
    op=$(nvme_operation "$raw")
    [[ $op =~ ^[0-9]+$ ]] || { echo INCOMPLETE; return; }
    if (( op != 0 )); then saw_running=true; sleep "$POLL_INTERVAL"; continue; fi
    rec=$(nvme_record "$raw")
    code=$(jq -r '."Self test code" // .stc // 0' <<< "$rec" 2>/dev/null || echo 0)
    result=$(jq -r '."Self test result" // .dsts // -1' <<< "$rec" 2>/dev/null || echo -1)
    # A completed log entry alone cannot prove freshness after an interruption.
    if [[ $saw_running == true && $code == "$expected" && $result =~ ^[0-9]+$ ]]; then
      (( result == 0 )) && echo PASS || echo FAIL
    else echo INCOMPLETE; fi
    return
  done
}

report_disk() {
  local kind=$1 serial=$2 dev=$3 result=$4 detail=$5 json summary level reason body
  json=$(smartctl -j -a "$dev" 2>/dev/null || true)
  if ! jq -e . >/dev/null 2>&1 <<< "$json"; then
    level=WARNING; reason='Could not read SMART health information.'
  else
    summary=$(health_summary "$kind" "$json"); level=${summary%%|*}; reason=${summary#*|}
  fi
  case "$result" in
    FAIL) level=CRITICAL; reason='Self-test failed. Review the detailed report.' ;;
    INCOMPLETE) [[ $level == CRITICAL ]] || level=WARNING; reason='Self-test outcome could not be confirmed.' ;;
    SKIPPED) reason="Self-test unsupported; health snapshot only. $reason" ;;
    SNAPSHOT) reason="Health snapshot only; no self-test requested. $reason" ;;
  esac
  body=$(printf 'SUMMARY: %s - %s\nSelf-test: %s\nDrive: %s\nSerial: %s\n\n=== Self-test details ===\n%s\n\n=== SMART details ===\n' "$level" "$reason" "$result" "$dev" "$serial" "$detail"; smartctl -a "$dev" 2>&1 || true)
  mail_report "[NAS SMART] $level - $serial" "$body"
  log "Reported $serial: $result ($level)"
}

process_drive() {
  local kind=$1 serial=$2 test=$3 phase=$4 dev raw op supported=false result=INCOMPLETE detail='' hours=0 code
  dev=$(resolve_device "$kind" "$serial") || { log "Drive missing: $serial"; return 1; }
  if [[ $test == none ]]; then
    report_disk "$kind" "$serial" "$dev" SNAPSHOT 'No test requested.'; return
  fi
  if [[ $kind == nvme ]]; then
    dev=${dev%n1} # namespace to controller
    if ! nvme_supported "$dev"; then
      report_disk "$kind" "$serial" "$dev" SKIPPED 'NVMe device self-test not supported.'; return
    fi
    code=1; [[ $test == long ]] && code=2
    if [[ $phase == pending ]]; then
      raw=$(nvme_log "$dev") || { report_disk "$kind" "$serial" "$dev" INCOMPLETE 'Cannot read NVMe self-test log.'; return; }
      op=$(nvme_operation "$raw")
      [[ $op == 0 ]] || { report_disk "$kind" "$serial" "$dev" INCOMPLETE 'Another NVMe test is active.'; return; }
      # Save state before starting, so reboot recovery does not start it twice.
      write_state "$ACTIVE" "$kind|$serial|$test|starting|0"
      if ! nvme device-self-test "$dev" -s "$code" >/dev/null 2>&1; then
        report_disk "$kind" "$serial" "$dev" INCOMPLETE 'NVMe test-start command failed.'; return
      fi
      write_state "$ACTIVE" "$kind|$serial|$test|running|0"
      # A fresh test should become observable as running; if too quick to
      # observe, conservatively report INCOMPLETE rather than a stale PASS.
    fi
    raw=$(nvme_log "$dev" 2>/dev/null || true)
    op=$(nvme_operation "$raw")
    supported=false; [[ $op =~ ^[0-9]+$ && $op != 0 ]] && supported=true
    result=$(wait_nvme "$dev" "$code" "$supported")
    detail=$(nvme self-test-log "$dev" 2>&1 || true)
  else
    if [[ $phase == pending ]]; then
      raw=$(smartctl -j -a "$dev" 2>/dev/null || true)
      hours=$(jq -r '.power_on_time.hours // 0' <<< "$raw" 2>/dev/null || echo 0)
      write_state "$ACTIVE" "$kind|$serial|$test|starting|$hours"
      if ! smartctl -t "$test" "$dev" >/dev/null 2>&1; then
        report_disk "$kind" "$serial" "$dev" INCOMPLETE 'ATA test-start command failed.'; return
      fi
      write_state "$ACTIVE" "$kind|$serial|$test|running|$hours"
    else
      hours=$phase # recovery supplies the saved start hour
    fi
    result=$(wait_ata "$dev" "$hours" "$test")
    detail=$(smartctl -l selftest "$dev" 2>&1 || true)
  fi
  report_disk "$kind" "$serial" "$dev" "$result" "$detail"
}

raid_report() {
  [[ $INCLUDE_RAID == true ]] || return 0
  local arrays md body level=OK
  arrays=$(awk '/^md[0-9]+[[:space:]]*:/ {print $1}' /proc/mdstat)
  body="$(cat /proc/mdstat)"
  if [[ -z $arrays ]]; then
    body="No Linux MD arrays discovered.\n\n$body"
  else
    while read -r md; do
      body+=$'\n\n'; body+=$(mdadm --detail "/dev/$md" 2>&1 || true)
    done <<< "$arrays"
    if grep -Eq '\[[U_]*_[U_]*\]' /proc/mdstat || grep -Eq 'State :.*(degraded|failed)' <<< "$body"; then level=CRITICAL; fi
  fi
  mail_report "[NAS RAID] $level" "SUMMARY: $level - Linux software RAID status\n\n$body"
}

if [[ $MODE == scheduled ]]; then
  if [[ -e $QUEUE || -e $ACTIVE ]]; then fail 'An unfinished run exists; use resume'; fi
  mapfile -t disks < <(discover)
  lines=()
  for disk in "${disks[@]}"; do
    IFS='|' read -r kind serial dev <<< "$disk"
    lines+=("$kind|$serial|$SMART_TEST_TYPE")
  done
  write_state "$QUEUE" "${lines[@]}"
else
  if [[ ! -e $QUEUE && ! -e $ACTIVE ]]; then log 'Nothing to resume'; exit 0; fi
fi

# An active drive is resumed before advancing the queue.
if [[ -s $ACTIVE ]]; then
  IFS='|' read -r kind serial test phase start < "$ACTIVE"
  if [[ $phase == starting ]]; then
    # The start command may or may not have reached the controller.
    # Never submit a second test blindly after a reboot.
    dev=$(resolve_device "$kind" "$serial" || true)
    [[ -n $dev ]] && report_disk "$kind" "$serial" "$dev" INCOMPLETE 'Interrupted while starting a test; not restarted automatically.' || log "Missing $serial"
  else
    if [[ $kind == ata ]]; then process_drive "$kind" "$serial" "$test" "$start" || log "Failed to resume $serial"
    else process_drive "$kind" "$serial" "$test" running || log "Failed to resume $serial"; fi
  fi
  rm -f "$ACTIVE"
  # Queue still contains the active item; remove it below.
  if [[ -s $QUEUE ]]; then sed -i '1d' "$QUEUE"; fi
fi

while [[ -s $QUEUE ]]; do
  IFS='|' read -r kind serial test < "$QUEUE"
  # Process the current item; do not silently lose the rest on a failure.
  if ! process_drive "$kind" "$serial" "$test" pending; then log "Unable to process $serial"; fi
  rm -f "$ACTIVE"
  sed -i '1d' "$QUEUE"
done
raid_report
rm -f "$QUEUE" "$ACTIVE"
log 'Monitoring run finished'
