# Decision brief: which Flatcar release should ACL adopt?

## What is available upstream?

As of **30 November 2026**, [Flatcar lists four current release channels][channels].
The table describes **stock Flatcar**, not what an ACL node gains by rebasing.
The last column answers the specific integrity question: does Flatcar's release
builder produce OS-dependent extension images with a dm-verity hash tree and a
signed root hash? Signing a kernel module inside an extension is not the same thing.

| Current channel and release | What it offers | Signed extension images? |
| --- | --- | --- |
| **[Stable 4757.2.4][4757-4]** (24 Nov) | Production channel. The [4757 line][4757] introduced signed OS and OEM extensions, mounted extensions earlier in boot, and moved `/etc` defaults to systemd configuration extensions. The `.2.4` patch changed how settings are passed into the SDK. Ships Linux 6.12.118 and containerd 2.3.5. | **Yes.** First Stable line with this format; no prerelease dependency needed. |
| **[Beta 4865.1.0][beta]** (24 Nov) | Preview of a newer stack: Linux 6.18.64, systemd 261, containerd 2.3.5. Adds opt-in NVIDIA 580 driver extensions (open and proprietary) and PCIe precision time measurement for supported hardware. | **Yes.** Relevant for driver or kernel evaluation, not necessary to obtain signed extensions. |
| **[Alpha 4890.0.0][alpha]** (24 Nov) | Linux 6.18.64 and systemd 261, with containerd 2.4.2. Notably [fixes SELinux labels][labels] on OS-dependent extensions and configuration extensions. Also adds Outscale cloud images. | **Yes.** The labeling fix is distinct from signing; it can be evaluated separately. |
| **[LTS 4081.3.12][lts]** (29 Oct) | Maintenance line: Linux 6.6.160, systemd 255, containerd 1.7.21. This patch includes kernel security updates and removes 49 email-only certificate authorities from the system TLS trust bundle. | **No.** Its tagged builder writes plain SquashFS. It also predates ACL's 4459 base. |

Two **historical Stable releases** explain the upgrade path. Neither is today's
Stable channel head:

| Historical release | What that Stable line brought | Signed extension images? |
| --- | --- | --- |
| [4459.2.4][4459-4] (ACL baseline) | The [4459 line][4459] added optional OverlayBD and Incus extensions and signed out-of-tree NVIDIA/ZFS kernel modules for Secure Boot. | **No.** The modules can be signed while the containing extension remains plain SquashFS. |
| [4593.2.5][4593-5] (intermediate) | The [4593 line][4593] added a smaller two-stage boot image, larger boot/OS partitions, and support for private extension download servers. | **No.** These are boot and distribution changes, not extension integrity. |

Channel versions and component versions were cross-checked against the
[upstream channel index][channels]; each release links to its tagged notes.
The signing distinction was also checked in `flatcar/scripts`' `build_sysext`
at **each of the six tags**. The detailed tables below explain which upstream
changes actually apply to ACL.

## Recommendation for ACL

**Recommendation (30 November 2026): choose [Flatcar Stable 4757.2.4][4757-4]
as ACL's next image-builder baseline. Do not ship an intermediate 4593 rebase.**
ACL is based on [Stable 4459.2.4][baseline-manifest]. The 4757 line is the first
Stable line that ships signed, dm-verity-backed system extensions: optional
OS components whose contents are checked as they are read. It gives ACL a
released implementation to build on without taking a Beta or Alpha dependency.

**What ACL gets:** a newer SDK, tools for assembling AMD64 and ARM64 images, and
explicit handling of build and test settings. **What it does not get:** a new
guest kernel, different boot layout, or signed ACL extensions just by rebasing.
ACL installs Azure Linux RPMs, and its extension builder still produces plain
SquashFS images. Treat **qualifying the new base** and **delivering signed ACL
extensions** as two separate milestones.

**Decision requested:** select 4757.2.4 as the engineering target, not as a
release-ready image. If the *only* business requirement is extension integrity,
the narrower alternative is to port signing to 4459.2.4. That avoids the
broader rebase but leaves ACL on the older SDK and still requires signing and
runtime validation.

## Why this version?

