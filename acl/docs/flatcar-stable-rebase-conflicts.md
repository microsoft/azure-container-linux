# What would conflict if ACL rebased onto Flatcar Stable?

**30 November 2026.** This compares the same [ACL `aclmain` commit, `a9cbc96941`][acl], against two independent targets. Both comparisons start with [Flatcar `4459.2.4`][base]. Neither uses the resolved spike or integration branch as input. No rebase was run and no conflict was resolved for this analysis.

| Target | Applying just the first ACL commit | Applying all ACL changes together |
| --- | ---: | ---: |
| [Stable `4593.2.5`][mid] | 5 conflicting paths | 8 conflicting path entries |
| [Stable `4757.2.4`][new] | 33 conflicting paths | 40 conflicting path entries |

`aclmain` at this revision contains **98 commits** after `4459.2.4`. The first column models replaying the [first commit adding the RPM builder][rpm]. The second treats all 98 commits as one set of changes. These are **different measurements**: do not add them, or interpret 8 and 40 as the number of times a real rebase would stop. Later stops depend on earlier human resolutions. The earlier 94-commit spike was a different ACL revision.

## 4593.2.5: all eight conflicts

| File | What Flatcar changed | What ACL changed | What the reviewer needs to distinguish |
| --- | --- | --- | --- |
| `build_library/build_image_util.sh` | Adjusts ownership of the `shadow` and `gshadow` files before copying `/etc`, assuming Flatcar's base-layout files exist. | Labels `/etc` using ACL's RPM SELinux policy before saving its defaults. | The operations are next to each other, not alternatives. Which files and policy exist in each build mode, and when must ownership and labels be set? |
| `build_library/disk_layout.json` | Changes the generic root partition's size as part of the larger boot, OS and platform partitions. | Changes the generic root partition's **type** from `flatcar-resize` to `dps-root`, so systemd can identify it. | Size and type are separate decisions. The conflict is in the generic layout, **not** ACL's separate UKI layout. |
| `build_library/disk_util` | Adds the `extract_blocks` layout key to limit how much partition data is extracted for update payloads. | Adds the `verity_hash` key to associate OS data with a dedicated integrity-hash partition. | Both edit the same list of valid keys. Dropping one would make the tool reject a layout that uses it. |
| `build_library/sysext_mangle_containerd-flatcar` | Changes how the extension directory is cleaned, including stripping debug files, and copies in Flatcar's containerd service files. | Keeps the Azure Linux RPM's service and configuration, and applies an ACL-specific systemd drop-in. | Cleanup and choice of service files are different concerns. Which configuration actually starts containerd in each image? |
| `ci-automation/test.sh` | Allows the Mantle test-runner image to be overridden with `MANTLE_REF`; pulls it when running tests. | Allows a locally built runner, passes the ACL distro and Azure gallery image to tests, and preserves retry handling. | Which runner and image does a test exercise, both initially and on retry? |
| `ci-automation/vendor-testing/azure.sh` | Removes explicit subnet/private-IP options from the Azure invocation and drops an extra NVIDIA VM type from the generic test matrix. | Supports ACL subnet, private-IP, resource-tag and trusted-source settings. Skips incompatible Gen1 tests for Gen2 gallery images. | Which network and VM generation are valid for the specific ACL test? |
| `sdk_container/.repo/manifests/mantle-container` | Pins a specific published Flatcar Mantle container. | Uses the locally named `mantle:latest`. | A one-line conflict, but choosing the wrong runner could make a green result irrelevant to ACL. |
| `sdk_lib/sdk_entry.sh` | Reads `.sdkenv` at SDK startup. | At that same point, validates package-removal mode and the RPM snapshot timestamp and forwards those settings to the SDK user. | How will each invocation get the intended package selection, including when a container is reused? |

### If signing is also backported to 4593

The eight above cover **only the base rebase**. `4593.2.5` still generates plain SquashFS extensions. The original signing change was [reverted][revert] after temporary keys disappeared between the OS and VM build steps. The [replacement that shipped][signing] also changed when platform extensions are built.

In a separate, file-level comparison, the following four files merged cleanly for the **4593 base change**, but the later signing changes conflicted with the resulting ACL versions:

| File | What would have to be reconciled |
| --- | --- |
| `build_sysext` | Flatcar's signed disk-image output and reader versus ACL's RPM package selection, extension identity, and package inventory. |
| `build_library/sysext_prod_builder` | Flatcar's signing and compression inputs versus how ACL invokes the builder for embedded extensions. |
| `build_library/prod_image_util.sh` | Installing the verification certificate and preparing signed extensions versus ACL's RPM image assembly. |
| `build_library/vm_image_util.sh` | Flatcar consumes a prebuilt platform extension; ACL builds the RPM platform extension during VM conversion. The signer used for that extension must be trusted by the OS image. |

These are **four demonstrated backport conflicts**, not an exhaustive estimate for the whole backport. The check did not resolve the eight base conflicts, compile a 4593-based ACL image, or test signatures.

## 4757.2.4: what the 32 additional path entries mean

