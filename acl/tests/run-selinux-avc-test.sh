#!/bin/bash
# Test script to validate that SELinux has no unexpected denied AVCs and
# enforces a known denial.
# Designed to run inside the Azure Container Linux (ACL) VM.

set -euo pipefail

echo "========================================="
echo "SELinux AVC Denial Validation Test"
echo "========================================="
echo ""

# Check if dmesg is available
if ! command -v dmesg &>/dev/null; then
    echo "❌ FAILED: dmesg command not found"
    exit 1
fi

echo "✓ dmesg command is available"

# Capture dmesg output
echo ""
echo "Checking kernel ring buffer for SELinux AVC denials..."

DMESG_OUTPUT=$(dmesg 2>/dev/null || true)

if [ -z "$DMESG_OUTPUT" ]; then
    echo "⚠ WARNING: dmesg returned no output (may need root privileges)"
    echo "Attempting with sudo..."
    DMESG_OUTPUT=$(sudo dmesg 2>/dev/null || true)
    if [ -z "$DMESG_OUTPUT" ]; then
        echo "❌ FAILED: Unable to read dmesg output"
        exit 1
    fi
fi

# Only exclude AVCs from this test's known probe, not other container_t denials.
probe_avc='avc:[[:space:]]+denied[[:space:]]+\{[[:space:]]+read[[:space:]]+\}.*comm="cat" name="acl-selinux-denial\.[[:alnum:]]{6}".*scontext=system_u:system_r:container_t:s0(:c[0-9]+,c[0-9]+)?[[:space:]].*tcontext=[^[:space:]]*:shadow_t:s0[[:space:]].*tclass=file.*permissive=0'
DMESG_AVC_DENIALS=$(echo "$DMESG_OUTPUT" | grep -E "avc:[[:space:]]+denied" | grep -Ev "$probe_avc" || true)

# Also check journalctl for AVC denials
JOURNAL_AVC_DENIALS=""
if command -v journalctl &>/dev/null; then
    echo "Checking journal for SELinux AVC denials..."
    JOURNAL_AVC_DENIALS=$(journalctl --no-pager -q -k 2>/dev/null | grep -E "avc:[[:space:]]+denied" | grep -Ev "$probe_avc" || true)
fi

# Final summary
echo ""
echo "========================================="
echo "Test Summary"
echo "========================================="

EXIT_CODE=0

if [ -n "$DMESG_AVC_DENIALS" ]; then
    DENIAL_COUNT=$(echo "$DMESG_AVC_DENIALS" | wc -l)
    echo "❌ AVC denials found in dmesg: $DENIAL_COUNT"
    echo ""
    echo "Denial details (dmesg):"
    echo "-----------------------------"
    echo "$DMESG_AVC_DENIALS"
    echo "-----------------------------"
    EXIT_CODE=1
else
    echo "✅ AVC denials in dmesg: 0"
fi

if [ -n "$JOURNAL_AVC_DENIALS" ]; then
    JOURNAL_COUNT=$(echo "$JOURNAL_AVC_DENIALS" | wc -l)
    echo "❌ AVC denials found in journal: $JOURNAL_COUNT"
    echo ""
    echo "Denial details (journal):"
    echo "-----------------------------"
    echo "$JOURNAL_AVC_DENIALS"
    echo "-----------------------------"
    EXIT_CODE=1
else
    echo "✅ AVC denials in journal: 0"
fi

echo ""
if [ $EXIT_CODE -eq 0 ]; then
    echo "✅ No unexpected SELinux AVC denials detected"
else
    echo "❌ FAILED: SELinux AVC denials detected"
fi

if [ "$EXIT_CODE" -ne 0 ]; then
    exit "$EXIT_CODE"
fi

