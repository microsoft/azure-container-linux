#!/bin/bash

# Copyright (c) Microsoft Corporation.
# Licensed under the MIT License.

# RPM package installation functions for Azure Linux packages
#
# ENVIRONMENT VARIABLES:
#   RPM_LOCAL_CACHE - Optional path to local repository cache directory.
#                     Caches are per release; the default staging dir is
#                     __build__/rpm-staging for 3.0 and
#                     __build__/rpm-staging-<release> otherwise.
#                     If set, will be configured as a local repo with priority=1
#                     If not set, falls back to RPM staging directory
#
# REPOSITORY CONFIGURATION:
#   - Local cache repository (if RPM_LOCAL_CACHE is set) - priority 1
#     Snapshot builds exclude retained upstream bootloader RPMs from this cache.
#   - Pipeline RPMs alongside RPM staging in ../pipeline-rpms - priority 99,
#     matching PMC; Trident RPMs are filtered by the pipeline before assembly.
#     Like the local cache, only existing directories are used and must have metadata.
#   - Bootstrap base repo (used only to install filesystem + azurelinux-repos)
#   - Azure Linux official repositories (installed via azurelinux-repos RPM)
#
# AZURE LINUX RELEASE SELECTION:
#   AZL_RELEASEVER   - Azure Linux release to build against (default: 3.0)
#   AZL_REPO_CHANNEL - packages.microsoft.com channel. Derived from
#                      AZL_RELEASEVER when unset: 4.0 -> beta, otherwise prod.
#                      Azure Linux 4.0 has two layouts: the beta channel under
#                      azurelinux/4.0/beta (not updated since August 2026) and
#                      the prod and preview channels under azurelinux/4/.

AZL_RELEASEVER="${AZL_RELEASEVER:-3.0}"
if [[ -z "${AZL_REPO_CHANNEL:-}" ]]; then
    case "${AZL_RELEASEVER}" in
        4.0) AZL_REPO_CHANNEL="beta" ;;
        *)   AZL_REPO_CHANNEL="prod" ;;
    esac
fi
export AZL_RELEASEVER AZL_REPO_CHANNEL

# Directory of the release under https://packages.microsoft.com/azurelinux/.
# '$releasever' is left for dnf to fill in, as before.
azl_repo_release_dir() {
    if [[ "${AZL_RELEASEVER}" == "4.0" && "${AZL_REPO_CHANNEL}" != "beta" ]]; then
        echo "4"
    else
        echo '$releasever'
    fi
}

# =============================================================================
# Helper function to find RPM staging directory
# =============================================================================
rpm_get_staging_dir() {
    # RPMs built for one Azure Linux release are not interchangeable with
    # another, so every release past 3.0 gets its own staging directory.
    # 3.0 keeps the historical path so existing caches keep working.
    local suffix=""
    if [[ "${AZL_RELEASEVER}" != "3.0" ]]; then
        suffix="-${AZL_RELEASEVER}"
    fi

    local rpm_staging="" fallback="" candidate
    for candidate in \
        "${RPM_STAGING_DIR:-}" \
        "/mnt/host/source/src/scripts/__build__/rpm-staging${suffix}" \
        "${SCRIPT_ROOT:-}/../__build__/rpm-staging${suffix}" \
        "__build__/rpm-staging${suffix}"; do
        [[ -n "${candidate}" ]] || continue
        if [[ -d "${candidate}" ]]; then
            rpm_staging="${candidate}"
            break
        fi
        # Remember the first candidate whose parent exists, so a release with
        # no cache yet still has somewhere to stage downloaded RPMs.
        if [[ -z "${fallback}" ]] && [[ -d "$(dirname "${candidate}")" ]]; then
            fallback="${candidate}"
        fi
    done

    echo "${rpm_staging:-${fallback}}"
}

