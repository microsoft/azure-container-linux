# Package reports and removal policy

[`report_image_packages.py`](../../build_library/rpm/report_image_packages.py) reports installed RPM packages, policy decisions, reasons, and their remaining dependents. It can be run against a mounted image or an ACL/ACL-T build artifact. The standalone script only reports; it never removes packages from the source image.

RPM image builds also use the reporter. A separate build hook reads its removal list and, by default, erases those packages before building embedded system extensions and generating SBOMs.

## Why this exists

1. **Remove unnecessary packages with dependency checks.** Removing unused packages reduces the software shipped on every node, along with its maintenance and vulnerability-tracking burden. Package sizes and top-level dependents help identify what can be removed and which applications keep libraries installed. The build fails if a package is selected for removal but is required by another package being kept. Runtime testing is still necessary for uses that RPM dependencies do not describe.

2. **Make package decisions reviewable.** The checked-in TOML policy records each explicit `keep`, `remove-top-level`, or `remove-dependency` decision. Reasons are required for `keep` and optional for removal decisions. Reviewers can see why a package ships, challenge that decision, and preserve the available rationale for future changes. The reports connect those decisions to the installed package versions.

3. **Surface new removal candidates during builds.** A package with no remaining dependents and no policy entry produces a warning. This gives maintainers a prompt to review unexplained packages as the image changes.

## Policy and outputs

All builds use [`acl/package-decisions-base.toml`](../package-decisions-base.toml) and the policy for their boot mode:

- UKI adds [`acl/package-decisions-uki.toml`](../package-decisions-uki.toml)
- GRUB adds [`acl/package-decisions-grub.toml`](../package-decisions-grub.toml)

The selected files must not contain overlapping package names.

The base policy keeps `azurelinux-repos`, `azurelinux-repos-cloud-native`, and `azurelinux-repos-shared` through this report. Both UKI and GRUB builds remove them during later image-finalization cleanup. Standalone analysis excludes these packages from the loaded policy since they are not included in the final artifacts. Standalone analysis also permits packages selected for removal to be absent for the same reason.

| Decision | Behavior |
| --- | --- |
| `decision = "keep"` | Keep the installed package with or without dependents. |
| `decision = "remove-top-level"` | Remove the top-level package. |
| `decision = "remove-dependency"` | Remove the package because it was a dependency of a top-level package that is selected for removal. |
| No entry | Keep the package; warn if no dependents remain after excluding packages selected for removal. |

A package with no remaining dependents is a candidate for review, but it may still be needed directly at runtime. If it has no TOML entry, the reporter warns so you can record an explicit decision, with a reason when required or available. Warnings use the remaining graph after excluding packages selected for removal. The warning never selects the package for removal.

The reporter writes these files under `--output-dir`:

| File | Contents |
| --- | --- |
| `package-decisions.csv` | Installed package identities, sizes, decision, reasons, and remaining dependents. |
| `package-decisions.md` | The same report as a Markdown table. |
| `packages-selected-for-removal.txt` | Sorted unique installed package names explicitly marked for removal, one per line. |
| `package-decisions-provenance.json` | Collection inputs, database identity, and explicit decision keyed by package name. |

It also prints package-size totals and estimated savings, excluding entries selected for removal from the remaining package size. These are RPM package sizes, not measured disk-image savings.

## Analyze a mounted image

Run the examples from the repository root. The script requires Python 3.11 or newer on x86_64/aarch64 Linux, plus native `rpm` and `dnf5` on `PATH`. The image must still contain its SQLite RPM database and an `os-release` file, with its separate `/usr` mounted if applicable.

Replace `/path/to/mounted-image` with the mounted image root:

```bash
python3 -B build_library/rpm/report_image_packages.py \
  --root-dir /path/to/mounted-image \
  --package-decisions-file acl/package-decisions-base.toml \
  --work-dir _tmp/package-report-work \
  --output-dir _tmp/package-reports
```

DNF5 is the default solver and supports cross-architecture image analysis. `--package-manager tdnf` selects the alternative native solver, which requires matching host and image package architectures.

For UKI images, also pass `--package-decisions-file acl/package-decisions-uki.toml`. For GRUB images, also pass `--package-decisions-file acl/package-decisions-grub.toml`. The same selection applies to build-artifact analysis below.

## Analyze a build artifact

Supply a positive numeric `--build-id`. Exactly one of `--build-id` and `--root-dir` is required. Artifact collection requires Python 3.11 or newer on x86_64/aarch64 Linux matching the artifact architecture, Docker, and permission to run the privileged tools through noninteractive sudo when not root.

Downloading also requires Azure CLI authentication and access to the selected Azure DevOps build. Sign in with `az login` before running:

```bash
python3 -B build_library/rpm/report_image_packages.py \
  --build-id 1237844 \
  --package-decisions-file acl/package-decisions-base.toml \
  --work-dir _tmp/build-package-report-work \
  --output-dir _tmp/build-package-reports
```

