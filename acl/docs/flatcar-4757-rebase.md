# Flatcar Stable releases: features, compatibility, and impact on Azure Container Linux

## What does each Stable release offer?

Azure Container Linux (ACL) uses Flatcar's tools to build its OS image. The
software inside that image comes from Azure Linux packages (RPMs).
This comparison covers three Stable versions, from [ACL's current base][baseline]
to the [latest Flatcar Stable release][releases] as of **30 November 2026**.

### How do the versions compare with Azure Linux 3?

The Flatcar rows show what shipped in each AMD64 release. The **ACL (Azure Linux 3)**
row shows what shipped in the 25 November 2026 ACL image; AMD64 and ARM64 had
the same versions. For example, Flatcar `4757.2.4` ships systemd `260.4`;
ACL runs `255-37`.

| Release or baseline | OS and boot components | Container components | What Flatcar added / comparison notes | Contains dm-verity-backed sysexts? |
| --- | --- | --- | --- | --- |
| [4459.2.4][4459-patch] - ACL's Flatcar base | systemd 256.9<br>Kernel 6.12.74<br>Ignition 2.22.0<br>dracut 106 | containerd 2.0.7<br>runc 1.3.3<br>Docker Engine 28.0.4<br>Docker CLI 28.0.4 | [4459.2.0][4459] introduced these changes unless noted: <ul><li><b>Containers:</b> Added optional OverlayBD and Incus extensions, and Podman support in the developer toolbox. Builders could choose settings per extension and build extensions for specific CPU architectures.</li><li><b>Drivers:</b> Signed NVIDIA and ZFS kernel modules for Secure Boot. This signed the drivers, not the extension images that carry them.</li><li><b>Boot and storage:</b> Compressed the kernel and early startup files with xz to save boot space. Enabled EROFS extended attributes and virtiofs, and fixed a race that could leave the root partition too small.</li><li><b>Azure and updates:</b> Fixed the Azure Linux agent overwriting SSH keys supplied by Ignition. Fixed OS updates unnecessarily removing and re-downloading required extensions.</li><li><b>Networking:</b> Added services to save and restore nftables firewall rules and stopped DHCP from configuring TUN/TAP interfaces by default.</li><li><b>Later patch:</b> [4459.2.1][4459-module-fix] fixed automatic loading of kernel modules from extensions at boot and added Nutanix images.</li></ul> | **No** |
| [4593.2.5][4593-patch] - intermediate Stable release | systemd 257.9<br>Kernel 6.12.102<br>Ignition 2.24.0<br>dracut 109 | containerd 2.1.5<br>runc 1.3.3<br>Docker Engine 28.0.4<br>Docker CLI 28.0.4 | [4593.2.0][4593] introduced these changes unless noted: <ul><li><b>Boot:</b> A small first stage opens <code>/usr</code>, then loads the rest of the startup environment. Flatcar reported roughly half the previous space for the kernel and startup files on <code>/boot</code>.</li><li><b>Disk space:</b> New images got 1 GiB for boot, 2 GiB for each OS slot, and 1 GiB for platform files. Existing nodes did not need repartitioning to keep receiving updates.</li><li><b>Extensions:</b> Operators could use a private download server. Removing debug symbols made containerd, Incus, and OverlayBD extensions smaller. When OverlayBD is enabled at boot, its services now start automatically.</li><li><b>Access and provisioning:</b> Adopted OpenSSH defaults that enable post-quantum key exchange. Restored LDAP authentication through SSSD and fixed loading Ignition settings from the platform partition.</li><li><b>Networking and diagnostics:</b> Enabled netkit networking and ARM64 function tracing. [4593.2.3][4593-storage] added NVMe storage over TCP.</li></ul> | **No** |
| [4757.2.4][4757-patch] - latest Stable as of 30 Nov 2026 | systemd 260.4<br>Kernel 6.12.118<br>Ignition 2.24.0<br>dracut 110 | containerd 2.3.5<br>runc 1.4.3<br>Docker Engine 28.4.0<br>Docker CLI 29.1.3 | [4757.2.0][4757] introduced these changes unless noted: <ul><li><b>Extension integrity:</b> Shipped signed, dm-verity-backed EROFS images for Flatcar's OS and platform extensions, including containerd, Docker, and Azure tools. This supports stricter verification; it does not mean every user-supplied extension must be signed.</li><li><b>Boot and settings:</b> Extensions available during early boot can start services then; extensions on a separately mounted disk still load later. Systemd now supplies default <code>/etc</code> settings while keeping local edits.</li><li><b>Platforms:</b> Converted the remaining legacy platform packages to extensions and changed how the platform partition is mounted. Added Oracle Cloud images and dropped Rackspace and Equinix Metal images.</li><li><b>Hardware and containers:</b> Added EROFS tools for containerd, Intel Arc video-offload support, and a loadable AMD GPU driver. [4757.2.1][4757-tracing] enabled AMD64 kernel tracing with FPROBE.</li><li><b>Later fixes:</b> [4757.2.2][4757-arm-boot] fixed a possible ARM64 AWS boot hang with NVMe disks. [4757.2.3][4757-3] removed 49 email-only certificate authorities from the TLS trust bundle.</li><li><b>Latest patch:</b> [4757.2.4][4757-patch] changed how SDK callers pass build settings: settings are now passed explicitly instead of loaded from shell environment files.</li></ul> | **Yes** |
| **ACL (Azure Linux 3)** | systemd 255-37<br>Kernel 6.6.162.1<br>Ignition 2.22.0<br>dracut 102 | containerd 2.3.7-3 (ACL build)<br>runc 1.4.4<br>Docker Engine 25.0.18-2 (optional)<br>Docker CLI 25.0.7 (optional) | ACL uses the standard Azure Linux kernel, embeds [its own containerd build][acl-containerd], and ships Docker as an optional extension. | **No** |

**How we checked:** We used [Flatcar's published Stable release notes][releases]
and inspected its AMD64 containerd and Azure extensions. Both used plain SquashFS in
[4459.2.4][old-packages] and [4593.2.5][mid-artifacts], and dm-verity with a signed
root hash in [4757.2.4][new-packages]. This check covered Flatcar, not ACL.

## Rebase options and observed conflicts

Flatcar `4757.2.4` uses its build tools to [sign its own extensions][signing], but ACL
builds its extensions separately from Azure Linux packages. After the rebase,
ACL's containerd extension, for example, is still read-only and unsigned.
Read-only means it cannot be edited while mounted; it does not prove who built it
or whether it was changed before mounting. To get that protection, ACL must
sign its own extensions and have ACL nodes verify the signature before loading
them and check their contents with dm-verity as they are read.

| Option | Scope | Observed result |
| --- | --- | --- |
| Rebase to `4593.2.5` and backport signing | Update the SDK and adapt the later signing changes to ACL. | Git reported conflicts at **8 paths** for the base change, before adding signing. The guest would still use systemd 255. |
| Rebase to `4757.2.4` | Update the SDK to a version that includes Flatcar's signing code. | Git reported conflicts at **40 paths**. The ACL RPM build still produces unsigned extensions. |

### Would Flatcar's systemd 260 break a node that runs systemd 255?

**Both options keep the node on Azure Linux 3's systemd `255-37`.** ACL's
[build entry point selects RPM mode][rpm-mode]. Its [package catalog][rpm-catalog]
selects the software installed in the image. Updating the Flatcar scripts and
SDK does not replace those packages. The compatibility question is **where a
script runs**: a build command can use the SDK's systemd, but a script that
runs during boot can use only the features in the node's RPMs.
Neither stock builder installs ACL's RPMs unchanged: the [ACL image
builder][rpm-install] calls the RPM installer instead of Flatcar's Portage
installer. That integration is needed with either target.

| What the scripts do | Rebase to `4593.2.5` | Rebase to `4757.2.4` |
| --- | --- | --- |
| Assemble the image in the SDK | The [stock SDK][sdk-4593] uses systemd 257.9. Its version need not match the node's: even the [4459 SDK][sdk-4459] contains 257.7. | The [stock SDK][sdk-4757] uses 260.1. **260.4 is the version on a stock Flatcar node**, not the version the rebase would install on ACL. |
| Set up writable `/etc` when the node boots | The [4593 boot script][boot-4593] mounts a writable overlay. The [Azure Linux bootengine RPM][azl-bootengine] uses that same mechanism. ACL [adjusts the installed script][acl-boot-adjust] to read its own directory of default files. This step does not depend on newer systemd features. | The [4757 boot script][boot-4757] instead uses a *mutable configuration extension*: it merges `/etc` with `systemd-confext` and exits if the default extension is missing. [Mutable mode arrived in systemd 256][mutable]. Copying that boot behavior unchanged is **not compatible with 255**. |
| Build and load system extensions | Stock 4593 builds plain SquashFS. Adding signing requires adapting the later signing changes to ACL, as described below. | Stock 4757 builds signed disk images and [tries to load extensions during early boot][early-4757]. The builder can create a signed image without requiring systemd 260 on the node. Moving extension loading into early boot is a separate change. |

**Does this favor 4593?** If the goal is to take Flatcar's **guest boot scripts
unchanged**, 4593 avoids the specific writable-`/etc` mismatch. That is not
proof that all 4593 scripts work unchanged; both stock releases also expect
a two-stage boot image, unlike ACL. If the goal is to take the **build scripts
while keeping ACL's RPM boot path**, this mismatch does not by itself rule out
4757. Boot scripts are shipped *inside* the [bootengine RPM][azl-bootengine];
replacing them is different from updating the SDK. The [4757 ACL code][etc-builder]
still prepares ACL's `/etc` defaults in RPM mode and only builds Flatcar's
configuration extension in Portage mode. ACL's [early boot settings][dracut-config]
also do not enable the upstream early extension merge. These are deliberate
differences from an unchanged Flatcar build, not evidence that ACL has booted.

**Signing has the same guest requirements on both bases.** [Systemd 255
understands the signed image format][v255-ddi] and [can verify signatures][v255-verify],
but its [default policy also accepts unsigned images][v255-policy]. The Azure
Linux RPMs ship the verification tools, and both baseline kernel RPMs include
EROFS and dm-verity. Neither rebase has demonstrated a signed ACL extension
mount, rejection of an untrusted signer, or a failed read on damaged data.
ACL's current zstd-compressed SquashFS is not proof of support for
zstd-compressed EROFS. If kernel IPE trust is required, userspace signature
verification alone does not establish it.

### What did the 4593 signing backport test show?

Flatcar 4593's history already
contains the [original signing change][signing] **and its [revert][signing-revert]**:
production builds lost the temporary signing key between building the OS image
and building its platform extension. The [replacement that shipped][signing-final]
moved the platform extension into the image build so the same key was available.
ACL also builds standalone extensions separately; their signing and trust
must work across build steps and OS updates.

In a Git-only test, the replacement changes applied cleanly to **stock**
4593.2.5. That was not the result for **ACL**: four build files merged
cleanly for the move from 4459 to 4593, but **all four needed manual changes**
when we then applied the signing changes. They build the extension, embed it
in the OS image, or add it to the VM image. This test did not compile or boot
a 4593-based ACL image. Its SDK ships `erofs-utils` and `cryptsetup`; the
test did not establish whether `systemd-repart` in that SDK was built with
cryptsetup support. The 4757 SDK profile explicitly requests it.

## How much work is left?

The [conflict map for 4593.2.5 and 4757.2.4](flatcar-stable-rebase-conflicts.md)
shows which files conflict, what changed on each side, and which decisions are left to the reviewer.

**The rebase is not complete.** Two separate changes into the same `aclmain`
snapshot ([`dcfd9deef4`](https://github.com/microsoft/azure-container-linux/commit/dcfd9deef47b2200b165dfdbf001300ceed656ab), 1 December 2026) are ready for review, one for each Stable target.
Neither has been merged into `aclmain` or qualified by a successful
`acldevel` run. The [per-commit ledger and qualification procedure](flatcar-stable-replay-ledger.md)
map all **102** source commits to both results, explain every manual resolution,
and list integration fixes separately.

| Target | Source commits applied automatically | Source commits requiring manual resolution | Integration candidate |
| --- | ---: | ---: | --- |
| `4593.2.5` | 97 | 5 | [Review `75b898637b` against `aclmain`](https://github.com/microsoft/azure-container-linux/compare/dcfd9deef47b2200b165dfdbf001300ceed656ab...75b898637b6f5e9eaeb2943a308a850ecfb7d465) |
| `4757.2.4` | 90 | 12 | [Review `a1c30f3719` against `aclmain`](https://github.com/microsoft/azure-container-linux/compare/dcfd9deef47b2200b165dfdbf001300ceed656ab...a1c30f37198fd40064ae7d2bc78b93a81f04aac8) |

The 8 and 40 counts refer to **paths** for all ACL changes combined;
5 and 12 count **source commits** that needed a manual resolution during replay.
Of the four changes since the November review snapshot, only FastTrack snapshot
coverage needed a new manual resolution, on 4757. The [earlier 4757 experiment][integration] covered 94 of the 102 source commits.
Its results are not qualification of either candidate above.

Local checks covered FastTrack snapshot handling, SDK settings, Azure test
arguments, eight disk-layout combinations and 49 release-verification unit tests
per candidate. Earlier 4757 runs stopped at an obsolete SDK file
link, then at a curl download after the [link fix][bootstrap-fix]. Neither
produced a boot result. CI is on hold. After review and explicit approval, the
next gate is a separate `acldevel` build and test run on each exact integration commit.

Two results remain unverified:

1. **Rebased ACL image:** The reported runs did not reach Azure boot on AMD64 or ARM64, container and GPU operation, or upgrade and rollback with local settings intact.
2. **Signed ACL extensions:** The reported runs did not demonstrate a live dm-verity mount for a built-in or downloaded ACL extension, rejection of an untrusted signer or damaged data, or kernel IPE verification.

## Details: what changes for ACL?

The [Flatcar comparison][diff] covers **4,154 paths**, counting a rename as
a deletion and an addition. **3,869 (93%)** are package recipes. Those recipes
matter to the build tools; they are not 3,869 updates to software on ACL nodes.
The tables below compare the ACL source [before][before] and [after][after]
the rebase. They describe what the code does, not what has passed in production.

### Building and booting the image

| Area | What Flatcar changed | What it means for ACL |
| --- | --- | --- |
| Build tools | The SDK moved from `4459.0.0` to `4757.0.0`, updating tools such as QEMU, UEFI firmware tools, Go, and CMake. | ACL [uses the new SDK][manifest] to assemble disk and boot images, even when the RPMs inside them stay the same. |
| AMD64 and ARM64 builds | New helpers run commands for the target processor, using QEMU to emulate it when needed. | ACL [uses these helpers][helpers] to set up shared libraries and language files. An AMD64 build does not test the ARM64 path. |
| Build and test settings | In `4757.2.4`, callers pass selected settings to the SDK container rather than loading `.env` and `.sdkenv` as shell scripts. | ACL's [build wrapper][sdk-wrapper] and [test settings list][test-env] changed. This affects CI, not a running node. |
| Disk space | `4593.2.0` increased the boot partition from 128 MiB to 1 GiB, each OS slot from 1 to 2 GiB, and the platform partition from 128 MiB to 1 GiB. | ACL picks this up in the [generic layout][generic-layout], **not its usual Azure image**. The [Azure boot layout][uki-layout] still has 192 MiB for boot, 1 GiB per OS slot, and 128 MiB for platform files. |
| Boot image size | `4593.2.0` split startup into two stages. Flatcar reported that the kernel and startup files on the boot partition took about half as much space. | ACL's [builder][initrd-report] keeps its single-stage unified kernel image (UKI). Flatcar's measurement does not describe ACL. |
| Extension signing | `4757.2.0` replaced plain SquashFS extension files with disk images containing the software, a tree of hashes used to check it, and a signature for the top hash. | The [builder has both options][sysext-builder]. Flatcar uses the signed format; ACL's RPM build still uses SquashFS for containerd, Azure tools, and GPU extensions. |
| When extensions load | `4757.2.0` made extensions available earlier so their services can start during boot. | ACL's [early boot settings][dracut-config] do not enable extension loading there. Loading an extension earlier and verifying its contents are separate choices. |
| Settings across updates | `4757.2.0` uses systemd configuration extensions to supply `/etc` defaults while keeping local edits. | ACL [keeps its existing approach][etc-builder]: defaults come from `/usr/share/distro/etc`, and local edits stay on writable storage. The reported runs did not test persistence across an upgrade and rollback. |
| Azure setup | `4757.2.0` moved platform settings, built signed platform extensions ahead of time, and changed how the platform partition is mounted. | ACL uses the new location but keeps its [Azure-specific build and boot steps][oem-builder]. Booting in QEMU alone does not test Azure setup. |
| Private downloads | `4593.2.0` let operators choose private servers for Flatcar extension downloads. | ACL delivers standalone extensions differently. We have not shown that ACL honors Flatcar's server settings. |
| Boot trust and rollback | Flatcar updated Secure Boot signing and test firmware. Signing extensions adds a separate check. | ACL keeps its signed boot image and its existing way to verify `/usr` and switch between two OS slots. Trusting `/usr` does **not** authenticate a separately downloaded extension. |

### Software on the node

These versions come from Flatcar's published AMD64 images and extensions for
[4459.2.4][old-packages] and [4757.2.4][new-packages]. They are **not** a list
of RPM upgrades for ACL.

| Area | What changed in Flatcar | What it means for ACL |
| --- | --- | --- |
| Kernel, networking, and storage | Linux `6.12.74` to `6.12.118`. Updates included netkit networking, ARM64 function tracing, NVMe/TCP storage, and AMD64 tracing with `FPROBE`. | ACL uses an Azure Linux kernel. Its configuration and installed modules determine which features are available. |
| Startup and provisioning | systemd `256.9` to `260.4`, dracut `106` to `110`, and Ignition `2.22.0` to `2.24.0`. Flatcar fixed how Ignition loads platform settings and allocates new partitions. | The build scripts changed, but ACL still gets these programs from RPMs. The Flatcar fixes do not establish ACL's first-boot behavior. |
| Containers | containerd `2.0.7` to `2.3.5`, runc `1.3.3` to `1.4.3`, and Docker Engine `28.0.4` to `28.4.0`. | ACL keeps its own containerd package and [extension settings][extensions]. It already included EROFS tools for container layers; those tools do not sign the extension. |
| SSH and TLS | OpenSSH `10.2p1` to `10.4p1` and OpenSSL `3.4.4` to `3.5.9`. Flatcar adopted SSH defaults that support post-quantum key exchange. [`4757.2.3`][4757-3] removed 49 email-only certificate authorities from its TLS trust bundle. | ACL's RPMs, SSH settings, and certificates determine its behavior. Flatcar's release notes do not establish which security fixes ACL has. |
| GPUs | Flatcar added Intel Arc hardware-offload support, built the AMD GPU driver as a module, and enabled `/dev/kfd` on AMD64. | ACL uses its Azure Linux kernel and NVIDIA driver packages. The rebase did not add Flatcar's drivers to ACL. |
| Other platforms | Flatcar added Oracle Cloud images, updated VirtualBox and Vagrant, and dropped Rackspace and Equinix Metal. ARM64 QEMU gained console diagnostics. | The shared tools for creating VM images changed. ACL's supported platforms did not change. |

[baseline]: https://github.com/microsoft/azure-container-linux/blob/424dd38a021e5db60c8310556866380aa9a27329/sdk_container/.repo/manifests/version.txt
[releases]: https://www.flatcar.org/releases/
[4459-patch]: https://github.com/flatcar/scripts/releases/tag/stable-4459.2.4
[4459]: https://github.com/flatcar/scripts/releases/tag/stable-4459.2.0
[4459-module-fix]: https://github.com/flatcar/scripts/releases/tag/stable-4459.2.1
[4593-patch]: https://github.com/flatcar/scripts/releases/tag/stable-4593.2.5
[4593]: https://github.com/flatcar/scripts/releases/tag/stable-4593.2.0
[4593-storage]: https://github.com/flatcar/scripts/releases/tag/stable-4593.2.3
[4757-patch]: https://github.com/flatcar/scripts/releases/tag/stable-4757.2.4
[4757]: https://github.com/flatcar/scripts/releases/tag/stable-4757.2.0
[4757-tracing]: https://github.com/flatcar/scripts/releases/tag/stable-4757.2.1
[4757-arm-boot]: https://github.com/flatcar/scripts/releases/tag/stable-4757.2.2
[mid-artifacts]: https://stable.release.flatcar-linux.net/amd64-usr/4593.2.5/
[signing]: https://github.com/flatcar/scripts/pull/3162
[signing-revert]: https://github.com/flatcar/scripts/pull/3567
[signing-final]: https://github.com/flatcar/scripts/pull/3619
[acl-containerd]: https://github.com/microsoft/azure-container-linux/blob/424dd38a021e5db60c8310556866380aa9a27329/acl/SPECS/containerd2/containerd2.spec
[sdk-4459]: https://mirror.release.flatcar-linux.net/sdk/amd64/4459.0.0/flatcar-sdk-amd64-4459.0.0.tar.bz2.CONTENTS.gz
[sdk-4593]: https://mirror.release.flatcar-linux.net/sdk/amd64/4593.0.0/flatcar-sdk-amd64-4593.0.0.tar.bz2.CONTENTS.gz
[sdk-4757]: https://mirror.release.flatcar-linux.net/sdk/amd64/4757.0.0/flatcar-sdk-amd64-4757.0.0.tar.bz2.CONTENTS.gz
[v255-ddi]: https://github.com/systemd/systemd/tree/v255/src/partition/definitions/sysext.repart.d
[v255-verify]: https://github.com/systemd/systemd/blob/v255/src/shared/dissect-image.c#L2533-L2673
[v255-policy]: https://github.com/systemd/systemd/blob/v255/src/shared/image-policy.c#L697-L718
[mutable]: https://github.com/systemd/systemd/blob/v260/NEWS#L4534-L4539
[rpm-mode]: ../../acl/build_rpm_image.sh#L178-L187
[rpm-install]: ../../build_library/prod_image_util.sh#L100-L119
[rpm-catalog]: ../../build_library/rpm/package_catalog.yaml#L17-L33
[azl-bootengine]: https://github.com/microsoft/azurelinux/blob/d8a2284b8716e63f3604b8be2d460da8d1369504/SPECS/bootengine/bootengine.spec#L1-L41
[acl-boot-adjust]: ../../build_library/rpm/dracut_install.sh#L208-L239
[boot-4593]: https://github.com/flatcar/bootengine/blob/ad278c3d870540715e5f4768163c87307a221856/dracut/99setup-root/initrd-setup-root#L151-L165
[boot-4757]: https://github.com/flatcar/bootengine/blob/b92a1ca9f698bb155ffb7e9cccf83e27e0727817/dracut/99setup-root/initrd-setup-root#L151-L174
[early-4757]: https://github.com/flatcar/bootengine/blob/b92a1ca9f698bb155ffb7e9cccf83e27e0727817/dracut/99setup-root/initrd-setup-root-after-ignition#L169-L181
[4757-3]: https://github.com/flatcar/scripts/releases/tag/stable-4757.2.3
[integration]: https://github.com/microsoft/azure-container-linux/commit/3ca12b16d8f93f63b58a2f3c2d0fd9169ec003cb
[bootstrap-fix]: https://github.com/microsoft/azure-container-linux/commit/7ff0a8f414769452c427a75f4b5422a2449ef474
[diff]: https://github.com/flatcar/scripts/compare/stable-4459.2.4..stable-4757.2.4
[before]: https://github.com/microsoft/azure-container-linux/commit/424dd38a021e5db60c8310556866380aa9a27329
[after]: https://github.com/microsoft/azure-container-linux/commit/1dbd1b6aa3a981acd9eb7520527dabb06299ab9d
[manifest]: ../../sdk_container/.repo/manifests/version.txt
[helpers]: ../../build_library/build_image_util.sh#L109-L125
[sdk-wrapper]: ../../run_sdk_container
[test-env]: ../../sdk_lib/env_mantle.txt
[generic-layout]: ../../build_library/disk_layout.json
[uki-layout]: ../../build_library/disk_layout_uki.json
[initrd-report]: ../../build_library/build_image_util.sh#L1058-L1072
[sysext-builder]: ../../build_sysext#L441-L478
[dracut-config]: ../../build_library/rpm/additional_files/99-acl.conf#L46-L47
[etc-builder]: ../../build_library/build_image_util.sh#L799-L840
[oem-builder]: ../../build_library/vm_image_util.sh#L693-L731
[extensions]: sysexts.md
[old-packages]: https://stable.release.flatcar-linux.net/amd64-usr/4459.2.4/
[new-packages]: https://stable.release.flatcar-linux.net/amd64-usr/4757.2.4/
