#!/bin/bash
# Shared host-side IPE/SELinux helpers for Azure profile changes and reboots.
# Provide exit cleanup that restores the original profile after test mutations.

source "${SCRIPT_DIR}/build_library/rpm/additional_files/acl-node-security-profile.sh"

SSH_OPTS=()
SECURITY_PROFILE_TAG_NAME="acl-node-security-profile"
ORIGINAL_SECURITY_PROFILE_STATE=""
SECURITY_PROFILE_MUTATED=false

setup_ssh_opts() {
    SSH_OPTS=(
        -o StrictHostKeyChecking=no
        -o UserKnownHostsFile=/dev/null
        -o BatchMode=yes
        -o ConnectTimeout=10
        -o ServerAliveInterval=5
        -o ServerAliveCountMax=2
        -i "$VM_SSH_KEY"
    )
}

ssh_cmd() {
    local -a command=(ssh)
    if [[ "${1:-}" == "--timeout" ]]; then
        command=(timeout --signal=TERM --kill-after=1s "$2" ssh)
        shift 2
    fi
    "${command[@]}" "${SSH_OPTS[@]}" "${VM_SSH_USER}@${VM_IP}" "$@"
}

imds_security_profile_state() {
    local raw read_timeout="${1:-10}"
    raw=$(ssh_cmd --timeout "${read_timeout}s" \
        "curl -fsS --connect-timeout 5 --max-time ${read_timeout} -H Metadata:true --noproxy '*' \
        'http://169.254.169.254/metadata/instance/compute/tagsList?api-version=2021-02-01'") || {
        error "Could not read the security profile from IMDS (SSH/curl exit code $?)"
        return 1
    }
    jq -sce --arg tag "${SECURITY_PROFILE_TAG_NAME}" \
        "$(acl_security_profile_jq_filter)" <<<"${raw}"
}

imds_security_profile() {
    local state
    state="$(imds_security_profile_state)" || return 1
    jq -r 'if .present then .value else "" end' <<< "${state}"
}

azure_security_profile_state() {
    az vm show \
        --resource-group "${VM_RG}" \
        --name "${VM_NAME}" \
        --query tags \
        --output json |
        jq -ce --arg tag "${SECURITY_PROFILE_TAG_NAME}" '
            if type == "object" and has($tag) then
                if (.[$tag] | type) != "string" then
                    error("security profile tag value is not a string")
                else
                    {present: true, value: .[$tag]}
                end
            else
                {present: false, value: ""}
            end
        '
}

security_profile_with_key() {
    local profile="$1" target_key="$2" target_value="$3"
    local segment segment_key updated=""
    local -a segments=()

    IFS=',' read -r -a segments <<< "${profile}"
    for segment in "${segments[@]}"; do
        [[ -n "${segment}" ]] || continue
        segment_key="${segment%%=*}"
        [[ "${segment_key}" == "${target_key}" ]] && continue
        updated+="${updated:+,}${segment}"
    done
    updated+="${updated:+,}${target_key}=${target_value}"
    printf '%s\n' "${updated}"
}

boot_id() {
    ssh_cmd 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null
}

update_security_profile_tag() {
    local delay output rc
    # Replay the same merge/delete if the connection drops before we get a response.
    for delay in 2 5 0; do
        if output="$(az tag update "$@" --output none 2>&1)"; then
            [[ -z "$output" ]] || printf '%s\n' "$output" >&2
            return 0
        else
            rc=$?
        fi
        printf '%s\n' "$output" >&2
        (( delay > 0 )) || return "$rc"
        case "$output" in
            *RemoteDisconnected*|*"Connection reset by peer"*)
                info "Azure tag write disconnected; retrying in ${delay}s..."
                sleep "$delay" || return 1
                ;;
            *) return "$rc" ;;
        esac
    done
}

