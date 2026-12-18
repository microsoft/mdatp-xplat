#!/bin/bash

#============================================================================
#
#  Copyright (c) 2021 Microsoft Corporation.  All rights reserved.
#
#  Abstract:
#    MDE installation script 
#    - Fingerprinting OS and manually installs MDE as described in the online documentation
#      https://learn.microsoft.com/en-us/defender-endpoint/linux-install-manually?view=o365-worldwide
#    - Runs additional optional checks: minimal requirements, fanotify subscribers, etc.
#
#============================================================================

SCRIPT_VERSION="1.2.14" # MDE installer version set this to track the changes in the script used by tools like ansible, MDC etc.
ASSUMEYES=-y
CHANNEL=
MDE_VERSION=
#Dont use this variable directly
ALL_MDE_VERSIONS=
SUPPORTED_LAST_N_VERSIONS=9
DISTRO=
DISTRO_FAMILY=
ARCHITECTURE=
PKG_MGR=
INSTALL_MODE=
DEBUG=0
VERBOSE=
PMC_URL=https://packages.microsoft.com/config
SCALED_VERSION=
VERSION=
ONBOARDING_SCRIPT=
OFFBOARDING_SCRIPT=
PRE_REQ_CHECK=
SKIP_CONFLICTING_APPS=
PASSIVE_MODE=
RTP_MODE=
MIN_MEM_MB=1024
MIN_DISK_SPACE_MB=2048
MIN_GLIBC_VERSION="2.17"
MINIMUM_REQUIRED_KERNEL="3.10.0-327"
CURRENT_KERNEL=
MDATP_STATE="/var/opt/microsoft/mdatp/wdavstate"
SUPPORTED_FILESYSTEMS=("btrfs" "ecryptfs" "ext2" "ext3" "ext4" "fuse" "fuseblk" "jfs" "nfs"
    "overlay" "ramfs" "reiserfs" "tmpfs" "udf" "vfat" "xfs" "Efs" "S3fs" "Blobfuse" "Lustr"
    "glustrefs" "Afs" "sshfs" "cifs" "smb" "gcsfuse" "sysfs")

declare -A tags

# Error codes
SUCCESS=0
ERR_INTERNAL=1
ERR_INVALID_ARGUMENTS=2
ERR_INSUFFICIENT_PRIVILAGES=3
ERR_CONFLICTING_APPS=5
ERR_UNSUPPORTED_DISTRO=10
ERR_UNSUPPORTED_VERSION=11
ERR_INSUFFICIENT_REQUIREMENTS=12
ERR_CORRUPT_MDE_INSTALLED=15
ERR_MDE_NOT_INSTALLED=20
ERR_INSTALLATION_FAILED=21
ERR_UNINSTALLATION_FAILED=22
ERR_FAILED_DEPENDENCY=23
ERR_FAILED_REPO_SETUP=24
ERR_INVALID_CHANNEL=25
ERR_FAILED_REPO_CLEANUP=26
ERR_ONBOARDING_NOT_FOUND=30
ERR_ONBOARDING_FAILED=31
ERR_OFFBOARDING_NOT_FOUND=32
ERR_OFFBOARDING_FAILED=33
ERR_TAG_NOT_SUPPORTED=40
ERR_PARAMETER_SET_FAILED=41
ERR_INSTALL_PATH_SETUP=51
ERR_INSTALL_PATH_PERMISSIONS=52
ERR_MDE_VERSION_NOT_FOUND=53

# Predefined values
export DEBIAN_FRONTEND=noninteractive

_log() {
    level="$1"
    dest="$2"
    msg="${*:3}"
    ts=$(date -u +"%Y-%m-%dT%H:%M:%S")

    if [ "$dest" = "stdout" ]; then
       echo "$msg"
    elif [ "$dest" = "stderr" ]; then
       >&2 echo "$msg"
    fi

    if [ -n "$log_path" ]; then
       echo "$ts $level $msg" >> "$log_path"
    fi
}

log_debug() {
    _log "DEBUG" "stdout" "$@"
}

log_info() {
    _log "INFO " "stdout" "$@"
}

log_warning() {
    _log "WARN " "stderr" "$@"
}

log_error() {
    _log "ERROR" "stderr" "$@"
}

script_exit()
{
    if [ -z "$1" ]; then
        log_error "[!] INTERNAL ERROR. script_exit requires an argument"
        exit $ERR_INTERNAL
    fi

    if [ "$DEBUG" != "0" ]; then
        print_state
    fi

    if [ "$2" = "0" ]; then
        log_info "[v] $1"
    else
	    log_error "[x] $1"
    fi

    if [ -z "$2" ]; then
        exit $ERR_INTERNAL
    elif ! [ "$2" -eq "$2" ] 2> /dev/null; then #check error is number
        exit $ERR_INTERNAL
    else
        log_info "[*] exiting ($2)"
        cleanup $2
        exit $2
    fi
}

cleanup()
{
    # If installation failed in case of custom installation, delete symlink
    if [ "$1" = "$ERR_INSTALLATION_FAILED" ] && [ -n "$INSTALL_PATH" ]; then
        local mdatp_symlink="/opt/microsoft/mdatp"
        delete_sym_link "$mdatp_symlink"
    fi
}

