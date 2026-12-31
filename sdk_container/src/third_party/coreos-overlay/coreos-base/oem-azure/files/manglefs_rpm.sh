# Copyright (c) Microsoft Corporation.
# Licensed under the MIT License.

# Create waagent sub-dir if it doesn't exist
mkdir -p "${rootfs}/usr/lib/waagent"
# Move waagent.conf out of /etc to /usr/lib to preserve it in sysext
if [[ -f "${rootfs}/etc/waagent.conf" ]]; then
    mv "${rootfs}/etc/waagent.conf" "${rootfs}/usr/lib/waagent/waagent.conf"
fi

# Patch waagent service file by removing ConditionPathExists line
if [[ -f "${rootfs}/usr/lib/systemd/system/waagent.service" ]]; then
    sed -i \
        '/^ConditionPathExists=/d' \
        "${rootfs}/usr/lib/systemd/system/waagent.service"
fi

# CIS 6.1.3.1: Restrict existing logs and new files created by waagent.
if [[ -f "${rootfs}/usr/lib/systemd/system/waagent.service" ]]; then
    mkdir -p "${rootfs}/usr/lib/systemd/system/waagent.service.d"
    cat > "${rootfs}/usr/lib/systemd/system/waagent.service.d/cis-umask.conf" <<'EOF'
[Service]
UMask=0027
# Ignore missing paths and leave directory modes unchanged.
ExecStartPre=-/bin/sh -c 'for path in /var/log/waagent.log /var/log/azure; do [ -e "$$path" ] || continue; /usr/bin/find "$$path" -xdev -type f -exec /usr/bin/chmod g-wx,o-rwx {} +; done'
EOF
    chmod 0644 "${rootfs}/usr/lib/systemd/system/waagent.service.d/cis-umask.conf"
fi

# Patch waagent service file to create symlink back to /etc/waagent.conf at ExecStartPre
if [[ -f "${rootfs}/usr/lib/systemd/system/waagent.service" ]]; then
    # Insert ExecStartPre lines after the [Service] header
    sed -i \
        '/^\[Service\]$/a ExecStartPre=/bin/bash -c '\''if [[ ! -e /etc/waagent.conf ]]; then ln -sf /usr/lib/waagent/waagent.conf /etc/waagent.conf; fi'\''' \
        "${rootfs}/usr/lib/systemd/system/waagent.service"

    sed -i \
        '/^\[Service\]$/a ExecStartPre=/bin/bash -c '\''if [[ ! -e /oem/waagent.conf ]]; then ln -sf /etc/waagent.conf /oem/waagent.conf; fi'\''' \
        "${rootfs}/usr/lib/systemd/system/waagent.service"

    # SSH is socket-activated, so this Wants= revives sshd once a node disables SSH.
    sed -i -E '/^Wants=/ s/[[:space:]]*\bsshd\.service\b//' \
        "${rootfs}/usr/lib/systemd/system/waagent.service"

    if grep -qE '^Wants=.*\bsshd\.service\b' "${rootfs}/usr/lib/systemd/system/waagent.service" ||
       ! grep -qE '^Wants=.*sshd-keygen\.service' "${rootfs}/usr/lib/systemd/system/waagent.service"; then
        echo "ERROR: unexpected waagent.service Wants= after mangle" >&2
        exit 1
    fi
fi

# Create chrony sub-dir if it doesn't exist
mkdir -p "${rootfs}/usr/lib/chrony"
# Move chrony.conf out of /etc to /usr/lib to preserve it in sysext
if [[ -f "${rootfs}/etc/chrony.conf" ]]; then
    mv "${rootfs}/etc/chrony.conf" "${rootfs}/usr/lib/chrony/chrony.conf"
fi

# Move chrony environment file out of /etc to /usr/lib to preserve it in sysext
if [[ -f "${rootfs}/etc/sysconfig/chronyd" ]]; then
    mv "${rootfs}/etc/sysconfig/chronyd" "${rootfs}/usr/lib/chrony/chronyd"
fi

# Move NTP keys file out of /etc to /usr/lib to preserve it in sysext
if [[ -f "${rootfs}/etc/chrony.keys" ]]; then
    mv "${rootfs}/etc/chrony.keys" "${rootfs}/usr/lib/chrony/chrony.keys"
fi

