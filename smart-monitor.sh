#!/usr/bin/env bash
# Simple SMART monitoring: test, wait, report, forget.
set -Eeuo pipefail
STATE_DIR=${STATE_DIR:-/state}
SMART_TEST_TYPE=${SMART_TEST_TYPE:-long}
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
log() { printf '%s [SMART] %s\n' "$(date -Is)" "$*" >&2; }
fail() { log "ERROR: $*"; exit 1; }
[[ $SMART_TEST_TYPE =~ ^(none|short|long)$ ]] || fail 'SMART_TEST_TYPE must be none, short or long'
[[ $MODE =~ ^(scheduled|resume)$ ]] || fail 'Mode must be scheduled or resume'
mkdir -p "$STATE_DIR"
QUEUE=$STATE_DIR/queue
ACTIVE=$STATE_DIR/active
save() { local path=$1; shift; printf '%s\n' "$@" > "$path.tmp"; mv -f "$path.tmp" "$path"; }

# Avoid hanging forever on an external command. SMART exit codes may be
# nonzero even when usable JSON is returned, so callers inspect output.
smart_json() { timeout 30 smartctl -j -a "$1" 2>/dev/null || true; }
nvme_log() { timeout 30 nvme self-test-log "$1" -o json 2>/dev/null; }

# Output: kind|serial|device; the serial is used to rediscover devices after reboot.
discover() {
  local sys name path kind rotational json serial
  for sys in /sys/block/sd* /sys/block/nvme*n*; do
    [[ -e $sys/device ]] || continue
    name=${sys##*/}
    path=$(readlink -f "$sys/device")
    [[ $path == *'/usb'* && $INCLUDE_USB != true ]] && continue
    if [[ $name == nvme* ]]; then
      [[ $INCLUDE_NVME == true ]] || continue
      kind=nvme
    else
      [[ $INCLUDE_HDD == true ]] || continue
      rotational=$(cat "$sys/queue/rotational" 2>/dev/null || echo 0)
      [[ $rotational == 1 ]] || continue
      kind=ata
    fi
    json=$(timeout 30 smartctl -j -i "/dev/$name" 2>/dev/null || true)
    serial=$(jq -r '.serial_number // empty' <<< "$json" 2>/dev/null || true)
    [[ -n $serial ]] && printf '%s|%s|%s\n' "$kind" "$serial" "/dev/$name"
  done
}
resolve() {
  local kind=$1 serial=$2 k s d
  while IFS='|' read -r k s d; do
    [[ $k == "$kind" && $s == "$serial" ]] && { printf '%s' "$d"; return 0; }
  done < <(discover)
  return 1
}
email() {
  local subject=$1 body=$2
  { printf 'From: %s\nTo: %s\nSubject: %s\nContent-Type: text/plain; charset=UTF-8\n\n' "$MAIL_FROM" "$MAIL_TO" "$subject"
    printf '%s\n' "$body"; } | timeout 60 msmtp --host="$SMTP_HOST" --port="$SMTP_PORT" --auth=off --tls=on --tls-starttls=on --from="$MAIL_FROM" "$MAIL_TO"
}
health() {
  local kind=$1 json=$2
  if ! jq -e . >/dev/null 2>&1 <<< "$json"; then echo 'WARNING|SMART data unavailable'; return; fi
  if jq -e '.smart_status.passed == false' <<< "$json" >/dev/null 2>&1; then echo 'CRITICAL|SMART health check failed'; return; fi
  if [[ $kind == nvme ]]; then
    if jq -e '(.nvme_smart_health_information_log.critical_warning // 0) != 0 or (.nvme_smart_health_information_log.media_errors // 0) != 0 or ((.nvme_smart_health_information_log.available_spare // 100) < (.nvme_smart_health_information_log.available_spare_threshold // 0))' <<< "$json" >/dev/null 2>&1; then
      echo 'WARNING|NVMe health counters require attention'; return
    fi
  else
    if jq -e '[.ata_smart_attributes.table[]? | select(.id == 5 or .id == 197 or .id == 198) | (.raw.value // 0)] | any(. > 0)' <<< "$json" >/dev/null 2>&1; then
      echo 'WARNING|HDD reports concerning sector counters'; return
    fi
  fi
  echo 'OK|No immediate SMART warnings detected'
}
report() {
  local kind=$1 serial=$2 dev=$3 result=$4 detail=$5 json summary level reason body
  json=$(smart_json "$dev")
  summary=$(health "$kind" "$json")
  level=${summary%%|*}; reason=${summary#*|}
  case $result in
    FAIL) level=CRITICAL; reason='Self-test failed' ;;
    INCOMPLETE) [[ $level == CRITICAL ]] || level=WARNING; reason='Self-test result could not be confirmed' ;;
    SKIPPED) reason="Self-test unsupported; health snapshot only. $reason" ;;
    SNAPSHOT) reason="Health snapshot only. $reason" ;;
  esac
  body=$(printf 'SUMMARY: %s - %s\nSelf-test: %s\nDrive: %s\nSerial: %s\n\n=== Test details ===\n%s\n\n=== SMART details ===\n' "$level" "$reason" "$result" "$dev" "$serial" "$detail"; timeout 30 smartctl -a "$dev" 2>&1 || true)
  email "[NAS SMART] $level - $serial" "$body"
  log "Reported $serial: $result ($level)"
}

