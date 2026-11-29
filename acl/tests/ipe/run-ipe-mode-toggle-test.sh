#!/bin/bash
# Test reboot-based IPE mode selection through acl-node-security-profile.
#
# Canonical acl-node-security-profile values are 'disabled' and 'audit';
# 'off' is also accepted as a runtime alias for 'disabled'.
# 'enforcing' is reserved: it must never activate at runtime, and any
# assertion that observes it fails loudly and immediately (see
# assert_ipe_mode / assert_ipe_not_enforcing).
#
# This script accepts whatever acl-node-security-profile tag the VM was
# *created* with (e.g. a smoke-test pipeline tagging
# acl-node-security-profile=ipe=audit before first boot): Step 0 reads and
# validates that initial state without forcing a reset first, then Steps
# 1-4 exercise the canonical disabled/audit reboot toggle, and Step 5
# exercises the 'off' alias.

set -euo pipefail

source "${SCRIPT_DIR}/acl/validate/validate_common.sh"
source "${SCRIPT_DIR}/acl/tests/azure-security-profile-test-common.sh"
source "${SCRIPT_DIR}/acl/tests/ipe/run-ipe-audit-test.sh"
# Reuse the exact same key=value profile parser the in-guest loader uses,
# so the host-side test can never disagree with production parsing.
source "${SCRIPT_DIR}/build_library/rpm/additional_files/acl-node-security-profile.sh"

POLICY_NAME="acl_ipe_boot_policy"
IPE_DIR="/sys/kernel/security/ipe"
POLICY_DIR="${IPE_DIR}/policies/${POLICY_NAME}"
# Qualification supplies intent independently of the guest. Generic tests
# resolve auto on the first boot and retain that baseline across toggles.
EXPECTED_USR_SIGNATURE_MODE="${ACL_EXPECTED_USR_SIGNATURE_MODE-auto}"
case "${EXPECTED_USR_SIGNATURE_MODE}" in
    required|none|auto) ;;
    *) echo "Invalid ACL_EXPECTED_USR_SIGNATURE_MODE: ${EXPECTED_USR_SIGNATURE_MODE}" >&2; exit 1 ;;
esac

get_ipe_mode() {
    local active enforce
    if ! ssh_cmd "sudo test -r '${POLICY_DIR}/active'"; then
        echo "off"
        return 0
    fi

    active=$(ssh_cmd "sudo cat '${POLICY_DIR}/active'" 2>/dev/null | tr -d '[:space:]')
    if [[ "$active" != "1" ]]; then
        echo "off"
        return 0
    fi

    enforce=$(ssh_cmd "sudo cat '${IPE_DIR}/enforce'" 2>/dev/null | tr -d '[:space:]')
    case "$enforce" in
        0) echo "audit" ;;
        1) echo "enforcing" ;;
        *) echo "unknown:${enforce}" ;;
    esac
}

# Maps an acl-node-security-profile 'ipe' value (canonical or supported alias)
# to the runtime state the loader is expected to produce. Mirrors
# build_library/rpm/additional_files/dracut-acl-ipe-load/acl-ipe-load.sh:
# disabled|off -> inactive, audit or no selection -> active/audit,
# enforcing (reserved) and anything unrecognized -> inactive.
expected_mode_for_tag() {
    case "$1" in
        disabled|off) echo "off" ;;
        audit|"") echo "audit" ;;
        *) echo "off" ;;
    esac
}

# CRITICAL, fails loudly and immediately: 'enforcing' must never be the
# observed runtime state, regardless of what was expected or requested.
assert_ipe_not_enforcing() {
    local actual
    actual=$(get_ipe_mode)
    if [[ "$actual" == "enforcing" ]]; then
        error "CRITICAL: IPE is ENFORCING at runtime; the reserved 'enforcing' value must never activate."
        return 1
    fi
    info "Confirmed IPE is not enforcing (actual='${actual}')"
}

assert_ipe_mode() {
    local expected="$1" actual
    actual=$(get_ipe_mode)
    if [[ "$actual" == "enforcing" ]]; then
        error "CRITICAL: IPE is ENFORCING at runtime; the reserved 'enforcing' value must never activate."
        return 1
    fi
    if [[ "$actual" != "$expected" ]]; then
        error "IPE mode is '${actual}' but expected '${expected}'"
        return 1
    fi
    info "IPE mode is '${actual}' (expected '${expected}')"
}