| Candidate | Measured overlap with ACL | Decision |
| --- | ---: | --- |
| [4593.2.5 Stable][4593-5] | 8 conflicting paths | Useful as a debugging checkpoint, not a shipping target. Its main changes are boot and disk layout, neither of which ACL adopts on its primary boot path. Its extensions are not signed. |
| **[4757.2.4 Stable][4757-4]** | **40 conflicting paths** | **Best fit.** It includes the signed-extension format introduced in [4757.2.0][4757], has subsequent Stable fixes, and is the target on which we completed the ACL replay. |
| [4865.1.0 Beta][beta] | 41 conflicting paths | An option for testing future upstream compatibility. It offers no necessary advantage for signed extensions over 4757 and adds prerelease qualification risk. |
| [4890.0.0 Alpha][alpha] | 45 conflicting paths | Useful as a reference for its [extension SELinux labeling fix][labels], not a production base. Evaluate that fix separately if ACL shows the same problem. |

These are **conflicting paths, not days or counts of broken features**. For
each tag we applied the same net changes from ACL [`424dd38a`][acl-before] in a
three-way Git comparison using `stable-4459.2.4` as the base.

## How difficult is the rebase?

**The Git work is feasible and has been done. Production qualification is the
larger, unfinished part.** The actual replay onto 4757 stopped on **33 paths
in the first ACL commit**, where support for Azure Linux RPMs was introduced.
That is a different measurement from the 40 above; the counts are not additive.
All **94 ACL commits** were subsequently replayed. The [integration commit][integration]
preserves the original `aclmain` history and the resolved candidate's files.

| Work | What the experiment established | What remains |
| --- | --- | --- |
| Reconcile the builders | Conflicts concentrated in shared code: disk layout, Azure boot configuration, SDK settings, and extension packaging. The candidate kept ACL's boot and RPM behavior instead of taking Flatcar's versions wholesale. | Review those choices as changes to a supported product, not just resolved Git conflicts. |
| Build and boot ACL | Local checks covered the SDK/test interfaces and eight disk-layout combinations. The first integration build exposed an obsolete release-file link; the [fix][bootstrap-fix] let the next attempt reach SDK compilation. That attempt stopped fetching a curl source archive, before producing an ACL image. | Demonstrate a reproducible SDK build, an AMD64 and ARM64 image that boots on Azure, a working container runtime, and update and rollback from the old ACL image. **Boot has not been demonstrated by these runs.** |
| Deliver signed ACL extensions | The upstream producer is present. The ACL RPM producer still selects SquashFS rather than the signed disk-image format. | Integrate ACL signer trust and prove that both an embedded extension and a separately delivered one reject tampering. This is additional work, not part of the completed Git replay. |

**Planning judgment:** budget the production rebase as a multi-week integration
and qualification effort, not a version bump. That is a planning allowance,
not a measured delivery date. Re-estimate when the first candidate image boots;
until then, build failures prevent us from measuring boot and upgrade risk.

## Feature impact: image construction, boot, and extensions

The tables below compare upstream Stable `4459.2.4` through `4757.2.4`
(including 4593) against the ACL [before][acl-before] and [after][acl-after]
source. The [upstream diff][upstream-diff] spans **4,154 paths** with renames
counted as a deletion and an addition. **3,869 (93%)** are in Flatcar's package
recipe trees, not a list of packages changed on ACL nodes.