nvme_supported() {
  local id oacs
  id=$(timeout 30 nvme id-ctrl "$1" -o json 2>/dev/null) || return 1
  oacs=$(jq -r '.oacs // empty' <<< "$id")
  [[ $oacs =~ ^[0-9]+$ ]] && (( (oacs & 16) != 0 ))
}
# nvme-cli 2.x uses descriptive JSON keys. The newest record is first.
nvme_status() {
  jq -r '[."Current Device Self-Test Operation" // .current_operation // -1,
          ((."List of Valid Reports" // .result // [])[0]."Self test code" // 0),
          ((."List of Valid Reports" // .result // [])[0]."Self test result" // -1)] | @tsv' <<< "$1"
}
# Only read an already-started test. Never initiate another test in resume mode.
wait_nvme() {
  local dev=$1 expected=$2 raw op code outcome deadline=$((SECONDS + 86400))
  while (( SECONDS < deadline )); do
    raw=$(nvme_log "$dev") || { echo INCOMPLETE; return; }
    read -r op code outcome < <(nvme_status "$raw")
    log "NVMe $dev: operation=$op, latest-code=$code, result=$outcome"
    [[ $op =~ ^[0-9]+$ ]] || { echo INCOMPLETE; return; }
    if (( op == 0 )); then
      if [[ $code == "$expected" && $outcome =~ ^[0-9]+$ ]]; then
        (( outcome == 0 )) && echo PASS || echo FAIL
      else echo INCOMPLETE; fi
      return
    fi
    sleep "$POLL_INTERVAL"
  done
  echo INCOMPLETE
}
wait_ata() {
  local dev=$1 test=$2 start_hours=$3 json status record type passed hours deadline=$((SECONDS + 172800))
  while (( SECONDS < deadline )); do
    json=$(smart_json "$dev")
    status=$(jq -r '.ata_smart_data.self_test.status.string // "unknown"' <<< "$json" 2>/dev/null || echo unknown)
    log "ATA $dev: $status"
    if [[ ${status,,} == *'in progress'* ]]; then sleep "$POLL_INTERVAL"; continue; fi
    record=$(jq -c '.ata_smart_self_test_log.standard.table[0] // empty' <<< "$json" 2>/dev/null || true)
    type=$(jq -r '.type.string // ""' <<< "$record" 2>/dev/null || true)
    passed=$(jq -r '.status.passed // false' <<< "$record" 2>/dev/null || true)
    hours=$(jq -r '.lifetime_hours // -1' <<< "$record" 2>/dev/null || true)
    if [[ $hours =~ ^[0-9]+$ && $hours -ge $start_hours ]] &&
       { [[ $test == short && $type == *Short* ]] || [[ $test == long && ( $type == *Extended* || $type == *Long* ) ]]; }; then
      [[ $passed == true ]] && echo PASS || echo FAIL
    else echo INCOMPLETE; fi
    return
  done
  echo INCOMPLETE
}
process() {
  local kind=$1 serial=$2 test=$3 phase=$4 start_hours=$5 dev controller raw op code result detail
  dev=$(resolve "$kind" "$serial") || { log "Missing drive $serial"; return 1; }
  if [[ $test == none ]]; then report "$kind" "$serial" "$dev" SNAPSHOT 'No self-test requested'; return; fi
  if [[ $kind == nvme ]]; then
    controller=${dev%n1}
    if ! nvme_supported "$controller"; then report "$kind" "$serial" "$dev" SKIPPED 'NVMe self-test unsupported'; return; fi
    code=1; [[ $test == long ]] && code=2
    if [[ $phase == pending ]]; then
      raw=$(nvme_log "$controller") || { report "$kind" "$serial" "$dev" INCOMPLETE 'Cannot read NVMe log'; return; }
      read -r op _ < <(nvme_status "$raw")
      [[ $op == 0 ]] || { report "$kind" "$serial" "$dev" INCOMPLETE 'Another NVMe test already active'; return; }
      save "$ACTIVE" "$kind|$serial|$test|starting|0"
      log "Starting NVMe $test test on $serial"
      if ! timeout 45 nvme device-self-test "$controller" -s "$code" >/dev/null 2>&1; then
        report "$kind" "$serial" "$dev" INCOMPLETE 'Test start failed'; return
      fi
      save "$ACTIVE" "$kind|$serial|$test|running|0"
    else
      log "Resuming NVMe test for $serial without restarting"
    fi
    result=$(wait_nvme "$controller" "$code")
    detail=$(timeout 30 nvme self-test-log "$controller" 2>&1 || true)
  else
    if [[ $phase == pending ]]; then
      raw=$(smart_json "$dev")
      start_hours=$(jq -r '.power_on_time.hours // 0' <<< "$raw" 2>/dev/null || echo 0)
      save "$ACTIVE" "$kind|$serial|$test|starting|$start_hours"
      log "Starting ATA $test test on $serial"
      if ! timeout 45 smartctl -t "$test" "$dev" >/dev/null 2>&1; then
        report "$kind" "$serial" "$dev" INCOMPLETE 'Test start failed'; return
      fi
      save "$ACTIVE" "$kind|$serial|$test|running|$start_hours"
    else log "Resuming ATA test for $serial without restarting"; fi
    result=$(wait_ata "$dev" "$test" "$start_hours")
    detail=$(timeout 30 smartctl -l selftest "$dev" 2>&1 || true)
  fi
  report "$kind" "$serial" "$dev" "$result" "$detail"
}
raid_report() {
  [[ $INCLUDE_RAID == true ]] || return 0
  local arrays md body level=OK
  arrays=$(awk '/^md[0-9]+[[:space:]]*:/ {print $1}' /proc/mdstat)
  body=$(cat /proc/mdstat)
  if [[ -n $arrays ]]; then
    while read -r md; do body+=$'\n\n'; body+=$(timeout 30 mdadm --detail "/dev/$md" 2>&1 || true); done <<< "$arrays"
    if grep -Eq '\[[U_]*_[U_]*\]' /proc/mdstat || grep -Eiq 'State :.*(degraded|failed)' <<< "$body"; then level=CRITICAL; fi
  else body="No Linux MD arrays discovered."$'\n'"$body"; fi
  email "[NAS RAID] $level" "$(printf 'SUMMARY: %s - Linux software RAID status\n\n%s' "$level" "$body")"
  log "Reported RAID: $level"
}
if [[ $MODE == scheduled ]]; then
  [[ ! -e $QUEUE && ! -e $ACTIVE ]] || fail 'Unfinished run exists: use resume'
  mapfile -t disks < <(discover)
  entries=()
  for disk in "${disks[@]}"; do IFS='|' read -r kind serial dev <<< "$disk"; entries+=("$kind|$serial|$SMART_TEST_TYPE"); done
  if (( ${#entries[@]} )); then save "$QUEUE" "${entries[@]}"; else : > "$QUEUE"; fi
else
  [[ -e $QUEUE || -e $ACTIVE ]] || { log 'Nothing to resume'; exit 0; }
fi
if [[ -s $ACTIVE ]]; then
  IFS='|' read -r kind serial test phase hours < "$ACTIVE"
  if [[ $phase == starting ]]; then
    dev=$(resolve "$kind" "$serial" || true)
    if [[ -n $dev ]]; then report "$kind" "$serial" "$dev" INCOMPLETE 'Interrupted during test submission; not restarted'; fi
  else
    process "$kind" "$serial" "$test" running "$hours"
  fi
  rm -f "$ACTIVE"
  if [[ -s $QUEUE ]]; then sed -i '1d' "$QUEUE"; fi
fi
while [[ -s $QUEUE ]]; do
  IFS='|' read -r kind serial test < "$QUEUE"
  process "$kind" "$serial" "$test" pending 0
  rm -f "$ACTIVE"
  sed -i '1d' "$QUEUE"
done
raid_report
rm -f "$QUEUE" "$ACTIVE"
log 'Monitoring run finished'