run_quietly()
{
    # run_quietly <command> <error_msg> [<error_code>]
    # run_quietly <executable> <error_msg> <error_code> -- [<arg>...]
    # use error_code for script_exit

    local -a command_args=()
    if [[ "${4-}" == "--" ]]; then
        command_args=("$1" "${@:5}")
        local display_command
        printf -v display_command '%q ' "${command_args[@]}"
        set -- "${display_command% }" "$2" "$3"
    fi

    if [ $# -lt 2 ] || [ $# -gt 3 ]; then
        log_error "[!] INTERNAL ERROR. run_quietly requires 2 or 3 arguments"
        exit 1
    fi

    local out exit_code

    if [ "$DEBUG" != "0" ]; then
        log_debug "[>] Running command: $1"
    fi

    if out=$(
        if [[ ${#command_args[@]} -gt 0 ]]; then
            "${command_args[@]}"
        else
            eval "$1"
        fi </dev/null 2>&1
    ); then
        exit_code=0
    else
        exit_code=$?
    fi

    if [ -n "$VERBOSE" ]; then
        log_info "$out"
    fi

    if [ "$exit_code" != "0" ]; then
        if [ "$DEBUG" != "0" ]; then
            log_debug "[>] Command output: $out"
            log_debug "[>] Command exit_code: $exit_code"
        fi

        local error_msg="$2 (exit code: $exit_code)"
        if [ $# -eq 2 ]; then
            log_error "$error_msg"
        else
            script_exit "$error_msg" "$3"
        fi
    fi

    return "$exit_code"
}

retry_quietly()
{
    # retry_quietly <retries> <command> <error_msg> [<error_code>]
    # Runs <command> up to <retries> times. Per-attempt failures are silent;
    # only the FINAL failure emits log_error/script_exit. This avoids
    # spurious error logs from transient failures that the retry recovers.

    if [ $# -lt 3 ] || [ $# -gt 4 ]; then
        log_error "[!] INTERNAL ERROR. retry_quietly requires 3 or 4 arguments"
        exit 1
    fi

    local out exit_code=1
    local retries=$1

    while [ "$retries" -gt 0 ]
    do
        if [ "$DEBUG" != "0" ]; then
            log_debug "[>] Running command: $2"
        fi

        if out=$(eval "$2" </dev/null 2>&1); then
            exit_code=0
        else
            exit_code=$?
        fi

        if [ -n "$VERBOSE" ]; then
            log_info "$out"
        fi

        if [ "$exit_code" = "0" ]; then
            return 0
        fi

        if [ "$DEBUG" != "0" ]; then
            log_debug "[>] Command output: $out"
            log_debug "[>] Command exit_code: $exit_code"
        fi
        retries=$((retries - 1))
        if [ "$retries" -gt 0 ]; then
            sleep 1
            log_info "[!] retrying ($(($1-$retries))/$1): ${2%% *}"
        fi
    done

    local error_msg="$3 (exit code: $exit_code)"
    if [ $# -eq 4 ]; then
        script_exit "$error_msg" "$4"
    else
        log_error "$error_msg"
    fi

    return "$exit_code"
}

get_health_field()
{
    # get_health_field <field>
    # get the health field from mdatp health --field <field>
    # extract the value from the output and return it

    if ! command -v mdatp >/dev/null 2>&1; then
        return 1
    fi

    local val
    val=$(mdatp health --field "$1" 2>/dev/null)
    cmd_status=$?
    if [ $cmd_status -ne 0 ]; then
        return 1
    fi
    clean_output=$(echo "$val" | sed '1{/^ATTENTION/d}' | sed 's/^"\(.*\)"$/\1/')
    echo "$clean_output"
    return 0
}

print_state()
{
    if ( ! check_if_pkg_is_installed mdatp ) && ( ! command -v mdatp >/dev/null 2>&1 ); then
        log_warning "[S] MDE not installed."
    else
        log_info "[S] MDE installed."
        if run_quietly "mdatp health" "[S] Could not connect to the daemon -- MDE is not ready to connect yet."; then
            log_info "[S] Version: $(get_health_field "app_version")"
            log_info "[S] Onboarded: $(get_health_field "licensed")"
            log_info "[S] Passive mode: $(get_health_field "passive_mode_enabled")"
            log_info "[S] Device tags: $(get_health_field "edr_device_tags")"
            log_info "[S] Subsystem: $(get_health_field "real_time_protection_subsystem")"
            log_info "[S] Conflicting applications: $(get_health_field "conflicting_applications")"
        fi
    fi
}

detect_arch()
{
    arch=$(uname -m)
    ARCHITECTURE=$arch
    log_info "[v] detected: $ARCHITECTURE architecture"
}

# Isolated in its own function so the os-release path is always the fixed
# system file, never an environment- or caller-controlled path.
load_os_release()
{
    . /etc/os-release
}

detect_distro()
{
    if [ -f /etc/os-release ] || [ -f /etc/mariner-release ]; then
        load_os_release
        DISTRO=$ID
        VERSION=$VERSION_ID
        VERSION_NAME=$VERSION_CODENAME
    elif [ -f /etc/redhat-release ]; then
        if [ -f /etc/oracle-release ]; then
            DISTRO="ol"
        elif [[ $(grep -o -i "Red\ Hat" /etc/redhat-release) ]]; then
            DISTRO="rhel"
        elif [[ $(grep -o -i "Centos" /etc/redhat-release) ]]; then
            DISTRO="centos"
        fi
        VERSION=$(grep -o "release .*" /etc/redhat-release | cut -d ' ' -f2)
    else
        script_exit "unable to detect distro" $ERR_UNSUPPORTED_DISTRO
    fi

    # change distro to ubuntu for linux mint support
    if [ "$DISTRO" = "linuxmint" ]; then
        DISTRO="ubuntu"
    fi

    if [ "$DISTRO" = "debian" ] || [ "$DISTRO" = "ubuntu" ]; then
        DISTRO_FAMILY="debian"
    elif [ "$DISTRO" = "rhel" ] || [ "$DISTRO" = "centos" ] || [ "$DISTRO" = "ol" ] || [ "$DISTRO" = "fedora" ] || [ "$DISTRO" = "amzn" ] || [ "$DISTRO" = "almalinux" ] || [ "$DISTRO" = "rocky" ]; then
        DISTRO_FAMILY="fedora"
    elif [ "$DISTRO" = "mariner" ]; then
        DISTRO_FAMILY="mariner"
    elif [ "$DISTRO" = "azurelinux" ]; then
        DISTRO_FAMILY="azurelinux"
    elif [ "$DISTRO" = "sles" ] || [ "$DISTRO" = "sle-hpc" ] || [ "$DISTRO" = "sles_sap" ] || [ "$DISTRO" = "opensuse-leap" ] || [ "$DISTRO" = "opensuse" ]; then
        DISTRO_FAMILY="sles"
    else
        script_exit "unsupported distro $DISTRO $VERSION" $ERR_UNSUPPORTED_DISTRO
    fi

    log_info "[v] detected: $DISTRO $VERSION $VERSION_NAME ($DISTRO_FAMILY)"
}

verify_channel()
{
    if [ "$CHANNEL" != "prod" ] && [ "$CHANNEL" != "insiders-fast" ] && [ "$CHANNEL" != "insiders-slow" ]; then
        script_exit "Invalid channel: $CHANNEL. Please provide valid channel. Available channels are prod, insiders-fast, insiders-slow" $ERR_INVALID_CHANNEL
    fi
}

verify_privileges()
{
    if [ -z "$1" ]; then
        script_exit "Internal error. verify_privileges require a parameter" $ERR_INTERNAL
    fi

    if [ "$(id -u)" -ne 0 ]; then
        script_exit "root privileges required to perform $1 operation" $ERR_INSUFFICIENT_PRIVILAGES
    fi
}

join_string()
{
    local sep="$1"
    shift
    local result=""
    local val

    for val in "$@"; do
        if [ -n "$val" ]; then
            if [ -n "$result" ]; then
                result+=" $sep "
            fi
            result+="$val"
        fi
    done

    echo "$result"
}

#Blocking
verify_disk_space()
{
    local i_path=/opt
    if [ -n "$INSTALL_PATH" ]; then
        i_path=$(dirname "$INSTALL_PATH")
    fi
    disk_space_mb=$(df -m $i_path | tail -1 | awk '{print $4}')
    if [ "$disk_space_mb" -lt $MIN_DISK_SPACE_MB ]; then
        log_error "[x] Error: MDE requires at least $MIN_DISK_SPACE_MB MB of free disk space for installation. found $disk_space_mb MB."
        return 1
    fi
    return 0
}

#Blocking
verify_total_memory()
{
    mem_mb=$(free -m | grep Mem | awk '{print $2}')
    if [ "$mem_mb" -lt $MIN_MEM_MB ]; then
        log_error "[x] Error: MDE requires at least $MIN_MEM_MB MB of RAM to run. found $mem_mb MB."
        return 1
    fi
    return 0
}

verify_system_specifications()
{
    # verifying minimal reuirements: $MIN_MEM_MB MB RAM, $MIN_DISK_SPACE_MB MB disk disk_space_mb

    disk_error_message=$(verify_disk_space)
    local prereqs_passed=$?

    memory_error_message=$(verify_total_memory)
    (( prereqs_passed |= $? ))

    join_string "|" "$disk_error_message" "$memory_error_message"

    return $prereqs_passed
}

# Split and sanitize extra version
sanitize_extra_version()
{
    local input="$1"
    IFS='.' read -ra tokens <<< "$input"
    local output=()
    for token in "${tokens[@]}"; do
        if [[ "$token" =~ ^[0-9]+$ ]]; then
            output+=("$token")
        else
            break
        fi
    done
    # Pad to length 3
    while [ "${#output[@]}" -lt 3 ]; do output+=("0"); done
    echo "${output[@]}"
}

is_newer_kernel()
{
    if [ "$DEBUG" != "0" ]; then
        log_debug "[>] Comparing kernel versions: [$1] (current) >= [$2] (minimum required)"
    fi
    local current_kernel="$1"
    local minimum_kernel="$2"

    # Split on "-" into main and extra version
    IFS='-' read -r current_main current_extra <<< "$current_kernel"
    IFS='-' read -r minimum_main minimum_extra <<< "$minimum_kernel"

    # Convert main parts to arrays
    IFS='.' read -ra current_parts <<< "$current_main"
    IFS='.' read -ra minimum_parts <<< "$minimum_main"

    # Pad to length 3
    while [ "${#current_parts[@]}" -lt 3 ]; do current_parts+=("0"); done
    while [ "${#minimum_parts[@]}" -lt 3 ]; do minimum_parts+=("0"); done

    # Compare main version numbers
    for (( i=0; i<=2; i++ )); do
        if (( current_parts[i] < minimum_parts[i] )); then
            return 1  # current < minimum
        elif (( current_parts[i] > minimum_parts[i] )); then
            return 0  # current > minimum
        fi
    done

    # If current is an RC, treat it as older
    if [[ "$current_extra" == rc* ]]; then
        return 1
    fi
    if [[ "$minimum_extra" == rc* ]]; then
        return 0
    fi

    # Inline sanitize_extra_version logic to avoid command substitution issues
    # Process current_extra
    local current_extra_cleaned
    current_extra_cleaned=$(echo "$current_extra" | sed 's/[^0-9.]//g')
    IFS='.' read -ra current_tokens <<< "$current_extra_cleaned"
    local current_extra_major="${current_tokens[0]:-0}"
    local current_extra_minor="${current_tokens[1]:-0}"
    local current_extra_patch="${current_tokens[2]:-0}"
    
    # Validate that each part is numeric
    if ! [[ "$current_extra_major" =~ ^[0-9]+$ ]]; then current_extra_major=0; fi
    if ! [[ "$current_extra_minor" =~ ^[0-9]+$ ]]; then current_extra_minor=0; fi
    if ! [[ "$current_extra_patch" =~ ^[0-9]+$ ]]; then current_extra_patch=0; fi
    
    # Process minimum_extra
    local minimum_extra_cleaned
    minimum_extra_cleaned=$(echo "$minimum_extra" | sed 's/[^0-9.]//g')
    IFS='.' read -ra minimum_tokens <<< "$minimum_extra_cleaned"
    local minimum_extra_major="${minimum_tokens[0]:-0}"
    local minimum_extra_minor="${minimum_tokens[1]:-0}"
    local minimum_extra_patch="${minimum_tokens[2]:-0}"
    
    # Validate that each part is numeric
    if ! [[ "$minimum_extra_major" =~ ^[0-9]+$ ]]; then minimum_extra_major=0; fi
    if ! [[ "$minimum_extra_minor" =~ ^[0-9]+$ ]]; then minimum_extra_minor=0; fi
    if ! [[ "$minimum_extra_patch" =~ ^[0-9]+$ ]]; then minimum_extra_patch=0; fi

    # Compare each part individually
    if (( current_extra_major < minimum_extra_major )); then
        return 1
    elif (( current_extra_major > minimum_extra_major )); then
        return 0
    fi
    
    if (( current_extra_minor < minimum_extra_minor )); then
        return 1
    elif (( current_extra_minor > minimum_extra_minor )); then
        return 0
    fi
    
    if (( current_extra_patch < minimum_extra_patch )); then
        return 1
    elif (( current_extra_patch > minimum_extra_patch )); then
        return 0
    fi

    return 0  # versions are equal
}

#Non-Blocking
verify_kernel_version()
{
    if [[ -z "$CURRENT_KERNEL" ]]; then
        log_warning "[!] Warning: Failed to get kernel version."
        return 0
    fi

    is_newer_kernel $CURRENT_KERNEL "$MINIMUM_REQUIRED_KERNEL"
    local result=$?
    if [ "$result" -ne 0 ]; then
        local msg="MDE requires kernel version $MINIMUM_REQUIRED_KERNEL or later but found $CURRENT_KERNEL."
        log_warning "[!] Warning: $msg"
    fi
    return 0
}

is_fs_supported()
{
    for fs in "${SUPPORTED_FILESYSTEMS[@]}"; do
        if [[ "$1" == "$fs" ]]; then
            return 0
        fi
    done
    return 1
}

#Non-Blocking
verify_filesystem_support()
{
    # Extract mount points and fs types
    local mount_info
    mount_info=$(cut -d' ' -f2,3 /proc/mounts)
    if [[ $? -ne 0 ]]; then
        log_warning "[!] Warning: Failed to read /proc/mounts"
        return 0
    fi

    # Loop over each mount and check for unsupported filesystems
    local is_any_fs_supported=false
    unsupported_filesystems=()
    while IFS=' ' read -r mount_point fs_type; do
        if ! is_fs_supported "$fs_type"; then
            unsupported_filesystems+=( "${mount_point}:${fs_type}" )
        else
            is_any_fs_supported=true
        fi
    done <<< "$mount_info"

    if $is_any_fs_supported; then
        return 0
    else
        log_warning "[!] Warning: No supported filesystem found"
        return 0
    fi
}

verify_ebpf_support()
{
    local ebpf_minimum_required_kernel=$1

    if [[ -z "$CURRENT_KERNEL" ]]; then
        log_warning "[!] Warning: Failed to get kernel version. Won't be able to verify eBPF support."
        return 0
    fi

    is_newer_kernel $CURRENT_KERNEL "$ebpf_minimum_required_kernel"
    local result=$?
    if [ "$result" -ne 0 ]; then
        local msg="MDE with eBPF requires kernel version $ebpf_minimum_required_kernel or later but found $CURRENT_KERNEL."
        log_warning "[!] Warning: $msg"
    fi
    return $result
}

#Non blocking
verify_supported_distros()
{
    if [[ "$VERSION" == *.* ]]; then
      local major="${VERSION%%.*}"
      local minor="${VERSION#*.}"
    else
      local major="$VERSION"
      local minor="0"
    fi

	local arm_arch='^(aarch64|arm64)'
    local is_arm=false
    [[ "$ARCHITECTURE" =~ $arm_arch ]] && is_arm=true

    local os_not_supported_msg="[!] Warning: The OS $DISTRO $VERSION ($ARCHITECTURE) is not officially supported."

	case "$DISTRO" in
        debian)
            ( $is_arm && [[ "$VERSION" =~ ^(11|12|13)$ ]] ) || (! $is_arm && (( major >= 9 && major <= 13 )) ) || log_warning "$os_not_supported_msg"
            ;;
        ubuntu)
            [[ "$VERSION" =~ ^(20.04|22.04|24.04|26.04)$ ]] || (! $is_arm && [[ "$VERSION" =~ ^(16.04|18.04)$ ]] ) || log_warning "$os_not_supported_msg"
            ;;
        rhel|ol)
            [[ "$major" =~ ^(8|9|10)$ ]] || ( ! $is_arm && (( major >= 7 && minor >= 2 )) ) || log_warning "$os_not_supported_msg"
            ;;
        centos)
            $is_arm && log_warning "$os_not_supported_msg" || [[ "$major" == 8 || ( "$major" == 7 && "$minor" -ge 2 ) ]] || log_warning "$os_not_supported_msg"
            ;;
        sles|sle-hpc|sles_sap)
            [[ "$major" =~ ^(15|16)$ ]] || (! $is_arm && [[ "$major" =~ ^(12)$ ]] ) || log_warning "$os_not_supported_msg"
            ;;
        amzn)
            [[ "$VERSION" == 2 || "$VERSION" == 2023 ]] || log_warning "$os_not_supported_msg"
            ;;
        fedora)
            ( $is_arm && (( VERSION >= 40 && VERSION <= 44 )) ) || ( ! $is_arm && (( VERSION >= 33 && VERSION <= 44 )) ) || log_warning "$os_not_supported_msg"
            ;;
        almalinux)
            # AlmaLinux 8.4+, 9.2+ and all of 10 support both x86_64 and ARM64
            [[ "$major" == 10 ]] || [[ "$major" == 8 && "$minor" -ge 4 || "$major" == 9 && "$minor" -ge 2 ]] || log_warning "$os_not_supported_msg"
            ;;
        rocky)
            [[ ( "$major" == 8 && "$minor" -ge 7 ) || ( "$major" == 9 && "$minor" -ge 2 ) || "$major" == 10 ]] || log_warning "$os_not_supported_msg"
            ;;
        mariner)
            $is_arm && log_warning "$os_not_supported_msg" || [[ "$VERSION" == 2 ]] || log_warning "$os_not_supported_msg"
            ;;
        azurelinux)
            [[ "$major" == 3 || "$major" == 4 ]] || log_warning "$os_not_supported_msg"
            ;;
        *)
            log_warning "[!] Warning: unsupported distro $DISTRO $VERSION"
            ;;
    esac

    if is_newer_kernel "$CURRENT_KERNEL" "4.15"; then
        :
    elif [[ "$CURRENT_KERNEL" =~ ^3\.10\.0 ]] && is_newer_kernel "$CURRENT_KERNEL" "3.10.0-957.10"; then
        :
    else
        log_warning "[!] Warning: MDE with eBPF requires kernel version 4.15 or later but found $CURRENT_KERNEL."
    fi

    return 0
}

#Non-blocking
verify_fanotify_kernel_flags()
{
    # Will checks for the following flags:
    # CONFIG_FANOTIFY -> this flag controls support for the fanotify file access notification system in the Linux kernel
    # CONFIG_FANOTIFY_ACCESS_PERMISSIONS -> If enabled, fanotify can be run in blocking mode.
    # These are kernel flags and can't be changed during runtime.

    if [[ -z "$CURRENT_KERNEL" ]]; then
        log_warning "[!] Warning: Failed to get kernel version. Won't be able to get FANOTIFY kernel flags."
        return 0
    fi

    local kernel_config_file="/boot/config-${CURRENT_KERNEL}"

    if [[ ! -f "$kernel_config_file" ]]; then
        log_warning "[!] Warning: Kernel config file not found: $kernel_config_file"
        return 0
    fi

    declare -A fanotify_flags

    while IFS='=' read -r key value; do
        if [[ "$key" == *FANOTIFY* ]]; then
            fanotify_flags["$key"]="$value"
        fi
    done < "$kernel_config_file"

    # Check for required kernel options
    if [[ "${fanotify_flags[CONFIG_FANOTIFY]}" != "y" ]]; then
        log_warning "[!] Warning: Fanotify(CONFIG_FANOTIFY) is not enabled"
        return 0
    fi

    if [[ "${fanotify_flags[CONFIG_FANOTIFY_ACCESS_PERMISSIONS]}" != "y" ]]; then
        log_warning "[!] Warning: CONFIG_FANOTIFY_ACCESS_PERMISSIONS is not enabled. Fanotify can't run in blocking mode."
    fi

    return 0
}

#Blocking
verify_glibc_version()
{
    # Check if ldd command is available (most common way to check glibc version)
    if ! command -v ldd >/dev/null 2>&1; then
        log_warning "[!] Warning: ldd command not found. Cannot verify glibc version."
        return 0
    fi
    
    # Get glibc version using ldd --version
    local glibc_version_output
    glibc_version_output=$(ldd --version 2>/dev/null | head -n1)
    
    if [ -z "$glibc_version_output" ]; then
        log_warning "[!] Warning: Failed to get glibc version."
        return 0
    fi
    
    # Extract version number from output (format: "ldd (GNU libc) 2.17" or similar)
    local current_glibc_version
    current_glibc_version=$(echo "$glibc_version_output" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1)
    
    if [ -z "$current_glibc_version" ]; then
        log_warning "[!] Warning: Could not parse glibc version from: $glibc_version_output"
        return 0
    fi
    
    # Compare versions using version comparison
    if ! is_version_greater_or_equal "$current_glibc_version" "$MIN_GLIBC_VERSION"; then
        local msg="MDE requires glibc version $MIN_GLIBC_VERSION or later but found $current_glibc_version."
        log_error "[x] Error: $msg"
        echo "$msg"
        return 1
    fi
    
    return 0
}