assert_ipe_assets_present() {
    local expected_active="${1:-0}"
    local cmdline usr_hash policy_hash policy_active usr_signature_mode
    cmdline=$(ssh_cmd "cat /proc/cmdline")

    if [[ " ${cmdline} " == *" ipe.enforce="* ]]; then
        error "IPE mode is still embedded in the kernel command line"
        return 1
    fi
    # Verify the policy hash token is present on cmdline
    policy_hash="$(ipe_cmdline_field "${cmdline}" acl.ipe.policy_sha256)"
    if ! [[ "${policy_hash}" =~ ^[0-9a-f]{64}$ ]]; then
        error "acl.ipe.policy_sha256 token is missing or malformed in UKI cmdline"
        return 1
    fi
    if ! ssh_cmd "sudo test -r '${POLICY_DIR}/active'"; then
        error "IPE policy was not loaded"
        return 1
    fi
    policy_active="$(
        ssh_cmd "sudo cat '${POLICY_DIR}/active'" 2>/dev/null |
            tr -d '[:space:]'
    )"
    if [[ "${policy_active}" != "${expected_active}" ]]; then
        error "IPE policy active state is '${policy_active}', expected '${expected_active}'"
        return 1
    fi
    usr_hash="$(ipe_cmdline_field "${cmdline}" usrhash)"
    usr_hash="${usr_hash,,}"
    if ! [[ "${usr_hash}" =~ ^[[:xdigit:]]{64}$ ]]; then
        error "Valid /usr root hash is missing from the UKI"
        return 1
    fi
    if [[ "${EXPECTED_USR_SIGNATURE_MODE}" == auto ]]; then
        EXPECTED_USR_SIGNATURE_MODE=none
        if ipe_has_root_hash_signature "${cmdline}"; then
            EXPECTED_USR_SIGNATURE_MODE=required
        fi
    fi
    # The smoke preflight recognizes this inner SSH invocation and error handler.
    usr_signature_mode="$(
        ssh "${SSH_OPTS[@]}" "${VM_SSH_USER}@${VM_IP}" \
            "sudo bash -s -- --verity-only '${EXPECTED_USR_SIGNATURE_MODE}'" \
            < "${SCRIPT_DIR}/acl/tests/ipe/run-ipe-audit-test.sh" || {
            error "/usr dm-verity state changed or is invalid"
            return 1
        }
    )" || return 1
    info "IPE /usr dm-verity validation: PASS (signature mode='${usr_signature_mode}')"
    info "IPE assets are present and policy active state is '${policy_active}'"
}

run_audit_validation() {
    local phase="${1:-standalone}" status=0
    info "IPE audit phase: ${phase} (BEGIN)"
    ssh "${SSH_OPTS[@]}" "${VM_SSH_USER}@${VM_IP}" \
        "sudo bash -s -- --expected-usr-signature-mode '${EXPECTED_USR_SIGNATURE_MODE}'" \
        < "${SCRIPT_DIR}/acl/tests/ipe/run-ipe-audit-test.sh" || status=$?
    if [[ "${status}" -ne 0 ]]; then
        error "IPE audit phase: ${phase} (FAIL, exit=${status})"
    else
        info "IPE audit phase: ${phase} (PASS)"
    fi
    return "${status}"
}

run_audit_fallback_validation() (
    local config="/run/containerd/ipe-fallback-test.toml"
    local dropin="/run/systemd/system/containerd.service.d/99-ipe-fallback-test.conf"
    local status=0

    ssh_cmd "sudo test ! -e '${config}' && sudo test ! -e '${dropin}'" || {
        error "IPE fallback test files already exist or the VM is unreachable"
        return 1
    }
    trap '
        status=$?
        if ! ssh_cmd "sudo rm -f \"${config}\" \"${dropin}\" &&
            sudo systemctl daemon-reload && sudo systemctl restart containerd"; then
            error "Could not restore containerd after the IPE fallback test"
            status=1
        else
            info "IPE containerd fallback cleanup: PASS (temporary overrides removed; containerd restarted)"
        fi
        exit "${status}"
    ' EXIT

    ssh_cmd "sudo bash -s -- '${config}' '${dropin}'" <<'EOF' || return
set -euo pipefail
containerd_bin=/usr/libexec/containerd-acl/containerd
"${containerd_bin}" --config /usr/share/containerd/config.toml config dump |
    sed -e '/^imports = /d' \
        -e 's/^\([[:space:]]*use_local_image_pull = \)false$/\1true/' > "$1"
grep -Eq '^[[:space:]]*use_local_image_pull = true$' "$1"
printf '[Service]\nEnvironment=CONTAINERD_CONFIG=%s\n' "$1" > "$2"
systemctl daemon-reload
systemctl restart containerd
systemctl is-active --quiet containerd
pid="$(systemctl show --property=MainPID --value containerd)"
[[ "$(readlink "/proc/${pid}/exe")" == "${containerd_bin}" ]] || {
    echo "Containerd fallback did not keep the ACL daemon" >&2
    exit 1
}
cmdline="$(tr '\0' ' ' < "/proc/${pid}/cmdline")"
[[ " ${cmdline} " == *" --config /run/containerd/acl-config.toml "* ]] || {
    echo "Containerd is not using the IPE-selected config" >&2
    exit 1
}
expected="$("${containerd_bin}" --config "$1" config dump | sed '/^imports = /d')"
effective="$("${containerd_bin}" --config /run/containerd/acl-config.toml config dump |
    sed '/^imports = /d')"