| Optional flag | Purpose |
| --- | --- |
| `--acl-template` | Download the build's ACL-T VHDX and extract its RPM database using read-only mounts. Requires `qemu-nbd`, partition tools, and an available NBD device. |
| `--build-rpmdb PATH` | Use an existing SQLite RPM database and skip the artifact download. Azure CLI authentication is then unnecessary. |
| `--image-platform azure\|qemu` | Select which downloaded ACL RPM database to analyze. Defaults to `azure`. Cannot be combined with `--root-dir`, `--build-rpmdb`, or `--acl-template`. |
| `--tools-image IMAGE` | Override the tools image, defaulting to `mcr.microsoft.com/azurelinux/base/core:3.0`. |

For standard ACL artifact analysis, the script downloads the Azure RPM database to `acl-azure-rpmdb.sqlite` and the QEMU alternative to `acl-qemu-rpmdb.sqlite` under `--work-dir`. Only the selected database is analyzed. Add `--image-platform qemu` to the build-ID example above to analyze QEMU. Provenance identifies the selected platform and records the other database as download-only. `--build-rpmdb` skips both downloads, and `--acl-template` uses the ACL-T Azure image path.

The script exports the tools image into a work-directory chroot and uses its RPM and tdnf tools.

## Build and pipeline modes

The build hook passes `--build-hook` to retain repository-package policy entries
and require their presence before finalization.

Non-production pipelines that build RPM base images expose `packageOperation` at queue time and forward the selection as `PACKAGE_OPERATION` through base-image assembly and the SDK login shell. Production pipelines always use `report-and-remove`.

The following modes apply to non-production pipelines and local builds:

| `packageOperation` / `PACKAGE_OPERATION` | Behavior |
| --- | --- |
| `report-and-remove` | Default. Run dependency checks, generate reports, then erase selected packages. |
| `report-only` | Run dependency checks and generate reports, but skip selected-package removal. |
| `disabled` | Skip dependency checks, reporting, and selected-package removal. |

The default is `report-and-remove`. An unset or empty environment value also selects that default.

Pipelines that only test, customize, or publish existing images do not expose this option. The setting only applies when the run builds an RPM base image; it has no effect when the run reuses an existing image.

For a local report-only build:

```bash
PACKAGE_OPERATION=report-only ./acl/build_rpm_image.sh --rebuild
```

This command builds an image. Use the standalone reporter above to analyze an existing image without rebuilding it. `PACKAGE_OPERATION` does not change the reporter scripts's behavior when run by itself.

The integration is implemented by [`report_and_remove_image_packages_rpm`](../../build_library/rpm/build_image_util.sh) and called from [`create_prod_image`](../../build_library/prod_image_util.sh). See the [build guide](BUILD_RPM_IMAGE_README.md#phase-3-build-the-image) for the complete image-build workflow.

## Azure system-extension policies

RPM builds also apply separate policies to the two extensions shipped in the
standard Azure image:

- [`package-decisions-sysext-containerd.toml`](../package-decisions-sysext-containerd.toml)
  records the container runtime's retained packages.
- [`package-decisions-sysext-oem-azure.toml`](../package-decisions-sysext-oem-azure.toml)
  removes `bc`, `bison`, `flex`, `make`, and their removable `m4`, `gettext`, and
  `libgomp` dependencies. Python, including `python3-setuptools`, and the Azure
  guest-service/storage interfaces remain.

These are not image-wide denylists. For example, OEM Python requires `gdbm`, even
though the base policy removes it from the common OS. Other extensions retain
their existing behavior and do not use these policies.

`build_sysext` records the base RPM inventory before installing extension
packages. After installation, while the combined overlay is mounted, the reporter
checks the complete base-plus-extension dependency graph. Only extension-added
packages are eligible for removal or included in report rows and size totals.
Policy entries inherited from the base are explicitly protected and ignored for
extension removal, including when a `report-only` base still contains those
packages. Missing or replaced base RPM identities fail the build, as do
host-masking overlay deletion markers under `/usr`.

The same `PACKAGE_OPERATION` setting applies to the base and these extensions:
`report-and-remove` checks and removes, `report-only` checks without removing,
and `disabled` skips policy reporting/removal. Existing extension filesystem
manglers still run in every mode.

Each extension emits the four standard report files in
`<name>_package-reports/` beside its `.raw` build artifact. The provenance records
the protected base names and the base-inventory digest; the raw working inventory
retains the combined dependency graph. Reports describe packages before removal.
Final package lists, embedded manifests and SBOMs are produced after removal and
the existing filesystem manglers. Whether these additional report directories
are uploaded depends on the consuming pipeline's artifact collection.

For manual mounted-root analysis, add
`--sysext-base-packages-file /path/to/pre-install-packages.txt` to the reporter
command and use only the relevant extension policy. The file must contain the
sorted pre-install `rpm_query_packages` output (one NEVRA per line); use the
matching base and extension versions. A finished `.raw` alone is insufficient:
it lacks the combined RPM database and base filesystem required by this mode.

Dependency validation does not establish runtime compatibility. Changes to
these policies require Azure provisioning, guest-agent/VM-extension, time-sync,
reboot, and container-runtime validation on AMD64 and ARM64 before release.
