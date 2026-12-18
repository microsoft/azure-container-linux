# Signed dm-verity for native EROFS layers

**Overview:** Today, Azure Container Linux (ACL) pulls a separate OCI referrer
for each signed tar image. This document proposes shipping native EROFS layers that carry
their own dm-verity tree and root-hash signature instead.

ACL would support both paths during migration. Once workloads use the signed
native images, ACL can retire its referrer patches and switch to the Azure
Linux (AL) `containerd2` RPM.

## Comparison of embedded signatures and referrers

| Architecture | Today: tar with OCI referrers | Proposed: native EROFS |
| --- | --- | --- |
| Distribution | Tar image plus a separate OCI referrer artifact | OCI image with native EROFS layers |
| Signature location | In the referrer with the layer metadata and Merkle tree | In each signed EROFS blob, immediately after the Merkle tree |
| Discovery | Find the platform manifest's referrer and match its payloads to tar layer digests | OCI layer descriptor annotations locate the signature |
| Upstream alignment | There is no work currently done to support referrer discovery | Dependencies for OS features and native EROFS layers with dm-verity is already supported or in development |

- **Why switch:** Today ACL tracks a second artifact through transfer, unpack,
  the differ, the snapshotter, garbage collection and mount. Embedded signatures
  travel with the layer, removing the need to implement logic to pass keep track of referrer payloads.
- **Trade-off:** Replacing a referrer leaves the image digest intact. Re-signing
  a native layer changes its digest, DiffID, dependent ChainIDs and manifest
  digest, even when the root hash stays the same. This means a new container image must be created and pulled onto the node.

**Native EROFS layer spec**

```text
0                 hash_offset                   sig_offset             end
+-----------------+-----------------------------+----------------------+
| EROFS + padding | dm-verity superblock + tree | DER PKCS#7 signature |
+-----------------+-----------------------------+----------------------+
|<-- protected -->|                             |<----- sig_size ----->|

OCI layer descriptor annotations
      org.erofs.dmverity.hash_offset  Start of the dm-verity superblock
      org.erofs.dmverity.root_digest  Root digest of the Merkle tree
      org.erofs.dmverity.block_size   Block size in bytes (default: 4096)
[new] org.erofs.dmverity.sig_offset   Start of the signature, immediately after the tree
[new] org.erofs.dmverity.sig_size     Signature length in bytes
```

## Proposed `containerd2` patches

| Proposed patch | Source and scope | What the patch does |
| --- | --- | --- |
| `cri-runtime-platform-pull.patch` | **Full port** of containerd PR 14314 (merged) | For container image pulls, use the handler's preferred platform (e.g., `linux(+erofs)/amd64` for the `erofs` OS feature) and save it on the CRI image record. |
| `cri-runtime-platform-start.patch` | **Partial port** of containerd PR 14605 (draft). | Reuse the saved platform and image config so workloads start with the `linux(+erofs)/amd64` variant selected at pull instead of the default overlayfs variant. This requires no changes to how CRI stores or manages images per handler. |
| `erofs-native-layer.patch` | **Partial port** of containerd PR 14075 (draft) | Unpack `application/vnd.erofs` layers as `overlay-lower`. A raw, single-device layer is enough to test the publisher's tree and signature, so defer transport compression, chunk indexes, external devices and `overlay-data` composition. |
| `erofs-publisher-dmverity.patch` | **Upstream dependency**, PR TBD. ACL provides a temporary implementation. | Mount with the dm-verity payload defined in the annotations. |
| `erofs-native-dmverity-signatures.patch` | **New**: ACL to implement and submit to containerd. This is a follow up to PR 14075 | Enforce kernel validation of the signature defined in the annotations. |
| `erofs-native-ipe-audit-fallback.patch` | **New: ACL only**, not for upstream containerd | With IPE in audit mode, retry a kernel signature rejection as unsigned dm-verity using the same layer. |

### Proposed configuration option

With dm-verity enabled, setting `verify_dmverity_signatures` to `true`
requires the kernel to verify a layer's root-hash signature if its descriptor
declares one. Unsigned layers keep their existing policy.

```toml
[plugins."io.containerd.snapshotter.v1.erofs"]
  dmverity_mode = "auto"
  verify_dmverity_signatures = true  # default off.
```

## Migration of `containerd2` from ACL to Azure Linux

ACL's dm-verity referrer path has no upstream support. Even disabled, it
would leave the entire AL fleet carrying code needed only for retired ACL
referrer behavior.

1. **Build the embedded path in ACL.** Port the CRI and native EROFS changes
   and implement the remaining patches listed above in the ACL package.
2. **Support both paths in `containerd2` while container images migrate.**
   Keep the current referrer patches in ACL
   while publishing signed native EROFS variants of each image. This avoids
   IPE denials for current ACL workloads during the transition.
3. **Retire referrers in ACL.** Remove the referrer patches when every image
   has a signed native EROFS variant.
4. **Add the native layer patches to AL.** Merge the embedded patches into
   AL's `containerd2`.
5. **Remove the separate ACL build.** Once the patched `containerd2` RPM is
   available in PMC, pull it into the ACL image and remove the spec from
   `azure-container-linux`.

## Next Steps

1. **Submit the layer spec PR upstream.** Propose the embedded root-hash signature
   and its OCI layer annotations in `erofs-image-spec`.
2. **Implement signature verification upstream.** Follow with a containerd PR
   that uses those annotations to verify the signature before mounting a layer.

**In parallel with upstream review:**

- **ACL:** Update the `containerd2` patches and EROFS profile as the spec and
  containerd changes evolve.
- **Prism:** Build native EROFS layers, sign each dm-verity root and embed the
  signature in the layer.
- **Dalec:** Update the shared image publishing workflow to call Prism and
  publish signed native variants alongside the existing tar images.

## Validation

**Planned test suites:** Use containerd's upstream Linux CI as the baseline.

| Test suite | What it validates |
| --- | --- |
| Unit Tests | Core containerd package behavior in isolation. |
| Privileged Runtime and Storage Tests | Linux mounts, snapshotters, and resource controls such as cgroups. |
| Client Integration - Race Detection | Container and image operations against a running daemon with Go's race detector enabled. |
| Client Integration - Reduced Parallelism | Rerun the client suite with one parallel test at a time to identify concurrency-sensitive failures. |
| CRI Integration | Sandbox and container lifecycles, logging, and daemon recovery through the Kubernetes runtime interface. |
| CRI Conformance | `critest` checks whether containerd meets the Kubernetes Container Runtime Interface (CRI) contract. |
| Checkpoint and Restore | A running container can be checkpointed and resumed from an archive or OCI image. |
| Checkpoint and Restore Disabled | The runtime rejects checkpoint and restore requests when the feature is disabled. |

**AL and ACL packages:** Run the applicable runtime tests on these images.
Compare each ACL build with the stock AL RPM on the same image and IPE mode.

| Node image | IPE mode | `containerd2` builds |
| --- | --- | --- |
| Production AL 3.0 | N/A | Stock AL RPM (baseline) |
| Production ACL | Off and audit | Shipped ACL RPM vs. stock AL RPM |
| Custom ACL | Off and audit | Patched candidate RPM vs. stock AL RPM |


