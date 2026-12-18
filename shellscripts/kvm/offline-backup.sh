#!/usr/bin/env bash
# =============================================================================
# offline-backup.sh - full offline backup of a KVM VM (config + disks)
#
# Usage:
#   ./offline-backup.sh [-n <VM_NAME>] [-s <BACKUP_SUFFIX>]
#
# Without -n, the VM is selected interactively with fzf.
#
# Requirements:
#   - If the VM is running, the script shuts it down gracefully and waits until
#     it is shut off before copying anything.
#   - The backup device must be mounted at $BACKUP_MOUNT (default: /media/temp).
#   - Every file-backed disk must be a standalone image (no backing chain).
#
# Backups are written to:
#   $BACKUP_MOUNT/<VM_NAME>/<timestamp>[.<suffix>]/
# containing config.xml, one copy of each disk, disks.list, sha256sums and a
# backup.complete marker. Restore with ./offline-restore.sh.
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
    printf 'Usage: %s [-n <VM_NAME>] [-s <BACKUP_SUFFIX>]\n' "$SCRIPT_NAME"
    printf 'Without -n, the VM is selected with fzf.\n'
    printf 'Example: %s -n centos7-02 -s initial-backup\n' "$SCRIPT_NAME"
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

# Starts timing a report step. Args: $1 = step name, $2 = detail.
report_begin() {
    report_step_name="$1"
    report_step_detail="${2:-}"
    report_step_start_epoch="$(date +%s)"
}

# Ends the current step, records its line and rewrites the report file.
report_end() {
    local end_epoch start_human end_human duration
    end_epoch="$(date +%s)"
    start_human="$(date -d "@$report_step_start_epoch" '+%Y-%m-%d %H:%M:%S')"
    end_human="$(date -d "@$end_epoch" '+%Y-%m-%d %H:%M:%S')"
    duration="$(format_duration $((end_epoch - report_step_start_epoch)))"
    report_lines+=(
        "$(printf '%-15s %-30s %-19s %-19s %s' \
            "$report_step_name" "$report_step_detail" "$start_human" "$end_human" "$duration")"
    )
    report_save
}

