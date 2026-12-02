# ACL Architecture

## Overview

Azure Container Linux (ACL) is a Microsoft derivative of [Flatcar Container Linux](https://www.flatcar.org/). It replaces the traditional Portage-based build system with **Azure Linux 3.0 RPM packages**, leveraging Microsoft **sovereign supply chain** — every binary in the image is built, scanned, and signed within Microsoft's Azure Linux infrastructure. This means CVE fixes flow through Azure Linux's rapid package rebuild pipeline and can be picked up by ACL without waiting for upstream Flatcar releases, dramatically reducing the time-to-patch for critical vulnerabilities. Leveraging Azure Linux packages also enables first-class NVIDIA GPU support delivered as system extensions (CUDA, vGPU, container toolkit, fabric manager).

ACL currently tracks **Flatcar Linux stable** as its upstream base.

## Relationship with Flatcar

ACL preserves a high degree of parity with Flatcar Linux and enjoys healthy upstream/downstream collaboration: it both pushes its changes upstream and pulls in Flatcar updates on a regular cadence. The core design principles of an immutable, minimal container host with a focus on security and reliability remain intact.

Where ACL aligns with Flatcar:

- The SDK container, board setup, and image build pipeline reuse the Flatcar `build_library` infrastructure.
- The Flatcar update model, partition layout (USR-A/USR-B A/B scheme, OEM, ROOT), and OEM package model are retained.
- Test collateral runs against the same `kola` harness (from the Mantle project) used by upstream Flatcar.

Where ACL diverges (temporarily, with plans to upstream most of these changes):

- Package installation uses RPMs sourced from Azure Linux repositories instead of Portage ebuilds.
- UKI boot mode with `systemd-boot` is the primary boot path (see [Boot, Partitions, and Provisioning](#boot-partitions-and-provisioning) below).
- Partition growing, dm-verity device setup, fstab generation, and the initramfs build all use **upstream systemd tooling** (`systemd-repart`, `systemd-growfs`, `systemd-veritysetup-generator`, `systemd-fstab-generator`) instead of the custom CoreOS/Flatcar bootengine generators, reducing maintenance burden and aligning with conventions that are becoming the industry standard.
- The initramfs is a **single-stage dracut image** instead of Flatcar's two-stage bootengine approach (minimal embedded initrd → squashfs). Flatcar's bootengine is still included for the `/etc` overlay setup and Ignition provisioning, but its verity and `/usr` mount modules are replaced by their systemd equivalents.
- **Boot performance optimizations** — `ldconfig.service` is reordered to run after `systemd-sysext.service` and removed from the `sysinit.target` critical path, reducing first-boot time by ~6 s on Azure VMs.
- The production image does not ship with Docker embedded.

## Image Outputs

The build system produces a base OS image (`acl_production_image.bin`) and then converts it into platform-specific disk images via `image_to_vm.sh`:

- **Azure VHD** — the production output, published to the Azure Compute Gallery. Includes the `oem-azure` package and platform sysexts.
- **QEMU/KVM qcow2** (`qemu_uefi`) — the development and CI target, used for local iteration and automated kola testing.
- **Test image** — a variant of either format that includes additional test dependencies, used as the boot target for kola test runs.

## Container Runtime

The embedded containerd system extension ships RPMs `containerd2` and `containerd2-acl`. `containerd2` supplies
the core binary, service unit, base configuration, and tools. `containerd2-acl`
requires the matching `containerd2` build and adds the signed EROFS binary.

With IPE off, `containerd.service` starts `/usr/bin/containerd` with the base
configuration, which defaults to overlayfs. When the initramfs IPE loader
activates audit mode, it installs a systemd drop-in. The drop-in uses
`/usr/libexec/containerd-acl/containerd` to validate the EROFS profile and starts
the same daemon with the generated `/run/containerd/acl-config.toml`. If profile
validation fails in audit mode, the selector uses the base configuration without
switching back to the stock daemon. Both modes use the same service and
persistent containerd data root.

## Boot, Partitions, and Provisioning

### systemd-boot, UKI, and Addons

ACL's primary boot path uses **systemd-boot** with **Unified Kernel Images (UKI)**:

- `ukify` packs the kernel, initramfs, a slot-independent kernel command line, and an EFI stub into a single signed PE binary installed on the EFI System Partition. Slot-specific verity parameters are not baked into this shared command line; they are delivered separately via a per-slot systemd-stub addon (see dm-verity section below).
- **systemd-boot** is the UEFI bootloader that discovers and launches UKIs from the ESP.

**Addons** extend UKI behavior without rebuilding the image:

- **First-boot addon** — an addon that triggers Ignition provisioning on the initial boot cycle. After first-boot processing completes, the addon is removed so subsequent boots skip provisioning.
- **OEM selection addon** — injects the `oem_id` and Ignition platform identifier for the target cloud or hypervisor, allowing a single UKI to adapt to different environments.
- **FIPS addon** - activates FIPS mode.
- **kdump addon** - enables kdump support.

### dm-verity for `/usr`

The `/usr` partition (USR-A) is a read-only btrfs filesystem with zstd compression. **dm-verity** provides block-level integrity verification:

- The verity hash tree is stored in a dedicated hash partition (HASH-A, immediately following USR-A on disk).
- At boot, `systemd-veritysetup` activates the verity device using slot-specific parameters delivered via a per-slot systemd-stub addon: `systemd.verity_usr_data=PARTUUID=<usr-data-partition>`, `systemd.verity_usr_hash=PARTUUID=<usr-hash-partition>`, and `systemd.verity_usr_options=panic-on-corruption`.
- The main UKI cmdline stays slot-independent (`mount.usr=/dev/mapper/usr`); Trident switches slots by swapping which addon is active in `<uki>.efi.extra.d/`, so the same signed UKI boots either A or B. (The secondary GRUB boot path is out of scope for A/B update and is unchanged: it still uses the inline PARTUUID + hash-offset verity cmdline on the existing non-UKI partition layout.)
- By default (`ACL_ROOT_HASH_SIGNING_ENABLED=false`), the active slot addon carries `usrhash` without a detached root-hash signature or `root-hash-signature=` option. dm-verity still checks block integrity; `/usr` does not satisfy IPE's `dmverity_signature=TRUE` allow rule, so execution produces would-deny events when the policy is active in audit mode.
- IPE policy assets are selected through two independent build-time controls: `ACL_IPE_MODE=disabled|audit|enforcing` (default `disabled`; `enforcing` is reserved and rejected at build time) and `ACL_IPE_SIGNING_MODE=ephemeral|esrp` (default `ephemeral`), which only applies when `ACL_IPE_MODE=audit`. Azure launchers retain their existing defaults rather than selecting a VM security profile from IPE capability. Production policies trusted by the kernel can activate without Trusted Launch; test-signed policies still require their test trust.
- Opt-in signed roots add `ACL_ROOT_HASH_SIGNING_ENABLED=true` for IPE-capable UKI builds. This installs a per-UKI root-hash signature credential, referenced by the slot addon's `root-hash-signature=` option, and adds the `${BUILD_DIR}/usr-signature-mode` marker with value `required`. dm-verity requires the signature independently of runtime IPE activation, including when IPE is inactive. See the build README's [optional signed `/usr` root-hash instructions](BUILD_RPM_IMAGE_README.md#phase-3-build-the-image).
- On IPE-capable (`audit`) images, the signed policy candidate CMS is staged at `${BUILD_DIR}/acl-ipe-policy/acl-ipe-policy.p7b.cred` and installed as a per-UKI `.extra.d` credential companion at `EFI/Linux/<uki>.efi.extra.d/acl-ipe-policy.p7b.cred`, alongside the active slot addon. The main UKI cmdline includes an `acl.ipe.policy_sha256=<hash>` token that binds the credential to the signed kernel command line independently of slot selection. At boot, systemd-stub makes the credential available at `/.extra/credentials/acl-ipe-policy.p7b.cred`. On Azure, the initramfs loader validates the credential SHA-256, loads the policy into the kernel, and activates it in audit mode (runtime enforcement state `0`) when a successful IMDS lookup returns `ipe=audit` or no IPE setting; `ipe=disabled`/`ipe=off` leave it loaded but inactive, and a manually requested `ipe=enforcing` is logged as an explicit unsupported diagnostic and safely falls back to inactive without failing boot. IMDS lookup, validation, and loading failures are logged and leave IPE inactive without blocking boot. Runtime mode is never persisted as image/artifact metadata. Development and test builds use `ephemeral` signing mode. Production IPE validation uses `esrp` signing mode (the build still creates a build-local ephemeral candidate so pre-publish VHDs remain bootable; the `ACL-Publish-MCR-And-ACG` pipeline replaces it later), while normal production pipeline defaults remain `disabled` until activation is approved. The IPE policy producer marker is the optional `${BUILD_DIR}/ipe-signing-mode` file (`ephemeral` or `esrp`); its absence means disabled, and `disabled` builds remove any staged policy data and stale ephemeral private-key/cert material.
- Before VM conversion re-signs an IPE UKI, it verifies the staged credential's signer, selects the UKI named by `loader.conf`, and requires that UKI's exact companion credential to match the staged bytes and its single `acl.ipe.policy_sha256` token. Inconsistent artifacts fail conversion rather than being discovered only at boot.
- Any corruption of `/usr` causes an immediate kernel panic, preventing the system from running a tampered image.

The A/B partition scheme (USR-A / USR-B) enables safe updates: the inactive slot is written, verified, and then atomically switched on reboot.

### `/etc` Overlay from `/usr`

`/etc` is mounted as an **overlayfs** with:

- **Lower (read-only)**: `/usr/share/distro/etc` — defaults shipped in the image.
- **Upper (writable)**: persisted on the ROOT partition.

This allows `/usr` to remain fully immutable and verity-protected while giving services and users a writable `/etc`. The overlay is configured early in boot by Flatcar's BootEngine.

### Ignition

[Ignition](https://coreos.github.io/ignition/) is the first-boot provisioning tool. It processes a JSON configuration delivered through platform metadata (Azure custom data, QEMU `fw_cfg`, etc.) to:

- Write files, create users, and configure SSH keys.
- Set up systemd units, mount points, and network configuration.
- Format and mount additional disks.

In UKI mode, Ignition execution is gated by the first-boot addon described above.

### systemd Partition Growth

The ROOT partition is created at a minimal size in the shipped image. On first boot, **systemd-repart** and **systemd-growfs** automatically expand it to fill all remaining disk space, giving workloads access to the full disk without manual intervention.

### SELinux

ACL ships with **SELinux in enforcing mode by default**. The policy is aligned with Flatcar's upstream SELinux policy, which focuses on strict separation between the host OS and container workloads — host system services run in confined domains while containers are isolated by the `container_t` type. See [SELinux Container Domains](selinux.md) for specialized workload domains and safe configuration examples.