set_security_profile_tag_state() {
    local state="$1"
    local present value vm_id

    # Use the generic ARM tag endpoint to avoid round-tripping unrelated VM
    # properties through the Compute RP.
    vm_id="$(az vm show --resource-group "$VM_RG" --name "$VM_NAME" --query id -o tsv)" || {
        error "Could not resolve the Azure VM resource ID"
        return 1
    }
    [[ -n "${vm_id}" ]] || {
        error "Azure VM resource ID is empty"
        return 1
    }
    if ! jq -e '
        type == "object" and
        (.present | type) == "boolean" and
        (.value | type) == "string"
    ' >/dev/null <<< "${state}"; then
        error "Invalid security profile tag state"
        return 1
    fi
    present="$(jq -r '.present' <<< "${state}")"
    value="$(jq -r '.value' <<< "${state}")"
    SECURITY_PROFILE_MUTATED=true
    if [[ "${present}" == "false" ]]; then
        info "Removing acl-node-security-profile tag..."
        if ! update_security_profile_tag \
            --resource-id "$vm_id" \
            --operation delete \
            --tags "${SECURITY_PROFILE_TAG_NAME}="; then
            error "Could not remove acl-node-security-profile"
            return 1
        fi
    else
        info "Setting acl-node-security-profile=${value}..."
        if ! update_security_profile_tag \
            --resource-id "$vm_id" \
            --operation merge \
            --tags "${SECURITY_PROFILE_TAG_NAME}=${value}"; then
            error "Could not update acl-node-security-profile"
            return 1
        fi
    fi

    info "Waiting for in-guest IMDS to report the updated security profile..."
    local deadline remaining read_timeout seen_state last_seen_state="unavailable"
    deadline=$(( $(date +%s) + 60 ))
    while (( (remaining = deadline - $(date +%s)) > 0 )); do
        read_timeout=$(( remaining < 10 ? remaining : 10 ))
        if seen_state="$(imds_security_profile_state "${read_timeout}")"; then
            last_seen_state="${seen_state}"
            if [[ "${seen_state}" == "${state}" ]] &&
                (( $(date +%s) < deadline )); then
                return 0
            fi
        fi
        remaining=$(( deadline - $(date +%s) ))
        (( remaining > 0 )) || break
        sleep "$(( remaining < 2 ? remaining : 2 ))"
    done
    error "IMDS did not converge to the requested security profile within 60s (expected ${state}; last observed ${last_seen_state})"
    return 1
}

set_security_profile_key() {
    local key="$1" value="$2"
    local current_profile updated_profile desired_state

    current_profile="$(imds_security_profile)" || {
        error "Could not read current acl-node-security-profile from IMDS"
        return 1
    }
    updated_profile="$(security_profile_with_key "${current_profile}" "${key}" "${value}")"
    desired_state="$(jq -cn --arg value "${updated_profile}" '{present: true, value: $value}')"
    set_security_profile_tag_state "${desired_state}"
}

capture_security_profile_state() {
    ORIGINAL_SECURITY_PROFILE_STATE="$(azure_security_profile_state)" || {
        error "Could not capture the original acl-node-security-profile tag"
        return 1
    }
    info "Captured the original acl-node-security-profile tag"
}

reboot_diagnostics_az() {
    # Bound each read independently. Azure CLI errors can contain signed URLs.
    timeout --signal=TERM --kill-after=2s 15s az "$@" --only-show-errors 2>/dev/null
}

download_reboot_blob() {
    local file="$1" storage_uri="$2" uri="$3" name="${1##*/}"
    local blob_pattern='^https://([a-z0-9]{3,24})\.blob\.core\.windows\.net/([a-z0-9][a-z0-9-]+)/([A-Za-z0-9_][A-Za-z0-9_.-]*)$'
    local signature='[?&]sig=[^&]+'
    if [[ ! "${uri%%\?*}" =~ $blob_pattern ]]; then
        warn "Missing or invalid boot diagnostics URI for $name"
        return
    fi
    local account="${BASH_REMATCH[1]}" container="${BASH_REMATCH[2]}" blob="${BASH_REMATCH[3]}"
    # An inherited storage connection string can override --account-name.
    local -x AZURE_STORAGE_CONNECTION_STRING="" AZURE_STORAGE_KEY="" AZURE_STORAGE_SAS_TOKEN=""
    if [[ -n "$storage_uri" ]]; then
        if [[ "${storage_uri%/}" != "https://${account}.blob.core.windows.net" ]]; then
            warn "Skipping $name: URI does not match the VM's boot diagnostics storage"
            return
        fi
    elif [[ "$uri" =~ $signature ]]; then
        # The CLI ignores SAS tokens in login mode. Never put the token in argv.
        local -x AZURE_STORAGE_AUTH_MODE=key
        AZURE_STORAGE_SAS_TOKEN="${uri#*\?}"
    else
        warn "Missing managed boot diagnostics signature for $name"
        return
    fi

    if reboot_diagnostics_az storage blob download \
        --account-name "$account" --container-name "$container" --name "$blob" \
        --file "$file" --no-progress -o none >/dev/null; then
        if [[ -s "$file" ]]; then
            info "Saved $file"
            return
        fi
        warn "Azure returned an empty $name"
    else
        warn "Could not download $name (exit $?)"
    fi
    rm -f -- "$file" || warn "Could not remove incomplete $name"
}

