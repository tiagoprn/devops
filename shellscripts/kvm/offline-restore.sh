#!/usr/bin/env bash
# =============================================================================
# offline-restore.sh - restore a KVM VM from an offline-backup.sh backup
#
# Usage:
#   ./offline-restore.sh [-n <VM_NAME>] [-b <BACKUP_DIR>]
#
# Without -b, fzf selects a backup; without -n and -b, fzf selects among all
# backups under $BACKUP_MOUNT. Without -n but with -b, the VM name is read
# from config.xml.
#
# If the VM is running, the script shuts it down gracefully and waits until it
# is shut off before touching any disk. The VM may also be undefined.
# After a successful restore, fzf asks whether to start the VM now.
# Every disk listed in the backup's
# disks.list is verified, copied to a temporary file in its original directory,
# verified again, and only then swapped in. The previous disk is kept as
# <path>.pre-restore.<timestamp> instead of being overwritten or deleted.
#
# Backups from the older layout (config.xml + disk images, no disks.list) are
# also accepted; their disks come from config.xml and have no stored checksums.
# =============================================================================

set -euo pipefail

readonly SCRIPT_NAME="${0##*/}"
readonly BACKUP_MOUNT="${BACKUP_MOUNT:-/media/temp}"
readonly VIRSH_URI="qemu:///system"
readonly SPACE_RESERVE_KB=102400
readonly SHUTDOWN_TIMEOUT_SECONDS=120
readonly SHUTDOWN_POLL_SECONDS=5

virsh_cmd() {
    sudo virsh -c "$VIRSH_URI" "$@"
}

usage() {
    printf 'Usage: %s [-n <VM_NAME>] [-b <BACKUP_DIR>]\n' "$SCRIPT_NAME"
    printf 'Without -b, fzf selects a backup directory.\n'
    printf 'Example: %s -n centos7-02 -b /media/temp/centos7-02/20261218.093000.initial\n' \
        "$SCRIPT_NAME"
}

log_info() {
    printf '==> %s\n' "$*"
}

log_ok() {
    printf 'OK: %s\n' "$*"
}

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

# Prints the console line for the next numbered step.
log_step() {
    step_current=$((step_current + 1))
    log_info "[$step_current/$step_total] $*"
}

# Formats a duration in whole seconds as 35s, 7m36s or 1h02m05s.
format_duration() {
    local seconds="$1"
    if ((seconds < 60)); then
        printf '%ds' "$seconds"
    elif ((seconds < 3600)); then
        printf '%dm%02ds' "$((seconds / 60))" "$((seconds % 60))"
    else
        printf '%dh%02dm%02ds' "$((seconds / 3600))" "$(((seconds % 3600) / 60))" "$((seconds % 60))"
    fi
}

# Appends one line to the restore report; disables writing on first failure.
report_write() {
    local line="$1"
    [[ -n "$report_file" ]] || return 0
    if ! printf '%s\n' "$line" >> "$report_file"; then
        printf 'WARNING: cannot write report to %s\n' "$report_file" >&2
        report_file=""
    fi
}

# Appends the per-run header block to the restore report.
report_header() {
    local started_human
    started_human="$(date -d "@$report_start_epoch" '+%Y-%m-%d %H:%M:%S')"
    report_write ""
    report_write "== offline-restore report =="
    report_write "vm: $vm_name"
    report_write "backup: $backup_dir"
    report_write "restore: $report_run_stamp"
    report_write "started: $started_human"
    report_write ""
    report_write "$(printf '%-15s %-30s %-19s %-19s %s' 'step' 'detail' 'started' 'ended' 'duration')"
}

# Starts timing a report step. Args: $1 = step name, $2 = detail.
report_begin() {
    report_step_name="$1"
    report_step_detail="${2:-}"
    report_step_start_epoch="$(date +%s)"
}