rpm_bootloader_package_file() {
    local disk_image="$1" package="$2" arch="$3"
    local download_dir
    download_dir="$(dirname "${disk_image}")/bootloader-rpms"
    [[ -d "${download_dir}" ]] ||
        die "Bootloader RPM directory not found: ${download_dir}"

    local -a matches=()
    mapfile -t matches < <(find "${download_dir}" -maxdepth 1 -type f \
        -name "${package}-[0-9]*.${arch}.rpm")
    # Azure Linux 4 renames shim and systemd-boot; resolve their Provides
    # only within this image's downloads, preserving snapshot isolation.
    if [[ ${#matches[@]} -eq 0 ]]; then
        local candidate provides
        while IFS= read -r candidate; do
            provides=$(rpm -qp --provides "${candidate}") ||
                die "Failed to query RPM Provides: ${candidate}"
            if grep -qE "^${package}([[:space:]]|=|$)" <<< "${provides}"; then
                matches+=("${candidate}")
            fi
        done < <(find "${download_dir}" -maxdepth 1 -type f -name "*.${arch}.rpm")
    fi
    [[ ${#matches[@]} -eq 1 ]] ||
        die "Expected one ${package} RPM for ${arch} in ${download_dir}, found ${#matches[@]}"
    printf '%s\n' "${matches[0]}"
}

RPM_MANIFEST_QUERY_FORMAT='%|ARCH?{%{NAME}\t%{VERSION}-%{RELEASE}\t%{INSTALLTIME}\t%{BUILDTIME}\t%{VENDOR}\t%{EPOCH}\t%{SIZE}\t%{ARCH}\t%{EPOCHNUM}\t%{SOURCERPM}\n}:{}|'

rpm_snapshot_args() {
    local -n args="$1"
    [[ -n "${PACKAGE_SNAPSHOT_TIME:-}" ]] || return 0
    [[ "${PACKAGE_SNAPSHOT_TIME}" =~ ^[1-9][0-9]{9}$ ]] ||
        die "PACKAGE_SNAPSHOT_TIME must be a ten-digit Unix UTC timestamp"
    /usr/bin/dnf5 --help | grep -- '--snapshot-time' >/dev/null ||
        die "SDK DNF5 does not support --snapshot-time; rebuild the SDK with the snapshot plugin"
    args+=(--snapshot-time="${PACKAGE_SNAPSHOT_TIME}" "--snapshot-exclude-repos=azurelinux-local-cache,azurelinux-pipeline-cache")
}

# Emit a Syft-compatible RPM manifest for the installed packages in a rootfs.
# The ARCH guard drops non-package entries for the same reason as in
# rpm_query_packages. This is so both producers agree on what a package is.
rpm_query_manifest() {
    local root_fs_dir="$1"
    local dbpath="${root_fs_dir}/var/lib/rpm"

    if [[ ! -f "${dbpath}/rpmdb.sqlite" ]]; then
        error "RPM manifest query failed: RPM database not found at ${dbpath}/rpmdb.sqlite"
        return 1
    fi

    sudo rpm --dbpath="${dbpath}" -qa --queryformat "${RPM_MANIFEST_QUERY_FORMAT}"
}

# Initialize RPM database in target rootfs
rpm_init_database() {
    local root_fs_dir="$1"
    local dbpath_fs="${root_fs_dir}/var/lib/rpm"

    if [[ -f "${dbpath_fs}/rpmdb.sqlite" ]]; then
        info "RPM database already initialized in ${root_fs_dir}"
        return 0
    fi

    info "Initializing RPM database in ${root_fs_dir}"
    sudo mkdir -p "${dbpath_fs}"
    sudo rpm --root="${root_fs_dir}" --initdb
    if [[ $? -ne 0 ]]; then
        error "Failed to initialize RPM database"
        return 1
    fi

    return 0
}

# Setup Azure Linux repositories in target rootfs
rpm_setup_repos() {
    local root_fs_dir="$1"
    local releasever="${2:-${AZL_RELEASEVER}}"
    local local_repo_dir="${3:-}"  # Optional local repository cache
    local pipeline_repo_dir="${4:-}"

    local repo_dir="${root_fs_dir}/etc/yum.repos.d"
    sudo mkdir -p "${repo_dir}"

    # Setup GPG directory
    sudo mkdir -p "${root_fs_dir}/etc/pki/rpm-gpg"

    info "Setting up Azure Linux repositories in ${root_fs_dir}"

    local bootloader_exclusions=""
    if [[ -n "${PACKAGE_SNAPSHOT_TIME:-}" ]]; then
        bootloader_exclusions="grub2 grub2-efi grub2-efi-binary shim systemd-boot"
    fi

    # Setup local repository cache if provided and has proper metadata
    if [[ -n "${local_repo_dir}" ]] && [[ -d "${local_repo_dir}" ]]; then
        if [[ -f "${local_repo_dir}/repodata/repomd.xml" ]]; then
            info "  Adding local repository cache: ${local_repo_dir}"
            local local_exclusions="${bootloader_exclusions:+excludepkgs=${bootloader_exclusions}}"
            sudo tee "${repo_dir}/azurelinux-local.repo" > /dev/null <<EOF
[azurelinux-local-cache]
name=Azure Linux Local Package Cache
baseurl=file://${local_repo_dir}
enabled=1
gpgcheck=0
repo_gpgcheck=0
priority=1
${local_exclusions}
EOF
        else
            warn "  Skipping local cache (no repository metadata): ${local_repo_dir}"
            info "  Hint: Run 'createrepo_c ${local_repo_dir}' to create repository metadata"
            # An explicitly requested cache that cannot be used is a mistake
            # worth stopping for.  An auto-discovered staging directory may
            # simply hold downloaded RPMs that were never indexed, so carry on.
            if [[ -n "${RPM_LOCAL_CACHE:-}" ]]; then
                exit 1
            fi
        fi
    fi

    # Setup pipeline repository cache if provided. It matches PMC's priority of 99, so the highest version package may come from either PMC or the pipeline repository.
    if [[ -n "${pipeline_repo_dir}" ]] && [[ -d "${pipeline_repo_dir}" ]]; then
        if [[ -f "${pipeline_repo_dir}/repodata/repomd.xml" ]]; then
            info "  Adding pipeline RPM repository: ${pipeline_repo_dir}"
            local pipeline_exclusions="${bootloader_exclusions:+excludepkgs=${bootloader_exclusions}}"
            sudo tee "${repo_dir}/azurelinux-pipeline.repo" > /dev/null <<EOF
[azurelinux-pipeline-cache]
name=Azure Linux Pipeline Packages
baseurl=file://${pipeline_repo_dir}
enabled=1
gpgcheck=0
repo_gpgcheck=0
priority=99
${pipeline_exclusions}
EOF
        else
            warn "  Skipping pipeline cache (no repository metadata): ${pipeline_repo_dir}"
            info "  Hint: Run 'createrepo_c ${pipeline_repo_dir}' to create repository metadata"
            exit 1
        fi
    else
        sudo rm -f "${repo_dir}/azurelinux-pipeline.repo"
    fi

    # Minimal bootstrap repo — just enough to install 'filesystem' and
    # 'azurelinux-repos'.  The azurelinux-repos RPM ships the full set
    # of official .repo files and GPG keys, so we do not duplicate them here.
    # The Microsoft GPG key is baked into the SDK container at
    # /etc/pki/rpm-gpg/MICROSOFT-RPM-GPG-KEY
    # packages.microsoft.com is a public RPM repository — no authentication
    # or special credentials are required to access it.
    info "  Setting up bootstrap repository"

    sudo tee "${repo_dir}/azurelinux-bootstrap.repo" > /dev/null <<EOF
[azurelinux-bootstrap]
name=Azure Linux Bootstrap \$releasever \$basearch
baseurl=https://packages.microsoft.com/azurelinux/$(azl_repo_release_dir)/${AZL_REPO_CHANNEL}/base/\$basearch
gpgkey=file:///etc/pki/rpm-gpg/MICROSOFT-RPM-GPG-KEY
gpgcheck=1
repo_gpgcheck=1
enabled=1
skip_if_unavailable=False
sslverify=1
EOF

    # If a fasttrack preview .repo file was generated by the pipeline, copy it
    # into the installroot so dnf5 resolves fasttrack RPMs with priority=1.
    if [[ -n "${FASTTRACK_REPO_FILE:-}" ]]; then
        if [[ -f "${FASTTRACK_REPO_FILE}" ]]; then
            info "  Adding fasttrack preview repo: ${FASTTRACK_REPO_FILE}"
            sudo cp "${FASTTRACK_REPO_FILE}" "${repo_dir}/"
        else
            error "  FASTTRACK_REPO_FILE set but file not found: ${FASTTRACK_REPO_FILE}"
            return 1
        fi
    fi

    return 0
}

# Mount pseudo-filesystems needed for RPM scriptlets
rpm_mount_pseudofs() {
    local root_fs_dir="$1"

    # Mount /dev, /proc, /sys for scriptlets
    sudo mkdir -p "${root_fs_dir}"/{dev,proc,sys}

    if ! mountpoint -q "${root_fs_dir}/dev"; then
        # Use --rbind + --make-rslave so that sub-mounts (pts, shm, etc.)
        # are visible inside the installroot but unmounting them later does
        # not tear down the host's /dev sub-mounts.
        sudo mount --rbind /dev "${root_fs_dir}/dev"
        sudo mount --make-rslave "${root_fs_dir}/dev"
    fi

    if ! mountpoint -q "${root_fs_dir}/proc"; then
        sudo mount -t proc proc "${root_fs_dir}/proc"
    fi

    if ! mountpoint -q "${root_fs_dir}/sys"; then
        sudo mount -t sysfs sysfs "${root_fs_dir}/sys"
    fi
}

# Unmount pseudo-filesystems
rpm_umount_pseudofs() {
    local root_fs_dir="$1"

    # Kill processes that RPM/dnf5 may have spawned inside the installroot
    # (e.g., gpg-agent and scdaemon from GPG signature verification).
    # These hold file descriptors on /dev and prevent unmounting.
    if mountpoint -q "${root_fs_dir}/dev"; then
        local pids
        pids=$(sudo fuser -m "${root_fs_dir}/dev" 2>/dev/null | tr -s ' ') || true
        if [[ -n "${pids}" ]]; then
            sudo fuser -km "${root_fs_dir}/dev" >/dev/null 2>&1 || true
            sleep 1
        fi
    fi

    if mountpoint -q "${root_fs_dir}/sys"; then
        sudo umount "${root_fs_dir}/sys" 2>/dev/null || warn "Failed to umount ${root_fs_dir}/sys"
    fi

    if mountpoint -q "${root_fs_dir}/proc"; then
        sudo umount "${root_fs_dir}/proc" 2>/dev/null || warn "Failed to umount ${root_fs_dir}/proc"
    fi

    # /dev bind-mount brings along sub-mounts (pts, shm, mqueue, hugepages).
    # Use --recursive so all of them are torn down in one call.
    if mountpoint -q "${root_fs_dir}/dev"; then
        sudo umount --recursive "${root_fs_dir}/dev" 2>/dev/null || warn "Failed to umount --recursive ${root_fs_dir}/dev"
    fi

    # Verify nothing remains mounted under the rootfs
    local leftover
    leftover=$(grep -c "${root_fs_dir}/\(dev\|proc\|sys\)" /proc/mounts 2>/dev/null || true)
    if [[ "${leftover}" -gt 0 ]]; then
        warn "Pseudo-filesystem mounts still present after unmount:"
        grep "${root_fs_dir}/\(dev\|proc\|sys\)" /proc/mounts >&2 || true
        warn "Checking for processes holding mounts open:"
        sudo fuser -vm "${root_fs_dir}/dev" 2>&1 | head -20 >&2 || true
        return 1
    fi
}

# Denylist to force remove RPM packages.
# Uses --nodeps to avoid removing packages that depend on these (e.g., git depends on perl and python3)
# MAY BREAK DEPENDENT PACKAGES - use with caution
remove_denylist_rpm_packages() {
    local root_fs_dir="$1"
    local dbpath_fs="${root_fs_dir}/var/lib/rpm"
    local dbpath_root="/var/lib/rpm"
    local -a denylist_globs=("perl*" "ncurses-term" "texinfo" "rpm" "rpm-libs" "libarchive")

    if [[ "${RPM_PRESERVE_PYTHON:-0}" != "1" ]]; then
        denylist_globs+=("python3" "python3-*")
    fi

    info "RPM mode: Removing denylisted rpm packages"
    if [[ ! -d "${dbpath_fs}" ]]; then
        warn "RPM mode: No RPM database found at ${dbpath_fs}"
        return 0
    fi

    local denylist_packages
    denylist_packages=$(sudo rpm --dbpath="${dbpath_fs}" -qa "${denylist_globs[@]}" 2>/dev/null | sort -u)
    local count_before
    count_before=$(printf '%s\n' "${denylist_packages}" | sed '/^$/d' | wc -l)

    if [[ ${count_before} -eq 0 ]]; then
        info "RPM mode: No denylisted packages found to remove"
        return 0
    fi

    info "RPM mode: Found ${count_before} denylisted packages to remove"

    sudo rpm --root="${root_fs_dir}" --dbpath="${dbpath_root}" -e --nodeps ${denylist_packages} || {
        warn "RPM mode: Some denylisted packages could not be removed (may already be removed)"
    }

    local remaining
    remaining=$(sudo rpm --dbpath="${dbpath_fs}" -qa "${denylist_globs[@]}" 2>/dev/null | sort -u | wc -l)

    info "RPM mode: Removed $((count_before - remaining)) denylisted packages (${remaining} remaining)"
    info "RPM mode: Package cleanup complete"
}

# Remove perl scripts and modules orphaned by force-removing the perl denylist.
# groff and git-core depend on perl, but perl is removed via --nodeps in
# remove_denylist_rpm_packages. The scripts below are non-functional without
# the perl interpreter and must be deleted explicitly.
remove_orphaned_perl_scripts() {
    local root_fs_dir="$1"

    info "RPM mode: Removing orphaned perl scripts and modules"

    # Perl module tree
    sudo rm -rf "${root_fs_dir}/usr/share/perl5"

    # groff perl scripts
    sudo rm -f "${root_fs_dir}/usr/bin/afmtodit"
    sudo rm -f "${root_fs_dir}/usr/bin/chem"
    sudo rm -f "${root_fs_dir}/usr/bin/glilypond"
    sudo rm -f "${root_fs_dir}/usr/bin/gp-display-html"
    sudo rm -f "${root_fs_dir}/usr/bin/gperl"
    sudo rm -f "${root_fs_dir}/usr/bin/gpinyin"
    sudo rm -f "${root_fs_dir}/usr/bin/grog"
    sudo rm -f "${root_fs_dir}/usr/bin/gropdf"
    sudo rm -f "${root_fs_dir}/usr/bin/mmroff"
    sudo rm -f "${root_fs_dir}/usr/bin/pdfmom"

    # git-core perl scripts
    sudo rm -f "${root_fs_dir}/usr/bin/git-cvsserver"
    sudo rm -f "${root_fs_dir}/usr/libexec/git-core/git-archimport"
    sudo rm -f "${root_fs_dir}/usr/libexec/git-core/git-cvsexportcommit"
    sudo rm -f "${root_fs_dir}/usr/libexec/git-core/git-cvsimport"
    sudo rm -f "${root_fs_dir}/usr/libexec/git-core/git-cvsserver"
    sudo rm -f "${root_fs_dir}/usr/libexec/git-core/git-send-email"
    sudo rm -f "${root_fs_dir}/usr/libexec/git-core/git-svn"
    sudo rm -f "${root_fs_dir}/usr/share/git-core/templates/hooks/fsmonitor-watchman.sample"

    # git contrib/libexec perl helpers (Azure Linux 4 git packaging)
    sudo rm -f "${root_fs_dir}/usr/libexec/git-core/git-contacts"
    sudo rm -f "${root_fs_dir}/usr/libexec/git-core/git-credential-netrc"
    sudo rm -rf "${root_fs_dir}/usr/share/git-core/contrib"

    # gitweb (perl CGI) and its launcher
    sudo rm -f "${root_fs_dir}/usr/libexec/git-core/git-instaweb"
    sudo rm -rf "${root_fs_dir}/usr/share/gitweb"
}

# Remove Python scripts orphaned by force-removing the python denylist.
# Several packages ship optional helper scripts that depend on python3, but
# python3 is removed via --nodeps in remove_denylist_rpm_packages for the base
# image. The scripts below are non-functional without the python interpreter and
# must be deleted explicitly.
remove_orphaned_python_scripts() {
    local root_fs_dir="$1"
    info "RPM mode: Removing optional python helper scripts"

    # nfs-utils helpers that are not required for core NFS client/server usage.
    sudo rm -f "${root_fs_dir}/usr/sbin/rpcctl"
    sudo rm -f "${root_fs_dir}/usr/sbin/nfsiostat"
    sudo rm -f "${root_fs_dir}/usr/sbin/nfsdclnts"
    sudo rm -f "${root_fs_dir}/usr/sbin/nfsdclddb"
    sudo rm -f "${root_fs_dir}/usr/sbin/mountstats"

    # git helper that is not required for core git usage.
    sudo rm -f "${root_fs_dir}/usr/libexec/git-core/git-p4"

    # cifs-utils helpers; core CIFS mount support remains via mount.cifs/mount.smb3.
    sudo rm -f "${root_fs_dir}/usr/bin/smb2-quota"
    sudo rm -f "${root_fs_dir}/usr/bin/smbinfo"

    # usbutils upstream drops this when Python support is disabled.
    sudo rm -f "${root_fs_dir}/usr/bin/lsusb.py"

    # xfsprogs periodic scrub wrapper and its cron hook are optional helpers.
    sudo rm -f "${root_fs_dir}/usr/sbin/xfs_scrub_all"
    sudo rm -f "${root_fs_dir}/usr/share/xfsprogs/xfs_scrub_all.cron"

    # nghttp2 helper script; not required for the shipped runtime/library usage.
    sudo rm -f "${root_fs_dir}/usr/share/nghttp2/fetch-ocsp-response"

    # ACL keeps glib-devel as dependency because Azure Linux puts some required GLib
    # binaries there, remove these python helpers that are not required.
    # TODO: move gdbus-codegen and friends out of glib-devel or split into subpackage
    sudo rm -f "${root_fs_dir}/usr/bin/gdbus-codegen"
    sudo rm -f "${root_fs_dir}/usr/bin/glib-genmarshal"
    sudo rm -f "${root_fs_dir}/usr/bin/glib-mkenums"
    sudo rm -f "${root_fs_dir}/usr/bin/gtester-report"
}

# Check whether a package name is available in the configured RPM repos.
# Uses dnf5 repoquery which is fast and doesn't modify the system.
# Returns 0 if found, 1 otherwise.
# Usage: _rpm_package_exists <root_fs_dir> <package_name>
_rpm_package_exists() {
    local root_fs_dir="$1"
    local pkg_name="$2"

    local dnf_args=(
        --installroot="${root_fs_dir}"
        --releasever="${AZL_RELEASEVER}"
        -q
    )
    if [[ ${BOARD:-} == "arm64-usr" ]]; then
        dnf_args+=(--forcearch="aarch64")
    fi
    local -a snapshot_args=()
    rpm_snapshot_args snapshot_args

    # repoquery exits 0 with output if package exists, 0 with no output if not
    local result
    result=$(sudo /usr/bin/dnf5 "${snapshot_args[@]}" repoquery "${dnf_args[@]}" "${pkg_name}" 2>/dev/null)
    [[ -n "${result}" ]]
}

# Install RPM packages to image using dnf5
# Usage: rpm_install_package [--nogpgcheck] <root_fs_dir> <package> [package ...]
rpm_install_package() {
    local nogpgcheck=false
    if [[ "${1:-}" == "--nogpgcheck" ]]; then
        nogpgcheck=true
        shift
    fi
    local root_fs_dir="$1"; shift
    local packages=("$@")

    if [[ ${#packages[@]} -eq 0 ]]; then
        return 0
    fi

    info "Installing ${#packages[@]} RPM packages using dnf5: ${packages[*]}"

    # Build dnf5 command arguments (always use --nodocs to minimize image size)
    local dnf_args=(
        --installroot="${root_fs_dir}"
        --releasever="${AZL_RELEASEVER}"
        --nodocs
        --setopt=install_weak_deps=False
        -y
    )

    local forcearch_arg=""
    if [[ ${BOARD:-} == "arm64-usr" ]]; then
        dnf_args+=(--forcearch="aarch64")
        forcearch_arg="--forcearch=aarch64"
    fi

    if [[ "${nogpgcheck}" == "true" ]]; then
        dnf_args+=(--nogpgcheck)
    fi
    local -a snapshot_args=()
    rpm_snapshot_args snapshot_args

    # Log fasttrack repo packages that will be preferred during install
    if [[ -n "${FASTTRACK_REPO_FILE:-}" ]] && [[ -f "${root_fs_dir}/etc/yum.repos.d/$(basename "${FASTTRACK_REPO_FILE}")" ]]; then
        info "=== FastTrack preview repo packages available ==="
        sudo /usr/bin/dnf5 "${snapshot_args[@]}" repoquery --installroot="${root_fs_dir}" --releasever=3.0 \
            ${forcearch_arg} --repo=fasttrack-preview --available "${packages[@]}" 2>/dev/null | sort || true
        info "=== End of fasttrack packages ==="
    fi

    # Mount pseudo-filesystems for scriptlets
    rpm_mount_pseudofs "${root_fs_dir}"

    # Disable errexit around dnf5 + unmount to guarantee pseudofs cleanup
    set +e
    info "Running: dnf5 ${snapshot_args[*]} install ${dnf_args[*]} ${packages[*]}"
    sudo /usr/bin/dnf5 "${snapshot_args[@]}" install "${dnf_args[@]}" "${packages[@]}" 2>&1 | sudo tee /tmp/rpm-install.log
    local dnf_exit_code=${PIPESTATUS[0]}

    # Always unmount pseudo-filesystems after dnf5 finishes
    rpm_umount_pseudofs "${root_fs_dir}"
    set -e

    # Check for errors in output
    if grep -q "Error: transaction check" /tmp/rpm-install.log || \
       grep -q "error: transaction check" /tmp/rpm-install.log || \
       grep -q "Error:" /tmp/rpm-install.log || \
       [[ $dnf_exit_code -ne 0 ]]; then
        error "Failed to install RPM packages"
        error "DNF install command failed with exit code: $dnf_exit_code"
        error "Full output:"
        cat /tmp/rpm-install.log | while IFS= read -r line; do
            error "  $line"
        done
        return 1
    fi

    # Log FastTrack transaction references and installed packages with matching candidates.
    if [[ -n "${FASTTRACK_REPO_FILE:-}" ]] && [[ -f "${root_fs_dir}/etc/yum.repos.d/$(basename "${FASTTRACK_REPO_FILE}")" ]]; then
        info "=== FastTrack references in install transaction ==="
        grep -i "fasttrack-preview" /tmp/rpm-install.log 2>/dev/null || info "  (none or repo name not shown in transaction log)"
        info "=== Installed packages with FastTrack candidates available ==="
        local ft_name ft_evr
        while IFS=' ' read -r ft_name ft_evr; do
            [[ -z "${ft_name}" || -z "${ft_evr}" ]] && continue
            local installed_ver
            installed_ver=$(sudo rpm --dbpath="${root_fs_dir}/var/lib/rpm" -q "${ft_name}" 2>/dev/null || true)
            if [[ -n "${installed_ver}" && "${installed_ver}" != *"not installed"* ]]; then
                info "  ${installed_ver} (fasttrack candidate: ${ft_name}-${ft_evr})"
            fi
        done < <(sudo /usr/bin/dnf5 "${snapshot_args[@]}" repoquery --installroot="${root_fs_dir}" --releasever=3.0 \
            ${forcearch_arg} --repo=fasttrack-preview --available --queryformat="%{name} %{evr}\n" \
            "${packages[@]}" 2>/dev/null || true)
        info "=== End of fasttrack verification ==="
    fi

    remove_denylist_rpm_packages "${root_fs_dir}"

    remove_orphaned_perl_scripts "${root_fs_dir}"

    remove_orphaned_python_scripts "${root_fs_dir}"

    # Remove documentation and locale directories that Portage mode excludes via INSTALL_MASK (see make.defaults)
    info "RPM mode: Removing documentation and locale directories (INSTALL_MASK parity)"
    sudo rm -rf "${root_fs_dir}/usr/share/doc"
    sudo rm -rf "${root_fs_dir}/usr/share/man"
    sudo rm -rf "${root_fs_dir}/usr/share/info"
    sudo rm -rf "${root_fs_dir}/usr/share/gtk-doc"
    sudo rm -rf "${root_fs_dir}/usr/share/bash-completion"
    sudo rm -rf "${root_fs_dir}/usr/share/zsh"
    sudo rm -rf "${root_fs_dir}/usr/share/locale"

    # Remove /var/log/README symlink and patch legacy.conf so systemd-tmpfiles
    # won't recreate it at boot. The target (usr/share/doc/systemd/README.logs)
    # was removed above with /usr/share/doc
    sudo rm -f "${root_fs_dir}/var/log/README"
    if [[ -f "${root_fs_dir}/usr/lib/tmpfiles.d/legacy.conf" ]]; then
        sudo sed -i '\|/var/log/README|d' "${root_fs_dir}/usr/lib/tmpfiles.d/legacy.conf"
    fi

    # Remove debug info
    info "RPM mode: Removing debug info files"
    sudo rm -rf "${root_fs_dir}/usr/lib/debug"

    # /usr/lib/.build-id is a tree of symlinks into the debuginfo payload;
    # every entry dangles once /usr/lib/debug is gone.
    sudo rm -rf "${root_fs_dir}/usr/lib/.build-id"

    # kernel modules build/source point at kernel-devel, which is not
    # installed into the image.
    sudo rm -f "${root_fs_dir}"/usr/lib/modules/*/build \
               "${root_fs_dir}"/usr/lib/modules/*/source

    # gssproxy ships a compat symlink to a runtime socket that never
    # exists in a built image.
    sudo rm -f "${root_fs_dir}/var/lib/gssproxy/default.sock"

    # Remove dangling ignition-delete-config.service symlink from sysinit.target.wants.
    # The coreos-init RPM installs this symlink but the target unit doesn't exist.
    sudo rm -f "${root_fs_dir}/usr/lib/systemd/system/sysinit.target.wants/ignition-delete-config.service"

    info "Successfully installed ${#packages[@]} RPM packages"

    # Append explicitly installed packages to build log
    local pkg_log="${BUILD_DIR}/.rpm-packages-explicit"
    printf '%s\n' "${packages[@]}" >> "${pkg_log}"

    return 0
}

# Import Microsoft GPG key into a root filesystem's RPM database for signature verification.
# The key is baked into the SDK container at /etc/pki/rpm-gpg/MICROSOFT-RPM-GPG-KEY.
#
# Usage: rpm_import_gpg_key <root_fs_dir>
rpm_import_gpg_key() {
    local root_fs_dir="$1"

    local gpg_key="/etc/pki/rpm-gpg/MICROSOFT-RPM-GPG-KEY"
    if [[ -f "${gpg_key}" ]]; then
        info "Importing Microsoft GPG key into ${root_fs_dir} RPM database"
        sudo rpm --root="${root_fs_dir}" --import "${gpg_key}"
    else
        die "Microsoft GPG key not found at ${gpg_key} — it must be baked into the SDK container"
    fi
}

# Install local RPM files directly to a root filesystem with GPG verification
# This is used for installing packages to BOARD_ROOT without dependency resolution
# (e.g., bootloader packages that only need binaries, not runtime dependencies)
#
# Note: Call rpm_import_gpg_key first to enable signature verification
#
# Usage: rpm_install_local_packages <root_fs_dir> <rpm_file> [rpm_file ...]
rpm_install_local_packages() {
    local root_fs_dir="$1"; shift
    local rpm_files=("$@")

    if [[ ${#rpm_files[@]} -eq 0 ]]; then
        warn "rpm_install_local_packages: no RPM files specified"
        return 0
    fi

    info "Installing ${#rpm_files[@]} local RPM(s) to ${root_fs_dir} with GPG signature verification"
    local rpm_args=(
        --root="${root_fs_dir}"
        --install
        --verbose
        --replacepkgs
        --nodeps
    )

    if [[ ${BOARD:-} == "arm64-usr" ]]; then
        rpm_args+=(--ignorearch)
    fi

    sudo rpm "${rpm_args[@]}" "${rpm_files[@]}"

    if [[ $? -ne 0 ]]; then
        error "Failed to install local RPM packages to ${root_fs_dir}"
        return 1
    fi

    info "Successfully installed ${#rpm_files[@]} local RPM(s) to ${root_fs_dir}"
    return 0
}

# This handles: database init, repository setup
rpm_install_init() {
    local root_fs_dir="$1"; shift

    local -a snapshot_check_args=()
    rpm_snapshot_args snapshot_check_args
    # Initialize RPM database if needed
    rpm_init_database "${root_fs_dir}" || return 1

    # Trust Microsoft-signed packages before the first bootstrap transaction.
    rpm_import_gpg_key "${root_fs_dir}" || return 1

    # Setup repositories
    local rpm_staging
    rpm_staging=$(rpm_get_staging_dir 2>/dev/null || echo "")
    local local_cache="${RPM_LOCAL_CACHE:-${rpm_staging}}"
    local pipeline_cache=""
    if [[ -n "${rpm_staging}" ]]; then
        pipeline_cache="${rpm_staging%/}/../pipeline-rpms"
    fi
    rpm_setup_repos "${root_fs_dir}" "${AZL_RELEASEVER}" "${local_cache}" "${pipeline_cache}"
}

# Query installed RPM packages
rpm_query_packages() {
    local root_fs_dir="$1"
    local dbpath="${root_fs_dir}/var/lib/rpm"

    if [[ ! -d "${dbpath}" ]]; then
        return 0
    fi

    # "rpm -qa" lists gpg-pubkey-<hash>-<hash> rpmdb entries, which are imported
    # signing keys rather than packages. These carry no ARCH tag
    # (lib/keystore.cc makePubkeyHeader never sets RPMTAG_ARCH) and %|TAG?...|
    # tests presence, so the guard drops them. rpm applies the same test in
    # reverse: an entry named gpg-pubkey that does have ARCH is rejected as
    # "not a valid public key" (lib/keystore.cc keystore_rpmdb::load_keys).
    #
    # We additionally use the "%{NEVRA}" format for two reasons:
    #     1. to provide a stable API for readers: "rpm -qa" alone does not guarantee every line to be a NEVRA,
    #        e.g. gpg-pubkey-<hash>-<hash>.
    #     2. to include the epoch: "rpm -qa" returns NVRAs, not NEVRAs, for packages, and the epoch is sometimes needed
    #        to completely identify a package, e.g. during security scanning, where the epoch is used to map packages to
    #        vulnerabilities.
    #
    # Captured rather than piped straight into sort so rpm failures aren't masked.
    local nevras
    nevras=$(sudo rpm --dbpath="${dbpath}" -qa --qf '%|ARCH?{%{NEVRA}\n}:{}|') || return 1

    [[ -n "${nevras}" ]] || return 0
    sort <<< "${nevras}"
}

# Get RPM package metadata
rpm_get_metadata() {
    local root_fs_dir="$1"
    local package="$2"
    local key="$3"
    local dbpath="${root_fs_dir}/var/lib/rpm"
    local format
    case "${key}" in
        LICENSE) format="%{LICENSE}" ;;
        HOMEPAGE) format="%{URL}" ;;
        VERSION) format="%{VERSION}" ;;
        RELEASE) format="%{RELEASE}" ;;
        ARCH) format="%{ARCH}" ;;
        SUMMARY) format="%{SUMMARY}" ;;
        DESCRIPTION) format="%{DESCRIPTION}" ;;
        CONTENTS)
            # For RPM, list files in the package
            sudo rpm --dbpath="${dbpath}" -ql "${package}" 2>/dev/null | sed 's/^/obj /'
            return
            ;;
        SRC_URI)
            # RPM doesn't have SRC_URI, return URL instead
            format="%{URL}"
            ;;
        *) format="%{${key}}" ;;
    esac

    # Use --dbpath only (not --root which doesn't work correctly)
    local result
    result=$(sudo rpm --dbpath="${dbpath}" -q "${package}" --qf "${format}" 2>/dev/null)
    # Sanitize output - remove control characters that break JSON
    echo "$result" | tr -d '\000-\011\013-\037'
}

# Get all dependencies for a package using emerge --pretend
# Returns list of category/package names that would be installed
# Usage: get_portage_dependencies "/path/to/root" "coreos-base/coreos"
get_portage_dependencies() {
    local root_fs_dir="$1"
    local package="$2"

    # Determine the correct config root
    # For sysext builds, use the board config; for image builds, use BUILD_DIR/configroot
    local config_root="/build/${BOARD:-amd64-usr}"
    if [[ -d "${BUILD_DIR}/configroot" ]]; then
        config_root="${BUILD_DIR}/configroot"
    fi

    local emerge_output
    info "Resolving dependencies for ${package}"
    emerge_output=$(emerge-amd64-usr --pretend --verbose --tree "${package}" 2>&1) || true

    # Parse [binary N] or [ebuild N] lines
    # Format: [ebuild  N     ] category/package-version:slot/subslot::repo  USE="..." SIZE
    # We want to extract just "category/package"
    local parsed_pkgs
    parsed_pkgs=$(echo "$emerge_output" | \
        grep -E '^\[(binary|ebuild)' | \
        sed -E 's/^\[[^]]+\]\s+//' | \
        sed -E 's/-[0-9]+(\.[0-9]+)*.*$//' | \
        sort -u) || true

    if [[ -z "$parsed_pkgs" ]]; then
        warn "No packages found in emerge output for ${package}. Checking for errors..."
        # Check for common issues
        if echo "$emerge_output" | grep -q "USE changes are necessary"; then
            warn "USE flag changes required - check package.use configuration"
        fi
        if echo "$emerge_output" | grep -q "blocked by"; then
            warn "Package blockers detected"
        fi
        info Emerge output:
        info "$emerge_output"
        info "End of emerge output."

        die "Failed to resolve dependencies for ${package} - no packages found in emerge output"
    fi

    echo "$parsed_pkgs"
}

# Get dependencies for multiple packages
# Usage: get_all_dependencies "/path/to/root" "pkg1" "pkg2" ...
get_all_dependencies() {
    local root_fs_dir="$1"; shift
    local packages=("$@")
    local all_deps=()

    for pkg in "${packages[@]}"; do
        # Check if package is already in RPM catalog with RPM status
        local pkg_status=$(get_package_status "$pkg")

        if [[ "$pkg_status" == "RPM" ]]; then
            # Package has RPM mapping - add it directly without resolving Portage deps
            info "Package $pkg is in RPM catalog - skipping dependency resolution"
            all_deps+=("$pkg")
        else
            # Package not in RPM catalog - resolve Portage dependencies
            info "Resolving Portage dependencies for $pkg (status: $pkg_status)"
            local deps
            deps=$(get_portage_dependencies "${root_fs_dir}" "${pkg}")
            while IFS= read -r dep; do
                [[ -n "$dep" ]] && all_deps+=("$dep")
            done <<< "$deps"
        fi
    done

    # Return unique sorted list
    if [[ ${#all_deps[@]} -gt 0 ]]; then
        printf '%s\n' "${all_deps[@]}" | sort -u
    fi
}

# Full RPM mode installation workflow:
# For each package, first attempt direct RPM installation (the name may already
# be a valid RPM package).  If the name is not found in the repos, fall back to
# the portage-to-RPM catalog translation and dependency resolution.
rpm_install_package_using_portage_name() {
    local root_fs_dir="$1"; shift
    local packages=("$@")

    info "Requested packages: ${packages[*]}"

    local direct_rpms=()
    local catalog_pkgs=()

    # Triage: check which names are directly available as RPMs.
    # Names containing '/' are portage-style (e.g. "sys-apps/foo") and go
    # straight to the catalog without probing RPM repos.
    for pkg in "${packages[@]}"; do
        if [[ "${pkg}" == */* ]]; then
            info "Package '${pkg}' is portage-style — routing to catalog"
            catalog_pkgs+=("${pkg}")
        elif _rpm_package_exists "${root_fs_dir}" "${pkg}"; then
            info "Package '${pkg}' found in RPM repos — will install directly"
            direct_rpms+=("${pkg}")
        else
            info "Package '${pkg}' not in RPM repos — falling back to catalog"
            catalog_pkgs+=("${pkg}")
        fi
    done

    # Install any packages that are directly available as RPMs
    if [[ ${#direct_rpms[@]} -gt 0 ]]; then
        info "Installing ${#direct_rpms[@]} direct RPM package(s): ${direct_rpms[*]}"
        rpm_install_package "${root_fs_dir}" "${direct_rpms[@]}" || {
            error "Failed to install direct RPM packages: ${direct_rpms[*]}"
            return 1
        }
    fi

    # Nothing left to resolve via catalog
    if [[ ${#catalog_pkgs[@]} -eq 0 ]]; then
        # Skipping backup of installed package list for now. That logic is only
        # used for the base image, and base image is only created using Portage
        # packages. We should revisit this over time.
        return 0
    fi

    # --- Catalog-based resolution for remaining packages ---
    info "Resolving ${#catalog_pkgs[@]} package(s) via catalog..."

    # Step 1: Get complete dependency tree
    local all_deps
    all_deps=$(get_all_dependencies "${root_fs_dir}" "${catalog_pkgs[@]}")

    local dep_count=$(echo "$all_deps" | grep -c . || echo 0)
    info "Total dependencies found: ${dep_count}"

    # Step 2: Categorize and report
    info "Step 2: Categorizing packages by source..."
    local rpm_pkgs=()
    local portage_pkgs=()
    local unrecognized_pkgs=()
    local missing_pkgs=()
    local skip_count=0

    while IFS= read -r dep; do
        [[ -z "$dep" ]] && continue

        local source=$(get_package_status "$dep")
        case "$source" in
            RPM)
                local rpm_name=$(get_rpm_package_name "$dep")
                [[ -n "$rpm_name" ]] && rpm_pkgs+=("$rpm_name")
                ;;
            PORTAGE)
                portage_pkgs+=("$dep")
                ;;
            SKIP)
                # Don't install, dependency satisfied elsewhere or not needed
                info "DEBUG: Skipping package: $dep"
                skip_count=$((skip_count + 1))
                ;;
            MISSING)
                # Needed, but no package exists for this release yet.
                missing_pkgs+=("$dep")
                ;;
            *)
                unrecognized_pkgs+=("$dep")
        esac
    done <<< "$all_deps"

    info "Categorization complete:"
    info "  Will install from RPM: ${#rpm_pkgs[@]} packages"
    info "  Will install from Portage: ${#portage_pkgs[@]} packages"
    info "  Skipped: ${skip_count} packages"

    if [[ ${#unrecognized_pkgs[@]} -gt 0 ]]; then
        error "Unrecognized packages: ${unrecognized_pkgs[*]}"
        die "Found ${#unrecognized_pkgs[@]} unrecognized package(s), catalog them first."
    fi

    if [[ ${#missing_pkgs[@]} -gt 0 ]]; then
        error "The following package(s) are required but have no equivalent on"
        error "Azure Linux ${AZL_RELEASEVER:-3.0}: ${missing_pkgs[*]}"
        error "They are marked MISSING in the package catalog.  Substituting a"
        error "similarly-named package would silently produce a broken image."
        die "Found ${#missing_pkgs[@]} package(s) with no ${AZL_RELEASEVER:-3.0} equivalent."
    fi

    if [[ ${#portage_pkgs[@]} -gt 0 ]]; then
        die "Installation of Portage packages is disabled. Extend the package catalog accordingly."
    fi

    # Step 3: Install RPM packages (base layer)
    if [[ ${#rpm_pkgs[@]} -gt 0 ]]; then
        info "Step 3: Installing RPM packages..."
        # Remove duplicates
        local unique_rpm_pkgs=($(printf '%s\n' "${rpm_pkgs[@]}" | sort -u))
        rpm_install_package "${root_fs_dir}" "${unique_rpm_pkgs[@]}" || {
            error "Failed to install RPM packages during RPM mode installation"
            error "Root filesystem: ${root_fs_dir}"
            error "Attempted to install: ${unique_rpm_pkgs[*]}"
            return 1
        }

        # Backup the installed RPM package list for later use by write_packages
        # This is needed because the RPM database may be in a different location
        # or inaccessible when write_packages runs
        # Skip for sysext builds (they don't need the backup and it causes permission issues)
        if [[ -n "${BUILD_DIR:-}" && ! "${BUILD_DIR}" =~ sysext-build ]]; then
            local backup_file="${BUILD_DIR}/.rpm_packages_installed.txt"
            info "Backing up RPM package list to ${backup_file}"
            # Use sudo to remove any existing file (may be owned by root from previous run)
            sudo rm -f "${backup_file}" 2>/dev/null || true
            # Query packages
            rpm_query_packages "${root_fs_dir}" | sudo tee "${backup_file}" > /dev/null 2>/dev/null || true
            # Make it readable and writable by the current user for cleanup
            sudo chown "$(id -u):$(id -g)" "${backup_file}" 2>/dev/null || true
            sudo chmod 644 "${backup_file}" 2>/dev/null || true
            local backup_count=$(wc -l < "${backup_file}" 2>/dev/null || echo 0)
            info "  Backed up ${backup_count} packages to ${backup_file}"
        fi
    else
        info "Step 3: No RPM packages to install (skipped)"
    fi

    info "=== RPM mode installation complete ==="
    return 0
}

# =============================================================================
# Download RPM packages to a local staging directory
# =============================================================================
# Downloads named packages from Azure Linux repos into a local directory.
#
# Usage:  rpm_download_packages <dest_dir> <root_fs_dir> <package> [package ...]
#
# <root_fs_dir> must contain /etc/yum.repos.d/ with .repo files
# (installed by the azurelinux-repos RPM).
# -----------------------------------------------------------------------------
rpm_download_packages() {
    local dest_dir="$1"; shift
    local root_fs_dir="$1"; shift
    local packages=("$@")

    if [[ ${#packages[@]} -eq 0 ]]; then
        warn "rpm_download_packages: no packages specified"
        return 0
    fi

    mkdir -p "${dest_dir}"

    local repo_dir="${root_fs_dir}/etc/yum.repos.d"
    if [[ ! -d "${repo_dir}" ]] || ! ls "${repo_dir}"/*.repo &>/dev/null 2>&1; then
        die "rpm_download_packages: no repo files found in ${repo_dir} – is azurelinux-repos installed?"
    fi

    info "Downloading ${#packages[@]} packages to ${dest_dir}: ${packages[*]}"

    # Use --nogpgcheck for downloads since:
    # 1. Packages come from trusted Azure Linux repos configured in /etc/yum.repos.d
    # 2. They'll be verified during rpm_install_package (which uses --installroot with GPG check)
    # 3. Using --installroot here causes dnf5 to write state files inside target FS (permission issues)
    # Note: Not using --resolve to only download requested packages (dependencies installed separately)
    local download_args=(
        --setopt=reposdir="${repo_dir}"
        --releasever="${AZL_RELEASEVER}"
        --destdir="${dest_dir}"
        --nogpgcheck
    )

    if [[ ${BOARD:-} == "arm64-usr" ]]; then
        download_args+=(--forcearch="aarch64")
    fi
    local -a snapshot_args=()
    rpm_snapshot_args snapshot_args
    if [[ -n "${PACKAGE_SNAPSHOT_TIME:-}" ]]; then
        local cache
        for cache in local pipeline; do
            if [[ -f "${repo_dir}/azurelinux-${cache}.repo" ]]; then
                snapshot_args+=("--disable-repo=azurelinux-${cache}-cache")
            fi
        done
    fi

    dnf5 "${snapshot_args[@]}" download "${download_args[@]}" "${packages[@]}"
}

# Remove the bootstrap repo after azurelinux-repos has been installed,
# and import the GPG key into the installroot's RPM keyring.
#
# The Microsoft GPG key is already present on the SDK host (baked into the
# container image at /etc/pki/rpm-gpg/MICROSOFT-RPM-GPG-KEY), so librepo and
# RPM can resolve gpgkey=file:///etc/pki/rpm-gpg/MICROSOFT-RPM-GPG-KEY for
# both repo_gpgcheck and package gpgcheck.
rpm_use_official_repos() {
    local root_fs_dir="$1"
    local repo_dir="${root_fs_dir}/etc/yum.repos.d"
    local bootstrap_repo="${repo_dir}/azurelinux-bootstrap.repo"

    if [[ -f "${bootstrap_repo}" ]]; then
        info "Removing bootstrap repository (replaced by azurelinux-repos)"
        sudo rm -f "${bootstrap_repo}"
    fi

    # Azure Linux 4.0 repo files reference a per-release GPG key
    # (RPM-GPG-KEY-azurelinux-$releasever-$basearch) that is not shipped by
    # azurelinux-repos.  packages.microsoft.com signs every Azure Linux release
    # with the same Microsoft key, so alias it to the expected filenames.
    local sdk_key="/etc/pki/rpm-gpg/MICROSOFT-RPM-GPG-KEY"
    if [[ -f "${sdk_key}" ]]; then
        sudo mkdir -p "${root_fs_dir}/etc/pki/rpm-gpg"
        local basearch
        case "${BOARD:-amd64-usr}" in
            arm64-usr) basearch="aarch64" ;;
            *)         basearch="x86_64" ;;
        esac
        sudo cp -f "${sdk_key}" \
            "${root_fs_dir}/etc/pki/rpm-gpg/RPM-GPG-KEY-azurelinux-${AZL_RELEASEVER}-${basearch}"
        sudo cp -f "${sdk_key}" "${root_fs_dir}${sdk_key}"
    fi

    # Add Nvidia repository - azurelinux-repos does not include it.
    # Azure Linux 4.0 does not publish a usable nvidia repository yet, so skip it.
    if [[ "${AZL_RELEASEVER}" == "4.0" ]]; then
        info "Skipping Nvidia repository (not published for Azure Linux ${AZL_RELEASEVER})"
        sudo rm -f "${repo_dir}/azurelinux-nvidia.repo"
        return 0
    fi

    info "Adding Nvidia repository"
    sudo tee "${repo_dir}/azurelinux-nvidia.repo" > /dev/null <<EOF
[azurelinux-official-nvidia]
name=Azure Linux Official Nvidia \$releasever \$basearch
baseurl=https://packages.microsoft.com/azurelinux/\$releasever/${AZL_REPO_CHANNEL}/nvidia/\$basearch
gpgkey=file:///etc/pki/rpm-gpg/MICROSOFT-RPM-GPG-KEY
gpgcheck=1
repo_gpgcheck=1
enabled=1
skip_if_unavailable=True
sslverify=1
EOF
}

rpm_record_ipe_signing_mode() {
    local ipe_signing_mode="$1"
    [[ -n "${BUILD_DIR:-}" ]] || return 0
    printf '%s\n' "${ipe_signing_mode}" > "${BUILD_DIR}/ipe-signing-mode" ||
        die "RPM mode: failed to record IPE signing mode"
}

rpm_clear_ipe_signing_mode() {
    [[ -n "${BUILD_DIR:-}" ]] || return 0
    rm -f -- "${BUILD_DIR}/ipe-signing-mode"
}

rpm_validate_ipe_policy_source() {
    local policy_src="$1"
    [[ -f "${policy_src}" ]] ||
        die "RPM mode: IPE policy source not found: ${policy_src}"
    grep -Fq 'op=EXECUTE dmverity_signature=TRUE action=ALLOW' "${policy_src}" ||
        die "RPM mode: IPE policy does not trust verified dm-verity signatures"
}

rpm_prepare_ipe_policy_artifact() {
    local policy_src="$1" policy_sig="$2" cert_dir="$3"
    local key="${cert_dir}/ca.key"
    local cert="${cert_dir}/uki-signing-ca.pem"

    "${BUILD_LIBRARY_DIR}/rpm/ensure_ephemeral_cert.sh" "${cert_dir}" ||
        die "RPM mode: IPE could not ensure ephemeral signing cert"
    if ! openssl smime -sign -binary \
            -in "${policy_src}" \
            -signer "${cert}" \
            -inkey "${key}" \
            -noattr -nodetach -nosmimecap \
            -outform der \
            -out "${policy_sig}" 2>/dev/null || [[ ! -s "${policy_sig}" ]]; then
        die "RPM mode: IPE failed to sign policy"
    fi
}

rpm_verify_ipe_policy_artifact() {
    local policy_src="$1" policy_sig="$2" verified_policy="$3"
    if ! openssl smime -verify -inform der -binary \
            -in "${policy_sig}" -noverify \
            -out "${verified_policy}" >/dev/null 2>&1; then
        die "RPM mode: IPE policy is not a valid attached DER PKCS#7 artifact"
    fi
    cmp -s "${policy_src}" "${verified_policy}" ||
        die "RPM mode: verified IPE policy content differs from source policy"
}

rpm_install_ipe_policy() {
    local root_fs_dir="$1"
    local ipe_mode="${ACL_IPE_MODE:-disabled}"

    case "${ipe_mode}" in
        disabled)
            if [[ -n "${BUILD_DIR:-}" ]]; then
                rm -rf -- "${BUILD_DIR}/acl-ipe-policy" "${BUILD_DIR}/acl-ipe-ephemeral"
            fi
            rpm_clear_ipe_signing_mode
            return 0
            ;;
        audit) ;;
        *) die "Invalid ACL_IPE_MODE: ${ipe_mode}" ;;
    esac

    local ipe_signing_mode="${ACL_IPE_SIGNING_MODE:-ephemeral}"
    case "${ipe_signing_mode}" in
        ephemeral|esrp) ;;
        *) die "Invalid ACL_IPE_SIGNING_MODE: ${ipe_signing_mode}" ;;
    esac

    [[ "${BOOTLOADER_MODE:-uki}" == "uki" ]] ||
        die "RPM mode: IPE requires the UKI bootloader"
    [[ -n "${BUILD_DIR:-}" ]] ||
        die "RPM mode: BUILD_DIR is not set; cannot create IPE signing assets"

    local policy_src="${BUILD_LIBRARY_DIR}/rpm/additional_files/ipe/acl-ipe-boot-policy.pol"

    rpm_validate_ipe_policy_source "${policy_src}"

    local cert_dir
    cert_dir="$(readlink -f "${BUILD_DIR}")/acl-ipe-ephemeral"

    # Stage directory for Pipelines collector and uki_install.sh.
    local stage_dir="${BUILD_DIR}/acl-ipe-policy"
    rm -rf -- "${stage_dir}"
    mkdir -p "${stage_dir}"

    local policy_sig="${stage_dir}/acl-ipe-policy.p7b.cred"
    local staged_raw="${stage_dir}/acl-ipe-boot-policy.pol"
    local work_dir verified_policy
    work_dir="$(mktemp -d)"
    verified_policy="${work_dir}/acl-ipe-boot-policy.verified.pol"

    rpm_prepare_ipe_policy_artifact \
        "${policy_src}" "${policy_sig}" "${cert_dir}"
    rpm_verify_ipe_policy_artifact \
        "${policy_src}" "${policy_sig}" "${verified_policy}"

    # ESRP replaces the candidate CMS downstream and therefore needs the
    # canonical source. Ephemeral builds consume only the verified CMS.
    if [[ "${ipe_signing_mode}" == "esrp" ]]; then
        cp "${policy_src}" "${staged_raw}" ||
            die "RPM mode: failed to stage raw IPE policy"
    fi

    rm -rf "${work_dir}"
    rpm_record_ipe_signing_mode "${ipe_signing_mode}"

    info "RPM mode: Staged ${ipe_signing_mode} IPE policy candidate at ${stage_dir}"
}

# Read a policy module CIL file, which may or may not be bzip2 compressed.
_selinux_module_cil() {
    local cil="$1"
    sudo bzcat "${cil}" 2>/dev/null || sudo cat "${cil}" 2>/dev/null
}

# Print a single line of an installed policy module's CIL file.
_selinux_module_line() {
    local root_fs_dir="$1" rel="$2" no="$3"
    _selinux_module_cil \
        "${root_fs_dir}/var/lib/selinux/targeted/active/modules/${rel}" \
        | sed -n "${no}p"
}

# Apply tmpfiles.d using the image's own systemd-tmpfiles.
#
# Azure Linux 4 ships tmpfiles.d entries that use modifiers the SDK's older
# systemd-tmpfiles does not understand, which makes it exit with EX_DATAERR
# and skip those entries. The image's own binary always understands the
# configuration shipped alongside it.
rpm_run_systemd_tmpfiles() {
    local root_fs_dir="$1"
    local d rc=0

    for d in proc sys dev; do
        sudo mount --bind "/${d}" "${root_fs_dir}/${d}"
    done

    sudo chroot "${root_fs_dir}" systemd-tmpfiles \
        --create --remove --boot --exclude-prefix=/dev || rc=$?

    for d in dev sys proc; do
        sudo umount -l "${root_fs_dir}/${d}" || true
    done

    return "${rc}"
}

rpm_configure_selinux() {
    local root_fs_dir="$1"

    info "RPM mode: Setting SELinux policy Booleans"
    # Semanage is not in the image, so this must be done manually by writing to the local
    # booleans file; therefore, it won't take effect until the policy is rebuilt by
    # semodule (below) or 'semodule -B'.
    sudo tee "${root_fs_dir}/var/lib/selinux/targeted/active/booleans.local" > /dev/null << EOF
container_mounton_non_security=1
container_use_host_all_caps=1
cron_read_generic_user_content=1
tmpfiles_manage_all_non_security=1
user_all_users_send_syslog=1
EOF

    info "RPM mode: Installing SELinux policy hotfixes."
    local policy_hotfix="/tmp/hotfix.cil"
    sudo tee "${root_fs_dir}/${policy_hotfix}" > /dev/null << EOF
(allow kernel_t unlabeled_t (service (status start stop)))
(allow kernel_t node_t (icmp_socket (node_bind)))
(allow kernel_t self (perf_event (kernel open cpu read)))
(allow kernel_t file_type (service (start status stop)))

;
; Ported Flatcar rules
;
(allow corenet_unconfined_type node_t (icmp_socket (node_bind)))
(allow kernel_t container_domain (process2 (nnp_transition nosuid_transition)))
(typetransition kernel_t etc_t dir "cni" container_file_t)
(allow kernel_t kernel_t (capability2 (audit_read)))
(allow kernel_t kernel_t (perf_event (open cpu kernel read)))
(allow kernel_t unlabeled_t (system (module_load)))
(typetransition kernel_t var_run_t dir "flannel" container_file_t)
(allow local_login_t local_login_t (process (setpgid)))
(allow ping_t node_t (icmp_socket (node_bind)))
(allow traceroute_t node_t (icmp_socket (node_bind)))
(filecon "/usr/share/containerd(/.*)?" any (system_u object_r container_config_t ((s0)(s0))))

(allow container_domain self (bpf (map_create))) ; kubeadm.v<VERSION>.cilium.base
(allow container_domain container_file_t (file (mounton)))
(allow container_domain container_file_t (chr_file (append create getattr ioctl link lock open read rename setattr unlink write)))
(allow container_domain devpts_t (chr_file (setattr)))
(allow container_domain etc_t (file (watch))) ; kubeadm.v<VERSION>.<CNI>.base
(allow container_domain kernel_t (fd (use)))
(allow container_domain kernel_t (process (sigchld)))
(allow container_domain kernel_t (fifo_file (getattr ioctl read write open append)))
(allow container_domain kernel_t (system (module_request)))
(allow container_domain proc_kmsg_t (file (getattr read open)))
(allow container_domain tmp_t (file (read))) ; docker.base, docker.network and docker.userns
(allow container_domain tmpfs_t (dir (add_name create ioctl link lock read remove_name rename reparent rmdir setattr unlink write)))
(allow container_domain tmpfs_t (file (append create getattr ioctl link lock open read rename setattr unlink write)))
(allow container_domain tmpfs_t (lnk_file (append create getattr ioctl link lock open read rename setattr unlink write)))
(allow container_domain tmpfs_t (chr_file (append create getattr ioctl link lock open read rename setattr unlink write)))
(allow container_domain tmpfs_t (fifo_file (append create getattr ioctl link lock open read rename setattr unlink write)))
(allow container_domain tmpfs_t (filesystem (remount)))
(allow container_domain tty_device_t (chr_file (append getattr ioctl link lock open read write)))
(allow container_domain usr_t (file (watch execute execute_no_trans map))) ; kubeadm.v<VERSION>.calico.base, kubeadm.v<VERSION>.<CNI>.base
(allow container_domain var_lib_t (file (getattr ioctl open read entrypoint execute execute_no_trans)))
(allow container_domain var_lib_t (lnk_file (getattr ioctl read)))

;
; Container backports and hotfixes:
;
(typeattributeset container_engine_system_domain kernel_t)
(dontaudit container_domain self (io_uring (override_creds sqpoll cmd)))
(allow container_domain self (netlink_netfilter_socket (create read write setopt bind getattr)))
(allow container_domain container_runtime_t (dir (add_name create ioctl link lock read remove_name rename reparent rmdir setattr unlink write)))
(allow container_domain container_runtime_t (file (append create getattr ioctl link lock map open read rename setattr unlink write)))
(allow container_domain container_runtime_t (lnk_file (append create getattr ioctl link lock map open read rename setattr unlink write)))
(allow container_domain container_var_lib_t (dir (add_name create ioctl link lock read remove_name rename reparent rmdir setattr unlink write)))
(allow container_domain container_var_lib_t (file (append create getattr ioctl link lock map open read rename setattr unlink write)))
(allow container_domain container_var_lib_t (lnk_file (append create getattr ioctl link lock map open read rename setattr unlink write)))
(allow container_domain proc_psi_t (file (read getattr open)))
(allow container_domain sysctl_vm_t (file (read getattr open)))
(allow spc_t self (capability2 (checkpoint_restore)))
(allow spc_t self (perf_event (tracepoint write)))
(allow spc_t file_type (service (start status stop reload)))
(allow spc_t unlabeled_t (service (start status stop reload)))
(allow spc_t unlabeled_t (system (module_load)))

; /etc/cni/net.d/10-flannel.conflist:
(allow container_domain unlabeled_t (dir (add_name search write)))
(allow container_domain unlabeled_t (file (watch getattr write open read create)))
; /opt/cni/bin/flannel:
(allow container_domain usr_t (dir (watch add_name write)))
(allow container_domain usr_t (file (create write)))

; AKS fixes
(allow unconfined_domain_type domain (io_uring (override_creds sqpoll cmd)))
EOF
    # Statements that only one release needs are kept apart, in
    # selinux-hotfix.<releasever>.cil, and appended to the common ones above.
    local policy_hotfix_overlay="${BUILD_LIBRARY_DIR}/rpm/additional_files/selinux-hotfix.${AZL_RELEASEVER}.cil"
    local policy_hotfix_common_lines
    policy_hotfix_common_lines=$(sudo sed -n '$=' "${root_fs_dir}/${policy_hotfix}")
    if [[ -f "${policy_hotfix_overlay}" ]]; then
        sudo tee -a "${root_fs_dir}/${policy_hotfix}" > /dev/null < "${policy_hotfix_overlay}"
    fi
    # Some common statements reference SELinux types or attributes that only
    # exist in a subset of the supported Azure Linux releases (for example
    # container_engine_system_domain, which Azure Linux 4.0's container-selinux
    # does not define).  Rather than forking them per release, install the
    # hotfix and comment out any common statement semodule reports as
    # unresolvable, warning loudly for each one.  A failing statement of the
    # release's own file stops the build.
    local _attempt _semodule_out _bad_line
    for _attempt in $(seq 1 64); do
        if _semodule_out=$(sudo chroot "${root_fs_dir}" \
                semodule -X 200 -i "${policy_hotfix}" 2>&1); then
            break
        fi
        _bad_line=$(echo "${_semodule_out}" \
            | grep -oE 'hotfix/cil:[0-9]+' | head -1 | cut -d: -f2)
        if [[ -z "${_bad_line}" ]]; then
            echo "${_semodule_out}" >&2
            die "RPM mode: failed to install the SELinux policy hotfix"
        fi
        if (( _bad_line > policy_hotfix_common_lines )); then
            echo "${_semodule_out}" >&2
            die "RPM mode: failing SELinux statement in ${policy_hotfix_overlay##*/}: $(
                sudo sed -n "${_bad_line}p" "${root_fs_dir}/${policy_hotfix}")"
        fi
        warn "RPM mode: dropping unresolvable SELinux hotfix statement: $(
            sudo sed -n "${_bad_line}p" "${root_fs_dir}/${policy_hotfix}")"
        sudo sed -i "${_bad_line}s|.*|; dropped: unresolvable on this release|" \
            "${root_fs_dir}/${policy_hotfix}"
    done
    sudo rm -f "${root_fs_dir}/${policy_hotfix}"

    # Remove unnecessary SELinux policy modules (minimize the policy)
    info "RPM mode: Minimizing SELinux policy".
    # Azure Linux releases differ in which modules own which types, so the
    # removal list can orphan a symbol that a surviving module still needs.
    # semodule -r is atomic, so resolve the owning module and keep it instead
    # of failing the build. On 3.0 the list resolves on the first attempt.
    local -a _sel_remove=(
        abrt accountsd acct acpi afs aide aisexec alsa amanda amavis amtu anaconda apache
        apcupsd apt aptcacher arpwatch asterisk auditadm automount avahi awstats backup bacula
        bind bird bitlbee blueman bluetooth boinc brctl bugzilla cachefilesd calamaris canna
        cdrecord certbot certmaster certmonger certwatch cfengine cgmanager cgroup chkrootkit
        chromium chronyd clamav cloudinit cobbler cockpit collectd colord comsat condor
        consolesetup container_compat corosync couchdb courier cpucontrol cpufreqselector crio
        cryfs ctdb cups cvs cyphesis cyrus daemontools dante dbadm dbskk ddclient devicekit
        dhcp dictd dirmngr distcc djbdns dkim dmidecode dnsmasq docker dovecot dphysswapfile
        dpkg drbd eg25manager entropyd evolution exim fail2ban fakehwclock fapolicyd fcoe
        fetchmail finger firewalld firstboot fprintd ftp games gatekeeper gdomap geoclue git
        gitosis glance glusterfs gnome gnomeclock gpg gpm gpsd gssproxy guest hadoop haproxy
        hddtemp hostapd hwloc hypervkvp i18n_input icecast ifplugd iiosensorproxy inetd inn
        iodine ipsec irc ircd irqbalance iscsi isns jabber java kdump kerberos kerneloops
        keystone kismet knot ksmtuned kubernetes l2tp ldap libmtp lightsquid likewise lircd
        livecd lldpad loadkeys logadm logrotate logwatch lowmemorymonitor lpd lsm mailman
        man2html mandb matrixd mcelog mediawiki memcached memlockd milter minidlna minissdpd
        modemmanager mojomojo mon mongodb monit mono monop mozilla mpd mplayer mrtg munin mysql
        nagios ncftool nessus netlabel networkmanager nis node_exporter nsd nslcd ntop ntp
        numad nut nx obex obfs4proxy oddjob oident openarc openca openct openhpi openoffice
        opensm openvpn openvswitch pacemaker pads passenger pcscd pegasus perdition pingd pkcs
        pki plymouthd podman portmap portreserve portslave postfix postfixpolicyd postgresql
        postgrey powerprofiles ppp prelink prelude privoxy procmail psad publicfile pulseaudio
        puppet pwauth pxe pyzor qemu qmail qpid quantum quota rabbitmq radius radvd rasdaemon
        razor rdisc realmd redis remotelogin resmgr rhsmcertd rkhunter rlogin rngd rootlesskit
        rpc rpcbind rpm rshd rssh rtkit rwho samba samhain sanlock sasl sblim screen secadm
        sendmail sensord setroubleshoot seunshare shibboleth shorewall shutdown sigrok slocate
        slpd slrnpull smartmon smokeping smstools snmp snort sosreport soundserver spamassassin
        squid stubby stunnel sudo svnserve switcheroo sxid sympa syncthing sysstat systemtap
        tboot tcpd tcsd telepathy telnet tftp tgtd thunderbird thunderbolt timidity tmpreaper
        tomcat tor tpm2 transproxy tripwire tuned tvtime tzdata ucspitcp ulogd uml updfstab
        uptime usbguard usbmodules usbmuxd userhelper usernetctl uucp uuidd uwimap varnishd
        vbetool vdagent vhostmd virt vlock vmware vnstatd vpn watchdog wdmd webadm webalizer
        wine wireguard wireshark wm xen xfs xguest xscreensaver xserver zabbix zarafa zebra zfs
        zosremote
    )
    local -a _sel_keep=() _sel_args=()
    local _sel_attempt _sel_out _sel_ref _sel_rel _sel_no _sel_sym _sel_owner _sel_dir _m _k _skip
    for _sel_attempt in $(seq 1 40); do
        _sel_args=()
        for _m in "${_sel_remove[@]}"; do
            _skip=0
            for _k in ${_sel_keep[@]+"${_sel_keep[@]}"}; do
                [[ "${_m}" == "${_k}" ]] && _skip=1
            done
            [[ ${_skip} -eq 0 ]] && _sel_args+=("${_m}")
        done
        if _sel_out=$(sudo chroot "${root_fs_dir}" \
                semodule -X 100 -r "${_sel_args[@]}" 2>&1); then
            break
        fi
        _sel_ref=$(echo "${_sel_out}" \
            | grep -oE '/var/lib/selinux/targeted/tmp/modules/[0-9]+/[^:]+:[0-9]+' \
            | head -1)
        if [[ -z "${_sel_ref}" ]]; then
            echo "${_sel_out}" >&2
            die "RPM mode: failed to minimize the SELinux policy"
        fi
        _sel_rel=${_sel_ref%:*}
        _sel_rel=${_sel_rel#/var/lib/selinux/targeted/tmp/modules/}
        _sel_no=${_sel_ref##*:}
        _sel_sym=$(_selinux_module_line "${root_fs_dir}" "${_sel_rel}" "${_sel_no}" \
            | tr -d '()' | awk '{print $NF}')
        _sel_owner=""
        for _sel_dir in $(sudo ls \
                "${root_fs_dir}/var/lib/selinux/targeted/active/modules/100"); do
            if _selinux_module_cil \
                    "${root_fs_dir}/var/lib/selinux/targeted/active/modules/100/${_sel_dir}/cil" \
                    | grep -qE "^\((type|boolean|typealias) ${_sel_sym}[ )]"; then
                _sel_owner="${_sel_dir}"
                break
            fi
        done
        if [[ -z "${_sel_owner}" ]]; then
            _sel_owner=${_sel_rel#*/}
            _sel_owner=${_sel_owner%/cil}
        fi
        for _k in ${_sel_keep[@]+"${_sel_keep[@]}"}; do
            if [[ "${_k}" == "${_sel_owner}" ]]; then
                echo "${_sel_out}" >&2
                die "RPM mode: failed to minimize the SELinux policy"
            fi
        done
        warn "RPM mode: keeping SELinux module ${_sel_owner} (provides ${_sel_sym})"
        _sel_keep+=("${_sel_owner}")
    done

    info "RPM mode: Adding SELinux policy compatibility fixes"
    # Add policy name compatibility symlink.  The Gentoo MCS policy is
    # equivalent to the RHEL/CentOS/AzureLinux targeted policy.
    sudo ln -sf targeted "${root_fs_dir}/etc/selinux/mcs"

    # Add temporary workaround for host processes running in kernel_t:
    sudo tee -a "${root_fs_dir}/etc/selinux/targeted/contexts/default_contexts" > /dev/null << EOF
system_r:kernel_t:s0		system_r:kernel_t:s0
EOF

    sudo tee "${root_fs_dir}/etc/selinux/targeted/seusers" > /dev/null << EOF
__default__:system_u:s0
EOF

    # Keep sshd's pre-authentication child in kernel_t, as on Azure Linux 3.0,
    # whose policy has neither this file nor its type, sshd_net_t.  The policy
    # lets only sshd's own domains switch to sshd_net_t, not kernel_t.
    local openssh_contexts="${root_fs_dir}/etc/selinux/targeted/contexts/openssh_contexts"
    if sudo test -f "${openssh_contexts}"; then
        sudo tee "${openssh_contexts}" > /dev/null << EOF
privsep_preauth=kernel_t
EOF
    fi

    info "RPM mode: Setting SELinux to enforcing"
    sudo sed -r -i -e '/^SELINUX=/s/permissive/enforcing/' "${root_fs_dir}/etc/selinux/config"
}

# Unmount any pseudo-filesystems under BUILD_DIR before rm -rf.
# Call this before removing build output directories to avoid
# "Device or resource busy" errors from stale /dev bind-mounts.
rpm_cleanup_build_dir() {
    local build_dir="$1"
    if [[ ! -d "${build_dir}" ]]; then
        return 0
    fi
    # Look for any rootfs dirs that might have pseudofs mounted
    local rootfs_dir
    for rootfs_dir in "${build_dir}"/*-rootfs "${build_dir}"/rootfs; do
        if [[ -d "${rootfs_dir}" ]]; then
            rpm_umount_pseudofs "${rootfs_dir}" 2>/dev/null || true
        fi
    done
}

# Export functions
export -f rpm_snapshot_args
export -f rpm_install_package_using_portage_name
export -f rpm_get_staging_dir
export -f rpm_install_init
export -f rpm_install_package
export -f rpm_query_packages
export -f rpm_get_metadata
export -f rpm_download_packages
export -f rpm_use_official_repos
export -f rpm_cleanup_build_dir
export -f rpm_umount_pseudofs
export -f rpm_record_ipe_signing_mode
export -f rpm_clear_ipe_signing_mode
export -f rpm_validate_ipe_policy_source
export -f rpm_prepare_ipe_policy_artifact
export -f rpm_verify_ipe_policy_artifact
export -f rpm_install_ipe_policy
export -f rpm_configure_selinux
