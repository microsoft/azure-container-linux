#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
COMMON_HELPER="${SCRIPT_DIR}/acl/tests/azure-security-profile-test-common.sh"
VALIDATE_COMMON="${SCRIPT_DIR}/acl/validate/validate_common.sh"

# shellcheck source=acl/tests/azure-security-profile-test-common.sh
source "${COMMON_HELPER}"

VM_SSH_KEY="/tmp/test-vm-ssh-key"
setup_ssh_opts

contains_ssh_option() {
    local option="$1"
    local index

    for ((index = 0; index < ${#SSH_OPTS[@]} - 1; index++)); do
        if [[ "${SSH_OPTS[index]}" == "-o" && "${SSH_OPTS[index + 1]}" == "${option}" ]]; then
            return 0
        fi
    done

    return 1
}

contains_ssh_option "ServerAliveInterval=5"
contains_ssh_option "ServerAliveCountMax=2"

# shellcheck disable=SC2016 # Check the literal flags forwarded by the harness.
{
    grep -Fq '"--ssh-timeout=${VM_SSH_TIMEOUT}"' "${VALIDATE_COMMON}"
    grep -Fq '"--boot-timeout=${VM_BOOT_TIMEOUT}"' "${VALIDATE_COMMON}"
}

echo "azure security profile helper timeout contract passed"

# Persist attempts across the command substitution used to capture az diagnostics.
test_dir="$(mktemp -d)"
trap 'rm -rf -- "$test_dir"' EXIT
attempts="$test_dir/attempts"
info() { :; }
sleep() { :; }
# shellcheck disable=SC2032 # Only the tag tests use this stub. Reboot tests stub timeout itself.
az() {
    printf '%q ' "$@" >> "$attempts"
    printf '\n' >> "$attempts"
    if (( $(wc -l < "$attempts") <= failures )); then
        printf '%s\n' "$diagnostic" >&2
        return 17
    fi
}

check_tag_write() {
    local operation="$1" tag="$2" diagnostic="$3" failures="$4"
    local expected_attempts="$5" expected_rc="$6" rc=0
    : > "$attempts"
    update_security_profile_tag --resource-id test-vm --operation "$operation" --tags "$tag" || rc=$?
    [[ "$rc" == "$expected_rc" ]]
    [[ $(wc -l < "$attempts") -eq expected_attempts ]]
    [[ $(sort -u "$attempts" | wc -l) -eq 1 ]]
}

check_tag_write merge "acl-node-security-profile=ipe=audit" \
    "ERROR: ('Unable to connect to proxy', RemoteDisconnected('Remote end closed connection without response'))" 1 2 0
check_tag_write delete "acl-node-security-profile=" "Connection reset by peer" 2 3 0
check_tag_write merge "acl-node-security-profile=ipe=audit" "Connection reset by peer" 3 3 17
check_tag_write merge "acl-node-security-profile=ipe=audit" "AuthorizationFailed" 1 1 17
echo "azure security profile tag retry tests passed"

VM_RG=test-group
VM_NAME=test-vm
VM_IP=192.0.2.1
VM_SSH_USER="test"
VM_SSH_TIMEOUT=2
VM_BOOT_TIMEOUT=4
vm_id=11111111-2222-3333-4444-555555555555
old_id=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee
storage=https://teststorage.blob.core.windows.net
output="$test_dir/output"
printf 'Starting test image...\n[    0.100] Booting synthetic kernel\n' > "$test_dir/serial"
printf 'BM\000\377\012\000' > "$test_dir/screenshot"

info() { printf '%s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
error() { printf 'ERROR: %s\n' "$*" >&2; }
date() {
    if [[ "$1" == +%s ]]; then echo "$elapsed"; else command date "$@"; fi
}
sleep() { elapsed=$((elapsed + $1)); }
boot_id() {
    if (( elapsed == 0 )); then
        echo "$old_id"
    elif [[ "$scenario" == success ]]; then
        echo 11111111-bbbb-cccc-dddd-eeeeeeeeeeee
    else
        return 255
    fi
}

timeout() {
    printf '%s\n' "$*" >> "$attempts"
    [[ "$1" == --signal=TERM && "$2" =~ ^--kill-after=[1-9][0-9]*s$ && "$3" =~ ^[1-9][0-9]*s$ ]] || return 2
    shift 3
    case "$1 $2 $3" in
        "ssh "*) return 255 ;;
        "az vm get-instance-view")
            if [[ "$scenario" == unavailable ]]; then
                echo 'CLI error: sig=private-marker' >&2
                return 124
            fi
            if [[ "$scenario" == managed ]]; then
                printf '{"vmId":"%s","diagnosticsProfile":{"bootDiagnostics":{"enabled":true}},"instanceView":{}}\n' "$vm_id"
                return
            fi
            local screenshot="$storage/bootdiagnostics-test/console.bmp"
            [[ "$scenario" != empty ]] || screenshot=https://other.blob.core.windows.net/bootdiagnostics-test/console.bmp
            cat <<EOF
{
  "vmId": "$vm_id",
  "diagnosticsProfile": {"bootDiagnostics": {"storageUri": "$storage/"}},
  "instanceView": {
    "statuses": [
      {"code": "ProvisioningState/succeeded", "displayStatus": "sig=private-marker"},
      {"code": "PowerState/running", "message": "sig=private-marker"}
    ],
    "vmAgent": {"statuses": [{"code": "ProvisioningState/succeeded", "displayStatus": "Ready"}]},
    "bootDiagnostics": {
      "serialConsoleLogBlobUri": "$storage/bootdiagnostics-test/serial.log",
      "consoleScreenshotBlobUri": "$screenshot"
    }
  }
}
EOF
            ;;
        "az vm boot-diagnostics")
            [[ "$4" == get-boot-log-uris && "$scenario" == managed ]] || return 1
            printf '{"serialConsoleLogBlobUri":"%s/bootdiagnostics-test/serial.log?sv=test&sig=private-marker"}\n' "$storage"
            ;;
        "az storage blob")
            [[ "$4" == download && " $* " == *" --account-name teststorage "* &&
                " $* " == *" --container-name bootdiagnostics-test "* ]] || return 2
            [[ -z "${AZURE_STORAGE_CONNECTION_STRING:-}" && -z "${AZURE_STORAGE_KEY:-}" ]] || return 2
            if [[ "$scenario" == managed ]]; then
                [[ "$AZURE_STORAGE_AUTH_MODE" == key &&
                    "${AZURE_STORAGE_SAS_TOKEN:-}" == 'sv=test&sig=private-marker' ]] || return 2
            else
                [[ -z "${AZURE_STORAGE_SAS_TOKEN:-}" ]] || return 2
            fi
            local file="" name=""
            while (( $# )); do
                case "$1" in
                    --file) file="$2" ;;
                    --name) name="$2" ;;
                esac
                shift
            done
            case "$name" in
                serial.log)
                    case "$scenario" in
                        mixed)
                            echo partial > "$file"
                            echo 'CLI error: sig=private-marker' >&2
                            return 124
                            ;;
                        empty) : > "$file" ;;
                        *) cp "$test_dir/serial" "$file" ;;
                    esac
                    ;;
                console.bmp) cp "$test_dir/screenshot" "$file" ;;
                *) return 2 ;;
            esac
            ;;
        *) return 2 ;;
    esac
}

