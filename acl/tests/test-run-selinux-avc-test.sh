#!/bin/bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUTPUT=$(mktemp)
LABEL_LOG=$(mktemp)
export LABEL_LOG
trap 'rm -f -- "$OUTPUT" "$LABEL_LOG"' EXIT

dmesg() { printf '%s\n' "${DMESG_LOG:-boot completed}"; }
journalctl() { printf '%s\n' "${JOURNAL_LOG:-}"; }
getenforce() { printf '%s\n' "${MODE:-Enforcing}"; }
stat() {
    if [[ "$3" == *acl-selinux-cat.* ]]; then
        printf '%s\n' 'system_u:object_r:container_file_t:s0'
    else
        printf '%s\n' 'system_u:object_r:shadow_t:s0'
    fi
}
chcon() {
    printf '%s\n' "$*" >> "$LABEL_LOG"
}
runcon() {
    while [[ "$1" != -- ]]; do shift; done
    shift
    if [[ "$2" == /proc/self/attr/current ]]; then
        grep -Eq '^-t container_file_t /tmp/acl-selinux-context\.[^ ]+ /tmp/acl-selinux-error\.[^ ]+$' "$LABEL_LOG" || {
            echo 'Runcon streams were not labeled for the confined domain' >&2
            return 1
        }
        [[ "${CONTEXT_CAPTURE_WRITABLE:-true}" == true ]] || return 1
        if [[ "${CONTEXT_ERROR:-}" == true ]]; then
            echo 'runcon: probe executable: Permission denied' >&2
            return 1
        fi
        if [[ "${CONTEXT_STATUS:-0}" -ne 0 ]]; then
            return "$CONTEXT_STATUS"
        fi
        printf '%s\n' "${PROCESS_CONTEXT:-system_u:system_r:container_t:s0}"
    elif [[ "${READ_RESULT:-denied}" == denied ]]; then
        printf 'cat: %s: Permission denied\n' "$2" >&2
        return 1
    else
        cat "$2"
    fi
}
export -f dmesg journalctl getenforce chcon stat runcon

check_case() {
    local name="$1" expected_status="$2" expected_output="$3" status=0
    : > "$LABEL_LOG"
    bash "$SCRIPT_DIR/run-selinux-avc-test.sh" > "$OUTPUT" 2>&1 || status=$?
    if [[ "$status" -ne "$expected_status" ]] || ! grep -Fq "$expected_output" "$OUTPUT"; then
        printf 'FAIL: %s (status %s, expected %s)\n' "$name" "$status" "$expected_status" >&2
        cat "$OUTPUT" >&2
        exit 1
    fi
    printf 'PASS: %s\n' "$name"
}

check_case 'confined read is denied' 0 'Enforcing SELinux denied container_t read of shadow_t'
CONTEXT_CAPTURE_WRITABLE=false
export CONTEXT_CAPTURE_WRITABLE
check_case 'inaccessible context output fails' 1 'Cannot enter the confined container_t domain'
unset CONTEXT_CAPTURE_WRITABLE
CONTEXT_ERROR=true
export CONTEXT_ERROR
check_case 'failed domain entry reports error' 1 'runcon: probe executable: Permission denied'
unset CONTEXT_ERROR
CONTEXT_STATUS=139
DMESG_LOG='acl-selinux-cat[2213]: segfault at 0'
export CONTEXT_STATUS DMESG_LOG
check_case 'segfault reports kernel diagnostic' 1 'acl-selinux-cat[2213]: segfault at 0'
unset CONTEXT_STATUS DMESG_LOG
READ_RESULT=allowed
export READ_RESULT
check_case 'unexpectedly allowed read fails' 1 'Confined read was not denied as expected'
READ_RESULT=denied
MODE=Permissive
export READ_RESULT MODE
check_case 'permissive mode fails' 1 'SELinux is not enforcing'
MODE=Enforcing
PROCESS_CONTEXT=system_u:system_r:unconfined_t:s0
export MODE PROCESS_CONTEXT
check_case 'wrong process domain fails' 1 'Probe process has unexpected context'
PROCESS_CONTEXT=system_u:system_r:container_t:s0
DMESG_LOG='audit: avc: denied { read } comm="acl-selinux-cat" name="other" scontext=system_u:system_r:container_t:s0 tcontext=system_u:object_r:shadow_t:s0 tclass=file permissive=0'
export PROCESS_CONTEXT DMESG_LOG
check_case 'unrelated AVC still fails' 1 'AVC denials found in dmesg: 1'
DMESG_LOG='audit: avc: denied { read } comm="acl-selinux-cat" name="acl-selinux-denial.abcdef" scontext=system_u:system_r:container_t:s0 tcontext=system_u:object_r:shadow_t:s0 tclass=file permissive=0'
export DMESG_LOG
check_case 'prior probe AVC is excluded' 0 'Enforcing SELinux denied container_t read of shadow_t'
DMESG_LOG='audit: avc: denied { read } comm="acl-selinux-cat" name="acl-selinux-denial.abcdef" scontext=system_u:system_r:container_t:s0:c123,c456 tcontext=system_u:object_r:shadow_t:s0 tclass=file permissive=0'
export DMESG_LOG
check_case 'category-tagged source is not excluded' 1 'AVC denials found in dmesg: 1'
DMESG_LOG='boot completed'
JOURNAL_LOG='audit: avc: denied { read } comm="acl-selinux-cat" name="acl-selinux-denial.abcdef" scontext=system_u:system_r:container_t:s0 tcontext=system_u:object_r:shadow_t:s0:c123,c456 tclass=file permissive=0'
export DMESG_LOG JOURNAL_LOG
check_case 'category-tagged target is not excluded' 1 'AVC denials found in journal: 1'
JOURNAL_LOG=''
export JOURNAL_LOG
DMESG_LOG='audit: avc: denied { write } comm="acl-selinux-cat" name="acl-selinux-denial.abcdef" scontext=system_u:system_r:container_t:s0 tcontext=system_u:object_r:shadow_t:s0 tclass=file permissive=0'
export DMESG_LOG
check_case 'other access to probe is not excluded' 1 'AVC denials found in dmesg: 1'
DMESG_LOG='boot completed'
JOURNAL_LOG='audit: avc: denied { read } comm="acl-selinux-cat" name="other" scontext=system_u:system_r:container_t:s0 tcontext=system_u:object_r:shadow_t:s0 tclass=file permissive=0'
export DMESG_LOG JOURNAL_LOG
check_case 'unrelated journal AVC still fails' 1 'AVC denials found in journal: 1'
