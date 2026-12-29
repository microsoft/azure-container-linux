#!/bin/bash

set -euo pipefail

SCRIPT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
work_dir="$(mktemp -d)"
trap 'rm -rf -- "${work_dir}"' EXIT
toolkit="${work_dir}/__build__/rpms_build_dir/azurelinux/toolkit"
mkdir -p "${work_dir}/acl/SPECS" "${toolkit}"
cp "${SCRIPT_ROOT}/acl/build.sh" "${work_dir}/acl/"

# Check what GNU make receives, without cloning the Toolkit or running as root.
cat > "${toolkit}/Makefile" <<'EOF'
build-packages:
	@test '$(origin DELTA_FETCH):$(DELTA_FETCH)' = 'command line:n' || \
	    { echo 'Expected DELTA_FETCH=n on the build-packages command line' >&2; exit 1; }
	test '$(QUICK_REBUILD_PACKAGES)' = y
	test -z '$(PACKAGE_REBUILD_LIST)'
	printf '%s\n' '$(SRPM_PACK_LIST)' > requested
compress-srpms compress-rpms: ;
EOF

cat > "${work_dir}/build-env" <<'EOF'
git() { echo "Unexpected git command: $*" >&2; exit 1; }
sudo() {
    case "$1" in
        make) "$@" ;;
        chown) ;;
        *) echo "Unexpected sudo command: $*" >&2; exit 1 ;;
    esac
}
EOF

env -i PATH="${PATH}" BASH_ENV="${work_dir}/build-env" DELTA_FETCH=y \
    bash "${work_dir}/acl/build.sh" containerd2
diff -u - "${toolkit}/requested" <<< containerd2