[[ "${effective}" == "${expected}" ]] || {
    echo "Containerd did not select the expected base fallback" >&2
    exit 1
}
EOF
    assert_ipe_mode "audit" || return
    info "IPE containerd fallback: PASS (/run/containerd/acl-config.toml matches the test base configuration)"
)

main() {
    parse_validate_args "$@"

    section "IPE IMDS Reboot Toggle Test"

    if [[ "$VM_TYPE" != "azure" ]]; then
        info "Skipping IPE toggle test (requires Azure VM with IMDS)"
        exit 0
    fi

    read_vm_state
    setup_ssh_opts

    info "VM: ${VM_NAME} (RG: ${VM_RG}, IP: ${VM_IP})"
    if ! wait_for_ssh "$VM_IP" "$VM_SSH_TIMEOUT"; then
        error "Cannot reach VM via SSH"
        exit 1
    fi
    capture_security_profile_state || exit 1
    trap restore_security_profile_on_exit EXIT

    section "Step 0: Accept the VM's initial acl-node-security-profile state"
    # Read whatever tag the VM was already created/booted with (e.g. a smoke
    # pipeline pre-tagging acl-node-security-profile=ipe=audit) without
    # forcing a reset first, and validate it is honored.
    local initial_profile initial_ipe_value initial_expected expected_tag
    expected_tag="${ACL_EXPECTED_IPE_MODE:-}"
    case "${expected_tag}" in
        disabled|audit|"") ;;
        *)
            error "Invalid ACL_EXPECTED_IPE_MODE: ${expected_tag}"
            exit 1
            ;;
    esac
    initial_profile="$(imds_security_profile 2>/dev/null)" || {
        error "Could not read initial acl-node-security-profile from IMDS"
        exit 1
    }
    initial_ipe_value="$(acl_security_profile_value "${initial_profile}" "ipe")"
    if [[ -n "${expected_tag}" && "${initial_ipe_value}" != "${expected_tag}" ]]; then
        error "Initial IPE tag is '${initial_ipe_value:-<absent>}' but expected '${expected_tag}'"
        exit 1
    fi
    initial_expected="$(expected_mode_for_tag "${initial_ipe_value}")"
    info "Initial acl-node-security-profile: '${initial_profile:-<absent>}' (ipe='${initial_ipe_value:-<absent>}') -> expected IPE mode '${initial_expected}'"
    assert_ipe_mode "${initial_expected}"
    if [[ "${initial_expected}" == "audit" ]]; then
        assert_ipe_assets_present 1
        run_audit_validation initial-audit
    else
        assert_ipe_assets_present 0
    fi

    section "Step 1: Disable IPE through the canonical 'disabled' value"
    set_security_profile_key_and_reboot "ipe" "disabled"
    assert_ipe_mode "off"
    assert_ipe_assets_present

    section "Step 2: Verify the reserved 'enforcing' value is rejected and never activates"
    set_security_profile_key_and_reboot "ipe" "enforcing"
    assert_ipe_not_enforcing
    assert_ipe_mode "off"
    assert_ipe_assets_present

    section "Step 3: Enable IPE through the canonical 'audit' value"
    set_security_profile_key_and_reboot "ipe" "audit"
    assert_ipe_mode "audit"
    assert_ipe_assets_present 1
    run_audit_validation reenabled-audit

    info "Verifying containerd base fallback while IPE remains in audit mode"
    run_audit_fallback_validation
    run_audit_validation post-containerd-fallback

    section "Step 4: Disable IPE through the canonical 'disabled' value"
    set_security_profile_key_and_reboot "ipe" "disabled"
    assert_ipe_mode "off"
    assert_ipe_assets_present
    ssh_cmd "sudo bash -s" <<'EOF'
set -euo pipefail
systemctl is-active --quiet containerd
pid="$(systemctl show --property=MainPID --value containerd)"
exe="$(readlink "/proc/${pid}/exe")"
[[ "${exe}" == /usr/bin/containerd ]] || {
    echo "IPE is off but containerd is running from ${exe}" >&2
    exit 1
}
EOF

    section "Step 5: Verify the 'off' alias"
    set_security_profile_key_and_reboot "ipe" "off"
    assert_ipe_mode "off"
    assert_ipe_assets_present

    section "IPE IMDS Reboot Toggle Test Summary"
    info "All reboot-based IPE toggle assertions passed"
}

# Allow this script to be sourced (e.g. by an offline unit-test harness)
# without executing main, while preserving the exact same invocation
# contract when run directly.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