# Helper function to compare version numbers
is_version_greater_or_equal()
{
    local current_version="$1"
    local required_version="$2"

    # Split versions into arrays
    IFS='.' read -ra current_parts <<< "$current_version"
    IFS='.' read -ra required_parts <<< "$required_version"

    # Pad arrays to same length
    local max_length=${#current_parts[@]}
    if [ ${#required_parts[@]} -gt $max_length ]; then
        max_length=${#required_parts[@]}
    fi
    
    while [ ${#current_parts[@]} -lt $max_length ]; do
        current_parts+=("0")
    done
    
    while [ ${#required_parts[@]} -lt $max_length ]; do
        required_parts+=("0")
    done
    
    # Compare each part
    for i in $(seq 0 $((max_length - 1))); do
        if [ "${current_parts[i]}" -lt "${required_parts[i]}" ]; then
            return 1  # current < required
        elif [ "${current_parts[i]}" -gt "${required_parts[i]}" ]; then
            return 0  # current > required
        fi
    done
    
    return 0  # versions are equal
}

verify_min_requirements()
{
    verify_system_specifications
    prereqs_passed=$?

    CURRENT_KERNEL=$(uname -r)

    verify_kernel_version
    (( prereqs_passed |= $? ))

    verify_glibc_version
    (( prereqs_passed |= $? ))

    verify_fanotify_kernel_flags
    (( prereqs_passed |= $? ))

    verify_filesystem_support
    (( prereqs_passed |= $? ))

    verify_supported_distros
    (( prereqs_passed |= $? ))

    if [ "$prereqs_passed" -ne 0 ]; then
        script_exit "Prerequisite check failed" "$ERR_INSUFFICIENT_REQUIREMENTS"
    else
        log_info "[v] All prerequisite passed"
    fi
}

find_service()
{
    if [ -z "$1" ]; then
        script_exit "INTERNAL ERROR. find_service requires an argument" $ERR_INTERNAL
    fi

	lines=$(systemctl status $1 2>&1 | grep "Active: active" | wc -l)
	
    if [ $lines -eq 0 ]; then
		return 1
	fi

	return 0
}

verify_mdatp_installed()
{
    op=$(command -v mdatp)
            #make sure mdatp is installed
    if [ ! -z $op ]; then
        #check if mdatp is onboarded or not
        check_missing_license=$(get_health_field "health_issues" | grep "missing license" -c)
        onboard_file="${MDATP_ONBOARD_FILE:-/etc/opt/microsoft/mdatp/mdatp_onboard.json}"
        if [ "$check_missing_license" -gt 0 ] || [ ! -f "$onboard_file" ]; then
            log_info "[i] MDE already installed but not onboarded. Please use --onboard command to onboard the product."
        else
            current_mdatp_version=$(get_health_field "app_version")
            org_id=$(get_health_field "org_id")          
            if [ ! -z "$MDE_VERSION" ]; then
                local current_version requested_version
                current_version=$(echo "$current_mdatp_version" | sed 's/"//' | awk '{print $NF}' | awk -F. '{ printf("%d%05d%05d\n", $1,$2,$3); }')
                requested_version=$(echo "$MDE_VERSION" | awk -F. '{ printf("%d%05d%05d\n", $1,$2,$3); }')

                if [[ "$current_version" -lt "$requested_version" ]]; then
                    log_info "[i] Found MDE version $current_mdatp_version already installed and onboarded with org_id $org_id. To install newer version please use --upgrade option"
                elif [[ "$current_version" -gt "$requested_version" ]]; then
                    log_info "[i] Found MDE version $current_mdatp_version already installed and onboarded with org_id $org_id. To install older version please use --downgrade option"
                else
                    log_info "[i] The requested MDE version $current_mdatp_version already installed and onboarded with org_id $org_id."
                fi
            else
                log_info "[i] Found MDE already installed and onboarded with org_id $org_id and app_version $current_mdatp_version. Either try to upgrade/downgrade your MDE version using --upgrade/--downgrade option or Please verify that the onboarded linux server appears in Microsoft 365 Defender."
            fi
        fi
    else
        script_exit "Seems like, previous version of MDE is corrupted. Please, first try to uninstall the previous version of MDE using --remove option, aborting" $ERR_CORRUPT_MDE_INSTALLED
    fi
}

verify_conflicting_applications()
{
    # identifying conflicting applications (fanotify mounts)
    if ! command -v timeout >/dev/null 2>&1; then
        log_warning "[!] 'timeout' command not found. Skipping conflicting application check"
        return
    fi

    # find applications that are using fanotify
    local conflicting_apps
    conflicting_apps=$(timeout 5m find /proc/*/fdinfo/ -type f -print0 2>/dev/null \
        | xargs -r0 grep -Fl "fanotify mnt_id" 2>/dev/null \
        | xargs -I {} -r sh -c 'tr "\0" "" < "$(dirname {})/../cmdline"' 2>/dev/null)

    if [ ! -z "$conflicting_apps" ]; then
        if [ "$conflicting_apps" = "/opt/microsoft/mdatp/sbin/wdavdaemon" ]; then
            verify_mdatp_installed
        elif [[ "$conflicting_apps" =~ "fapolicyd" ]]; then
            # fapolicyd is supported with MDE in non-blocking mode
            log_warning "[!] [$conflicting_apps] is supported with MDE but for any run time conflicts, please check mdatp health output."
        else
            script_exit "found conflicting applications: [$conflicting_apps], aborting" $ERR_CONFLICTING_APPS
        fi

    fi

    # find known security services
    # | Vendor      | Service       |
    # |-------------|---------------|
    # | CrowdStrike | falcon-sensor | (removed in 0.8.2)
    # | CarbonBlack | cbsensor      |
    # | McAfee      | MFEcma        |
    # | Trend Micro | ds_agent      |

    local conflicting_services=('ds_agent' 'cbsensor' 'MFEcma')
    for t in "${conflicting_services[@]}"
    do
        set -- $t
        # locating service: $1
        if find_service $1; then
            script_exit "found conflicting service: [$1], aborting" $ERR_CONFLICTING_APPS
        fi        
    done 

    log_info "[v] no conflicting applications found"
}

set_package_manager()
{
    if [ "$DISTRO_FAMILY" = "debian" ]; then
        PKG_MGR=apt
        PKG_MGR_INVOKER="apt $ASSUMEYES"
    elif [ "$DISTRO_FAMILY" = "fedora" ]; then
        # Check if dnf is available (used in RHEL 8+, CentOS 8+, Fedora, Oracle Linux 8+)
        if command -v dnf >/dev/null 2>&1; then
            PKG_MGR=dnf
            PKG_MGR_INVOKER="dnf $ASSUMEYES"
        elif command -v yum >/dev/null 2>&1; then
            PKG_MGR=yum
            PKG_MGR_INVOKER="yum $ASSUMEYES"
        fi
    elif [ "$DISTRO_FAMILY" = "mariner" ] || [ "$DISTRO_FAMILY" = "azurelinux" ]; then
        PKG_MGR=dnf
        PKG_MGR_INVOKER="dnf $ASSUMEYES"
    elif [ "$DISTRO_FAMILY" = "sles" ]; then
        DISTRO="sles"
        PKG_MGR="zypper"
        PKG_MGR_INVOKER="zypper --non-interactive"
    else
        script_exit "unsupported distro", $ERR_UNSUPPORTED_DISTRO
    fi

    log_info "[v] set package manager: $PKG_MGR"
}

check_if_pkg_is_installed()
{
    if [ -z "$1" ]; then
        script_exit "INTERNAL ERROR. check_if_pkg_is_installed requires an argument" $ERR_INTERNAL
    fi

    if [ "$PKG_MGR" = "apt" ]; then
        dpkg -s $1 2> /dev/null | grep Status | grep "install ok installed" 1> /dev/null
    else
        # shellcheck disable=SC2046
        rpm --quiet --query $1
    fi

    return $?
}

check_if_device_is_onboarded()
{
    local onboarded
    onboarded=$(get_health_field "licensed")
    if [ "$onboarded" = "true" ]; then
        return 0
    fi
    return 1
}

ensure_mdatp_service_ready()
{
    if ! command -v systemctl >/dev/null 2>&1; then
        log_info "[i] systemctl is not available; preserving existing service management"
        return 0
    fi

    local dependency
    for dependency in timeout mdatp; do
        if ! command -v "$dependency" >/dev/null 2>&1; then
            log_warning "[!] Cannot prepare MDE service: $dependency is not available"
            return 1
        fi
    done

    local enabled_state enabled_status=0
    enabled_state=$(systemctl is-enabled mdatp.service 2>&1) || enabled_status=$?
    case "$enabled_state:$enabled_status" in
        enabled:0|enabled-runtime:0|disabled:1) ;;
        masked:*|masked-runtime:*)
            log_warning "[!] mdatp.service is masked; refusing to unmask it"
            return 1
            ;;
        *)
            log_warning "[!] Cannot determine mdatp.service enable state: $enabled_state (exit code: $enabled_status)"
            return 1
            ;;
    esac

    if [[ "$enabled_state" != "enabled" ]]; then
        log_info "[>] Enabling mdatp.service for subsequent boots"
        if ! systemctl enable mdatp.service; then
            log_warning "[!] Failed to enable mdatp.service"
            return 1
        fi
        enabled_status=0
        enabled_state=$(systemctl is-enabled mdatp.service 2>&1) || enabled_status=$?
        if [[ "$enabled_status" -ne 0 || "$enabled_state" != "enabled" ]]; then
            log_warning "[!] Unexpected mdatp.service enable state after enabling: $enabled_state (exit code: $enabled_status)"
            return 1
        fi
    fi

    if ! systemctl is-active --quiet mdatp.service; then
        log_info "[>] Starting mdatp.service"
        if ! systemctl start mdatp.service; then
            log_warning "[!] Failed to start mdatp.service"
            return 1
        fi
    fi

    local response availability_status
    local max_attempts=3
    local retry_delay_seconds=2
    local timeout_seconds=5
    local kill_grace_seconds=0.5
    if response=$(BASH_ENV='' timeout "--kill-after=${kill_grace_seconds}s" "${timeout_seconds}s" "$BASH" -c '
        max_attempts=$1
        retry_delay_seconds=$2
        for ((attempt = 1; attempt <= max_attempts; attempt++)); do
            if mdatp health --field healthy; then
                exit 0
            fi
            if ((attempt < max_attempts)); then
                sleep "$retry_delay_seconds"
            fi
        done
        exit 1
    ' mdatp-availability "$max_attempts" "$retry_delay_seconds" 2>&1); then
        log_info "[v] MDE service is available"
        return 0
    else
        availability_status=$?
    fi

    log_warning "[!] MDE service unavailable after up to $max_attempts attempts (exit code: $availability_status): $response"
    return 1
}

skip_if_mde_installed()
{
    if check_if_pkg_is_installed mdatp; then
        ensure_mdatp_service_ready || log_warning "[!] MDE service recovery failed; continuing existing installation checks"
        verify_mdatp_installed
        pkg_version=$(get_health_field "app_version") || script_exit "unable to fetch the app version. please upgrade to latest version $?" $ERR_INTERNAL
        log_info "[i] MDE already installed ($pkg_version)"
        return 0
    else
        return 1
    fi
}

exit_if_mde_not_installed()
{
    if ! check_if_pkg_is_installed mdatp; then
        script_exit "MDE package is not installed. Please install it with --install option" $ERR_MDE_NOT_INSTALLED
    fi
}

get_mdatp_version()
{
    local PKG_VERSION=""

    if [ "$DISTRO_FAMILY" = "debian" ]; then
        PKG_VERSION=$(dpkg -s mdatp | grep -i version)
    else
        PKG_VERSION=$(rpm -qi mdatp | grep -i version)
    fi

    if [ -z "$PKG_VERSION" ] && command -v mdatp >/dev/null 2>&1; then
        PKG_VERSION=$(get_health_field "app_version")
    fi

    echo $PKG_VERSION
}

get_mdatp_channel()
{
    local release_ring=""
    release_ring=$(mdatp health --field release_ring)
    local mdatp_exit_code=$?
    if [ "$mdatp_exit_code" = "0" ] && [ -n "$release_ring" ]; then
        release_ring=$(echo "$release_ring" | tail -n 1 | awk -F'"' '{print $2}')
    else
        install_log=/var/log/microsoft/mdatp/install.log
        if [ -e "$install_log" ]; then
            release_ring=$(cat "$install_log" | grep "Release ring: " | tail -n 1 | awk -F': ' '{print $2}')
        fi
    fi

    local channel=""
    if [[ "$release_ring" == *"Production"* ]]; then
        channel="prod"
    elif [[ "$release_ring" == *"InsiderFast"* ]]; then
        channel="insiders-fast"
    elif [[ "$release_ring" == *"External"* ]]; then
        channel="insiders-slow"
    else
        channel="dogfood"
    fi

    echo $channel
}

install_required_pkgs()
{
    local packages=()
    local pkgs_to_be_installed=
    local exit_on_failure=1  # Default: exit on failure

    if [ -z "$1" ]; then
        script_exit "INTERNAL ERROR. install_required_pkgs requires an argument" $ERR_INTERNAL
    fi

    if [[ "$1" == "--no-exit" ]]; then
        exit_on_failure=0
        shift 1  # Remove the flag from arguments
    fi

    packages=("$@")
    for pkg in "${packages[@]}"
    do
        if  ! check_if_pkg_is_installed $pkg; then
            pkgs_to_be_installed="$pkgs_to_be_installed $pkg"
        fi
    done

    if [ ! -z "$pkgs_to_be_installed" ]; then
        log_info "[>] installing $pkgs_to_be_installed"

        if [ "$exit_on_failure" -eq 1 ]; then
            run_quietly "$PKG_MGR_INVOKER install $pkgs_to_be_installed" "Unable to install the required packages" $ERR_FAILED_DEPENDENCY
        else
            run_quietly "$PKG_MGR_INVOKER install $pkgs_to_be_installed" "Unable to install the required packages"
        fi
    else
        log_info "[v] required pkgs are installed"
    fi
}

package_manager_is_busy()
{
    local lock_pid=
    local zypp_lock_file="${ZYPP_LOCK_FILE:-/var/run/zypp.pid}"

    if [[ "$PKG_MGR" == "zypper" ]] && [[ -e "$zypp_lock_file" ]]; then
        if command -v fuser >/dev/null 2>&1 \
            && fuser "$zypp_lock_file" >/dev/null 2>&1; then
            return 0
        fi

        if [[ -r "$zypp_lock_file" ]]; then
            read -r lock_pid < "$zypp_lock_file"
            if [[ "$lock_pid" =~ ^[0-9]+$ ]] && kill -0 "$lock_pid" 2>/dev/null; then
                return 0
            fi
        fi
    fi

    ps axo pid,comm | grep "$PKG_MGR" | grep -v grep -q
}

wait_for_package_manager_to_complete()
{
    local counter=120

    while [[ "$counter" -gt 0 ]]
    do
        if ! package_manager_is_busy; then
            log_debug "[>] package manager freed, resuming installation"
            return 0
        fi
        sleep 1
        ((counter--))
    done

    log_warning "[!] pkg_mgr blocked"
    return 1
}

get_all_mde_version_from_channel()
{
    if [ -n "$ALL_MDE_VERSIONS" ]; then
        echo "$ALL_MDE_VERSIONS"
        return 0
    fi

    local search_command
    local cmd_status
    if [ "$PKG_MGR" = "apt" ]; then
        search_command='apt $ASSUMEYES policy mdatp 2>/dev/null'
    elif [ "$PKG_MGR" = "yum" ]; then
        check_option="yum list --help | grep '\-\-showduplicates' &> /dev/null"
        eval $check_option
        cmd_status=$?
        if [ $cmd_status -eq 0 ]; then
            search_command='yum $ASSUMEYES -v list mdatp --showduplicates 2>/dev/null'
        else
            search_command='echo &>/dev/null'
        fi
    elif [ "$PKG_MGR" = "dnf" ]; then
        search_command='dnf $ASSUMEYES search --showduplicates mdatp 2>/dev/null'
    elif [ "$PKG_MGR" = "zypper" ]; then
        search_command='zypper search -s mdatp 2>/dev/null'
    fi

    local channel_filter=""
    if [ "$1" = "insiders-fast" ]; then
        channel_filter="insiderfast"
    elif [ "$1" = "insiders-slow" ]; then
        channel_filter="external"
    fi

    local search_output
    search_output=$(eval $search_command 2>/dev/null)
    cmd_status=$?
    if [ "$cmd_status" -ne 0 ]; then
        ALL_MDE_VERSIONS=""
        echo ""
        return 1
    fi

    local versions
    if [ -n "$channel_filter" ]; then
        versions=$(echo "$search_output" | grep "$channel_filter" | grep -oP "101\.[0-9]{1,5}\.[0-9]{4}")
    else
        versions=$(echo "$search_output" | grep -vE "insiderfast|external" | grep -oP "101\.[0-9]{1,5}\.[0-9]{4}")
    fi

    if [ -z "$versions" ]; then
        ALL_MDE_VERSIONS=""
        echo ""
        return 1
    fi
    ALL_MDE_VERSIONS="$versions"
    echo "$ALL_MDE_VERSIONS"
    return 0
}

get_latest_versions_by_group() {
    local versions="$1"
    declare -A latest_versions

    # Process each version
    while IFS= read -r version; do
        local major minor patch
        # shellcheck disable=SC2034
        IFS='.' read -r major minor patch <<< "$version"
        local key="$major.$minor"

        # Update if it's the first time or patch is greater
        #if [[ -z "${latest_versions[$key]}" ]] || [[ "${version##*.}" -gt "${latest_versions[$key]##*.}" ]]; then
        if [[ -z "${latest_versions[$key]}" ]] || (( 10#${version##*.} > 10#${latest_versions[$key]##*.} )); then
            latest_versions[$key]="$version"
        fi
    done <<< "$versions"

    # Print sorted result
    for v in "${latest_versions[@]}"; do
        echo "$v"
    done | sort -V
}

get_nth_latest_mde_version_from_channel()
{
    local nth="$1"
    local all_versions
    all_versions=$(get_all_mde_version_from_channel "$2")
    if [ $? -ne "0" ]; then
        echo ""
        return 1
    fi

    local all_unique_versions
    all_unique_versions=$(get_latest_versions_by_group "$all_versions")
    if [ $? -ne "0" ] || [ -z "$all_unique_versions" ]; then
        echo ""
        return 1
    fi
    local nth_version
    nth_version=$(echo "$all_unique_versions" | sort -V | tail -n "$nth" | head -n 1)

    if [ -z "$nth_version" ]; then
        echo ""
        return 1
    fi

    echo "$nth_version"
}

get_latest_mde_version()
{
    local latest_version
    latest_version=$(get_nth_latest_mde_version_from_channel "1" "$CHANNEL")
    local ret=$?
    echo "$latest_version"
    return $ret
}

check_if_version_too_old()
{
    local requested_version="$1"

    # Get the 9th latest version
    local latest_nth_version
    latest_nth_version=$(get_nth_latest_mde_version_from_channel "$SUPPORTED_LAST_N_VERSIONS" "$CHANNEL") || return 0

    # Extract month from version (e.g., from 101.202405.0001 → 202405)
    local latest_nth_month
    latest_nth_month=$(echo "$latest_nth_version" | grep -oE '101\.[0-9]{1,5}\.[0-9]{4}' | cut -d '.' -f2)

    local requested_version_month
    requested_version_month=$(echo "$requested_version" | cut -d '.' -f2)

    # Ensure both are valid numbers
    if ! [[ "$latest_nth_month" =~ ^[0-9]+$ ]] || ! [[ "$requested_version_month" =~ ^[0-9]+$ ]]; then
        log_warning "[!] Warning: Failed to extract numeric month parts from version strings."
        return 0
    fi

    # Compare months
    if [ "$requested_version_month" -lt "$latest_nth_month" ]; then
        echo "$latest_nth_version"
        return 1
    fi

    return 0
}

exit_if_version_is_older()
{
    oldest_supported_version=$(check_if_version_too_old "$1")
    if [ $? -ne 0 ]; then
        script_exit "The requested MDE version is older than the oldest version [$oldest_supported_version] available within support window. Use newer MDE" $ERR_UNSUPPORTED_VERSION
    fi
}

validate_mde_version()
{
    if ! [[ "$MDE_VERSION" =~ ^101\.[0-9]{1,5}\.[0-9]{4}$ ]]; then
        echo ""
        return $ERR_INVALID_ARGUMENTS
    fi

    if [ -z "$SKIP_MDE_SUPPORT_WINDOW_CHECK" ] && [ -n "$PRE_REQ_CHECK" ]; then #Set as env variable
        exit_if_version_is_older "$MDE_VERSION"
    fi

    local sep='_'
    local suffix='-1'
    local prefix='-'
    if [ "$DISTRO_FAMILY" = "debian" ]; then
        sep='-'
        suffix=''
        prefix='='
    fi
    local version
    if [ "$CHANNEL" = "insiders-fast" ]; then
        version="${MDE_VERSION}${sep}insiderfast${suffix}"
    elif [ "$CHANNEL" = "insiders-slow" ]; then
        version="${MDE_VERSION}${sep}external${suffix}"
    else
        version="$MDE_VERSION"
    fi

    local search_command
    if [ "$PKG_MGR" = "apt" ]; then
        search_command='apt $ASSUMEYES policy mdatp 2>/dev/null | grep "$version" &> /dev/null'
    elif [ "$PKG_MGR" = "yum" ]; then
        check_option="yum list --help | grep '\-\-showduplicates' &> /dev/null"
        eval $check_option
        cmd_status=$?
        if [ $cmd_status -eq 0 ]; then
            search_command='yum $ASSUMEYES -v list mdatp --showduplicates 2>/dev/null | grep "$version"  &> /dev/null'
        else
            search_command='echo &>/dev/null'
        fi
    elif [ "$PKG_MGR" = "dnf" ]; then
        search_command='dnf $ASSUMEYES search --showduplicates mdatp -y 2>/dev/null | grep "$version"  &> /dev/null'
    elif [ "$PKG_MGR" = "zypper" ]; then
        search_command='zypper search -s mdatp 2>/dev/null | grep "$version"  &> /dev/null'
    fi

    eval $search_command
    if [ $? -eq 0 ]; then
        echo "${prefix}${version}"
    else
        echo ""
        return $ERR_MDE_VERSION_NOT_FOUND
    fi
}

create_sym_link()
{
    local source_path="$1"
    local target_path="$2"

    if ! [ -d "$target_path" ]; then
        log_error "[x] Error: $target_path does not exist"
        return 1
    fi

    ## Check if source path's parent exists
    if ! [ -d "$(dirname "$source_path")" ]; then
        log_error "[x] Error: Parent directory of $source_path does not exist"
        return 2
    fi

    if [ -L "$source_path" ]; then
        log_debug "[i] Symlink already exists at $source_path"
        # Check if symlink is pointing to correct path
        if [ "$(readlink -f "$source_path")" = "$target_path" ]; then
            log_warning "[!] Warning: Symlink is already pointing to correct path"
            return 0
        else
            log_error "[x] Error: Symlink is not pointing to correct path"
            return 3
        fi
    fi

    if ! ln -sf "$target_path" "$source_path"; then
        log_error "[x] Error: Failed to create symlink at $target_path"
        return 4
    fi

    return 0
}

delete_sym_link()
{
    local source_path="$1"

    if [ -L "$source_path" ]; then
        if ! rm -f "$source_path"; then
            log_error "[!] Error: Failed to delete symlink $source_path"
            return 1
        fi
    fi

    return 0
}

validate_custom_path_installation_version()
{
    # Custom Path installation is available from version 101.25062.0003
    requested_version="$1"
    if [ -n "$requested_version" ] && [ -n "$MDE_VERSION" ]; then
        # Split version into major, minor, patch
        IFS='.' read -r major minor patch <<< "$MDE_VERSION"
        # Custom path install supported from 101.25062.0003
        if (( major < 101 )) || (( major == 101 && minor < 25062 )) || (( major == 101 && minor == 25062 && patch < 3 )); then
            return 1
        fi
    fi
    return 0
}

handle_custom_installation() 
{
    # Check that the directory exists and has the right access permission
    if [ ! -d "$INSTALL_PATH" ]; then
        log_info "[>] INSTALL_PATH=$INSTALL_PATH does not exist, creating it."
        (umask 022 && mkdir -p "$INSTALL_PATH") || script_exit "Failed to create directory $INSTALL_PATH" $ERR_INSTALL_PATH_SETUP
    fi
    
    local installation_path="$INSTALL_PATH/microsoft_mdatp"
    mkdir -p $installation_path || script_exit "Failed to create directory $installation_path" $ERR_INSTALL_PATH_SETUP
    chmod 755 "$installation_path" || script_exit "Failed to set permissions on $installation_path" $ERR_INSTALL_PATH_PERMISSIONS
    local mde_config_dir="${MDE_CONFIG_DIR:-/etc/opt/microsoft/mdatp}"
    local mde_config_path="$mde_config_dir/mde_path.json"
    (umask 022 && mkdir -p "$mde_config_dir") || script_exit "Failed to create directory mde_config_dir" $ERR_INSTALL_PATH_SETUP

    # Create a JSON file to set the installation path
    echo "{\"path\": \"$installation_path\"}" > $mde_config_path || script_exit "Failed to write installation path to JSON file" $ERR_INSTALL_PATH_SETUP
    chmod 644 $mde_config_path || script_exit "Failed to set permissions for JSON file" $ERR_INSTALL_PATH_PERMISSIONS

    # Create a symlink to the installation path
    local src_path="/opt/microsoft/mdatp"
    local target_path="$installation_path/opt/microsoft/mdatp"
    (umask 022 && mkdir -p "$(dirname "$src_path")") || script_exit "Failed to create directory for symlink source path" $ERR_INSTALL_PATH_SETUP
    (umask 022 && mkdir -p "$target_path") || script_exit "Failed to create directory for symlink target path" $ERR_INSTALL_PATH_SETUP
    create_sym_link "$src_path" "$target_path" || script_exit "Failed to create symlink from $src_path to $target_path" $ERR_INSTALL_PATH_SETUP
}

write_mdc_installation_state()
{
    [[ -n "${tags[AzureResourceId]+set}" || -n "${tags[SecurityWorkspaceId]+set}" ]] || return 0

    local state_dir="${MDATP_STATE%/*}"
    if [[ -n "$INSTALL_PATH" ]]; then
        state_dir="${INSTALL_PATH%/}/microsoft_mdatp/var/opt/microsoft/mdatp"
    else
        local config_file custom_base
        for config_file in "${MDE_CONFIG_DIR:-/etc/opt/microsoft/mdatp}/mde_path.json" "/opt/microsoft/mdatp/conf/mde_path.json"; do
            if [[ -f "$config_file" ]]; then
                custom_base=$(sed -n 's/.*"path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$config_file")
                if [[ "$custom_base" != /* || "$custom_base" = *$'\n'* ]]; then
                    log_error "[x] Invalid custom installation state path"
                    return 1
                fi
                state_dir="${custom_base%/}/var/opt/microsoft/mdatp"
                break
            fi
        done
    fi

    local state_file="$state_dir/wdavstate.ddt"
    local max_state_bytes=65536
    if [[ -L "$state_file" || ( -e "$state_file" && ! -f "$state_file" ) ]]; then
        log_error "[x] MDC provisioning sidecar must be a regular file"
        return 1
    fi
    local temporary_file state_bytes contents='{"is_mdc_installation":true}'

    if [[ -s "$state_file" ]]; then
        local json_string='"([^"\\[:cntrl:]]|\\(["\\/bfnrt]|u[[:xdigit:]]{4}))*"'
        local whitespace='[ \t\r\n]*'
        local member="$json_string$whitespace:$whitespace($json_string|true|false|null)"
        local object="^$whitespace\{$whitespace($member($whitespace,$whitespace$member)*)?$whitespace\}$whitespace\$"
        local marker='"is_mdc_installation"[ \t\r\n]*:[ \t\r\n]*'
        if ! state_bytes=$(wc -c < "$state_file") || (( state_bytes > max_state_bytes )) ||
            ! contents=$(LC_ALL=C sed -nE "
                :read_json
                \$!{N; b read_json;}
                \\~$object~!q 1
                \\~$marker.*$marker~q 1
                \\~$marker~ {
                    \\~$marker(true|false)~!q 1
                    s~$marker(true|false)~\"is_mdc_installation\":true~
                    b complete
                }
                s~\}$whitespace\$~,\"is_mdc_installation\":true}~
                s~^($whitespace\{)$whitespace,~\\1~
                :complete
                s~$whitespace\$~~
                p
            " "$state_file") || [[ -z "$contents" ]]; then
            log_error "[x] MDC provisioning sidecar is not a supported flat JSON object or exceeds the size limit"
            return 1
        fi
    fi

    if [[ -s "$state_file" && "$(stat -c '%u:%a' -- "$state_file")" = "${EUID}:600" &&
        "$(< "$state_file")" = "$contents" ]]; then
        return 0
    fi
    if ! (umask 022 && mkdir -p "$state_dir") || ! temporary_file=$(mktemp "$state_file.XXXXXX"); then
        log_error "[x] Unable to create MDC provisioning temporary file"
        return 1
    fi
    if ! printf '%s\n' "$contents" > "$temporary_file" ||
        ! state_bytes=$(wc -c < "$temporary_file") || (( state_bytes > max_state_bytes )) ||
        ! mv -fT -- "$temporary_file" "$state_file"; then
        rm -f -- "$temporary_file"
        log_error "[x] Unable to persist MDC provisioning state"
        return 1
    fi
    log_info "[i] Persisted MDC provisioning before MDE installation"
}

install_on_debian()
{
    local packages=()
    local pkg_version=

    retry_quietly 2 "apt-get update" "[!] unable to refresh the repos properly"

    if [ -z "$SKIP_PMC_SETUP" ]; then 
        packages=(curl apt-transport-https gnupg)

        install_required_pkgs "${packages[@]}"

        ### Configure the repository ###
        log_info "[>] configuring the repository"

        rm -f microsoft.list > /dev/null
        run_quietly "curl -fsS -o microsoft.list $PMC_URL/$DISTRO/$SCALED_VERSION/$CHANNEL.list" "unable to fetch repo list" $ERR_FAILED_REPO_SETUP
        run_quietly "mv ./microsoft.list /etc/apt/sources.list.d/microsoft-$CHANNEL.list" "unable to copy repo to location" $ERR_FAILED_REPO_SETUP

        ### Fetch the gpg key ###
        local gpg_key_file="/usr/share/keyrings/microsoft-prod.gpg"
        if { [ "$DISTRO" = "ubuntu" ] && [ "$VERSION" = "24.04" ]; } || { [ "$DISTRO" = "debian" ] && [ "$VERSION" = "12" ]; }; then
            if [ ! -f "$gpg_key_file" ]; then
                run_quietly "curl -fsSL https://packages.microsoft.com/keys/microsoft.asc | gpg --dearmor -o $gpg_key_file" "unable to fetch the gpg key" $ERR_FAILED_REPO_SETUP
            fi
            if [ -f "$gpg_key_file" ]; then
                run_quietly "chmod o+r $gpg_key_file" "unable to set read permission on gpg key" $ERR_FAILED_REPO_SETUP
            fi
        elif { [ "$DISTRO" = "debian" ] && [ "$VERSION" = "13" ]; } || { [ "$DISTRO" = "ubuntu" ] && [ "$VERSION" = "26.04" ]; }; then
            if [ -f "$gpg_key_file" ]; then
                run_quietly "rm -f $gpg_key_file" "unable to remove existing microsoft-prod.gpg" $ERR_FAILED_REPO_SETUP
            fi
            run_quietly "curl -fsSL https://packages.microsoft.com/keys/microsoft-2025.asc | gpg --dearmor -o $gpg_key_file" "unable to fetch the gpg key" $ERR_FAILED_REPO_SETUP
            if [ -f "$gpg_key_file" ]; then
                run_quietly "chmod o+r $gpg_key_file" "unable to set read permission on gpg key" $ERR_FAILED_REPO_SETUP
            fi        
        else
            run_quietly "curl -s https://packages.microsoft.com/keys/microsoft.asc | apt-key add -" "unable to fetch the gpg key" $ERR_FAILED_REPO_SETUP
        fi
        retry_quietly 2 "apt-get update" "[!] unable to refresh the repos properly"
    else
        # Try to install/find curl, don't exit the script if it fails.
        packages=(curl)
        install_required_pkgs --no-exit "${packages[@]}"
    fi

    local version=""
    if [ ! -z "$MDE_VERSION" ]; then
        version=$(validate_mde_version)
        local exit_code=$?
        if [ "$exit_code" -ne 0 ]; then
            script_exit "Version validation failed for $MDE_VERSION" $exit_code
        fi
        if [ -z "$version" ]; then
            script_exit "Couldn't find the version $MDE_VERSION for channel $CHANNEL. Aborting installion" $ERR_INSTALLATION_FAILED
        fi
    fi

    if [ -n "$INSTALL_PATH" ]; then
        validate_custom_path_installation_version $version  || script_exit "Custom Path installation is not supported on version $version, Minimum expected version : 101.25062.0003" $ERR_INSTALLATION_FAILED
        handle_custom_installation
    fi

    write_mdc_installation_state || log_warning "[!] Unable to persist MDC provisioning state; continuing installation"

    ### Install MDE ###
    log_info "[>] installing MDE"

    if [ -z "$CHANNEL" ]; then
        run_quietly "$PKG_MGR_INVOKER install mdatp$version" "unable to install MDE" $ERR_INSTALLATION_FAILED
    elif [ "$CHANNEL" = "prod" ]; then
        if [[ -z "$VERSION_NAME" ]]; then
            run_quietly "$PKG_MGR_INVOKER install mdatp$version" "unable to install MDE" $ERR_INSTALLATION_FAILED
        else
            run_quietly "$PKG_MGR_INVOKER -t $VERSION_NAME install mdatp$version" "unable to install MDE" $ERR_INSTALLATION_FAILED
        fi
    else
        run_quietly "$PKG_MGR_INVOKER -t $CHANNEL install mdatp$version" "unable to install MDE" $ERR_INSTALLATION_FAILED
    fi

    sleep 5
    log_info "[v] Installation complete!"
}

install_on_mariner()
{
    local packages=()
    local pkg_version=
    local repo=

    retry_quietly 2 "dnf -y makecache" "[!] unable to refresh the repos properly"

    if [ -z "$SKIP_PMC_SETUP" ]; then 
        # To use config-manager plugin, install dnf-plugins-core package
        run_quietly "$PKG_MGR_INVOKER install dnf-plugins-core" "failed to install dnf-plugins-core"

        ### Configure the repository ###
        log_info "[>] configuring the repository"

        if [ "$CHANNEL" = "prod" ]; then
            run_quietly "$PKG_MGR_INVOKER install mariner-repos-extras" "unable to install mariner-repos-extras"
            run_quietly "$PKG_MGR_INVOKER config-manager --enable mariner-official-extras" "unable to enable extras repo"
            run_quietly "$PKG_MGR_INVOKER config-manager --disable mariner-official-extras-preview" "unable to disable extras-preview repo"
        elif [ "$CHANNEL" = "insiders-slow" ]; then
            ### Add Preview Repo File ###
            run_quietly "$PKG_MGR_INVOKER install mariner-repos-extras-preview" "unable to install mariner-repos-extras-preview"
            run_quietly "$PKG_MGR_INVOKER config-manager --enable mariner-official-extras-preview" "unable to enable extras-preview repo"
        else
            # mariner is only supported on prod and insiders-slow channels
            script_exit "Invalid channel: $CHANNEL. Available channels for $DISTRO_FAMILY are prod and insiders-slow channel only." $ERR_INVALID_CHANNEL
        fi
        retry_quietly 2 "dnf -y makecache" "[!] unable to refresh the repos properly"
    fi

    local version=""
    if [ ! -z "$MDE_VERSION" ]; then
        version=$(validate_mde_version)
        local exit_code=$?
        if [ "$exit_code" -ne 0 ]; then
            script_exit "Version validation failed for $MDE_VERSION" $exit_code
        fi
        if [ -z "$version" ]; then
            script_exit "Couldn't find the version $MDE_VERSION for channel $CHANNEL. Aborting installion" $ERR_INSTALLATION_FAILED
        fi
    fi

    if [ -n "$INSTALL_PATH" ]; then
        validate_custom_path_installation_version $version  || script_exit "Custom Path installation is not supported on version $version, Minimum expected version : 101.25062.0003" $ERR_INSTALLATION_FAILED
        handle_custom_installation
    fi

    write_mdc_installation_state || log_warning "[!] Unable to persist MDC provisioning state; continuing installation"

    ### Install MDE ###
    log_info "[>] installing MDE"
    run_quietly "$PKG_MGR_INVOKER install mdatp$version" "unable to install MDE" $ERR_INSTALLATION_FAILED

    sleep 5
    log_info "[v] Installation complete!"
}

write_azure_linux_beta_repository()
(
    set -o pipefail
    printf '[%s]\nname=Azure Linux 4.0 Beta Microsoft (insiders-slow)\nbaseurl=%s\nenabled=1\ngpgcheck=1\ngpgkey=%s\n' \
        "$1" "$2" "$3" | install -m 0644 /dev/stdin "$4"
)

install_on_azurelinux()
{
    local packages=()
    local pkg_version=
    local repo=

    retry_quietly 2 "dnf -y makecache" "[!] unable to refresh the repos properly"

    if [ -z "$SKIP_PMC_SETUP" ]; then 
        if [[ "$VERSION" != 4* ]]; then
            # To use config-manager plugin, install dnf-plugins-core package
            run_quietly "$PKG_MGR_INVOKER install dnf-plugins-core" "failed to install dnf-plugins-core"
        fi

        ### Configure the repository ###
        log_info "[>] configuring the repository"

        if [[ "$VERSION" == 4* ]]; then
            local beta_repo_name="azurelinux-4.0-beta-microsoft-${ARCHITECTURE}"
            local beta_repo_file="/etc/yum.repos.d/${beta_repo_name}.repo"
            local -a dnf_args=()
            [[ -n "$ASSUMEYES" ]] && dnf_args+=("$ASSUMEYES")

            case "$CHANNEL" in
                prod)
                    local -a dnf_bootstrap_args=("${dnf_args[@]}")
                    if [ -f "$beta_repo_file" ]; then
                        dnf_bootstrap_args+=(--disablerepo="$beta_repo_name")
                    fi
                    run_quietly "$PKG_MGR" "unable to install azurelinux-repos" $ERR_FAILED_REPO_SETUP -- "${dnf_bootstrap_args[@]}" install azurelinux-repos dnf5-plugins
                    run_quietly "$PKG_MGR" "unable to enable azurelinux-microsoft repo" $ERR_FAILED_REPO_SETUP -- "${dnf_bootstrap_args[@]}" config-manager setopt azurelinux-microsoft.enabled=1
                    run_quietly rm "unable to remove the Azure Linux 4.0 beta repository" "$ERR_FAILED_REPO_SETUP" -- -f "$beta_repo_file"
                    ;;
                insiders-slow)
                    run_quietly write_azure_linux_beta_repository "unable to configure the Azure Linux 4.0 beta repository" "$ERR_FAILED_REPO_SETUP" -- \
                        "$beta_repo_name" "https://packages.microsoft.com/yumrepos/${beta_repo_name}/" \
                        "file:///etc/pki/rpm-gpg/RPM-GPG-KEY-azurelinux-\$releasever-\$basearch" "$beta_repo_file"
                    ;;
                *)
                    script_exit "Invalid channel: $CHANNEL. Available channels for $DISTRO_FAMILY $VERSION are prod and insiders-slow." $ERR_INVALID_CHANNEL
                    ;;
            esac
        elif [ "$CHANNEL" = "prod" ]; then
            run_quietly "$PKG_MGR_INVOKER install azurelinux-repos-ms-non-oss" "unable to install azurelinux-repos-ms-non-oss"
            run_quietly "$PKG_MGR_INVOKER config-manager --enable azurelinux-official-ms-non-oss" "unable to enable ms-non-oss repo"
            # Disable preview repo only if it exists
            if dnf repolist --all 2>/dev/null | grep -q "azurelinux-official-ms-non-oss-preview"; then
                run_quietly "$PKG_MGR_INVOKER config-manager --disable azurelinux-official-ms-non-oss-preview" "unable to disable ms-non-oss-preview repo"
            fi
        else
            ### Add Preview Repo File ###
            run_quietly "$PKG_MGR_INVOKER install azurelinux-repos-ms-non-oss-preview" "unable to install azurelinux-repos-ms-non-oss-preview"
            run_quietly "$PKG_MGR_INVOKER config-manager --enable azurelinux-official-ms-non-oss-preview" "unable to enable ms-non-oss-preview repo"
        fi
        retry_quietly 2 "dnf -y makecache" "[!] unable to refresh the repos properly"
    fi

    local version=""
    if [ ! -z "$MDE_VERSION" ]; then
        version=$(validate_mde_version)
        local exit_code=$?
        if [ "$exit_code" -ne 0 ]; then
            script_exit "Version validation failed for $MDE_VERSION" $exit_code
        fi
        if [ -z "$version" ]; then
            script_exit "Couldn't find the version $MDE_VERSION for channel $CHANNEL. Aborting installion" $ERR_INSTALLATION_FAILED
        fi
    fi

    if [ -n "$INSTALL_PATH" ]; then
        validate_custom_path_installation_version $version  || script_exit "Custom Path installation is not supported on version $version, Minimum expected version : 101.25062.0003" $ERR_INSTALLATION_FAILED
        handle_custom_installation
    fi

    write_mdc_installation_state || log_warning "[!] Unable to persist MDC provisioning state; continuing installation"

    ### Install MDE ###
    log_info "[>] installing MDE"
    run_quietly "$PKG_MGR_INVOKER install mdatp$version" "unable to install MDE" $ERR_INSTALLATION_FAILED

    sleep 5
    log_info "[v] Installation complete!"
}

install_on_fedora()
{
    local packages=()
    local pkg_version=
    local repo=packages-microsoft-com
    local effective_distro=

    retry_quietly 2 "$PKG_MGR -y makecache" "[!] unable to refresh the repos properly"

    # curl-minimal results into issues when present and trying to install curl, so skip installing
    # the curl over Amazon Linux 2023
    if ! ([[ "$VERSION" == "2023" ]] && [[ "$DISTRO" == "amzn" ]] && check_if_pkg_is_installed curl-minimal); then
        packages=(curl)
    fi

    if [ -z "$SKIP_PMC_SETUP" ]; then
        if [ "$PKG_MGR" = "dnf" ]; then
            packages=("${packages[@]}" dnf-plugins-core)
        else
            packages=("${packages[@]}" yum-utils)
        fi

        if [[ $SCALED_VERSION == 7* ]] && [[ "$DISTRO" == "rhel" ]]; then
            packages=("${packages[@]}" deltarpm)
        fi

        install_required_pkgs "${packages[@]}"

        ### Configure the repo name from which package should be installed
        local repo_name=${repo}-${CHANNEL}
        local repo_channel="${CHANNEL#insiders-}"  
        case "$DISTRO:$SCALED_VERSION:$CHANNEL" in
            centos:8:insiders-slow | centos:8:insiders-fast)
                repo_name="packages-microsoft-com-${repo_channel}-prod"
                ;;
            rhel:7.2:insiders-slow | rhel:7.2:insiders-fast)
                repo_name="packages-microsoft-com-${repo_channel}-prod"
                ;;
            rhel:7.4:insiders-slow)
                repo_name="packages-microsoft-com-slow-prod"
                ;;
        esac

        if [ "$DISTRO" = "fedora" ]; then
            # Fedora 43+ uses its own packages.microsoft.com/fedora/<version>
            # repo. Older Fedora releases are not populated there yet, so they
            # fall back to the rhel repo (paired with SCALED_VERSION=8).
            if fedora_uses_native_repo; then
                effective_distro="fedora"
            else
                effective_distro="rhel"
            fi
        elif [ "$DISTRO" = "ol" ]; then
            effective_distro="rhel"
        elif [ "$DISTRO" = "almalinux" ]; then
            effective_distro="alma"
        elif [ "$DISTRO" = "amzn" ]; then
            effective_distro="amazonlinux"
        else
            effective_distro="$DISTRO"
        fi

        # Configure repository if it does not exist
        $PKG_MGR -q repolist "$repo_name" | grep "$repo_name"
        found_repo=$?
        if [ $found_repo -eq 0 ]; then
            log_info "[i] repository already configured"
        else
            log_info "[>] configuring the repository"

            # Use appropriate config manager based on package manager
            if [ "$PKG_MGR" = "dnf" ]; then
                # Fedora 41+ ships dnf5 which dropped --add-repo=<URL> in favor of
                # `addrepo --from-repofile=<URL>`. Detect the major version up front
                # so legacy hosts surface real transport errors (DNS, PMC 5xx, GPG)
                local repo_url="$PMC_URL/$effective_distro/$SCALED_VERSION/$CHANNEL.repo"
                local dnf_major
                dnf_major=$(LC_ALL=C "$PKG_MGR" --version 2>/dev/null | head -n1 | grep -oE '[0-9]+' | head -n1)
                if [ "${dnf_major:-4}" -ge 5 ]; then
                    run_quietly "$PKG_MGR config-manager addrepo --from-repofile=\"$repo_url\"" "Unable to fetch the repo" $ERR_FAILED_REPO_SETUP
                else
                    run_quietly "$PKG_MGR config-manager --add-repo=\"$repo_url\"" "Unable to fetch the repo" $ERR_FAILED_REPO_SETUP
                fi
            else
                run_quietly "yum-config-manager --add-repo=$PMC_URL/$effective_distro/$SCALED_VERSION/$CHANNEL.repo" "Unable to fetch the repo" $ERR_FAILED_REPO_SETUP
            fi

            ### Fetch the gpg key ###
            # Fedora installs from its native PMC repo validate packages against
            # the 2025-rotated Microsoft signing key; older RPM distros keep the
            # long-standing key. Gate on fedora_uses_native_repo (VERSION >= 43)
            # rather than an exact 43 match so the key stays aligned with the
            # repo-routing threshold as the bound widens.
            local gpg_key_url="https://packages.microsoft.com/keys/microsoft.asc"
            if [ "$DISTRO" = "fedora" ] && fedora_uses_native_repo; then
                gpg_key_url="https://packages.microsoft.com/keys/microsoft-2025.asc"
            fi
            run_quietly "curl $gpg_key_url > microsoft.asc" "unable to fetch gpg key" $ERR_FAILED_REPO_SETUP
            run_quietly "rpm --import microsoft.asc" "unable to import gpg key" $ERR_FAILED_REPO_SETUP
        fi

        # A prior --clean/--remove can leave the PMC repo present but disabled.
        # In that case `addrepo`/`--add-repo` above is a no-op and the subsequent
        # `makecache --refresh` silently skips the repo, so version validation
        # (a plain `dnf search`, which only looks at enabled repos) cannot find
        # the package. Force-enable the repo first. dnf4 uses `--set-enabled`;
        # dnf5 uses `setopt <repo>.enabled=1`. Non-fatal.
        if [ "$PKG_MGR" = "dnf" ]; then
            "$PKG_MGR" config-manager --set-enabled "$repo_name" >/dev/null 2>&1 \
                || "$PKG_MGR" config-manager setopt "${repo_name}.enabled=1" >/dev/null 2>&1 \
                || true
        fi

        # On dnf (especially dnf5/Fedora 41+) a plain `makecache` may reuse stale
        # cached metadata left behind after a previous --clean, so a freshly
        # (re-)added PMC repo is never actually downloaded and the subsequent
        # version validation cannot find the package. --refresh forces the
        # metadata to be re-fetched. yum is left unchanged.
        if [ "$PKG_MGR" = "dnf" ]; then
            retry_quietly 2 "$PKG_MGR -y makecache --refresh" "[!] unable to refresh the repos properly"
        else
            retry_quietly 2 "$PKG_MGR -y makecache" "[!] unable to refresh the repos properly"
        fi
    else
        # Try to install/find packages, don't exit the script if it fails.
        install_required_pkgs --no-exit "${packages[@]}"
    fi

    local version=""
    if [ ! -z "$MDE_VERSION" ]; then
        version=$(validate_mde_version)
        local exit_code=$?
        if [ "$exit_code" -ne 0 ]; then
            script_exit "Version validation failed for $MDE_VERSION" $exit_code
        fi
        if [ -z "$version" ]; then
            script_exit "Couldn't find the version $MDE_VERSION for channel $CHANNEL. Aborting installion" $ERR_INSTALLATION_FAILED
        fi
    fi

    if [ -n "$INSTALL_PATH" ]; then
        validate_custom_path_installation_version $version  || script_exit "Custom Path installation is not supported on version $version, Minimum expected version : 101.25062.0003" $ERR_INSTALLATION_FAILED
        handle_custom_installation
    fi

    write_mdc_installation_state || log_warning "[!] Unable to persist MDC provisioning state; continuing installation"

    ### Install MDE ###
    log_info "[>] installing MDE"

    if [ "$ARCHITECTURE" = "aarch64" ] || [ -z "$repo_name" ]; then
        run_quietly "$PKG_MGR_INVOKER install mdatp$version" "unable to install MDE" $ERR_INSTALLATION_FAILED
    else
        run_quietly "$PKG_MGR_INVOKER --enablerepo=$repo_name install mdatp$version" "unable to install MDE" $ERR_INSTALLATION_FAILED
    fi

    sleep 5
    log_info "[v] Installation complete!"
}

install_on_sles()
{
    local packages=()
    local pkg_version=
    local repo=packages-microsoft-com
    local ZYPP_LOCK_TIMEOUT=120
    export ZYPP_LOCK_TIMEOUT

    retry_quietly 2 "zypper --non-interactive --gpg-auto-import-keys refresh" "[!] unable to refresh the repos properly"

    packages=(curl)
    if [ -z "$SKIP_PMC_SETUP" ]; then 
        install_required_pkgs "${packages[@]}"

        if ! wait_for_package_manager_to_complete; then
            script_exit "Package manager remained busy after 120 seconds" $ERR_INSTALLATION_FAILED
            return "$ERR_INSTALLATION_FAILED"
        fi

        ### Configure the repository ###
        local repo_name=${repo}-${CHANNEL}

        # add repository if it does not exist
        lines=$($PKG_MGR_INVOKER lr | grep "$repo_name" | wc -l)

        if [ $lines -eq 0 ]; then
            log_info "[>] configuring the repository"
            run_quietly "$PKG_MGR_INVOKER addrepo -c -f -n $repo_name https://packages.microsoft.com/config/$DISTRO/$SCALED_VERSION/$CHANNEL.repo" "unable to load repo" $ERR_FAILED_REPO_SETUP
        else
            log_info "[i] repository already configured"
        fi

        ### Best-effort, idempotent import of the Microsoft GPG key (zypper --gpg-auto-import-keys retries as a fallback).
        if [[ "$DISTRO" =~ ^(sles|sle-hpc|sles_sap)$ ]] && [[ "$VERSION" == 16* ]]; then
            run_quietly "rpm --import https://packages.microsoft.com/keys/microsoft-2025.asc" "[!] unable to fetch gpg key (continuing; zypper auto-import will retry)"
        else
            run_quietly "rpm --import https://packages.microsoft.com/keys/microsoft.asc" "[!] unable to fetch gpg key (continuing; zypper auto-import will retry)"
        fi

        retry_quietly 2 "zypper --non-interactive --gpg-auto-import-keys refresh" "[!] unable to refresh the repos properly"
    else
        # Try to install/find packages, don't exit the script if it fails.
        install_required_pkgs --no-exit "${packages[@]}"
        if ! wait_for_package_manager_to_complete; then
            script_exit "Package manager remained busy after 120 seconds" $ERR_INSTALLATION_FAILED
            return "$ERR_INSTALLATION_FAILED"
        fi
    fi

    local version=""
    if [ ! -z "$MDE_VERSION" ]; then
        version=$(validate_mde_version)
        local exit_code=$?
        if [ "$exit_code" -ne 0 ]; then
            script_exit "Version validation failed for $MDE_VERSION" $exit_code
        fi
        if [ -z "$version" ]; then
            script_exit "Couldn't find the version $MDE_VERSION for channel $CHANNEL. Aborting installion" $ERR_INSTALLATION_FAILED
        fi
    fi

    if [ ! -z "$INSTALL_PATH" ]; then
        validate_custom_path_installation_version $version  || script_exit "Custom Path installation is not supported on version $version, Minimum expected version : 101.25062.0003" $ERR_INSTALLATION_FAILED
        handle_custom_installation
    fi

    write_mdc_installation_state || log_warning "[!] Unable to persist MDC provisioning state; continuing installation"

    ### Install MDE ###
    log_info "[>] installing MDE"

    if [ -z "$repo_name" ]; then
        run_quietly "$PKG_MGR_INVOKER --gpg-auto-import-keys install $ASSUMEYES mdatp$version" "[!] failed to install MDE" $ERR_INSTALLATION_FAILED
    else
        run_quietly "$PKG_MGR_INVOKER --gpg-auto-import-keys install $ASSUMEYES ${repo_name}:mdatp$version" "[!] failed to install MDE" $ERR_INSTALLATION_FAILED
    fi

    sleep 5
    log_info "[v] Installation complete!"
}

remove_repo()
{
    # Remove mdatp if installed
    if check_if_pkg_is_installed mdatp; then
        current_channel=$(get_mdatp_channel)
        if [ "$CHANNEL" = "$current_channel" ]; then
            log_info "[i] MDE is installed for $CHANNEL"
            remove_mdatp
        fi
    fi

    log_info "[>] Removing repo for $CHANNEL"

    local cmd_status
    # Remove configured packages.microsoft.com repository
    if [ "$DISTRO" = "sles" ] || [ "$DISTRO" = "sle-hpc" ]; then
        local repo=packages-microsoft-com
        local repo_name=${repo}-${CHANNEL}

        run_quietly "$PKG_MGR_INVOKER removerepo $repo_name" "failed to remove repo"
    
    elif [ "$DISTRO_FAMILY" = "fedora" ]; then
        local repo=packages-microsoft-com
        local repo_name=${repo}-${CHANNEL}
        local repo_channel="${CHANNEL#insiders-}"  
        case "$DISTRO:$SCALED_VERSION:$CHANNEL" in
            centos:8:insiders-slow | centos:8:insiders-fast)
                repo_name="packages-microsoft-com-${repo_channel}-prod"
                ;;
            rhel:7.2:insiders-slow | rhel:7.2:insiders-fast)
                repo_name="packages-microsoft-com-${repo_channel}-prod"
                ;;
            rhel:7.4:insiders-slow)
                repo_name="packages-microsoft-com-slow-prod"
                ;;
        esac

        $PKG_MGR -q repolist $repo_name | grep "$repo_name" &> /dev/null
        cmd_status=$?
        if [ $cmd_status -eq 0 ]; then
            # Use appropriate config manager based on package manager
            if [ "$PKG_MGR" = "dnf" ]; then
                # Fedora 41+ ships dnf5 which dropped `config-manager --disable`
                # in favor of `config-manager setopt <repo>.enabled=0`. Detect the
                # major version so legacy dnf4 hosts keep using the old syntax.
                local dnf_major
                dnf_major=$(LC_ALL=C "$PKG_MGR" --version 2>/dev/null | head -n1 | grep -oE '[0-9]+' | head -n1)
                if [ "${dnf_major:-4}" -ge 5 ]; then
                    run_quietly "dnf config-manager setopt $repo_name.enabled=0" "Unable to disable the repo" $ERR_FAILED_REPO_CLEANUP
                else
                    run_quietly "dnf config-manager --disable $repo_name" "Unable to disable the repo" $ERR_FAILED_REPO_CLEANUP
                fi
            else
                run_quietly "yum-config-manager --disable $repo_name" "Unable to disable the repo" $ERR_FAILED_REPO_CLEANUP
            fi
            run_quietly "find /etc/yum.repos.d -exec grep -lqR \"\[$repo_name\]\" '{}' \; -delete" "Unable to remove repo" $ERR_FAILED_REPO_CLEANUP
        else
            log_info "[i] nothing to clean up"
        fi
    
    elif [ "$DISTRO_FAMILY" = "debian" ]; then
        if [ -f "/etc/apt/sources.list.d/microsoft-$CHANNEL.list" ]; then
            run_quietly "rm -f '/etc/apt/sources.list.d/microsoft-$CHANNEL.list'" "unable to remove repo list" $ERR_FAILED_REPO_CLEANUP
        fi
    elif [ "$DISTRO_FAMILY" = "mariner" ]; then # in case of mariner, do not remove the repo
        log_info "[i] nothing to clean up"
        return
    elif [ "$DISTRO_FAMILY" = "azurelinux" ]; then
        # Azure Linux 3 uses the azurelinux-repos-* packages and the repo is
        # left in place; only the manually configured Azure Linux 4.0 beta repo
        # file is removed here.
        local al4_repo_file="/etc/yum.repos.d/azurelinux-4.0-beta-microsoft-${ARCHITECTURE}.repo"
        if [ -f "$al4_repo_file" ]; then
            run_quietly "rm -f '$al4_repo_file'" "unable to remove the Azure Linux 4.0 beta repository" $ERR_FAILED_REPO_CLEANUP
            log_info "[v] Repo removed for $CHANNEL"
        else
            # Azure Linux 3 has no manually configured beta repo; this is a no-op,
            # so do not claim a removal (matches the mariner no-op path).
            log_info "[i] nothing to clean up"
        fi
        return
    else
        script_exit "unsupported distro for remove repo $DISTRO" $ERR_UNSUPPORTED_DISTRO
    fi

    log_info "[v] Repo removed for $CHANNEL"
}

upgrade_mdatp()
{
    if [ -z "$1" ]; then
        script_exit "INTERNAL ERROR. upgrade_mdatp requires an argument (the upgrade command)" $ERR_INTERNAL
    fi

    exit_if_mde_not_installed
    if [[ "$INSTALL_MODE" == "u" ]]; then
        ensure_mdatp_service_ready || log_warning "[!] MDE service recovery failed; continuing existing upgrade flow"
    fi

    local VERSION_BEFORE_UPDATE VERSION_AFTER_UPDATE version current_version requested_version
    VERSION_BEFORE_UPDATE=$(get_mdatp_version)
    log_info "[i] Current $VERSION_BEFORE_UPDATE"

    local version=""
    if [ ! -z "$MDE_VERSION" ]; then
        version=$(validate_mde_version)
        local exit_code=$?
        if [ "$exit_code" -ne 0 ]; then
            script_exit "Version validation failed for $MDE_VERSION" $exit_code
        fi
        if [ -z "$version" ]; then
            script_exit "Couldn't find the version $MDE_VERSION for channel $CHANNEL. Aborting upgrade" $ERR_INSTALLATION_FAILED
        fi
    fi

    current_version=$(echo "$VERSION_BEFORE_UPDATE" | sed 's/^[ \t\n]*//;s/[ \t\n]*$//' | awk '{print $NF}' | awk -F. '{ printf("%d%05d%05d\n", $1,$2,$3); }')
    requested_version=$(echo "$MDE_VERSION" | awk -F. '{ printf("%d%05d%05d\n", $1,$2,$3); }')

    if [[ "$INSTALL_MODE" == "d" && "$current_version" -lt "$requested_version" ]]; then
        script_exit "For downgrade the requested version[$MDE_VERSION] should be older than current version[$VERSION_BEFORE_UPDATE]"
    elif [[ "$INSTALL_MODE" == "u" && ! -z "$MDE_VERSION" && "$current_version" -gt "$requested_version" ]]; then
        script_exit "For upgrade the requested version[$MDE_VERSION] should be newer than current version[$VERSION_BEFORE_UPDATE]. If you want to move to an older version instead, retry with --downgrade flag"
    fi

    write_mdc_installation_state || log_warning "[!] Unable to persist MDC provisioning state; continuing installation"
    run_quietly "$PKG_MGR_INVOKER $1 mdatp$version" "Unable to upgrade MDE" $ERR_INSTALLATION_FAILED

    VERSION_AFTER_UPDATE=$(get_mdatp_version)
    if [ "$VERSION_BEFORE_UPDATE" = "$VERSION_AFTER_UPDATE" ]; then
        log_info "[i] MDE is already up to date."
    else
        # check install mode and log appropriate message
        if [[ "$INSTALL_MODE" == "d" ]]; then
            log_info "[v] downgrade successful!"
        else
            log_info "[v] upgrade successful!"
        fi
    fi
}

remove_mdatp()
{
    exit_if_mde_not_installed

    log_info "[>] Removing MDE" 

    run_quietly "$PKG_MGR_INVOKER remove mdatp" "unable to remove MDE" $ERR_UNINSTALLATION_FAILED
}

rhel6_supported_version()
{
    local SUPPORTED_RHEL6_VERSIONS=("6.7" "6.8" "6.9" "6.10")
    for version in "${SUPPORTED_RHEL6_VERSIONS[@]}"; do
        if [[ "$1" == "$version" ]]; then 
            return 0
        fi
    done
    return 1    
}

# Returns 0 (true) when the current Fedora VERSION has a dedicated
# packages.microsoft.com/fedora/<version> repo populated in PMC. Older Fedora
# releases fall back to the rhel/8 repo until their repos are populated.
fedora_uses_native_repo()
{
    local major="${VERSION%%.*}"
    [[ "$major" =~ ^[0-9]+$ ]] && [ "$major" -ge 43 ]
}

scale_version_id()
{
    ### We dont have pmc repos for rhel versions > 7.4. Generalizing all the 7* repos to 7 and 8* repos to 8
    if [ "$DISTRO_FAMILY" = "fedora" ]; then
        if [[ "$DISTRO" == "fedora" ]]; then
            # Fedora 43+ has a dedicated packages.microsoft.com/fedora/<version>
            # repo. Older Fedora releases are not populated there yet, so keep
            # the historical rhel/8 mapping until their PMC repos come online.
            if fedora_uses_native_repo; then
                SCALED_VERSION=$VERSION
            else
                SCALED_VERSION=8
            fi
        elif [[ $VERSION == 6* ]]; then
            if rhel6_supported_version $VERSION; then # support versions 6.7+
                if [ "$DISTRO" = "centos" ] || [ "$DISTRO" = "rhel" ]; then
                    SCALED_VERSION=6
                else
                    script_exit "unsupported version: $DISTRO $VERSION" $ERR_UNSUPPORTED_VERSION
                fi
            else
               script_exit "unsupported version: $DISTRO $VERSION" $ERR_UNSUPPORTED_VERSION
            fi

        elif [[ $VERSION == 7* ]]; then
            SCALED_VERSION=7
        elif [[ $VERSION == 8* ]]; then
            SCALED_VERSION=8
        elif [[ $VERSION == 9* ]]; then
            if [[ $DISTRO == "almalinux" || $DISTRO == "rocky" || $DISTRO == "centos" ]]; then
                SCALED_VERSION=9
            else
                SCALED_VERSION=9.0
            fi
        elif [[ "$VERSION" == 10* ]] && [[ "$DISTRO" == "centos" || "$DISTRO" == "rhel" || "$DISTRO" == "ol" || "$DISTRO" == "almalinux" || "$DISTRO" == "rocky" ]]; then
            SCALED_VERSION=10
        elif [[ $DISTRO == "amzn" ]] &&  [[ $VERSION == "2" || $VERSION == "2023" ]]; then # For Amazon Linux the scaled version is 2023 or 2
            SCALED_VERSION=$VERSION
        else
            script_exit "unsupported version: $DISTRO $VERSION" $ERR_UNSUPPORTED_VERSION
        fi
    elif [ "$DISTRO_FAMILY" = "mariner" ]; then
        if [[ $VERSION == 2* ]]; then
            SCALED_VERSION=2
        else
            script_exit "unsupported version: $DISTRO $VERSION" $ERR_UNSUPPORTED_VERSION
        fi
    elif [ "$DISTRO_FAMILY" = "azurelinux" ]; then
        if [[ $VERSION == 3* ]]; then
            SCALED_VERSION=3
        elif [[ $VERSION == 4* ]]; then
            SCALED_VERSION=4
        else
            script_exit "unsupported version: $DISTRO $VERSION" $ERR_UNSUPPORTED_VERSION
        fi
    elif [ "$DISTRO_FAMILY" = "sles" ]; then
        if [[ "$DISTRO" == "opensuse-leap" || "$DISTRO" == "opensuse" ]]; then
            if [[ $VERSION == 15* ]]; then
                SCALED_VERSION=15
            elif [[ $VERSION == 16* ]]; then
                SCALED_VERSION=16
            else
                script_exit "unsupported version: $DISTRO $VERSION" $ERR_UNSUPPORTED_VERSION
            fi
        elif [[ $VERSION == 12* ]]; then
            SCALED_VERSION=12
        elif [[ $VERSION == 15* ]]; then
            SCALED_VERSION=15
        elif [[ $VERSION == 16* ]]; then
            SCALED_VERSION=16
        else
            script_exit "unsupported version: $DISTRO $VERSION" $ERR_UNSUPPORTED_VERSION
        fi
    elif [[ $DISTRO == "ubuntu" ]] && [[ $VERSION != "16.04" ]] && [[ $VERSION != "18.04" ]] && [[ $VERSION != "20.04" ]] && [[ $VERSION != "22.04" ]] && [[ $VERSION != "24.04" ]] && [[ $VERSION != "26.04" ]]; then
        SCALED_VERSION=18.04
    else
        # no problems with 
        SCALED_VERSION=$VERSION
    fi
    log_info "[v] scaled: $SCALED_VERSION"
}

parse_interpreter_args()
{
    # Fill the caller's local interpreter_args; group quotes without shell expansion.
    local text="$1" word="" quote="" char next escaped=0 started=0
    interpreter_args=()
    while [[ -n "$text" ]]; do
        char=${text:0:1}
        text=${text:1}
        if [[ "$escaped" -eq 1 ]]; then
            word+="$char"
            escaped=0
        elif [[ "$quote" == "'" ]]; then
            if [[ "$char" == "'" ]]; then quote=""; else word+="$char"; fi
        elif [[ "$char" == \\ ]]; then
            next=${text:0:1}
            if [[ "$quote" == '"' && "$next" != \\ && "$next" != '"' &&
                  "$next" != '$' && "$next" != '`' ]]; then
                word+="$char"
            else
                escaped=1
            fi
        elif [[ "$quote" == '"' ]]; then
            if [[ "$char" == '"' ]]; then quote=""; else word+="$char"; fi
        elif [[ "$char" == "'" || "$char" == '"' ]]; then
            quote="$char"
        elif [[ "$char" == ' ' || "$char" == $'\t' ]]; then
            if [[ "$started" -eq 1 ]]; then
                interpreter_args+=("$word")
                word=""
                started=0
            fi
            continue
        else
            word+="$char"
        fi
        started=1
    done
    if [[ -n "$quote" || "$escaped" -eq 1 ]]; then
        interpreter_args=()
        return 1
    fi
    if [[ "$started" -eq 1 ]]; then
        interpreter_args+=("$word")
    fi
    if [[ -z "${interpreter_args[0]-}" ]]; then
        interpreter_args=()
        return 1
    fi
    return 0
}

onboard_device()
{
    exit_if_mde_not_installed

    if check_if_device_is_onboarded; then
        log_info "[i] MDE already onboarded"
        return
    fi

    if [ ! -f "$ONBOARDING_SCRIPT" ]; then
        script_exit "error: onboarding script not found." $ERR_ONBOARDING_NOT_FOUND
    fi

    local onboarding_arg="$ONBOARDING_SCRIPT"
    [[ "$onboarding_arg" == -* ]] && onboarding_arg="./$onboarding_arg"

    if [[ $ONBOARDING_SCRIPT == *.py ]]; then
        # Make sure python is installed
        PYTHON=$(command -v python 2>/dev/null || command -v python3 2>/dev/null)

        if [ $? -ne 0 ]; then
            script_exit "error: cound not locate python." $ERR_FAILED_DEPENDENCY
        fi

        #remove mdatp_offboard.json if present
        mdatp_offboard_file=/etc/opt/microsoft/mdatp/mdatp_offboard.json
        if [ -f "$mdatp_offboard_file" ]; then
            echo "found mdatp_offboard file"
            run_quietly "rm -f $mdatp_offboard_file" "error: failed to remove offboarding blob" $ERR_ONBOARDING_FAILED
            if [ ! -f "$mdatp_offboard_file" ]; then
                echo "removed mdatp_offboard file"
            else
                echo "failed to remove mdatp_offboard file"
            fi
        fi

        # Run onboarding script
        sleep 1
        run_quietly "$PYTHON" "error: python onboarding failed" $ERR_ONBOARDING_FAILED -- "$onboarding_arg"

    elif [[ $ONBOARDING_SCRIPT == *.sh ]]; then        
        shebang_line=$(head -n 1 -- "$ONBOARDING_SCRIPT")
        if [[ "$shebang_line" == \#!* ]]; then
            interpreter_path=${shebang_line:2}
            local -a interpreter_args=()
            if ! parse_interpreter_args "$interpreter_path"; then
                script_exit "error: invalid onboarding shebang." $ERR_ONBOARDING_FAILED
            fi
            run_quietly "${interpreter_args[0]}" "error: $interpreter_path onboarding failed" $ERR_ONBOARDING_FAILED -- "${interpreter_args[@]:1}" "$onboarding_arg"
        else
            run_quietly sh "error: sh onboarding failed" $ERR_ONBOARDING_FAILED -- "$onboarding_arg"
        fi

    elif [[ $ONBOARDING_SCRIPT == *.json ]]; then
        local onboarding_dir=/etc/opt/microsoft/mdatp/
        if [ -d "$onboarding_dir" ]; then
            run_quietly cp "error: JSON onboarding failed" $ERR_ONBOARDING_FAILED -- "$onboarding_arg" "$onboarding_dir/mdatp_onboard.json"
        else
            script_exit "error: JSON onboarding failed. mdatp is not installed or installation failed." $ERR_ONBOARDING_FAILED
        fi
    else
        script_exit "error: unknown onboarding script type." $ERR_ONBOARDING_FAILED
    fi

    # validate onboarding
    local license_found
    license_found=false

    for ((i = 1; i <= 8; i++)); do
        sleep 10 # Delay for 10 seconds before checking the license status

        # Check if licensed field is true
        if check_if_device_is_onboarded; then
            license_found=true
            break
        fi
    done

    if [ "$license_found" = "false" ]; then
        script_exit "onboarding failed" $ERR_ONBOARDING_FAILED
    fi

    log_info "[v] Onboarded"
}

offboard_device()
{
    exit_if_mde_not_installed

    if ! check_if_device_is_onboarded; then
        log_info "[i] MDE already offboarded"
        return
    fi

    if [ ! -f "$OFFBOARDING_SCRIPT" ]; then
        script_exit "error: offboarding script not found." $ERR_OFFBOARDING_NOT_FOUND
    fi

    local offboarding_arg="$OFFBOARDING_SCRIPT"
    [[ "$offboarding_arg" == -* ]] && offboarding_arg="./$offboarding_arg"

    local cmd_status
    if [[ $OFFBOARDING_SCRIPT == *.py ]]; then
        # Make sure python is installed
        PYTHON=$(command -v python || command -v python3)

        cmd_status=$?
        if [ $cmd_status -ne 0 ]; then
            script_exit "error: cound not locate python." $ERR_FAILED_DEPENDENCY
        fi

        # Run offboarding script
        sleep 1
        run_quietly "$PYTHON" "error: python offboarding failed" $ERR_OFFBOARDING_FAILED -- "$offboarding_arg"

    elif [[ $OFFBOARDING_SCRIPT == *.sh ]]; then        
        run_quietly sh "error: bash offboarding failed" $ERR_OFFBOARDING_FAILED -- "$offboarding_arg"

    else
        script_exit "error: unknown offboarding script type." $ERR_OFFBOARDING_FAILED
    fi

    # validate offboarding
    local license_found
    license_found=true
    for ((i = 1; i <= 15; i++)); do
        sleep 10 # Delay for 10 seconds before checking the license status

        # Check if licensed field is false
        if ! check_if_device_is_onboarded; then
            license_found=false
            break
        fi
    done

    if [ "$license_found" = "true" ]; then
        script_exit "offboarding failed" $ERR_OFFBOARDING_FAILED "offboarding_failed"
    fi

    log_info "[v] Offboarded"
}

set_epp_to_passive_mode()
{
    exit_if_mde_not_installed

    if [[ $(get_health_field passive_mode_enabled) == "false" ]]; then
        log_info "[>] setting MDE/EPP to passive mode"
        retry_quietly 3 "mdatp config passive-mode --value enabled" "failed to set MDE to passive-mode" $ERR_PARAMETER_SET_FAILED
    else
        log_info "[i] MDE/EPP already in passive mode"
        return
    fi
    
    log_info "[v] passive mode set"
}

set_epp_to_rtp_mode()
{
    exit_if_mde_not_installed

    if [[ $(get_health_field real_time_protection_enabled) == "false" ]]; then
        log_info "[>] setting MDE/EPP to real time protection mode"
        retry_quietly 3 "mdatp config real-time-protection --value enabled" "failed to set MDE to rtp-mode" $ERR_PARAMETER_SET_FAILED
    else
        log_info "[i] MDE/EPP already in real time protection mode"
        return
    fi

    log_info "[v] real time protection mode set"
}

set_device_tags()
{
    for tag_key in "${!tags[@]}"; do
        tag_value="${tags[$tag_key]}"

        local set_tags tag_exists result value
        if [ "$tag_key" = "GROUP" ] || [ "$tag_key" = "SecurityWorkspaceId" ] || [ "$tag_key" = "AzureResourceId" ] || [ "$tag_key" = "SecurityAgentId" ]; then
            set_tags=$(get_health_field edr_device_tags)
            tag_exists=0

            result=$(echo "$set_tags" | grep -q "\"key\":\"$tag_key\""; echo "$?")
            if [ $result -eq 0 ]; then
                value=$(echo "$set_tags" | grep -o "\"key\":\"$tag_key\".*\"" | cut -d '"' -f 8)
                if [ "$value" = "$tag_value" ]; then
                    log_warning "[i] tag $tag_key already set to value $tag_value"
                    tag_exists=1
                fi
            fi

            if [ $tag_exists -eq 0 ]; then
                log_debug "[>] setting tag: ($tag_key, $tag_value)"
                retry_quietly 2 "mdatp edr tag set --name $tag_key --value $tag_value" "failed to set tag" $ERR_PARAMETER_SET_FAILED
            fi
        else
            script_exit "invalid tag name: $tag_key. supported tags: GROUP, SecurityWorkspaceId, AzureResourceId and SecurityAgentId" $ERR_TAG_NOT_SUPPORTED
        fi
    done
    log_info "[v] tags set."   
}

usage()
{
    echo "mde_installer.sh v$SCRIPT_VERSION"
    echo "usage: $1 [OPTIONS]"
    echo "Options:"
    echo "  -c|--channel              specify the channel (insiders-fast / insiders-slow / prod) from which to install. Default: prod"
    echo "  -i|--install              install the product"
    echo "  -r|--remove               uninstall the product"
    echo "  -u|--upgrade              upgrade the existing product to a newer version if available"
    echo "  -l|--downgrade            downgrade the existing product to an older version if available"
    echo "  -o|--onboard <script>     onboard MDE with the specified onboarding script"
    echo "  -f|--offboard <script>    offboard MDE with the specified offboarding script"
    echo "  -p|--passive-mode         set real-time protection to passive mode"
    echo "  -a|--rtp-mode             set real-time protection to active mode. Passive-mode and rtp-mode are mutually exclusive"
    echo "  -t|--tag                  set a tag by declaring <name> and <value>, e.g.: -t GROUP Coders"
    echo "  -q|--pre-req              check minimum system requirements for MDE (memory, CPU, disk space, supported OS) without installing"
    echo "  -x|--skip_conflict        skip conflicting application verification"
    echo "  -w|--clean                remove MDE repository from the package manager for the specified channel"
    echo "  -y|--yes                  assume yes for all mid-process prompts (default, deprecated)"
    echo "  -n|--no                   disable the default assume-yes behavior for prompts"
    echo "  -s|--verbose              enable verbose output"
    echo "  -v|--version              print the script version"
    echo "  -d|--debug                enable debug mode"
    echo "  --log-path <PATH>         also log output to PATH"
    echo "  --http-proxy <URL>        set http proxy"
    echo "  --https-proxy <URL>       set https proxy"
    echo "  --ftp-proxy <URL>         set ftp proxy"
    echo "  --mdatp <version>         install a specific version of MDE; uses the latest if not provided"
    echo "  --use-local-repo          skip MDE repository setup and use the locally configured repository"
    echo "  -b|--install-path <PATH>  specify the installation and configuration path for MDE. Default: /"
    echo "  -h|--help                 display help"
}

#__MAIN__

if [ $# -eq 0 ]; then
    usage
    script_exit "no arguments were provided. specify --help for details" $ERR_INVALID_ARGUMENTS
fi

while [ $# -ne 0 ];
do
    case "$1" in
        -c|--channel)
            if [ -z "$2" ]; then
                script_exit "$1 option requires an argument" $ERR_INVALID_ARGUMENTS
            fi
            CHANNEL=$2
            verify_channel
            shift 2
            ;;
        -i|--install)
            INSTALL_MODE="i"
            verify_privileges "install"
            shift 1
            ;;
        -u|--upgrade|--update)
            INSTALL_MODE="u"
            verify_privileges "upgrade"
            shift 1
            ;;
        -l|--downgrade)
            INSTALL_MODE="d"
            verify_privileges "downgrade"
            shift 1
            ;;
        -r|--remove)
            INSTALL_MODE="r"
            verify_privileges "remove"
            shift 1
            ;;
        -o|--onboard)
            if [ -z "$2" ]; then
                script_exit "$1 option requires an argument" $ERR_INVALID_ARGUMENTS
            fi
            ONBOARDING_SCRIPT=$2
            verify_privileges "onboard"
            shift 2
            ;;
        -f|--offboard)
            if [ -z "$2" ]; then
                script_exit "$1 option requires an argument" $ERR_INVALID_ARGUMENTS
            fi        
            OFFBOARDING_SCRIPT=$2
            verify_privileges "offboard"
            shift 2
            ;;
        -q|--pre-req)
            PRE_REQ_CHECK=1
            shift 1
            ;;
        -x|--skip_conflict)
            SKIP_CONFLICTING_APPS=1
            shift 1
            ;;
        -p|--passive-mode)
            verify_privileges "passive-mode"
            PASSIVE_MODE=1
            shift 1
            ;;
        -a|--rtp-mode)
            verify_privileges "rtp-mode"
            RTP_MODE=1
            shift 1
            ;;
        -t|--tag)
            if [[ -z "$2" || -z "$3" ]]; then
                script_exit "$1 option requires two arguments" $ERR_INVALID_ARGUMENTS
            fi
            verify_privileges "set-tag"
            tags["$2"]="$3"
            shift 3
            ;;
        -w|--clean)
            INSTALL_MODE='c'
            verify_privileges "clean"
            shift 1
            ;;
        -h|--help)
            usage "basename $0" >&2
            exit 0
            ;;
        -y|--yes)
            ASSUMEYES=-y
            shift 1
            ;;
        -n|--no)
            ASSUMEYES=
            shift 1
            ;;
        -s|--verbose)
            VERBOSE=1
            shift 1
            ;;
        -v|--version)
            script_exit "$SCRIPT_VERSION" $SUCCESS
            ;;
        -d|--debug)
            DEBUG=1
            shift 1
            ;;
        --http-proxy)
            if [[ -z "$2" ]]; then
                script_exit "$1 option requires two arguments" $ERR_INVALID_ARGUMENTS
            fi
            export http_proxy=$2
            shift 2
            ;;
        --https-proxy)
            if [[ -z "$2" ]]; then
                script_exit "$1 option requires two arguments" $ERR_INVALID_ARGUMENTS
            fi
            export https_proxy=$2
            shift 2
            ;;
        --ftp-proxy)
            if [[ -z "$2" ]]; then
                script_exit "$1 option requires two arguments" $ERR_INVALID_ARGUMENTS
            fi
            export ftp_proxy=$2
            shift 2
            ;;
        --log-path)
            if [[ -z "$2" ]]; then
                script_exit "$1 option requires two arguments" $ERR_INVALID_ARGUMENTS
            fi
            export log_path=$2
            shift 2
            ;;
        --mdatp)
            if [[ -z "$2" ]]; then
                script_exit "$1 option requires two arguments" $ERR_INVALID_ARGUMENTS
            fi
            export MDE_VERSION=$2
            shift 2
            ;;
        --use-local-repo)
            SKIP_PMC_SETUP=1
            shift 1
            ;;
        -b|--install-path)
            if [[ -z "$2" ]]; then
                script_exit "$1 option requires two arguments" $ERR_INVALID_ARGUMENTS
            else
                INSTALL_PATH=$(realpath "$2") || script_exit "Failed to resolve absolute path for $2" $ERR_INVALID_ARGUMENTS
                INSTALL_PATH="${INSTALL_PATH%/}"
            fi
            shift 2
            ;;
        *)
            echo "use -h or --help for details"
            script_exit "unknown argument $1" $ERR_INVALID_ARGUMENTS
            ;;
    esac