| Area | What changed in Flatcar Stable | What changes for ACL at the candidate revision |
| --- | --- | --- |
| SDK and toolchain | SDK `4459.0.0` to `4757.0.0`. The two release lines refreshed QEMU, UEFI firmware tools, Go, Rust, CMake, and Meson. | **Adopted for builds.** ACL uses the [4757 SDK baseline][manifest] with its RPM/DNF and UKI tooling. Even with identical RPM inputs, different tools assemble the disk and boot artifacts. |
| Cross-architecture builds | Board setup provides per-target wrappers, using QEMU emulation when needed. The shared builder changed how it runs `ldconfig` and creates locales in the target image. | **Adopted for builds.** The RPM image invokes the [shared helpers][helpers]. An AMD64-only test does not exercise the ARM64 path. |
| SDK and test configuration | In `4757.2.4`, `run_sdk_container` stopped sourcing `.env` and `.sdkenv`; callers pass selected environment variables explicitly. | **Adopted.** ACL's [SDK wrapper][sdk-wrapper] and [test environment allowlist][test-env] carry inputs such as package snapshot, signing mode, Azure image selection, and QEMU firmware. This changes CI behavior, not a node feature. |
| Disk capacity | In `4593`, the generic EFI partition grew from 128 MiB to 1 GiB, each `/usr` slot from 1 to 2 GiB, and OEM from 128 MiB to 1 GiB. | **Only the non-UKI layout grows.** ACL inherits the [generic layout][generic-layout], but its primary [UKI layout][uki-layout] is unchanged: 192 MiB EFI, 1 GiB per `/usr` slot, 128 MiB OEM. A standard ACL UKI image does not gain that extra space. |
| Early boot | In `4593`, a small first-stage initrd opens `/usr` and loads the full boot environment from there. Flatcar reported roughly half the previous kernel-plus-initrd footprint on `/boot`. | **Not adopted.** ACL retains a unified kernel image (UKI) with one dracut initrd. The [builder skips second-stage reporting][initrd-report] for RPM images; Flatcar's size saving is not an ACL result. |
| System extension format and trust | In `4757`, OS-dependent and OEM extensions changed from plain SquashFS to EROFS disk images containing a dm-verity hash tree and signed root hash. Examples include containerd and the Azure OEM extension. | **Present in source, not enabled for ACL.** The [same builder][sysext-builder] calls `mksquashfs` in RPM mode and `systemd-repart` on the Flatcar path. Embedded containerd, Azure OEM, and separately delivered GPU extensions do not gain their own verity protection from this rebase. |
| Extension activation at boot | In `4757`, Flatcar mounts available extensions in the initrd. Their systemd units can participate in normal boot ordering instead of relying on the old late-loading workaround. | **Not adopted as a boot change.** ACL's [dracut config][dracut-config] includes a buffered-loop setting without enabling `systemd-sysext` there. Changing when extensions load is independent of changing their on-disk format. |
| `/etc` and A/B update behavior | `4757` supplies default `/etc` contents via `systemd-confext`, preserving local edits in the writable layer. | **ACL behavior retained.** The [RPM path][etc-builder] keeps defaults under `/usr/share/distro/etc`; only the Flatcar path builds the configuration-extension image. Existing settings must survive an ACL update and rollback. |
| Azure OEM and provisioning | `4757` moved OEM configuration into the build library, prebuilds signed OEM extensions, and changed OEM partition mounting so Ignition no longer handles it by itself. | **Partially adopted.** ACL uses the relocated OEM configuration but keeps its [RPM-specific OEM assembly and UKI addon][oem-builder]. An Azure VHD boot exercises provisioning and `oem-azure` behavior that a QEMU boot cannot establish. |
| Private extension mirrors | `4593` added `flatcar.release_file_server_url` and `flatcar.dev_file_server_url` to redirect extension downloads to private servers. | **Not established for ACL.** These are Flatcar bootengine features. ACL uses packaged boot components and its own standalone-extension delivery path; the rebase alone does not prove that ACL honors these options. |
| Secure Boot, signed `/usr`, and rollback | Upstream changed shim-signing configuration, development certificates, and test firmware handling. Extension signing introduced a separate trust path. | **Shared test tooling changed; ACL's trust design was retained.** ACL still uses its signed UKI, per-slot `/usr` verity metadata, optional root-hash signing, and Trident slot switching. A verified `/usr` does not authenticate a separately downloaded extension. Test an old-image-to-candidate update and rollback as well as fresh boot. |

## Feature impact: software and platform support

Versions below describe **published Flatcar AMD64 images and extensions**, not
the RPM versions in the candidate. Compare the [4459 artifacts][artifacts-old]
with the [4757 artifacts][artifacts-new] (`flatcar_production_image_packages.txt`
and the package lists under `rootfs-included-sysexts/`).