# Ends the current step and appends its report line.
report_end() {
    local end_epoch start_human end_human duration
    end_epoch="$(date +%s)"
    start_human="$(date -d "@$report_step_start_epoch" '+%Y-%m-%d %H:%M:%S')"
    end_human="$(date -d "@$end_epoch" '+%Y-%m-%d %H:%M:%S')"
    duration="$(format_duration $((end_epoch - report_step_start_epoch)))"
    report_write "$(printf '%-15s %-30s %-19s %-19s %s' \
        "$report_step_name" "$report_step_detail" "$start_human" "$end_human" "$duration")"
}

# Appends the total restore duration row.
report_total() {
    local end_epoch start_human end_human duration
    end_epoch="$(date +%s)"
    start_human="$(date -d "@$report_start_epoch" '+%Y-%m-%d %H:%M:%S')"
    end_human="$(date -d "@$end_epoch" '+%Y-%m-%d %H:%M:%S')"
    duration="$(format_duration $((end_epoch - report_start_epoch)))"
    report_write "$(printf '%-15s %-30s %-19s %-19s %s' \
        'total' "$vm_name @ $report_run_stamp" "$start_human" "$end_human" "$duration")"
}

# Stops the VM if it is not already shut off and waits for the stopped state.
# Args: $1 = VM name. Returns 1 on shutdown failure or timeout.
stop_vm_if_running() {
    local vm="$1"
    local state
    local deadline=$((SECONDS + SHUTDOWN_TIMEOUT_SECONDS))
    if ! state="$(virsh_cmd domstate "$vm")"; then
        return 1
    fi
    [[ "$state" == "shut off" ]] && return 0
    local answer
    if ! command -v fzf > /dev/null 2>&1; then
        log_info "fzf is required to confirm shutdown of '$vm'"
        return 1
    fi
    if ! answer="$(
        printf 'No\nYes\n' | fzf --prompt "VM '$vm' is in state '$state'; shut it down now? "
    )"; then
        answer="No"
    fi
    if [[ "$answer" != "Yes" ]]; then
        log_info "Shutdown of '$vm' declined"
        return 1
    fi
    log_info "VM '$vm' is in state '$state'; shutting it down..."
    if ! virsh_cmd shutdown "$vm"; then
        return 1
    fi
    log_info "Waiting up to ${SHUTDOWN_TIMEOUT_SECONDS}s for '$vm' to shut off..."
    while ((SECONDS < deadline)); do
        if ! state="$(virsh_cmd domstate "$vm")"; then
            return 1
        fi
        if [[ "$state" == "shut off" ]]; then
            log_ok "VM '$vm' is shut off"
            return 0
        fi
        sleep "$SHUTDOWN_POLL_SECONDS"
    done
    return 1
}

select_backup_with_fzf() {
    local backups_root="$1"
    local selected
    command -v fzf > /dev/null 2>&1 || die "Missing -b parameter and fzf is not installed"
    [[ -d "$backups_root" ]] || die "Backups directory not found: $backups_root"
    if ! selected="$(
        find "$backups_root" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -r |
            fzf --prompt "Select backup in $backups_root: "
    )"; then
        die "No backup selected"
    fi
    [[ -n "$selected" ]] || die "No backup selected"
    printf '%s/%s\n' "$backups_root" "$selected"
}

select_any_backup_with_fzf() {
    local selected
    command -v fzf > /dev/null 2>&1 || die "Missing -n and -b parameters and fzf is not installed"
    if ! selected="$(
        find "$BACKUP_MOUNT" -mindepth 2 -maxdepth 2 -type d 2> /dev/null |
            while IFS= read -r dir; do
                [[ -f "$dir/config.xml" ]] || continue
                printf '%s\n' "${dir#"$BACKUP_MOUNT"/}"
            done | sort -r | fzf --prompt 'Select VM backup to restore: '
    )"; then
        die "No backup selected"
    fi
    [[ -n "$selected" ]] || die "No backup selected"
    printf '%s\n' "$selected"
}