done

if command -v mdatp >/dev/null 2>&1; then 
    INSTALLED_MDE_CHANNEL=$(get_mdatp_channel)
    if [ "$INSTALLED_MDE_CHANNEL" != "$CHANNEL" ] && [ "$INSTALL_MODE" != 'c' ]; then
        if [ ! -z "$CHANNEL" ]; then
            echo "[i] MDE Installed with $INSTALLED_MDE_CHANNEL. Cannot switch channel to $CHANNEL. Channel is being set to $INSTALLED_MDE_CHANNEL. To update chanel remove and re-install MDE with $CHANNEL"
        fi
        CHANNEL=$INSTALLED_MDE_CHANNEL
    fi
fi

if [[ -z "${INSTALL_MODE}" && -z "${PRE_REQ_CHECK}" && -z "${ONBOARDING_SCRIPT}" && -z "${OFFBOARDING_SCRIPT}" && -z "${PASSIVE_MODE}" && -z "${RTP_MODE}" && ${#tags[@]} -eq 0 ]]; then
    script_exit "no installation mode specified. Specify --help for help" $ERR_INVALID_ARGUMENTS
fi

# Check for mutually exclusive options
if [ ! -z "$PASSIVE_MODE" ] && [ ! -z "$RTP_MODE" ]; then
    echo "Options --passive-mode and --rtp-mode are mutually exclusive."
    usage
    exit 1
fi

if [ ! -z "$SKIP_PMC_SETUP" ]; then
    if [ "$INSTALL_MODE" == 'c' ]; then
        script_exit "--clean repo option is not supported with --use-local-repo" $ERR_INVALID_ARGUMENTS
    fi

    if [ ! -z "$CHANNEL" ]; then
        script_exit "--use-local-repo option is not supported with --channel" $ERR_INVALID_ARGUMENTS
    fi
else
    if [ -z "$CHANNEL" ]; then
        if [ "$INSTALL_MODE" == 'i' ]; then
            log_info "[i] Specify the install channel using \"--channel\" argument. If not provided, mde will be installed for prod by default. Expected channel values: prod, insiders-slow, insiders-fast."
        elif [ "$INSTALL_MODE" == 'c' ]; then
            log_info "[i] Specify the cleanup channel using \"--channel\" argument. If not provided, prod repo will be cleaned up by default. Expected channel values: prod, insiders-slow, insiders-fast."
        fi
        CHANNEL=prod
    fi
fi

if [[ "$INSTALL_MODE" == 'd' && -z "$MDE_VERSION" ]]; then
    script_exit "Specify the mdatp version using --mdatp argument when using --downgrade option" $ERR_INVALID_ARGUMENTS
fi

if [[ ! -z "$INSTALL_PATH" && "$INSTALL_MODE" != 'i' ]]; then
    script_exit "install path is only supported for installation" $ERR_INVALID_ARGUMENTS
fi

if [[ -z "$MDE_VERSION" && ( "$INSTALL_MODE" == 'i' || "$INSTALL_MODE" == 'u' ) ]]; then
    log_info "[i] Specify the version to be installed using \"--mdatp\" argument. If not provided, latest mde will be installed by default."
fi


# echo "--- mde_installer.sh v$SCRIPT_VERSION ---"
log_info "--- mde_installer.sh v$SCRIPT_VERSION ---"

## Detect the architecture type
detect_arch

### Detect the distro and version number ###
detect_distro

### Scale the version number according to repos avaiable on pmc ###
scale_version_id

### Set package manager ###
set_package_manager

### Validate mininum requirements ###
if [ "$INSTALL_MODE" = "i" ] && [ -n "$PRE_REQ_CHECK" ]; then
    verify_min_requirements
fi

# Run standalone checks when no install mode or other operations are set (supports composability)
if [[ -z "$INSTALL_MODE" && -z "$RTP_MODE" && -z "$PASSIVE_MODE" && -z "$ONBOARDING_SCRIPT" && -z "$OFFBOARDING_SCRIPT" && ${#tags[@]} -eq 0 ]]; then
    [[ -n "$PRE_REQ_CHECK" ]] && verify_min_requirements
    script_exit "Standalone checks completed" $SUCCESS
fi

# Log proxy configuration if set
if [[ -n "$http_proxy" || -n "$https_proxy" ]]; then
    log_info "[v] Proxy configuration set"
fi

# Reject the policy violation before repository lookup can mask it as "version not found".
if [[ "$INSTALL_MODE" == "i" && -n "$INSTALL_PATH" && -n "$MDE_VERSION" ]]; then
    validate_custom_path_installation_version "$MDE_VERSION" ||
        script_exit "Custom Path installation is not supported on version $MDE_VERSION, Minimum expected version : 101.25062.0003" $ERR_INSTALLATION_FAILED
fi

### Act according to arguments ###
if [ "$INSTALL_MODE" = "i" ]; then

    if ! skip_if_mde_installed; then

        if [ -z $SKIP_CONFLICTING_APPS ]; then
            verify_conflicting_applications
        fi

        if [ "$DISTRO_FAMILY" = "debian" ]; then
            install_on_debian
        elif [ "$DISTRO_FAMILY" = "fedora" ]; then
            install_on_fedora
        elif [ "$DISTRO_FAMILY" = "mariner" ]; then
            install_on_mariner
        elif [ "$DISTRO_FAMILY" = "azurelinux" ]; then
            install_on_azurelinux
        elif [ "$DISTRO_FAMILY" = "sles" ]; then
            install_on_sles
        else
            script_exit "unsupported distro $DISTRO $VERSION" $ERR_UNSUPPORTED_DISTRO
        fi
    fi

elif [ "$INSTALL_MODE" = "u" ]; then

    if [ "$DISTRO_FAMILY" = "debian" ]; then
        upgrade_mdatp "install --only-upgrade"
    elif [ "$DISTRO_FAMILY" = "fedora" ]; then
        upgrade_mdatp "update"
    elif [ "$DISTRO_FAMILY" = "mariner" ]; then
        upgrade_mdatp "update"
    elif [ "$DISTRO_FAMILY" = "azurelinux" ]; then
        upgrade_mdatp "update"
    elif [ "$DISTRO_FAMILY" = "sles" ]; then
        upgrade_mdatp "up"
    else    
        script_exit "unsupported distro $DISTRO $VERSION" $ERR_UNSUPPORTED_DISTRO
    fi

elif [ "$INSTALL_MODE" = "d" ]; then

    if [ "$DISTRO_FAMILY" = "debian" ]; then
        upgrade_mdatp "install --allow-downgrades"
    elif [ "$DISTRO_FAMILY" = "fedora" ]; then
        upgrade_mdatp "downgrade"
    elif [ "$DISTRO_FAMILY" = "mariner" ]; then
        upgrade_mdatp "downgrade"
    elif [ "$DISTRO_FAMILY" = "azurelinux" ]; then
        upgrade_mdatp "downgrade"
    elif [ "$DISTRO_FAMILY" = "sles" ]; then
        upgrade_mdatp "install --oldpackage"
    else
        script_exit "unsupported distro $DISTRO $VERSION" $ERR_UNSUPPORTED_DISTRO
    fi

elif [ "$INSTALL_MODE" = "r" ]; then
    if remove_mdatp; then
        script_exit "removed MDE" $SUCCESS
    fi

elif [ "$INSTALL_MODE" = "c" ]; then
    if remove_repo; then
        script_exit "removed repo" $SUCCESS
    fi
fi

if [ ! -z $PASSIVE_MODE ]; then
    set_epp_to_passive_mode
elif [ ! -z $RTP_MODE ]; then
    set_epp_to_rtp_mode
fi

if [ ! -z "$ONBOARDING_SCRIPT" ]; then
    onboard_device
fi

if [ ! -z "$OFFBOARDING_SCRIPT" ]; then
    offboard_device
fi

if [ ${#tags[@]} -gt 0 ]; then
    set_device_tags
fi

script_exit "--- mde_installer.sh ended. ---" $SUCCESS