# Check enforcement after the log scan; subsequent invocations exclude only
# the probe's narrowly identified AVCs.
check_enforced_denial() (
    local file context directory image pod_config container_config sandbox_id="" container_id=""
    local state status logs attempt
    [ "$(getenforce)" = "Enforcing" ] || {
        echo "❌ FAILED: SELinux is not enforcing"
        return 1
    }
    for tool in crictl chcon stat mktemp jq timeout; do
        command -v "$tool" &>/dev/null || {
            echo "❌ FAILED: $tool command not found"
            return 1
        }
    done

    file=$(mktemp /tmp/acl-selinux-denial.XXXXXX)
    directory=$(mktemp -d /tmp/acl-selinux-probe.XXXXXX) || {
        rm -f -- "$file"
        return 1
    }
    cleanup_probe() {
        local exit_status=$? cleanup_status=0
        trap - EXIT
        if [ -n "$container_id" ]; then
            crictl stop -t 2 "$container_id" > /dev/null || cleanup_status=1
            crictl rm "$container_id" > /dev/null || cleanup_status=1
        fi
        if [ -n "$sandbox_id" ]; then
            crictl stopp "$sandbox_id" > /dev/null || cleanup_status=1
            crictl rmp "$sandbox_id" > /dev/null || cleanup_status=1
        fi
        rm -f -- "$file" "$directory/pod.json" "$directory/container.json" "$directory/probe.log" || cleanup_status=1
        rmdir -- "$directory" || cleanup_status=1
        if [ "$cleanup_status" -ne 0 ]; then
            echo "❌ FAILED: Could not clean up SELinux probe container" >&2
            exit_status=1
        fi
        exit "$exit_status"
    }
    trap cleanup_probe EXIT
    printf 'SELinux denial probe\n' > "$file"
    chmod 644 "$file"
    chcon -t shadow_t "$file"
    context=$(stat -c %C "$file")
    [[ "$context" == *:shadow_t:* ]] || {
        echo "❌ FAILED: Probe file has unexpected label: $context"
        return 1
    }
    cat "$file" > /dev/null || {
        echo "❌ FAILED: Probe file is not readable without confinement"
        return 1
    }

    image='mcr.microsoft.com/azurelinux/base/nginx:1'
    for attempt in 1 2 3; do
        if timeout 300 crictl pull "$image" > /dev/null; then
            break
        fi
        if [ "$attempt" -eq 3 ]; then
            echo "❌ FAILED: Could not pull SELinux probe image after $attempt attempts"
            return 1
        fi
        sleep $((15 * attempt))
    done

    pod_config="$directory/pod.json"
    container_config="$directory/container.json"
    # Match containerd's systemd cgroup driver; the default parent uses cgroupfs syntax.
    cat > "$pod_config" <<EOF
{"metadata":{"name":"acl-selinux-probe","namespace":"default","uid":"${directory##*/}","attempt":1},
 "log_directory":"$directory",
 "linux":{"cgroup_parent":"system.slice","security_context":{"namespace_options":{"network":2}}}}
EOF
    jq -n --arg image "$image" --arg file "$file" '{
        metadata: {name: "acl-selinux-probe"},
        image: {image: $image},
        command: ["/bin/sh", "-c", "tr -d \"\\000\\n\" < /proc/self/attr/current; echo; cat /acl-selinux-denial > /dev/null"],
        envs: [{key: "LC_ALL", value: "C"}],
        mounts: [{container_path: "/acl-selinux-denial", host_path: $file,
                  readonly: true, selinux_relabel: false}],
        log_path: "probe.log",
        linux: {security_context: {run_as_user: {value: 0},
                                   selinux_options: {type: "container_t"}}}
    }' > "$container_config"

    sandbox_id=$(crictl runp "$pod_config") || {
        echo "❌ FAILED: Could not start SELinux probe sandbox"
        return 1
    }
    container_id=$(crictl create "$sandbox_id" "$container_config" "$pod_config") || {
        echo "❌ FAILED: Could not create SELinux probe container"
        return 1
    }
    crictl start "$container_id" > /dev/null || {
        echo "❌ FAILED: Could not start SELinux probe container"
        return 1
    }

    for attempt in {1..30}; do
        state=$(crictl inspect -o json "$container_id" | jq -er '.status.state') || return 1
        [ "$state" = CONTAINER_EXITED ] && break
        sleep 1
    done
    [ "$state" = CONTAINER_EXITED ] || {
        echo "❌ FAILED: SELinux probe container did not exit"
        return 1
    }
    status=$(crictl inspect -o json "$container_id" | jq -er '.status.exitCode') || return 1
    logs=$(crictl logs "$container_id" 2>&1) || {
        echo "❌ FAILED: Could not read SELinux probe container logs"
        echo "$logs"
        return 1
    }
    if ! grep -Eq '^system_u:system_r:container_t:s0(:c[0-9]+(,c[0-9]+)*)?$' <<< "$logs"; then
        echo "❌ FAILED: Probe process did not run as container_t"
        echo "$logs"
        return 1
    fi
    if [ "$status" -ne 1 ] ||
        ! grep -Eq 'cat: .*acl-selinux-denial.*Permission denied' <<< "$logs"; then
        echo "❌ FAILED: Confined read was not denied as expected (exit $status)"
        echo "$logs"
        return 1
    fi
    context=$(stat -c %C "$file")
    [[ "$context" == *:shadow_t:* ]] || {
        echo "❌ FAILED: Probe file was relabeled during container execution: $context"
        return 1
    }
    echo "✅ Enforcing SELinux denied container_t read of shadow_t despite DAC read permission"
)

check_enforced_denial