restore_started=false
cleanup_on_error() {
    local exit_code=$?
    if ((exit_code != 0)) && $restore_started; then
        printf 'ERROR: restore incomplete; any .pre-restore.* files remain the original disks\n' >&2
    fi
    exit "$exit_code"
}
trap cleanup_on_error EXIT

vm_name=""
backup_dir=""
report_file=""
report_run_stamp=""
report_start_epoch=0
step_current=0
step_total=0
report_step_name=""
report_step_detail=""
report_step_start_epoch=0

while getopts ':n:b:h' option; do
    case "$option" in
    n) vm_name="$OPTARG" ;;
    b) backup_dir="$OPTARG" ;;
    h)
        usage
        exit 0
        ;;
    :) die "Option -$OPTARG requires an argument" ;;
    \?)
        usage >&2
        die "Unknown option: -$OPTARG"
        ;;
    esac
done

if [[ -z "$vm_name" && -z "$backup_dir" ]]; then
    selected_backup="$(select_any_backup_with_fzf)"
    vm_name="${selected_backup%%/*}"
    backup_dir="${BACKUP_MOUNT}/${selected_backup}"
elif [[ -z "$backup_dir" ]]; then
    backup_dir="$(select_backup_with_fzf "${BACKUP_MOUNT}/${vm_name}")"
elif [[ -z "$vm_name" ]]; then
    [[ -d "$backup_dir" ]] || die "Backup directory not found: $backup_dir"
    [[ -f "$backup_dir/config.xml" ]] || die "Backup is missing config.xml: $backup_dir"
    vm_name="$(sed -nE 's|.*<name>([^<]+)</name>.*|\1|p' "$backup_dir/config.xml" | head -1)"
    [[ -n "$vm_name" ]] || die "Could not derive VM name from $backup_dir/config.xml; pass -n"
fi
[[ -n "$vm_name" ]] || die "Missing -n parameter"
[[ -n "$backup_dir" ]] || die "Missing -b parameter"
[[ "$vm_name" =~ ^[A-Za-z0-9._-]+$ ]] || die "Invalid VM name: $vm_name"
[[ -d "$backup_dir" ]] || die "Backup directory not found: $backup_dir"
backup_dir="$(cd -- "$backup_dir" && pwd)"
[[ -f "$backup_dir/config.xml" ]] || die "Backup is missing config.xml: $backup_dir"
log_info "Selected backup for VM '$vm_name': $backup_dir"

report_file="${backup_dir}/restore-reports.log"
report_run_stamp="$(date '+%Y%m%d.%H%M%S')"
report_start_epoch="$(date +%s)"
report_header

declare -a original_paths=()
declare -a backup_names=()
declare -A expected_hashes=()
declare -a disk_formats=()

if [[ -f "$backup_dir/disks.list" ]]; then
    [[ -f "$backup_dir/backup.complete" ]] ||
        die "Backup is incomplete (missing backup.complete): $backup_dir"
    [[ -s "$backup_dir/disks.list" ]] || die "Backup lists no disks: $backup_dir"
    [[ -f "$backup_dir/sha256sums" ]] || die "Backup is missing sha256sums: $backup_dir"

    while read -r hash file_name; do
        [[ -n "${hash:-}" && -n "${file_name:-}" ]] || continue
        expected_hashes["${file_name#\*}"]="$hash"
    done < "$backup_dir/sha256sums"

    while IFS=$'\t' read -r original_path backup_name; do
        [[ -n "$original_path" && -n "$backup_name" ]] || continue
        original_paths+=("$original_path")
        backup_names+=("$backup_name")
    done < "$backup_dir/disks.list"
else
    log_info "Legacy backup layout: deriving disks from config.xml (no checksums)"
    while IFS= read -r original_path; do
        [[ -n "$original_path" ]] || continue
        backup_name="$(basename -- "$original_path")"
        [[ -f "$backup_dir/$backup_name" ]] || continue
        original_paths+=("$original_path")
        backup_names+=("$backup_name")
    done < <(
        grep -oE "source file=['\"][^'\"]+['\"]" "$backup_dir/config.xml" |
            sed -E "s/.*file=['\"]//; s/['\"]$//" |
            grep '\.qcow2$' || true
    )
