#!/bin/bash
# Copyright (c) Microsoft Corporation.
# Licensed under the MIT License.

set -euo pipefail
SCRIPT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
BUILD_LIBRARY_DIR="${SCRIPT_ROOT}/build_library"
source "${BUILD_LIBRARY_DIR}/rpm/build_sysext"

error() { echo "$*" >&2; }
info() { :; }
die() { error "$*"; exit 1; }
work_dir="$(mktemp -d)"
trap 'rm -rf -- "${work_dir}"' EXIT
BUILD_DIR="${work_dir}/build"
root="${work_dir}/root"
baseline="${work_dir}/base"
mkdir -p "${BUILD_DIR}" "${root}/usr"
printf 'base-lib-1:1-1.x86_64\n' > "${baseline}"
installed=$'base-lib-1:1-1.x86_64\ntool-1-1.x86_64'
rpm_query_packages() { printf '%s\n' "${installed}"; }
python3() {
    printf '%s\n' "$@" > "${work_dir}/report-args"
    local output=""
    while [[ $# -gt 0 ]]; do
        if [[ "$1" == --output-dir ]]; then output="$2"; shift; fi
        shift
    done
    mkdir -p "${output}"
    printf 'tool\n' > "${output}/packages-selected-for-removal.txt"
    touch "${output}/package-decisions.csv" "${output}/package-decisions.md" \
        "${output}/package-decisions-provenance.json"
}
rpm() {
    printf '%s\n' "$@" > "${work_dir}/erase-args"
    [[ "${erase_failure:-false}" != true ]] || return 1
    if [[ "${remove_base:-false}" == true ]]; then installed=""; fi
}

PACKAGE_OPERATION=report-and-remove
report_and_remove_sysext_packages_rpm "${root}" oem-azure "${baseline}"
grep -Fxq -- '--sysext-base-packages-file' "${work_dir}/report-args"
grep -Fxq -- "${SCRIPT_ROOT}/acl/package-decisions-sysext-oem-azure.toml" "${work_dir}/report-args"
grep -Fxq -- 'tool' "${work_dir}/erase-args"
[[ "$(stat -c '%a' "${BUILD_DIR}/oem-azure_package-reports/package-decisions.csv")" == 644 ]]
rm "${work_dir}/erase-args"

PACKAGE_OPERATION=report-only
report_and_remove_sysext_packages_rpm "${root}" oem-azure "${baseline}"
[[ ! -e "${work_dir}/erase-args" ]] || die "Report-only must not erase packages"
PACKAGE_OPERATION=disabled
report_and_remove_sysext_packages_rpm "${root}" oem-azure "${baseline}"
[[ ! -e "${BUILD_DIR}/oem-azure_package-reports" ]] || die "Disabled mode must remove stale reports"

PACKAGE_OPERATION=invalid
if report_and_remove_sysext_packages_rpm "${root}" oem-azure "${baseline}"; then
    die "Invalid operation must fail"
fi
PACKAGE_OPERATION=report-and-remove
report_and_remove_sysext_packages_rpm "${root}" kola-testing "${baseline}"
[[ ! -e "${work_dir}/erase-args" ]] || die "Unconfigured extensions must not be pruned"
installed='base-lib-2-1.x86_64'
if report_and_remove_sysext_packages_rpm "${root}" oem-azure "${baseline}"; then
    die "Replacing a base package must fail before removal"
fi
[[ ! -e "${work_dir}/erase-args" ]]
installed='base-lib-1:1-1.x86_64'
erase_failure=true
if report_and_remove_sysext_packages_rpm "${root}" oem-azure "${baseline}"; then
    die "Erase errors must propagate"
fi
erase_failure=false
remove_base=true
if report_and_remove_sysext_packages_rpm "${root}" oem-azure "${baseline}"; then
    die "Removing a protected package must fail"
fi
remove_base=false
installed=$'base-lib-1:1-1.x86_64\ntool-1-1.x86_64'

if [[ "${EUID}" -eq 0 ]]; then
    SUDO_UID=65534 SUDO_GID=65534 report_and_remove_sysext_packages_rpm "${root}" oem-azure "${baseline}"
    [[ "$(stat -c '%u:%g' "${BUILD_DIR}/oem-azure_package-reports")" == 65534:65534 ]] ||
        die "Exported reports must belong to the unprivileged builder"
fi

validate_sysext_whiteouts_rpm "${root}" oem-azure
find() { printf '%s/usr/base-file\n' "${root}"; }
if validate_sysext_whiteouts_rpm "${root}" oem-azure; then
    die "Host-masking whiteouts must fail"
fi
unset -f find

install_and_report="$(sed -n '/^for package; do$/,/^# Pins mksquashfs timestamps/p' \
    "${SCRIPT_ROOT}/build_sysext" | sed '$d')"
PACKAGE_SOURCE_MODE=RPM
FLAGS_install_root_basename=install-root
SYSEXTNAME=oem-azure
rpm_install_package_using_portage_name() { touch "${work_dir}/installed"; }
report_and_remove_sysext_packages_rpm() {
    [[ -e "${work_dir}/installed" ]] || die "Policy must run after installation"
    touch "${work_dir}/reported"
}
set -- guest-service
eval "${install_and_report}"
[[ -e "${work_dir}/reported" ]] || die "build_sysext must invoke the policy hook"

mkdir -p "${BUILD_DIR}/.sysext-package-report-work/inventories"
touch "${BUILD_DIR}/.sysext-package-report-work/inventories/private.json"
umount() { :; }
eval "$(sed -n '/^cleanup() {$/,/^}$/p' "${SCRIPT_ROOT}/build_sysext")"
cleanup
[[ ! -e "${BUILD_DIR}/.sysext-package-report-work" ]] ||
    die "Privileged cleanup must remove private reporter work"