All eight paths listed for 4593 also conflict on 4757, sometimes for additional reasons. For example, `build_image_util.sh` now has Flatcar's signed configuration image for `/etc` competing with ACL's existing writable settings overlay. `sdk_entry.sh` now uses explicit environment forwarding rather than 4593's `.sdkenv` mechanism.

| Additional area | Paths | Why it conflicts and what needs review |
| --- | ---: | --- |
| Extension and production-image builders | 3 | `build_sysext`, `build_library/sysext_prod_builder`, `build_library/prod_image_util.sh`. Flatcar builds signed EROFS disk images, installs a certificate and reads the new format. ACL assembles RPMs into plain SquashFS and produces ACL package reports. Review packaging, signing and readers together; taking either file wholesale loses behavior. |
| Boot, OEM/platform files, and VM conversion | 8 | `image_to_vm.sh`, `build_library/vm_image_util.sh`, `build_library/grub_install.sh`, four `build_library/oem/{ami,azure,gce,scaleway}/uki.cfg` paths, and the old `common-oem-files-0-r11.ebuild`. Flatcar moved platform files, deleted the old recipe, prebuilds the platform extension, and changed GRUB signing inputs. ACL added boot parameters for its unified kernel image (UKI) in the old directory and builds platform files during conversion. Review the destination **and its callers**, when the extension is built, and which keys and certificates each boot path expects. |
| Build SDK and dependencies | 8 | `build_sdk_container_image`, `run_sdk_container`, `sdk_lib/{90_env_keep,Dockerfile.sdk-update,sdk_container_common.sh}`, the SDK `package.use`, and two entries for `sdk-depends-0.0.1-r57.ebuild`. Flatcar changed how the SDK starts, passes environment settings, and enables signing dependencies. ACL relies on RPM/DNF tools, UKI tools, package snapshots and signing controls. `90_env_keep` was deleted upstream but modified by ACL. The `sdk-depends` recipe is a **symlink upstream and a regular file in ACL**: Git reports a second, suffixed path for the same collision, not a second package to fix. |
| OS identity and shared helpers | 2 | `build_library/set_lsb_release`, `common.sh`. Flatcar derives OS branding from its build profile and removed old compatibility and helper code. ACL emits Azure Linux identity/version fields and keeps ARM emulation, SquashFS padding, and diagnostic helpers. Review SDK and guest behavior separately. An [observed example][link-fix] from the earlier spike: retaining an obsolete `usr/lib64/os-release` link broke creation of the empty SDK overlay. |
| CI and test entry points | 6 | `run_local_tests.sh`, `ci-automation/ci-config.env`, and four `.github/workflows/*.disabled` files: `cacerts-release.yaml`, `kernel-release.yaml`, `mantle-releases-main.yml`, `run-kola-tests.yaml` (each with the `.disabled` suffix). Flatcar updated its test image names, settings and workflow contents; ACL selects its own QEMU/UKI artifacts and networking, and pins or disables inherited workflows. Review which image is actually tested and which automation is intended to run in the fork. |
| Repository docs and policies | 5 | `CODE_OF_CONDUCT.md`, `CONTRIBUTING.md`, `MAINTAINERS.md`, `README.md`, `SECURITY.md`. Both projects added or changed their own project instructions; ACL deleted `MAINTAINERS.md` while Flatcar updated it. These are repository policy and ownership decisions, not OS boot conflicts. |

**What the counts do not say:** On 4757, a disabled workflow, a symlink/regular-file collision, and the extension builder are all counted as paths, but they do not carry the same risk. Conversely, code that merges without a text conflict can still expect a different boot layout, SDK command, or systemd feature. These comparisons predict merge decisions, not build or runtime results.

## Reproduce the inventory without starting a rebase

From a clone containing the pinned ACL revision and both Flatcar tags, run either command:

```shell
git merge-tree --write-tree --name-only --no-messages --merge-base=stable-4459.2.4 stable-4593.2.5 a9cbc96941006b96de03af2f1a021908302b7e74
git merge-tree --write-tree --name-only --no-messages --merge-base=stable-4459.2.4 stable-4757.2.4 a9cbc96941006b96de03af2f1a021908302b7e74
```

In Git 2.56.1, the first output line is a temporary result-tree ID, followed by the conflicting paths. Exit code `1` means conflicts were found. No checkout, index, or branch changes. To see the first-commit comparison, substitute `f967ba5de011437d560498838b2b48605db04377` for the final SHA. To inspect what each side changed in a particular file, compare each tip separately against `stable-4459.2.4` using `git diff`.

[acl]: https://github.com/microsoft/azure-container-linux/commit/a9cbc96941006b96de03af2f1a021908302b7e74
[base]: https://github.com/flatcar/scripts/tree/stable-4459.2.4
[mid]: https://github.com/flatcar/scripts/tree/stable-4593.2.5
[new]: https://github.com/flatcar/scripts/tree/stable-4757.2.4
[rpm]: https://github.com/microsoft/azure-container-linux/commit/f967ba5de011437d560498838b2b48605db04377
[revert]: https://github.com/flatcar/scripts/pull/3567
[signing]: https://github.com/flatcar/scripts/pull/3619
[link-fix]: https://github.com/microsoft/azure-container-linux/commit/7ff0a8f414769452c427a75f4b5422a2449ef474
