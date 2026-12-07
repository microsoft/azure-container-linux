# Signed dm-verity EROFS

Unsigned dm-verity uses a hash tree to verify layer data as it is read, but does
not authenticate the tree's root hash. Signed dm-verity adds a publisher
signature over that root hash. The kernel verifies the signature against its
trusted keys when activating the device. That extends verification beyond
pull time: the kernel can detect changes to a layer stored on disk when it
is used, without pulling the image again.

The proposal adds publisher-signed dm-verity to existing native OCI EROFS
layers. The publisher builds a standalone EROFS filesystem before distribution.
Although it can start from tar, the native blob contains no tar payload.

For mixed indexes, the proposed default is to reuse the
[existing `erofs` OS feature](https://github.com/containerd/containerd/blob/v2.4.2/core/images/converter/erofs/erofs.go#L218-L274).
A Kubernetes RuntimeClass can select a handler configured for
`linux(+erofs)/amd64` and the `erofs` snapshotter. The publisher can add a
signed native image without changing the original tar child. The updated index
gets a new digest, but nodes can still pull from the same tag:

```text
Before: ordinary OCI index
  image:tag --> original index --> tar image (linux/amd64)

After: mixed OCI index
  image:tag --> new index
                |--> same tar image (linux/amd64)
                |    selected by ordinary runtimes
                `--> signed EROFS image (linux/amd64, platform.os.features = ["erofs"])
                     preferred by containerd if the `erofs` feature is requested
```

The feature selects a native EROFS child. If there is no matching EROFS child,
the matcher can select tar. If the same index contains signed and unsigned
EROFS children for the same platform with identical platform metadata, the
runtime image selector cannot prefer the signed one. An explicit image
reference or child digest can select it.

Signed and unsigned native layers use the same
`application/vnd.erofs.layer.v1` media type.
The layer contains a standalone EROFS image padded to 4 KiB, a dm-verity
superblock and hash tree, a detached DER PKCS#7 root-hash signature, and a
versioned footer. The footer ends with a magic value and a version field.
Before mounting, containerd checks that dm-verity covers the whole padded
filesystem and reads its EROFS superblock through the verified mapper.

## Proposed layer byte layout

```text
0                 D                 H           S            F                  EOF
| EROFS + padding | verity superblk | hash tree | PKCS#7 DER | versioned footer |

Versioned footer: [version-specific fields][magic][version] EOF
```

Offsets are relative to the start of the blob:

- The EROFS filesystem starts at byte `0`. Its own superblock is at byte
  `1024`, separate from the dm-verity superblock at `D`.
- `D` (`HashOffset`): start of the dm-verity superblock, immediately after the
  padded EROFS data.
- `H`: start of the hash tree, one dm-verity hash block after `D`.
- `S` (`SignatureOffset`): start of the detached PKCS#7 signature, which
  ends immediately before `F`.
- `F`: start of the footer (`EOF - 68` for version 1).
- `EOF`: end of the blob.

The last 12 bytes of the footer have the same layout in every version.
The reader checks the magic and reads the version first. Each supported
version defines the total footer size, so there is no separate length field.

| Offset from EOF | Size | Field |
| --- | --- | --- |
| `-12` | 8 bytes | `EROFSVER` magic (the same in every version) |
| `-4` | 4 bytes | Footer version |

| Bytes from `F` in version 1 | Field |
| --- | --- |
| `[0, 8)` | `HashOffset` |
| `[8, 16)` | `SignatureOffset` |
| `[16, 24)` | Signature length |
| `[24, 56)` | SHA-256 root hash (32 raw bytes) |

Version 1 has a 68-byte footer: 56 bytes of version-specific fields plus
12 bytes for magic and version. The signature covers the 64 lowercase
ASCII hex characters of the root hash. A future version can use a larger
hash and a larger footer without moving the magic or version relative to
EOF. If the magic matches but the version is unsupported or the footer is
invalid, reject the layer rather than treating it as unsigned EROFS.

## Local configuration

```toml
[plugins."io.containerd.differ.v1.erofs"]
  signed_dmverity_erofs = true  # default: false (new signed-layer ingestion)
  enable_dmverity = false      # local unsigned formatting is independent

[plugins."io.containerd.snapshotter.v1.erofs"]
  dmverity_mode = "auto"
```

Use the [standard EROFS setup](https://github.com/containerd/containerd/blob/main/docs/snapshotters/erofs.md#configuration)
with the EROFS mount handler and mount manager enabled. For an index published
with the proposed `erofs` feature, use the existing CRI runtime-platform
setting in the active containerd config.

```toml
[plugins."io.containerd.cri.v1.images".runtime_platforms.runc]
  platform = "linux(+erofs)/amd64"
  snapshotter = "erofs"
```

Use the configured handler name and node architecture. This preference requires
CRI runtime-platform selection support.

| Setting | Plugin | What it controls |
| --- | --- | --- |
| `enable_dmverity` | EROFS differ | Generates and appends a local verity tree on applicable unpack paths. Not needed for a prebuilt signed layer. |
| `signed_dmverity_erofs` | EROFS differ | Allows unpacking a native layer with embedded signed verity metadata. Independent of `enable_dmverity`. |
| `dmverity_mode` | EROFS snapshotter | Controls the mount policy. `on` requires verity, not a signature for its layers. |

| Layer at mount time | `dmverity_mode = "off"` | `dmverity_mode = "auto"` (default) | `dmverity_mode = "on"` |
| --- | --- | --- | --- |
| Ordinary EROFS without `.dmverity` metadata | Mount without verity | Mount without verity | Reject |
| Ordinary EROFS with valid `.dmverity` metadata | Mount without verity | Mount with verity (no signature) | Mount with verity (no signature) |
| Native EROFS with signature embedded | Reject | Require signature verification | Require signature verification |

## Unpack and mount verification

For tar-derived layers with local dm-verity enabled, the EROFS differ converts
the tar layer and appends a verity tree at unpack. For signed native layers,
the publisher supplies the EROFS filesystem, verity tree, and root-hash
signature, so the differ validates and preserves the blob instead of rebuilding
it. Both paths verify blocks on read, but only the signed path requires the
kernel to verify the publisher's signature before mounting.

```mermaid
flowchart TD
    I["Mixed OCI index"]
    I -->|"Tar child selected"| RP["Existing path: tar image"]
    I -->|"erofs child selected in this example"| SP["Proposed path: native EROFS image with embedded dm-verity root-hash signatures"]
    RP --> RF["Pull: Transfer or local pull fetches layers"]
    SP --> SF["Pull: Transfer or local pull fetches layers"]
    RF --> RU["Unpack: EROFS differ applies layer"]
    SF --> SU["Unpack: EROFS differ applies layer"]
    RU -->|"Write layer.erofs: convert tar and generate the verity tree"| RS["Commit EROFS snapshot"]
    SU -->|"Recognize signed layout and preserve the validated blob"| SS["Commit EROFS snapshot"]
    SS -.- M[".signed: empty marker file recording that the layer was unpacked as signed"]
    RS --> RO["Snapshotter: request a dm-verity mount with the .dmverity file"]
    SS --> SO["Snapshotter: inspect the cached layer and request a signed dm-verity mount"]
    RO --> RM["Mount manager: EROFS handler activates a dm-verity mapper"]
    SO --> SM["Mount manager: EROFS handler activates a signature-required dm-verity mapper"]
    RM --> W["Read-only EROFS lower layer with kernel block verification on read"]
    SM -->|"Kernel verifies the root-hash signature at activation"| W
    W --> C["Container root filesystem: use EROFS mounts as OverlayFS lowerdirs"]
```

| Difference | Existing local dm-verity (tar-derived EROFS) | Publisher-signed dm-verity (native EROFS) |
| --- | --- | --- |
| Who creates the verity tree? | The EROFS differ at unpack | The publisher before distribution |
| Where are the verity superblock and tree? | Appended to `layer.erofs` by the differ | Appended to the native layer by the publisher and preserved by the differ |
| Where are the root hash and superblock offset? | The JSON file `layer.erofs.dmverity` | Embedded in `layer.erofs` |
| What does the kernel verify? | Data blocks on read against the locally generated root hash | The root-hash signature at activation, then data blocks on read |
| Can a new activation reuse a mapper? | Can reuse the mapper for the same snapshot | Creates a private mapper so the kernel checks each signature |

## Kernel requirements

Signed mounts require Linux EROFS, loop and device-mapper support (including
`CONFIG_DM_VERITY_VERIFY_ROOTHASH_SIG`), device nodes, a usable thread keyring,
and a signer trusted by the kernel's dm-verity verification keyring.

## Cached snapshots

- **Reopening a layer:** The snapshotter sees the cached file, not its original
  OCI layer media type. For example, an incomplete cache restore could leave
  the EROFS filesystem intact but `layer.erofs` missing its signed footer.
  Without `layer.erofs.signed`, the snapshotter can mistake that file for
  ordinary EROFS. With the marker still present, it rejects the layer instead.
  The empty marker records that the layer was unpacked as signed. It does not
  prove that the signature was verified. An intact signed layer can still be
  recognized without a marker by checking its footer. The reader also
  validates the dm-verity superblock before using the layer.
- **Reading signed layers:** Each signed layer mounts separately. The userspace
  EROFS fsview and merged fsmeta paths do not read signed layers as raw devices.
  Reading a layer directly would skip the signature check at mapper activation
  and the dm-verity block checks on read.

Signed-layer verification is not an image admission policy. Unsigned OCI
images remain supported, and ordinary EROFS and overlayfs paths are unchanged.
An EROFS runtime without signed-envelope support may treat a signed native
layer as ordinary EROFS; the shared media type does not require verification.

## Mapper lifetime and crash recovery

Containers that share a committed read-only snapshot (the same layer and
parent chain) reuse the same `layer.erofs` file on disk. With the signed
prototype, each container task still gets its own lower mount and dm-verity
mapper for that layer.

- Ordinary EROFS dm-verity mounts can share a mapper named by snapshot ID.
  The signed prototype creates a private mapper on each activation so the
  kernel checks the signature rather than reusing a mapper with the same
  root hash. When a signature is required, containerd must not reuse a
  mapper created without signature verification.
- If containerd crashes after creating a mapper but before mounting it, the
  device can remain allocated with no mount for cleanup to find. Orphaned
  mappers can accumulate, consuming kernel resources and potentially
  preventing new mounts. To recover, containerd records the mapper UUID in
  `.signed-verity-uuid` in the mount target directory before creating the
  mapper. Cleanup can then remove the orphan without touching another
  mapper for the same snapshot. Ordinary dm-verity keeps its existing
  name-based cleanup.
- The mount manager deletes the record with the activation directory after
  successful teardown. If unmounting or mapper removal fails, it keeps the
  record so garbage collection can retry.
