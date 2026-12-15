# Classify IPE audit denials on AKS

**IPE logged 3,276,536 would-deny checks but did not block execution.** Both nodes
had `active=1` and `enforce=0`. Every captured
`DEFAULT op=EXECUTE action=DENY` record had a
[matching syscall](ipe.md#did-the-operation-fail) with `success=yes`.
That tells you the call succeeded, not whether the program later exited
successfully.

This snapshot covers two Azure Container Linux nodes running Kubernetes
1.36.5 on AKS image `AKSAzureLinux-aclgen2TL-202612.02.0`. It starts at
first boot (01:13:38 UTC) and ends at 18:14:59 UTC on December 15, 2026.
It counts native journal records (`_TRANSPORT=audit`), not kernel copies.
The counts illustrate one workload mix, not expected rates for AKS.

## What generated the records?

Start with two separate questions: **Which file did IPE check?** and
**Which workload used it?** A pod can run a host file. A host service can
start a process inside a container. The two views below count the same
events, so don't add their totals together.

Each record appears once in this table, grouped by the file IPE checked.

| File source | Launch checks (`BPRM_CHECK`) | Executable mappings (`MMAP`) | Total |
|---|---:|---:|---:|
| [Container layers](#container-layers), matched | 480,961 | 961,914 | 1,442,875 |
| [Container layers](#container-layers), probable | 0 | 1,456,946 | 1,456,946 |
| [Host scripts and binaries](#host-scripts-and-binaries) | 241,394 | 1,172 | 242,566 |
| [System extensions](#system-extensions) | 16,737 | 16,731 | 33,468 |
| [Runtime-generated code](#runtime-generated-code) | 0 | 4,099 | 4,099 |
| [Unconfirmed file source](#unconfirmed-file-source) | 19,766 | 76,816 | 96,582 |
| **Total** | **758,858** | **2,517,678** | **3,276,536** |

For example, one Gatekeeper audit process generated **eight records in
about 50 milliseconds**. Linux checked `/usr/bin/manager` at launch, then
checked seven executable mappings: the same binary, the dynamic loader
and five libraries. Looking only at launch checks would miss the libraries.
Counting all eight as failed launches would also be wrong.

## Which workloads were involved?

Of 60 pods observed since boot, 14 accounted for **2,874,835 checks**.
The remaining 401,701 checks were associated with host services or had no
identified caller. The table groups replicas by their Kubernetes controller.
Node A and Node B are labels for this example. A dash means the workload
wasn't observed on that node. Zero means no checks were attributed to it.

| Workload | Would-deny checks | Node A | Node B | Containers (checks) | Why / evidence |
|---|---:|---:|---:|---|---|
| `azuresecuritylinuxagent` | **2,874,635** | 1,423,226 | 1,451,409 | `scheduled-events-watcher` (1,380,380), `azsecpack-disk-cleanup` (780,911), `azsecpack-cleanup-sidecar` (688,034), `init-package-installer` (8,456), `azsecd-container` (6,205), `rsyslog-container` (6,009), `mdsdmgr-container` (4,382), `init-mount-guard` (258), `init-rsyslog-copy-files` (0) | <ul><li>478,370 launch checks and 2,396,265 mappings.</li><li>Repeated helper launches continued after initialization.</li><li>1,443,603 caller matches were inferred.</li></ul> |
| `microsoft-defender-publisher-ds` | **64** | 32 | 32 | `microsoft-defender-publisher` (64), `old-file-cleaner` (0) | Two launch checks and 62 mappings. |
| `azure-cns` | **56** | 28 | 28 | `cns-container` (40), `cni-telemetry-sidecar` (16), `cni-installer` (0), `telemetry-sidecar-init` (0) | Eight launch checks and 48 mappings. Eight caller matches were inferred. |
| `microsoft-defender-collector-ds` | **32** | 16 | 16 | `microsoft-defender-low-level-collector` (16), `microsoft-defender-pod-collector` (16) | Four launch checks for `app` and 28 mappings. |
| `gatekeeper-controller` | **16** | - | 16 | `gatekeeper-controller-container` (16) | Two launch checks for `manager` and 14 mappings. |
| `gatekeeper-audit` | **8** | - | 8 | `gatekeeper-audit-container` (8) | One launch check for `manager` and seven mappings. |
| `azure-policy` | **8** | - | 8 | `azure-policy` (8) | One launch check for `azurepolicyaddon` and seven mappings. |
| `azure-policy-webhook` | **8** | - | 8 | `azure-policy-webhook` (8) | One launch check for `azurepolicywebhook` and seven mappings. |
| `microsoft-defender-collector-misc` | **8** | - | 8 | `microsoft-defender-pod-collector` (8) | One launch check for `app` and seven mappings. |
| [`azure-ip-masq-agent`](#verify-a-signed-layer) | **0** | 0 | 0 | `azure-ip-masq-agent` (0) | Both replicas used a signed dm-verity layer. |
| `cloud-node-manager` | **0** | 0 | 0 | `cloud-node-manager` (0) | Signed dm-verity layers observed. |
| `csi-azuredisk-node` | **0** | 0 | 0 | `azuredisk`, `liveness-probe`, `node-driver-registrar` (all 0) | Signed dm-verity layers observed. |
| `csi-azurefile-node` | **0** | 0 | 0 | `azfilesrefresh`, `azurefile`, `liveness-probe`, `node-driver-registrar`, `install-azurefile-proxy` (all 0) | Signed application layers. Both init container mounts were unavailable. |
| `kube-proxy` | **0** | 0 | 0 | `kube-proxy`, `kube-proxy-bootstrap` (both 0) | Signed application layers. Both bootstrap mounts were unavailable. |
| `azure-wi-webhook-controller-manager` | **0** | - | 0 | `manager` (0) | Signed dm-verity layers observed. |
| `coredns` | **0** | 0 | 0 | `coredns` (0) | Signed dm-verity layers observed. |
| `coredns-autoscaler` | **0** | - | 0 | `autoscaler` (0) | Signed dm-verity layers observed. One earlier mount was unavailable. |
| `konnectivity-agent` | **0** | 0 | 0 | `konnectivity-agent` (0) | Signed dm-verity layers observed across a rollout. |
| `konnectivity-agent-autoscaler` | **0** | - | 0 | `autoscaler` (0) | Signed dm-verity layers observed. |
| `metrics-server` | **0** | 0 | 0 | `metrics-server`, `metrics-server-vpa` (both 0) | Signed dm-verity layers observed. One earlier pod was no longer present. |
| Azure Security Linux Agent cleanup (23 pods) | **0** | 0 | - | `stale-pod-cleanup` (0) | No root mounts survived for inspection. Job ownership was confirmed for 18 pods. |
| **Pod total** | **2,874,835** | **1,423,302** | **1,451,533** | | |

**Timing matters.** All 200 pod checks outside Azure Security Linux Agent
occurred within the first minute of each container's creation. Of the
agent's 2,874,635 checks, 13,655 occurred in that first minute and 2,860,980
occurred later. The minute is a reporting interval, not an IPE setting.
For example, `init-package-installer` accounted for nine `jq` launch checks
and nine mappings of `jq` per node, all in its first minute.

### Why did the agent keep generating checks?

Three containers accounted for **99.1% of the agent's checks**. Their
observed layers used plain loop-backed EROFS, not signed dm-verity. Each
new helper launch triggered checks of the executable and its mappings.

- In a 15-minute period without inspectors, `scheduled-events-watcher`
  launched `curl` and `sleep` about every two seconds on each node.
  Across both nodes, each of 891 `curl` launches generated 19 checks
  (one launch and 18 mappings). Each of 891 `sleep` launches generated four.
- `azsecpack-disk-cleanup` repeatedly launched `sleep`, `cat`, `du` and
  `find`. The `azsecpack-cleanup-sidecar` alone accounted for 169,722
  `sleep` launch checks over the full snapshot.

These records show repeated program launches, not retries caused by IPE
blocking the programs.

## Container layers

To [identify the workload and file](ipe.md#did-the-denial-come-from-the-node-or-a-container),
match records from the same node and boot using `_AUDIT_ID`. For example,
two containers had `/usr/bin/curl` with the same inode. The loader's `PATH`
record distinguished them: `00:18e` in hexadecimal matched the decimal
root mount `0:398` for `scheduled-events-watcher`, while `00:1b8` matched
`0:440` for `init-package-installer`. Neither the path nor `dev="overlay"`
alone identifies the mount.

- **File source:** A matched container record had a transaction device
  matching a container root that existed at the time, plus a matching file
  inode in that root or a lower layer. For a mapping without a `PATH`
  device, a matching inode and a launch by the same PID within the previous
  two seconds counted as **probable**, not confirmed. The process could
  have changed mount namespaces.
- **Caller:** Time-checked process ancestry linked 1,431,224 checks to
  pods. The other 1,443,611 pod matches relied on mount devices or
  timing. Don't use a live process to explain an earlier event if it
  started after the event. PIDs can be reused.

### Verify a signed layer

**Zero checks alone don't prove trust.** On both nodes, the
`azure-ip-masq-agent` workload used
`mcr.microsoft.com/oss/v2/azure/ip-masq-agent-v2:v0.1.16-27`.
The following evidence tied its single EROFS layer to a signed dm-verity
mapping, independently of the audit count:

1. In the containerd journal, `Validated signed EROFS dm-verity materialization bundle`
   identified the image manifest and its referrer. The referrer's subject
   matched the platform-specific manifest, not the multi-platform index.
2. `Materialized signed EROFS tar-index layer` identified the source layer,
   signature digest and root hash. The layer matched the manifest, and the
   SHA-256 digest of the layer's signature file matched the PKCS#7 signature
   descriptor in the referrer.
3. The workload's overlay lower layer, not the pod sandbox, resolved to an
   active dm-verity device. Its root hash matched the logged hash and its
   table included `root_hash_sig_key_desc`.

This verifies the mounted layer's root-hash signature, not an OCI publisher
signature on the entire image. EROFS alone doesn't establish either.

## Host scripts and binaries

Node Problem Detector (NPD) ran from a system extension, but its plugins
ran from the host's `/etc` overlay. Verifying the NPD binary would not
verify those scripts.

| Source | Records | File or command |
|---|---:|---|
| NPD plugins | 238,476 | `check_scheduledevent.sh` (68,806), `check_scheduledevent_consolidated.sh` (60,705), `check_preempt.sh` (60,702) and other health checks (48,263) |
| CNI | 2,344 | `/opt/cni/bin/azure-vnet` (1,172 launch checks and 1,172 mappings) |
| AKS telemetry | 1,712 | `service-execution-telemetry.sh` |
| AKS log collection | 34 | `aks-log-collector.sh` |

## System extensions

These files matched system extension (sysext) devices. The signature on the
[base `/usr` filesystem](ipe.md#signed-usr-is-a-separate-check) does not
establish trust for files supplied by a separate extension.

| Extension | Records | File or command |
|---|---:|---|
| `containerd` | 28,772 | `/usr/bin/runc` (26,352), `containerd-shim-runc-v2` (1,870), `ctr` (392), `mkfs.erofs` (158) |
| `node-problem-detector-kubernetes` | 3,252 | `npd-log-counter` (3,246), `node-problem-detector` (4), `node-problem-detector-startup.sh` (2) |
| `kubectl` | 812 | `kubectl` |
| `oem-azure` | 456 | Python (444), `inotifywait` (8), `hypervkvpd` (4) |
| `ig` | 162 | `ig` (160), `import_gadgets.sh` (2) |
| `kubelet` | 8 | `kubelet` |
| `node-exporter-kubernetes` | 6 | `node-exporter` (4), `node-exporter-startup.sh` (2) |
| `aks-sysext`, `azure-acr-credential-provider` | 0 | Both were present, with no matched checks. |

## Unconfirmed file source

Leave a record unclassified when the evidence doesn't identify the backing
file. For example, the 13,944 checks of `/runc` are **not** part of the 26,352
sysext checks of `/usr/bin/runc`. Even the full path `/usr/bin/runc` had
another 238 records without a confirmed backing device.

Knowing the caller doesn't establish the file source. Of 8,456 checks
associated with `init-package-installer`, 3,584 had no confirmed file
source. They count toward the workload total but not the container layer
total.

## Runtime-generated code

In 4,099 mappings, `comm="grep"` and `ipe_hook=MMAP` referred to
`/memfd:sljit (deleted)`, not the `grep` executable. This is consistent with
a regular expression engine compiling a search pattern into machine code.
Process ancestry linked two mappings to `rsyslog-container`. The other
4,097 had no identified caller.

A [memory-backed file](https://man7.org/linux/man-pages/man2/memfd_create.2.html)
can remain open without a directory entry. The `(deleted)` suffix does not
mean someone removed `grep`. Signing the packaged binary does not cover
code generated later in memory.

## Coverage limits

- Retained audit coverage began about 17 seconds after each node booted,
  before the first observed container creation. The kernel audit loss
  counters increased by 30 across both nodes. These counters cover all
  audit types, so the number of missing IPE records is unknown.
- Temporary inspections overlapped 124,946 records. Overlap alone doesn't
  establish that the inspections caused them.
- When collection was delayed, retained journals covered the intervening
  time, but later pod snapshots could miss short-lived workloads. For 36
  container instances, no root mount survived for inspection.