| Area | What changed in released Flatcar | What changes for ACL |
| --- | --- | --- |
| Kernel, networking, and storage | Linux `6.12.74` to `6.12.118`. The intervening releases enabled netkit, ARM64 function tracing, NVMe/TCP, and AMD64 `FPROBE`. | **Not automatically inherited.** ACL boots an Azure Linux kernel RPM. Check the ACL kernel config and installed modules before claiming any of these features. |
| systemd, dracut, and Ignition | systemd `256.9` to `260.4`, dracut `106` to `110`, and Ignition `2.22.0` to `2.24.0`. Upstream fixed OEM Ignition config loading, PXE OEM customization, and automatic allocation of new partition numbers. | **Build assumptions change; guest versions do not follow Flatcar.** An upstream script may now expect a newer tool, while the ACL guest still gets that tool from RPMs. First-boot provisioning is a compatibility check, not proof that all Flatcar fixes shipped. |
| Container runtime | containerd `2.0.7` to `2.3.5`, runc `1.3.3` to `1.4.3`, and Docker Engine `28.0.4` to `28.4.0`. Flatcar added EROFS tools for containerd. | **No automatic runtime upgrade.** ACL keeps its own containerd RPM, service configuration, and [extension definitions][extensions]. ACL already specified `erofs-utils` in its containerd extension. EROFS tools for container layers and dm-verity protection for the extension itself are different things. |
| SSH, TLS, and trusted certificates | OpenSSH `10.2p1` to `10.4p1` and OpenSSL `3.4.4` to `3.5.9`. Flatcar adopted upstream SSH algorithm defaults, enabling post-quantum key exchange. `4757.2.3` removed 49 S/MIME-only roots from the TLS trust bundle. | **No automatic security or compliance change.** ACL's OpenSSH and OpenSSL RPMs, configuration, and CA bundle determine node behavior. Flatcar's release notes are not evidence of a CVE fix or CA removal in ACL. |
| GPUs and acceleration | `4757` added Intel Arc hardware-offload support in the kernel configuration, built the AMD GPU driver as a module, and enabled `/dev/kfd` on AMD64. | **No automatic driver change.** ACL's Azure Linux kernel and RPM-built NVIDIA CUDA, vGPU, toolkit, and fabric-manager extensions remain authoritative. GPU testing checks that the new builder still produces usable extensions. |
| Cloud and virtualization targets | Flatcar added Oracle Cloud images, refreshed VirtualBox/Vagrant, converted remaining legacy OEMs to sysexts, and dropped Rackspace and Equinix Metal. ARM64 QEMU also gained console diagnostics. | **Mostly outside ACL's product scope.** The shared VM-conversion scripts changed, so Azure VHD and QEMU outputs need testing. The rebase does not make Oracle Cloud or VirtualBox supported ACL targets. |

## Qualification boundary

For the **rebase**, build and boot on AMD64 and ARM64, run a container, exercise
Azure provisioning and GPU extensions, and update from the old ACL image to the
candidate and roll back with `/etc` settings intact. The comparisons above are
source findings for the two ACL commits, not a claim that these tests passed.

For **signed ACL extensions**, separately require a live dm-verity mapping for
both an embedded and a separately delivered extension, rejection of an untrusted
signer, and a failed read on corrupted data. If kernel IPE trust is required,
verify it independently of systemd's userspace signature check. A green rebase
build cannot establish any of those properties while the RPM path emits plain
SquashFS.

Upstream sources: [full tag diff][upstream-diff], [4593 Stable changes][4593],
[4757 Stable changes][4757], [4757.2.3 changes][4757-3],
[4757.2.4 changes][4757-4], and [upstream signing implementation][signing].

[acl-before]: https://github.com/microsoft/azure-container-linux/commit/424dd38a021e5db60c8310556866380aa9a27329
[acl-after]: https://github.com/microsoft/azure-container-linux/commit/1dbd1b6aa3a981acd9eb7520527dabb06299ab9d
[baseline-manifest]: https://github.com/microsoft/azure-container-linux/blob/424dd38a021e5db60c8310556866380aa9a27329/sdk_container/.repo/manifests/version.txt
[channels]: https://www.flatcar.org/releases/
[lts]: https://github.com/flatcar/scripts/releases/tag/lts-4081.3.12
[4459]: https://github.com/flatcar/scripts/releases/tag/stable-4459.2.0
[4459-4]: https://github.com/flatcar/scripts/releases/tag/stable-4459.2.4
[integration]: https://github.com/microsoft/azure-container-linux/commit/3ca12b16d8f93f63b58a2f3c2d0fd9169ec003cb
[bootstrap-fix]: https://github.com/microsoft/azure-container-linux/commit/7ff0a8f414769452c427a75f4b5422a2449ef474
[4593-5]: https://github.com/flatcar/scripts/releases/tag/stable-4593.2.5
[beta]: https://github.com/flatcar/scripts/releases/tag/beta-4865.1.0
[alpha]: https://github.com/flatcar/scripts/releases/tag/alpha-4890.0.0
[labels]: https://github.com/flatcar/scripts/pull/4385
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
[artifacts-old]: https://stable.release.flatcar-linux.net/amd64-usr/4459.2.4/
[artifacts-new]: https://stable.release.flatcar-linux.net/amd64-usr/4757.2.4/
[upstream-diff]: https://github.com/flatcar/scripts/compare/stable-4459.2.4..stable-4757.2.4
[4593]: https://github.com/flatcar/scripts/releases/tag/stable-4593.2.0
[4757]: https://github.com/flatcar/scripts/releases/tag/stable-4757.2.0
[4757-3]: https://github.com/flatcar/scripts/releases/tag/stable-4757.2.3
[4757-4]: https://github.com/flatcar/scripts/releases/tag/stable-4757.2.4
[signing]: https://github.com/flatcar/scripts/pull/3162