fi

((${#original_paths[@]} > 0)) || die "No disks found in backup: $backup_dir"

# Counts the steps for this run from the resolved backup layout and formats.
step_total=1
if [[ -f "$backup_dir/disks.list" ]]; then
    step_total=$((step_total + 1))
fi
for i in "${!original_paths[@]}"; do
    backup_name="${backup_names[$i]}"
    backup_file="${backup_dir}/${backup_name}"
    disk_format=""
    if disk_info="$(sudo qemu-img info -- "$backup_file" 2>/dev/null)"; then
        disk_format="$(awk -F': ' '/^file format:/ {print $2; exit}' <<< "$disk_info")"
    fi
    step_total=$((step_total + 3))
    if [[ "$disk_format" == "qcow2" ]]; then
        step_total=$((step_total + 1))
    fi
    expected_hash="${expected_hashes[$backup_name]:-}"
    if [[ -n "$expected_hash" ]]; then
        step_total=$((step_total + 1))
    elif [[ "$disk_format" == "qcow2" ]]; then
        step_total=$((step_total + 1))
    fi
done
step_total=$((step_total + 1))

report_begin validate_vm "$vm_name"
log_step "Validating VM '$vm_name'..."
vm_defined=false
if virsh_cmd dominfo "$vm_name" > /dev/null 2>&1; then
    vm_defined=true
fi
report_end

if [[ -f "$backup_dir/disks.list" ]]; then
    report_begin verify_backup "$backup_dir"
    log_step "Verifying backup checksums with sha256sum (reads every disk image, may take minutes)..."
    if ! (cd -- "$backup_dir" && sudo sha256sum --quiet -c sha256sums); then
        die "Backup checksum verification failed: $backup_dir"
    fi
    log_ok "Backup checksums verified"
    report_end
fi

for i in "${!original_paths[@]}"; do
    original_path="${original_paths[$i]}"
    backup_name="${backup_names[$i]}"
    backup_file="${backup_dir}/${backup_name}"
    report_begin validate_disk "$backup_name"
    log_step "Validating disk $backup_name and destination space..."
    [[ -f "$backup_file" ]] || die "Backup disk file missing: $backup_file"
    if [[ -f "$backup_dir/disks.list" && -z "${expected_hashes[$backup_name]:-}" ]]; then
        die "No checksum recorded for $backup_name"
    fi
    dest_dir="$(dirname -- "$original_path")"
    [[ -d "$dest_dir" ]] || die "Destination directory not found: $dest_dir"
    if ! disk_info="$(sudo qemu-img info -- "$backup_file" 2>&1)"; then
        die "Failed to inspect backup disk ${backup_file}: ${disk_info}"
    fi
    disk_format="$(awk -F': ' '/^file format:/ {print $2; exit}' <<< "$disk_info")"
    disk_formats+=("$disk_format")
    needed_kb="$(du -sk -- "$backup_file" | awk '{print $1}')"
    needed_kb=$((needed_kb + SPACE_RESERVE_KB))
    avail_kb="$(df -Pk "$dest_dir" | awk 'NR == 2 {print $4}')"
    if ((avail_kb < needed_kb)); then
        die "Not enough free space in $dest_dir: need ${needed_kb} KiB, available ${avail_kb} KiB"
    fi
    report_end
    if [[ "$disk_format" == "qcow2" ]]; then
        report_begin qemu_check "$backup_name"
        log_step "Checking $backup_file with qemu-img check (reads the whole image, may take minutes)..."
        if ! check_output="$(sudo qemu-img check "$backup_file" 2>&1)"; then
            printf '%s\n' "$check_output" >&2
            die "qemu-img check failed for $backup_file"
        fi
        report_end
    fi
done

if $vm_defined; then
    report_begin stop_vm "$vm_name"
    log_step "Stopping VM '$vm_name' if running..."
    if ! stop_vm_if_running "$vm_name"; then
        vm_state="$(virsh_cmd domstate "$vm_name" 2>/dev/null || printf 'unknown')"
        die "VM '$vm_name' must be shut off (current state: $vm_state)"
    fi
    report_end
fi

timestamp="$(date '+%Y%m%d.%H%M%S')"
declare -a previous_paths=()
restore_started=true
for i in "${!original_paths[@]}"; do
    original_path="${original_paths[$i]}"
    backup_name="${backup_names[$i]}"
    backup_file="${backup_dir}/${backup_name}"
    expected_hash="${expected_hashes[$backup_name]:-}"
    temp_path="${original_path}.restore-tmp.${timestamp}"
    report_begin restore_copy "$backup_name"
    log_step "Restoring $backup_name -> $original_path"
    if ! sudo rsync -aS --progress -- "$backup_file" "$temp_path"; then
        die "rsync failed while restoring $original_path"
    fi
    report_end
    if [[ -n "$expected_hash" ]]; then
        report_begin copy_verify "$backup_name"
        log_step "Verifying restored $backup_name with sha256sum (reads the whole image, may take minutes)..."
        temp_hash="$(sudo sha256sum -- "$temp_path" | awk '{print $1}')"
        if [[ "$temp_hash" != "$expected_hash" ]]; then
            sudo rm -f -- "$temp_path"
            die "Checksum mismatch after copy for $original_path"
        fi
        log_ok "Checksum verified for $original_path"
        report_end
    elif [[ "${disk_formats[$i]}" == "qcow2" ]]; then
        report_begin qemu_check "$backup_name"
        log_step "Checking $temp_path with qemu-img check (reads the whole image, may take minutes)..."
        if ! check_output="$(sudo qemu-img check "$temp_path" 2>&1)"; then
            sudo rm -f -- "$temp_path"
            printf '%s\n' "$check_output" >&2
            die "qemu-img check failed after copy for $temp_path"
        fi
        report_end
    fi
    report_begin swap_disk "$original_path"
    log_step "Swapping restored disk into $original_path"
    if [[ -e "$original_path" ]]; then
        previous_path="${original_path}.pre-restore.${timestamp}"
        sudo mv -- "$original_path" "$previous_path"
        previous_paths+=("$previous_path")
        log_ok "Previous disk kept at $previous_path"
    fi
    sudo mv -- "$temp_path" "$original_path"
    log_ok "Restored $original_path"
    report_end
done

if [[ "$vm_defined" == false ]]; then
    report_begin define_vm "config.xml"
    log_step "Defining libvirt VM from $backup_dir/config.xml..."
    virsh_cmd define "$backup_dir/config.xml" > /dev/null || die "Restored disks, but virsh define failed"
    report_end
fi

log_ok "Restore complete for VM '$vm_name'"
report_total
if ((${#previous_paths[@]} > 0)); then
    printf 'Previous disks kept as:\n'
    printf '  %s\n' "${previous_paths[@]}"
fi

started=false
if command -v fzf > /dev/null 2>&1; then
    if ! answer="$(printf 'No\nYes\n' | fzf --prompt "Start VM '$vm_name' now? ")"; then
        answer="No"
    fi
    if [[ "$answer" == "Yes" ]]; then
        report_begin start_vm "$vm_name"
        log_info "Starting VM '$vm_name'..."
        if virsh_cmd start "$vm_name"; then
            log_ok "VM '$vm_name' started"
            started=true
        else
            printf 'ERROR: failed to start VM %s\n' "$vm_name" >&2
        fi
        report_end
    fi
fi
if [[ "$started" == false ]]; then
    printf 'Next step: sudo virsh -c %s start %s\n' "$VIRSH_URI" "$vm_name"
fi
