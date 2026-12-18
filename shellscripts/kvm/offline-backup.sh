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
#   - The VM must be shut off.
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

vm_name=""
backup_suffix=""
backups_dir=""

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

log_info "Validating VM '$vm_name'..."
virsh_cmd dominfo "$vm_name" > /dev/null 2>&1 || die "VM '$vm_name' not found"
vm_state="$(virsh_cmd domstate "$vm_name")"
[[ "$vm_state" == "shut off" ]] || die "VM '$vm_name' must be shut off (current state: $vm_state)"

log_info "Checking backup device is mounted at $BACKUP_MOUNT..."
mountpoint -q "$BACKUP_MOUNT" ||
    die "Backup device is not mounted at $BACKUP_MOUNT (override with BACKUP_MOUNT=...)"

log_info "Discovering disks..."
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

log_info "Checking free space on $BACKUP_MOUNT..."
required_kb=$SPACE_RESERVE_KB
for disk_path in "${disk_paths[@]}"; do
    disk_kb="$(du -sk -- "$disk_path" | awk '{print $1}')"
    required_kb=$((required_kb + disk_kb))
done
avail_kb="$(df -Pk "$BACKUP_MOUNT" | awk 'NR == 2 {print $4}')"
if ((avail_kb < required_kb)); then
    die "Not enough free space on $BACKUP_MOUNT: need ${required_kb} KiB, available ${avail_kb} KiB"
fi

timestamp="$(date '+%Y%m%d.%H%M.%S')"
backups_root="${BACKUP_MOUNT}/${vm_name}"
backups_dir="${backups_root}/${timestamp}${backup_suffix:+.$backup_suffix}"
[[ ! -e "$backups_dir" ]] || die "Backup destination already exists: $backups_dir"
mkdir -p -- "$backups_dir" || die "Cannot create backup directory: $backups_dir"

log_info "Saving VM configuration..."
if ! virsh_cmd dumpxml "$vm_name" > "$backups_dir/config.xml"; then
    die "Failed to dump XML for '$vm_name'"
fi

: > "$backups_dir/sha256sums"
: > "$backups_dir/disks.list"
config_hash="$(sudo sha256sum -- "$backups_dir/config.xml" | awk '{print $1}')"
printf '%s  %s\n' "$config_hash" "config.xml" >> "$backups_dir/sha256sums"

for i in "${!disk_paths[@]}"; do
    disk_path="${disk_paths[$i]}"
    backup_name="${disk_names[$i]}"
    backup_file="${backups_dir}/${backup_name}"
    log_info "Copying disk $disk_path -> $backup_file"
    source_hash="$(sudo sha256sum -- "$disk_path" | awk '{print $1}')"
    if ! sudo rsync -aS --progress -- "$disk_path" "$backup_file"; then
        die "rsync failed while copying $disk_path"
    fi
    copy_hash="$(sudo sha256sum -- "$backup_file" | awk '{print $1}')"
    [[ "$source_hash" == "$copy_hash" ]] || die "Checksum mismatch for $disk_path after copy"
    printf '%s\t%s\n' "$disk_path" "$backup_name" >> "$backups_dir/disks.list"
    printf '%s  %s\n' "$copy_hash" "$backup_name" >> "$backups_dir/sha256sums"
    if [[ "${disk_formats[$i]}" == "qcow2" ]]; then
        log_info "Checking $backup_file with qemu-img check..."
        if ! check_output="$(sudo qemu-img check "$backup_file" 2>&1)"; then
            printf '%s\n' "$check_output" >&2
            die "qemu-img check failed for $backup_file"
        fi
    fi
done

printf 'vm=%s\ntimestamp=%s\n' "$vm_name" "$timestamp" > "$backups_dir/backup.complete"
log_ok "Backup complete: $backups_dir"
ls -lh -- "$backups_dir"