# Renders the backup report to stdout.
report_render() {
    local started_human
    started_human="$(date -d "@$report_start_epoch" '+%Y-%m-%d %H:%M:%S')"
    printf '== offline-backup report ==\n'
    printf 'vm: %s\n' "$vm_name"
    printf 'backup: %s\n' "$timestamp"
    printf 'started: %s\n\n' "$started_human"
    printf '%-15s %-30s %-19s %-19s %s\n' 'step' 'detail' 'started' 'ended' 'duration'
    if ((${#report_lines[@]} > 0)); then
        printf '%s\n' "${report_lines[@]}"
    fi
}

# Rewrites the report file once the backup directory exists.
report_save() {
    [[ -n "$report_file" ]] || return 0
    if ! report_render > "$report_file"; then
        printf 'WARNING: cannot write report to %s\n' "$report_file" >&2
        report_file=""
    fi
}

# Records the total backup duration row.
report_total() {
    local end_epoch start_human end_human duration
    end_epoch="$(date +%s)"
    start_human="$(date -d "@$report_start_epoch" '+%Y-%m-%d %H:%M:%S')"
    end_human="$(date -d "@$end_epoch" '+%Y-%m-%d %H:%M:%S')"
    duration="$(format_duration $((end_epoch - report_start_epoch)))"
    report_lines+=(
        "$(printf '%-15s %-30s %-19s %-19s %s' \
            'total' "$vm_name @ $timestamp" "$start_human" "$end_human" "$duration")"
    )
    report_save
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

select_vm_with_fzf() {
    local vm_line
    command -v fzf > /dev/null 2>&1 || die "Missing -n parameter and fzf is not installed"
    if ! vm_line="$(
        virsh_cmd list --all | awk '
            NR > 2 && NF >= 3 {
                state = $3
                for (i = 4; i <= NF; i++) state = state " " $i
                printf "%-24s %s\n", $2, state
            }' |
            fzf --prompt 'Select VM to back up: '
    )"; then
        die "No VM selected"
    fi
    [[ -n "$vm_line" ]] || die "No VM selected"
    awk '{print $1}' <<< "$vm_line"
}

# Counts the steps for this run from a read-only lookup.
plan_backup_steps() {
    local domblk
    local path
    local info
    local format
    step_total=6
    if ! domblk="$(virsh_cmd domblklist "$vm_name" --details 2>/dev/null)"; then
        return 0
    fi
    while IFS= read -r path; do
        [[ -n "$path" ]] || continue
        step_total=$((step_total + 3))
        if info="$(sudo qemu-img info -- "$path" 2>/dev/null)"; then
            format="$(awk -F': ' '/^file format:/ {print $2; exit}' <<< "$info")"
            if [[ "$format" == "qcow2" ]]; then
                step_total=$((step_total + 1))
            fi
        fi
    done < <(awk 'NR > 2 && $1 == "file" && $2 == "disk" && $4 != "-" {print $4}' <<< "$domblk")
    return 0
}

vm_name=""
backup_suffix=""
backups_dir=""
report_file=""
step_current=0
step_total=0
report_start_epoch=0
report_step_name=""
report_step_detail=""
report_step_start_epoch=0
declare -a report_lines=()

cleanup_on_error() {
    local exit_code=$?
    if ((exit_code != 0)) && [[ -n "$backups_dir" && -d "$backups_dir" ]]; then
        printf 'ERROR: backup incomplete; partial data left in %s\n' "$backups_dir" >&2
    fi
    exit "$exit_code"
}
trap cleanup_on_error EXIT

while getopts ':n:s:h' option; do
    case "$option" in
    n) vm_name="$OPTARG" ;;
    s) backup_suffix="$OPTARG" ;;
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

if [[ -z "$vm_name" ]]; then
    vm_name="$(select_vm_with_fzf)"
fi
[[ "$vm_name" =~ ^[A-Za-z0-9._-]+$ ]] || die "Invalid VM name: $vm_name"
[[ -z "$backup_suffix" || "$backup_suffix" =~ ^[A-Za-z0-9._-]+$ ]] ||
    die "Invalid backup suffix: $backup_suffix"

plan_backup_steps
report_start_epoch="$(date +%s)"

report_begin validate_vm "$vm_name"
log_step "Validating VM '$vm_name'..."
virsh_cmd dominfo "$vm_name" > /dev/null 2>&1 || die "VM '$vm_name' not found"
report_end

report_begin check_mount "$BACKUP_MOUNT"
log_step "Checking backup device is mounted at $BACKUP_MOUNT..."
mountpoint -q "$BACKUP_MOUNT" ||
    die "Backup device is not mounted at $BACKUP_MOUNT (override with BACKUP_MOUNT=...)"
report_end

report_begin stop_vm "$vm_name"
log_step "Stopping VM '$vm_name' if running..."
if ! stop_vm_if_running "$vm_name"; then
    vm_state="$(virsh_cmd domstate "$vm_name" 2>/dev/null || printf 'unknown')"
    die "VM '$vm_name' must be shut off (current state: $vm_state)"
fi
report_end

report_begin discover_disks "$vm_name"
log_step "Discovering disks..."
if ! domblk_output="$(virsh_cmd domblklist "$vm_name" --details)"; then
    die "Failed to list disks for '$vm_name'"
fi

declare -a disk_paths=()
declare -a disk_names=()
declare -a disk_formats=()
while IFS= read -r disk_path; do
    [[ -n "$disk_path" ]] || continue
    [[ -f "$disk_path" ]] || die "Disk image not found: $disk_path"
    if ! disk_info="$(sudo qemu-img info --backing-chain -- "$disk_path" 2>&1)"; then
        die "Failed to inspect disk ${disk_path}: ${disk_info}"
    fi
    if grep -q '^backing file:' <<< "$disk_info"; then
        die "Disk $disk_path has a backing chain; commit snapshots before backing up"
    fi
    disk_format="$(awk -F': ' '/^file format:/ {print $2; exit}' <<< "$disk_info")"
    backup_name="$(basename -- "$disk_path")"
    for existing_name in "${disk_names[@]}"; do
        [[ "$existing_name" != "$backup_name" ]] ||
            die "Two disks share basename '$backup_name'; cannot store both"
    done
    disk_paths+=("$disk_path")
    disk_names+=("$backup_name")
    disk_formats+=("$disk_format")
done < <(awk 'NR > 2 && $1 == "file" && $2 == "disk" && $4 != "-" {print $4}' <<< "$domblk_output")

((${#disk_paths[@]} > 0)) || die "No file-backed disks found for VM '$vm_name'"
report_end

report_begin check_space "$BACKUP_MOUNT"
log_step "Checking free space on $BACKUP_MOUNT..."
required_kb=$SPACE_RESERVE_KB
for disk_path in "${disk_paths[@]}"; do
    disk_kb="$(du -sk -- "$disk_path" | awk '{print $1}')"
    required_kb=$((required_kb + disk_kb))
done
avail_kb="$(df -Pk "$BACKUP_MOUNT" | awk 'NR == 2 {print $4}')"
if ((avail_kb < required_kb)); then
    die "Not enough free space on $BACKUP_MOUNT: need ${required_kb} KiB, available ${avail_kb} KiB"
fi
report_end

timestamp="$(date '+%Y%m%d.%H%M.%S')"
backups_root="${BACKUP_MOUNT}/${vm_name}"
backups_dir="${backups_root}/${timestamp}${backup_suffix:+.$backup_suffix}"
[[ ! -e "$backups_dir" ]] || die "Backup destination already exists: $backups_dir"
mkdir -p -- "$backups_dir" || die "Cannot create backup directory: $backups_dir"
log_info "Created backup directory: $backups_dir"
report_file="${backups_dir}/reports.log"
report_save

report_begin save_config "config.xml"
log_step "Saving VM configuration..."
if ! virsh_cmd dumpxml "$vm_name" > "$backups_dir/config.xml"; then
    die "Failed to dump XML for '$vm_name'"
fi

: > "$backups_dir/sha256sums"
: > "$backups_dir/disks.list"
config_hash="$(sudo sha256sum -- "$backups_dir/config.xml" | awk '{print $1}')"
printf '%s  %s\n' "$config_hash" "config.xml" >> "$backups_dir/sha256sums"
report_end

for i in "${!disk_paths[@]}"; do
    disk_path="${disk_paths[$i]}"
    backup_name="${disk_names[$i]}"
    backup_file="${backups_dir}/${backup_name}"
    report_begin source_hash "$disk_path"
    log_step "Hashing source disk $disk_path with sha256sum (reads the whole image, may take minutes)..."
    source_hash="$(sudo sha256sum -- "$disk_path" | awk '{print $1}')"
    log_ok "Source hash computed for $disk_path"
    report_end
    report_begin copy "$backup_name"
    log_step "Copying disk $disk_path -> $backup_file"
    if ! sudo rsync -aS --progress -- "$disk_path" "$backup_file"; then
        die "rsync failed while copying $disk_path"
    fi
    report_end
    report_begin copy_verify "$backup_name"
    log_step "Verifying copied disk $backup_file with sha256sum (reads the whole image, may take minutes)..."
    copy_hash="$(sudo sha256sum -- "$backup_file" | awk '{print $1}')"
    [[ "$source_hash" == "$copy_hash" ]] || die "Checksum mismatch for $disk_path after copy"
    log_ok "Checksum verified for $backup_name"
    report_end
    printf '%s\t%s\n' "$disk_path" "$backup_name" >> "$backups_dir/disks.list"
    printf '%s  %s\n' "$copy_hash" "$backup_name" >> "$backups_dir/sha256sums"
    if [[ "${disk_formats[$i]}" == "qcow2" ]]; then
        report_begin qemu_check "$backup_name"
        log_step "Checking $backup_file with qemu-img check (reads the whole image, may take minutes)..."
        if ! check_output="$(sudo qemu-img check "$backup_file" 2>&1)"; then
            printf '%s\n' "$check_output" >&2
            die "qemu-img check failed for $backup_file"
        fi
        report_end
    fi
done

printf 'vm=%s\ntimestamp=%s\n' "$vm_name" "$timestamp" > "$backups_dir/backup.complete"
report_total
log_ok "Backup complete: $backups_dir"
ls -lh -- "$backups_dir"
