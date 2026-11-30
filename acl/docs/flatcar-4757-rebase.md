# Which Flatcar Stable release should Azure Container Linux use?

## What does each Stable release offer?

Azure Container Linux (ACL) uses Flatcar's tools to build its OS image. The
software inside that image comes from Azure Linux packages (RPMs).
As of **30 November 2026**, these are the three Stable versions that matter
for this decision, from [ACL's current base][baseline] to the [latest Flatcar Stable release][releases].

| Stable version | What Flatcar added | Contains dm-verity-backed sysexts? |
| --- | --- | --- |
| [4459.2.4][4459-patch] - ACL uses this today | [4459.2.0][4459] introduced these changes unless noted: <ul><li><b>Containers:</b> Added optional OverlayBD and Incus extensions, and Podman support in the developer toolbox. Builders could choose settings per extension and build extensions for specific CPU architectures.</li><li><b>Drivers:</b> Signed NVIDIA and ZFS kernel modules for Secure Boot. This signed the drivers, not the extension images that carry them.</li><li><b>Boot and storage:</b> Compressed the kernel and early startup files with xz to save boot space. Enabled EROFS extended attributes and virtiofs, and fixed a race that could leave the root partition too small.</li><li><b>Azure and updates:</b> Fixed the Azure Linux agent overwriting SSH keys supplied by Ignition. Fixed OS updates unnecessarily removing and re-downloading required extensions.</li><li><b>Networking:</b> Added services to save and restore nftables firewall rules and stopped DHCP from configuring TUN/TAP interfaces by default.</li><li><b>Later patch:</b> [4459.2.1][4459-module-fix] fixed automatic loading of kernel modules from extensions at boot and added Nutanix images.</li></ul> | **No** |
| [4593.2.5][4593-patch] - intermediate option | [4593.2.0][4593] introduced these changes unless noted: <ul><li><b>Boot:</b> A small first stage opens <code>/usr</code>, then loads the rest of the startup environment. Flatcar reported roughly half the previous space for the kernel and startup files on <code>/boot</code>.</li><li><b>Disk space:</b> New images got 1 GiB for boot, 2 GiB for each OS slot, and 1 GiB for platform files. Existing nodes did not need repartitioning to keep receiving updates.</li><li><b>Extensions:</b> Operators could use a private download server. Removing debug symbols made containerd, Incus, and OverlayBD extensions smaller. When OverlayBD is enabled at boot, its services now start automatically.</li><li><b>Access and provisioning:</b> Adopted OpenSSH defaults that enable post-quantum key exchange. Restored LDAP authentication through SSSD and fixed loading Ignition settings from the platform partition.</li><li><b>Networking and diagnostics:</b> Enabled netkit networking and ARM64 function tracing. [4593.2.3][4593-storage] added NVMe storage over TCP.</li></ul> | **No** |
| **[4757.2.4][4757-patch] - recommended** | [4757.2.0][4757] introduced these changes unless noted: <ul><li><b>Extension integrity:</b> Shipped signed, dm-verity-backed EROFS images for Flatcar's OS and platform extensions, including containerd, Docker, and Azure tools. This supports stricter verification; it does not mean every user-supplied extension must be signed.</li><li><b>Boot and settings:</b> Extensions available during early boot can start services then; extensions on a separately mounted disk still load later. Systemd now supplies default <code>/etc</code> settings while preserving local edits.</li><li><b>Platforms:</b> Converted the remaining legacy platform packages to extensions and changed how the platform partition is mounted. Added Oracle Cloud images and dropped Rackspace and Equinix Metal images.</li><li><b>Hardware and containers:</b> Added EROFS tools for containerd, Intel Arc video-offload support, and a loadable AMD GPU driver. [4757.2.1][4757-tracing] enabled AMD64 kernel tracing with FPROBE.</li><li><b>Later fixes:</b> [4757.2.2][4757-arm-boot] fixed a possible ARM64 AWS boot hang with NVMe disks. [4757.2.3][4757-3] removed 49 email-only certificate authorities from the TLS trust bundle.</li><li><b>Latest patch:</b> [4757.2.4][4757-patch] ships Linux 6.12.118, containerd 2.3.5, and Docker Engine 28.4.0. SDK callers now pass build settings explicitly instead of loading shell environment files.</li></ul> | **Yes** |

`4757.2.0` was the **first Stable release** to ship dm-verity-backed OS and
platform extensions. `4757.2.4` is the **patch release we recommend for ACL**.

**How we checked:** We reviewed all 16 Stable release notes in these ranges:
`4459.2.0` through `4459.2.4`, `4593.2.0` through `4593.2.5`, and
`4757.2.0` through `4757.2.4`. We matched the tags to the [4459][branch-4459], [4593][branch-4593],
and [4757][branch-4757] release branches. The table highlights changes relevant
to container hosts; it excludes nightly changes and does not list every security update.
As a check on the Yes/No column, we inspected the published AMD64 containerd
and Azure platform extensions: both were plain SquashFS in [4459.2.4][old-packages]
and [4593.2.5][mid-artifacts]. Both had separate data, verity, and signature
partitions in [4757.2.0][first-signed-artifacts] and [4757.2.4][new-packages].
Those are Flatcar artifacts, not a test of ACL's RPM-built images.

## How do the versions compare with Azure Linux 3?

These are **shipped packages**, not versions inferred from a branch name.
The Flatcar columns are from its published AMD64 images and extensions.
The Azure Linux 3 column is the [Microsoft production RPM repository][azl-packages]
as of 30 November 2026. The last column is what was actually packaged in the
25 November ACL baseline; its AMD64 and ARM64 package lists agreed.

| Component | Flatcar 4459.2.4 | Flatcar 4593.2.5 | Flatcar 4757.2.4 | Azure Linux 3 | ACL baseline |
| --- | --- | --- | --- | --- | --- |
| systemd | 256.9 | 257.9 | 260.4 | 255-37 | 255-37 |
| Linux kernel | 6.12.74 | 6.12.102 | 6.12.118 | 6.6.162.1 | 6.6.162.1 |
| Ignition (first-boot setup) | 2.22.0 | 2.24.0 | 2.24.0 | 2.22.0 | 2.22.0 |
| dracut (builds the boot environment) | 106 | 109 | 110 | 102 | 102 |
| containerd | 2.0.7 | 2.1.5 | 2.3.5 | 2.3.7-1 | 2.3.7-3 (ACL build) |
| runc | 1.3.3 | 1.3.3 | 1.4.3 | 1.4.4 | 1.4.4 |
| Docker Engine | 28.0.4 | 28.0.4 | 28.4.0 | 25.0.18-3 | 25.0.18-2 (optional) |
| Docker CLI | 28.0.4 | 28.0.4 | 29.1.3 | 25.0.7 | 25.0.7 (optional) |

Azure Linux calls Docker Engine `moby-engine`; the CLI is a separate package.
ACL ships containerd in an embedded extension and Docker in an optional one,
not in the production base. ACL uses the standard `kernel` package, not the
optional `kernel-hwe`. Where shown, the number after a hyphen identifies an RPM
build: ACL has its [own containerd2 build][acl-containerd], and the Docker
Engine RPM in the baseline predates the repository snapshot.

### Would Flatcar's systemd 260 break a node that runs systemd 255?

**Not just by rebasing.** The SDK assembles the image; the node runs the
systemd RPM inside it. The [stock SDK for ACL's existing base][sdk-4459]
already contains systemd 257.7, while the verified ACL guest runs 255. The [4593 SDK][sdk-4593]
uses 257.9, and the [4757 SDK][sdk-4757] uses 260.1; Flatcar 4757.2.4's
own **guest** uses 260.4. None of those SDK versions forces ACL to install
a new guest systemd.

| What the guest must do | Does Azure Linux 3 need systemd 260? |
| --- | --- |
| Read a signed extension | **No, based on the source.** [Systemd 255 understands the signed partition format][v255-ddi] and [can verify its signature][v255-verify]. The Azure Linux RPMs ship `systemd-sysext` and `systemd-dissect`. Both baseline kernel RPMs include the EROFS and dm-verity modules and enable root-hash signature verification. This is evidence of capability, **not** a successful mount on ACL. |
| Reject an unsigned or untrusted extension | **Not a version upgrade; a trust and policy decision.** The [default policy in 255][v255-policy] allows unsigned images. ACL needs a trusted signer, a signed-only policy where required, and a negative test. If the kernel integrity policy (IPE) must recognize the signature, prove **kernel** verification; userspace verification alone is not enough. |
| Use Flatcar's new writable `/etc` and early-boot extension handling | **Do not copy this unchanged onto 255.** The mutable mode used for `/etc` [arrived in systemd 256][mutable], and the later boot flow assumes newer behavior. The [ACL rebase keeps its existing `/etc` setup][etc-builder] and [does not enable the early sysext service][dracut-config]. The signed-extension format does not require adopting either change. |

One compatibility issue to test on **either** base is filesystem compression.
ACL currently uses zstd with **SquashFS**. That does not imply its 6.6 kernel
can read zstd-compressed **EROFS**. Start with uncompressed EROFS or LZ4,
select the correct architecture when building the extension, and verify an
actual mount on AMD64 and ARM64. Use ACL's OS identity and version in the
extension metadata; don't use Flatcar's prebuilt binaries as a substitute.

## Recommendation

**Move ACL directly to Flatcar Stable `4757.2.4`.** This upgrades ACL's build
tools. Flatcar uses those tools to [sign its own extensions][signing], but ACL
builds its extensions separately from Azure Linux packages. After the rebase,
ACL's containerd extension, for example, is still read-only and unsigned.
Read-only means it cannot be edited while mounted; it does not prove who built it
or whether it was changed before mounting. To get that protection, ACL must
sign its own extensions and have ACL nodes verify the signature before loading
them and check their contents with dm-verity as they are read.

| Choice | Why choose it? | What we found |
| --- | --- | --- |
| Stay on `4459.2.4` | If signing is the only goal, adapt just that feature to ACL. | Avoids a full rebase but keeps the older build tools. ACL still needs to sign and test its extensions. |
| Move to `4593.2.5` and backport signing | A smaller base change if the team wants some SDK updates but cannot take the full `4757.2.4` rebase now. | Git reported conflicts at **8 paths** for the base change, before adding signing. ACL would own and test the backport. The guest would still use systemd 255. |
| **Move directly to `4757.2.4`** | Refresh the build tools and use the first Stable implementation of signed extensions. | Git reported conflicts at **40 paths**. |

**Would a cherry-pick onto 4593 be easier?** The base rebase is smaller, but
the feature is not one safe cherry-pick. Flatcar 4593's history already
contains the [original signing change][signing] **and its [revert][signing-revert]**:
production builds lost the temporary signing key between building the OS image
and building its platform extension. The [replacement that shipped][signing-final]
moved the platform extension into the image build so the same key was available.
ACL also builds standalone extensions separately; their signing and trust
must work across build steps and OS updates.

In a Git-only test, the replacement changes applied cleanly to **stock**
4593.2.5. That was not the result for **ACL**: four important files merged
cleanly for the move from 4459 to 4593, but **all four needed manual changes**
when we then applied the signing changes. They build the extension, embed it
in the OS image, or add it to the VM image. This test did not compile or boot
a 4593-based ACL image. Choose this option to limit the scope of the base
refresh, not because it removes the systemd or signing work.

**Decision rule:** for a supported base refresh, continue with `4757.2.4`
and keep Azure Linux's systemd 255. For a deliberately narrower refresh
focused on signed extensions, `4593.2.5` plus the corrected backport is a
credible alternative. Its SDK already ships `erofs-utils` and `cryptsetup`,
but verify that `systemd-repart` itself was built with cryptsetup support;
the 4757 SDK profile explicitly requests it. If no base refresh is needed,
consider porting directly to `4459.2.4` rather than funding an intermediate
release. Before committing to any signing schedule, test one embedded and one
separately built extension with the current ACL guest. That test answers more
than matching systemd version numbers.

## How much work is left?

**The code rebase is done. We have not yet shown that the new ACL image boots.**
We reapplied all **94 ACL commits** to `4757.2.4`. The difficult choices were
in code that both projects had changed: the disk layout, Azure boot settings,
build tools, and how extensions are packaged. The [integration branch commit][integration]
keeps ACL's original Git history.

The 8 and 40 counts above compare the **same combined ACL changes** against
each newer release. When we reapplied the commits one by one to `4757.2.4`,
the first commit alone had conflicts at 33 paths. That is a separate
measurement, not another 33 to add to 40. Neither count measures days of work.

Local checks covered how the SDK (the tools used to build the OS) passes
settings to tests, and eight combinations of disk layouts and architectures.
The first integration build stopped at an obsolete file link. After we
[fixed the link][bootstrap-fix], the next build got further but stopped while
downloading curl. Neither build produced an OS image. That is a **build
failure**, not an observed boot failure.

**Allow several weeks to get the rebase ready for production.** This is a
planning estimate, not a delivery date. Revisit it after the first image boots.
There are two separate milestones:

1. **Show that ACL works on the new base.** Repeat the build, boot on AMD64 and ARM64 in Azure, run a container, and check Azure setup and GPU extensions. Upgrade from the old ACL image, then roll back and confirm that local settings survive.
2. **Show that ACL extensions are protected.** Sign one built-in extension and one downloaded extension. Confirm that ACL reads both through dm-verity, rejects an untrusted signer, and refuses to read damaged data. If ACL's kernel integrity policy (IPE) must also trust an extension, test that separately.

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
| Boot image size | `4593.2.0` split startup into two stages. Flatcar reported that the kernel and startup files on the boot partition took about half as much space. | ACL's [builder][initrd-report] keeps its single-stage unified kernel image (UKI). Do not count Flatcar's space saving as an ACL benefit. |
| Extension signing | `4757.2.0` replaced plain SquashFS extension files with disk images containing the software, a tree of hashes used to check it, and a signature for the top hash. | The [builder has both options][sysext-builder]. Flatcar uses the signed format; ACL's RPM build still uses SquashFS for containerd, Azure tools, and GPU extensions. |
| When extensions load | `4757.2.0` made extensions available earlier so their services can start during boot. | ACL's [early boot settings][dracut-config] do not enable extension loading there. Loading an extension earlier and verifying its contents are separate choices. |
| Settings across updates | `4757.2.0` uses systemd configuration extensions to supply `/etc` defaults while keeping local edits. | ACL [keeps its existing approach][etc-builder]: defaults come from `/usr/share/distro/etc`, and local edits stay on writable storage. These edits must survive both an upgrade and a rollback. |
| Azure setup | `4757.2.0` moved platform settings, built signed platform extensions ahead of time, and changed how the platform partition is mounted. | ACL uses the new location but keeps its [Azure-specific build and boot steps][oem-builder]. Booting in QEMU alone does not test Azure setup. |
| Private downloads | `4593.2.0` let operators choose private servers for Flatcar extension downloads. | ACL delivers standalone extensions differently. We have not shown that ACL honors Flatcar's server settings. |
| Boot trust and rollback | Flatcar updated Secure Boot signing and test firmware. Signing extensions adds a separate check. | ACL keeps its signed boot image and its existing way to verify `/usr` and switch between two OS slots. Trusting `/usr` does **not** authenticate a separately downloaded extension. |

### Software on the node

These versions come from Flatcar's published AMD64 images and extensions for
[4459.2.4][old-packages] and [4757.2.4][new-packages]. They are **not** a list
of RPM upgrades for ACL.

| Area | What changed in Flatcar | What it means for ACL |
| --- | --- | --- |
| Kernel, networking, and storage | Linux `6.12.74` to `6.12.118`. Updates included netkit networking, ARM64 function tracing, NVMe/TCP storage, and AMD64 tracing with `FPROBE`. | ACL uses an Azure Linux kernel. Check its configuration and installed modules before claiming any of these features. |
| Startup and provisioning | systemd `256.9` to `260.4`, dracut `106` to `110`, and Ignition `2.22.0` to `2.24.0`. Flatcar fixed how Ignition loads platform settings and allocates new partitions. | The build scripts changed, but ACL still gets these programs from RPMs. Test first boot rather than assuming the same fixes shipped. |
| Containers | containerd `2.0.7` to `2.3.5`, runc `1.3.3` to `1.4.3`, and Docker Engine `28.0.4` to `28.4.0`. | ACL keeps its own containerd package and [extension settings][extensions]. It already included EROFS tools for container layers; those tools do not sign the extension. |
| SSH and TLS | OpenSSH `10.2p1` to `10.4p1` and OpenSSL `3.4.4` to `3.5.9`. Flatcar adopted SSH defaults that support post-quantum key exchange. [`4757.2.3`][4757-3] removed 49 email-only certificate authorities from its TLS trust bundle. | ACL's RPMs, SSH settings, and certificates determine its behavior. Flatcar's release notes do not establish which security fixes ACL has. |
| GPUs | Flatcar added Intel Arc hardware-offload support, built the AMD GPU driver as a module, and enabled `/dev/kfd` on AMD64. | ACL uses its Azure Linux kernel and NVIDIA driver packages. Test that existing GPU extensions still work; the rebase does not add these drivers to ACL. |
| Other platforms | Flatcar added Oracle Cloud images, updated VirtualBox and Vagrant, and dropped Rackspace and Equinix Metal. ARM64 QEMU gained console diagnostics. | The shared tools for creating VM images changed. Test Azure and QEMU images; this does not change which platforms ACL supports. |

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
[branch-4459]: https://github.com/flatcar/scripts/tree/flatcar-4459
[branch-4593]: https://github.com/flatcar/scripts/tree/flatcar-4593
[branch-4757]: https://github.com/flatcar/scripts/tree/flatcar-4757
[mid-artifacts]: https://stable.release.flatcar-linux.net/amd64-usr/4593.2.5/
[first-signed-artifacts]: https://stable.release.flatcar-linux.net/amd64-usr/4757.2.0/
[signing]: https://github.com/flatcar/scripts/pull/3162
[signing-revert]: https://github.com/flatcar/scripts/pull/3567
[signing-final]: https://github.com/flatcar/scripts/pull/3619
[azl-packages]: https://packages.microsoft.com/azurelinux/3.0/prod/base/x86_64/repodata/403c74e3e0a2b43c27ddbd48a32d27167b214969dc12a48a7dbba88ff0f18464-primary.xml.gz
[acl-containerd]: https://github.com/microsoft/azure-container-linux/blob/424dd38a021e5db60c8310556866380aa9a27329/acl/SPECS/containerd2/containerd2.spec
[sdk-4459]: https://mirror.release.flatcar-linux.net/sdk/amd64/4459.0.0/flatcar-sdk-amd64-4459.0.0.tar.bz2.CONTENTS.gz
[sdk-4593]: https://mirror.release.flatcar-linux.net/sdk/amd64/4593.0.0/flatcar-sdk-amd64-4593.0.0.tar.bz2.CONTENTS.gz
[sdk-4757]: https://mirror.release.flatcar-linux.net/sdk/amd64/4757.0.0/flatcar-sdk-amd64-4757.0.0.tar.bz2.CONTENTS.gz
[v255-ddi]: https://github.com/systemd/systemd/tree/v255/src/partition/definitions/sysext.repart.d
[v255-verify]: https://github.com/systemd/systemd/blob/v255/src/shared/dissect-image.c#L2533-L2673
[v255-policy]: https://github.com/systemd/systemd/blob/v255/src/shared/image-policy.c#L697-L718
[mutable]: https://github.com/systemd/systemd/blob/v260/NEWS#L4534-L4539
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