run_reboot() {
    local scenario="$1" expected_rc="$2" elapsed=0 rc=0
    local -x AZURE_STORAGE_AUTH_MODE=login AZURE_STORAGE_CONNECTION_STRING=unrelated AZURE_STORAGE_KEY=unrelated
    DIAGNOSTICS_DIR="$test_dir/$scenario"
    : > "$attempts"
    { set -x; reboot_and_wait || rc=$?; set +x; } > "$output" 2>&1
    [[ "$rc" == "$expected_rc" ]]
    grep -q '^--signal=TERM --kill-after=5s 15s ssh .* sudo reboot$' "$attempts"
    if grep -aRq 'private-marker' "$test_dir"; then
        echo "Credential leaked into diagnostics, log or command arguments" >&2
        exit 1
    fi
    if [[ "$scenario" == success ]]; then
        [[ "$elapsed" == 2 && ! -e "$DIAGNOSTICS_DIR" && $(wc -l < "$attempts") == 1 ]]
        return
    fi
    [[ "$elapsed" == "${VM_BOOT_TIMEOUT:-$VM_SSH_TIMEOUT}" ]]
    grep -q 'WARN: .*Z: VM did not come back .*reboot SSH exit=255' "$output"
    grep -q 'ERROR: VM did not come back after reboot' "$output"
    local dirs=("$DIAGNOSTICS_DIR"/*)
    [[ ${#dirs[@]} == 1 && -d "${dirs[0]}" ]]
    dir="${dirs[0]}"
}

run_reboot success 0
run_reboot custom 1
cmp "$test_dir/serial" "$dir/serial.log"
cmp "$test_dir/screenshot" "$dir/screenshot.bmp"
jq -e --arg vm "$vm_id" --arg boot "$old_id" '
    .vmId == $vm and .powerState == "PowerState/running" and .statuses[1].code == .powerState and
    .vmAgent[0].displayStatus == "Ready" and .lastBootId == $boot and .rebootSshExitCode == 255 and
    (.capturedAt | fromdateiso8601 > 0)
' "$dir/instance-view.json" >/dev/null

run_reboot mixed 1
cmp "$test_dir/screenshot" "$dir/screenshot.bmp"
[[ ! -e "$dir/serial.log" ]]
grep -q 'WARN: .*download serial.log' "$output"

run_reboot empty 1
[[ ! -e "$dir/serial.log" && ! -e "$dir/screenshot.bmp" ]]
[[ $(grep -c 'az storage blob download' "$attempts") == 1 ]]
grep -q 'WARN: .*empty serial.log' "$output"
grep -q 'WARN: .*screenshot.bmp' "$output"

run_reboot managed 1
cmp "$test_dir/serial" "$dir/serial.log"
[[ ! -e "$dir/screenshot.bmp" ]]
grep -q 'WARN: .*screenshot.bmp' "$output"

unset VM_BOOT_TIMEOUT
run_reboot unavailable 1
[[ ! -e "$dir/instance-view.json" ]]
grep -q 'WARN: .*instance view' "$output"
echo "azure security profile reboot diagnostics tests passed"