# Patch chrony service file for chronyd to point to new environment file and config
if [[ -f "${rootfs}/usr/lib/systemd/system/chronyd.service" ]]; then
    # Update EnvironmentFile path
    sed -i \
        's|^EnvironmentFile=-/etc/sysconfig/chronyd$|EnvironmentFile=-/usr/lib/chrony/chronyd|' \
        "${rootfs}/usr/lib/systemd/system/chronyd.service"

    # Update ExecStart to use -f /usr/lib/chrony/chrony.conf
    # (the second expression is the unit of Azure Linux 4)
    sed -i \
        -e 's|^ExecStart=/usr/sbin/chronyd $OPTIONS$|ExecStart=/usr/sbin/chronyd -f /usr/lib/chrony/chrony.conf $OPTIONS|' \
        -e 's|^ExecStart=!/usr/sbin/chronyd -n $OPTIONS$|ExecStart=!/usr/sbin/chronyd -n -f /usr/lib/chrony/chrony.conf $OPTIONS|' \
        "${rootfs}/usr/lib/systemd/system/chronyd.service"

    if ! grep -qE '^ExecStart=.* -f /usr/lib/chrony/chrony\.conf ' \
        "${rootfs}/usr/lib/systemd/system/chronyd.service"; then
        echo "ERROR: unexpected chronyd.service ExecStart= after mangle" >&2
        exit 1
    fi

    # Azure Linux 3 adds this command, but its chrony-helper does not implement it,
    # leaving chronyd failed after a clean stop. Azure Linux 4 has no chrony-helper.
    if [[ -e "${rootfs}/usr/libexec/chrony-helper" ]] &&
       ! grep -qE '^ExecStopPost=.*/chrony-helper remove-daemon-state$' \
        "${rootfs}/usr/lib/systemd/system/chronyd.service"; then
        echo "ERROR: expected chrony-helper remove-daemon-state line not found" >&2
        exit 1
    fi
    sed -i \
        '\|^ExecStopPost=.*/chrony-helper remove-daemon-state$|d' \
        "${rootfs}/usr/lib/systemd/system/chronyd.service"
fi

# Copy Azure-optimized chrony.conf from this directory.
# Overwrites the RPM default that manglefs already moved from /etc.
# Key differences: always-step, network fallback, and optional Hyper-V PTP.

# Copy Azure-optimized chrony.conf to /usr/lib/chrony/chrony.conf
if [[ ! -f "${script_dir}/chrony.conf" ]]; then
    echo "ERROR: missing ${script_dir}/chrony.conf" >&2
    exit 1
fi
cp "${script_dir}/chrony.conf" "${rootfs}/usr/lib/chrony/chrony.conf"

# Generate the optional Hyper-V PTP source before chronyd starts.
if [[ ! -f "${script_dir}/chrony-azure-ptp" ]]; then
    echo "ERROR: missing ${script_dir}/chrony-azure-ptp" >&2
    exit 1
fi
install -D -m 0755 "${script_dir}/chrony-azure-ptp" \
    "${rootfs}/usr/libexec/chrony-azure-ptp"

# chronyd.service drop-in for optional Hyper-V PTP configuration.
if [[ ! -f "${script_dir}/chrony-hyperv.conf" ]]; then
    echo "ERROR: missing ${script_dir}/chrony-hyperv.conf" >&2
    exit 1
fi
mkdir -p "${rootfs}/usr/lib/systemd/system/chronyd.service.d"
cp "${script_dir}/chrony-hyperv.conf" \
   "${rootfs}/usr/lib/systemd/system/chronyd.service.d/"
# The unit of Azure Linux 4 sets User=chrony, which applies to ExecStartPre= too.
# chrony-azure-ptp writes below /run: "!" runs it as root, inside the unit's
# sandbox.
if grep -q '^User=' "${rootfs}/usr/lib/systemd/system/chronyd.service" 2>/dev/null; then
    sed -i \
        's|^ExecStartPre=-/usr/libexec/chrony-azure-ptp$|ExecStartPre=-!/usr/libexec/chrony-azure-ptp|' \
        "${rootfs}/usr/lib/systemd/system/chronyd.service.d/chrony-hyperv.conf"

    if ! grep -qx 'ExecStartPre=-!/usr/libexec/chrony-azure-ptp' \
        "${rootfs}/usr/lib/systemd/system/chronyd.service.d/chrony-hyperv.conf"; then
        echo "ERROR: unexpected chrony-hyperv.conf ExecStartPre= after mangle" >&2
        exit 1
    fi
fi

# Chrony tmpfiles: /var/lib/chrony dir + /etc/chrony.keys copy-on-boot
if [[ -f "${script_dir}/var-chrony.conf" ]]; then
    mkdir -p "${rootfs}/usr/lib/tmpfiles.d"
    cp "${script_dir}/var-chrony.conf" "${rootfs}/usr/lib/tmpfiles.d/chrony.conf"
fi

# etc-chrony.conf is skipped - it creates a symlink to a Flatcar-specific
# path (/usr/share/oem-azure/) that doesn't exist on ACL, and chronyd.service
# is already patched above to use -f /usr/lib/chrony/chrony.conf directly.

# Remove the "dangling" os-release file because sysexts are not allowed to have
# a /usr/lib/os-release file. Probably brought over by azurelinux-release dependency.
os_release="${rootfs}/usr/lib/os-release"
if [[ -f "${os_release}" ]]; then
    echo "  Removing ${os_release}"
    rm -f "${os_release}"
fi

# OEM sysexts preserve python3 for Azure guest tooling, so create the
# compatibility symlink for python since it only ships with python3.
if [[ -x "${rootfs}/usr/bin/python3" && ! -e "${rootfs}/usr/bin/python" ]]; then
    ln -sf python3 "${rootfs}/usr/bin/python"
fi