capture_reboot_diagnostics() (
    # Keep signed URIs out of shell traces and isolate each attempt, including in /tmp.
    set +x
    umask 077
    local captured_at="$1" ssh_exit="$2" last_boot_id="$3"
    local root="${DIAGNOSTICS_DIR:-/tmp}" dir view summary storage_uri="" uris
    local -a vm_args=(--resource-group "$VM_RG" --name "$VM_NAME" -o json)
    if ! mkdir -p -- "$root" 2>/dev/null || ! dir=$(mktemp -d -- "$root/reboot.XXXXXXXX" 2>/dev/null); then
        warn "Could not create a private reboot diagnostics directory"
        return
    fi

    if view=$(reboot_diagnostics_az vm get-instance-view "${vm_args[@]}" \
        --query '{vmId:vmId,diagnosticsProfile:diagnosticsProfile,instanceView:instanceView}') &&
        jq -e 'type == "object"' >/dev/null 2>&1 <<< "$view"; then
        storage_uri=$(jq -r '.diagnosticsProfile.bootDiagnostics?.storageUri? // empty' <<< "$view")
        uris=$(jq -c '.instanceView.bootDiagnostics?' <<< "$view")
        # Save only structured status fields, not free-form messages or blob URIs.
        if summary=$(jq -e --arg at "$captured_at" --arg boot "$last_boot_id" --argjson rc "$ssh_exit" '
            def field: strings | select(test("^[[:alnum:] ._:/()+-]+$"));
            def statuses: [.[]? | objects | {code, level, displayStatus, time}
                           | map_values(field) | select(.code or .displayStatus)];
            {vmId: ((.vmId | field) // null), capturedAt: $at, lastBootId: $boot, rebootSshExitCode: $rc,
             statuses: (.instanceView.statuses | statuses),
             vmAgent: (.instanceView.vmAgent.statuses | statuses)}
            | .powerState = ([.statuses[].code | strings | select(startswith("PowerState/"))][0])
            | select(.vmId or .statuses[0] or .vmAgent[0])
        ' 2>/dev/null <<< "$view") && printf '%s\n' "$summary" > "$dir/instance-view.json"; then
            info "Saved $dir/instance-view.json"
            printf '%s\n' "$summary"
            if ! jq -e '.vmId and .powerState and .vmAgent[0]' >/dev/null <<< "$summary"; then
                warn "Incomplete instance view: missing VM ID, power state or agent status"
            fi
        else
            warn "Could not save VM instance view"
            rm -f -- "$dir/instance-view.json" || warn "Could not remove incomplete instance view"
        fi
    else
        warn "Could not read VM instance view"
    fi

    # Managed storage omits the blob URIs from the instance view.
    if [[ -z "$storage_uri" ]]; then
        if ! uris=$(reboot_diagnostics_az vm boot-diagnostics get-boot-log-uris "${vm_args[@]}") ||
            ! jq -e 'type == "object"' >/dev/null 2>&1 <<< "$uris"; then
            warn "Could not retrieve boot diagnostics URIs"
            return
        fi
    fi
    download_reboot_blob "$dir/serial.log" "$storage_uri" "$(jq -r '.serialConsoleLogBlobUri? // empty' <<< "$uris")"
    download_reboot_blob "$dir/screenshot.bmp" "$storage_uri" "$(jq -r '.consoleScreenshotBlobUri? // empty' <<< "$uris")"
)

reboot_and_wait() {
    local old new reboot_timeout captured_at reboot_ssh_exit=0 last_boot_id=unavailable
    reboot_timeout="${VM_BOOT_TIMEOUT:-$VM_SSH_TIMEOUT}"
    old=$(boot_id) || { error "Cannot read boot_id - VM unreachable?"; return 1; }
    info "Rebooting VM ${VM_NAME} via SSH (old boot_id=${old})..."
    timeout --signal=TERM --kill-after=5s 15s \
        ssh "${SSH_OPTS[@]}" "${VM_SSH_USER}@${VM_IP}" "sudo reboot" || reboot_ssh_exit=$?
    local deadline=$(( $(date +%s) + reboot_timeout ))
    while (( $(date +%s) < deadline )); do
        if new=$(boot_id); then
            last_boot_id="$new"
            if [[ "$new" != "$old" ]]; then
                info "VM rebooted (new boot_id=${new})"
                return 0
            fi
        fi
        sleep 2
    done
    captured_at=$(date -u +%FT%TZ) || warn "Could not timestamp the reboot timeout"
    warn "${captured_at:+$captured_at: }VM did not come back after reboot within ${reboot_timeout}s" \
        "(reboot SSH exit=$reboot_ssh_exit, last boot_id=$last_boot_id)"
    capture_reboot_diagnostics "$captured_at" "$reboot_ssh_exit" "$last_boot_id" || warn "Reboot diagnostics incomplete"
    error "VM did not come back after reboot"
    return 1
}

set_security_profile_key_and_reboot() {
    set_security_profile_key "$1" "$2"
    reboot_and_wait
}

restore_security_profile_on_exit() {
    local primary_status=$?
    local final_status="${primary_status}"

    trap - EXIT
    if [[ "${SECURITY_PROFILE_MUTATED}" == "true" ]] &&
        [[ -n "${ORIGINAL_SECURITY_PROFILE_STATE}" ]]; then
        section "Restoring original acl-node-security-profile tag"
        if ! set_security_profile_tag_state "${ORIGINAL_SECURITY_PROFILE_STATE}" ||
            ! reboot_and_wait; then
            warn "Failed to restore the original security profile and reboot"
            [[ "${final_status}" -ne 0 ]] || final_status=1
        else
            info "Restored the original security profile"
        fi
    fi

    exit "${final_status}"
}
