# Classify IPE audit denials on AKS

**Count audit records separately from failed commands.** In this example,
IPE logged 104,662 denials with `enforcing=0`. IPE did not block those
operations. To find out whether a particular call succeeded, check the
[matching syscall record](ipe.md#did-the-operation-fail).

The sample covers three Azure Container Linux nodes on AKS image
`AKSAzureLinux-aclgen2TL-202612.02.0` from 20:30 to 20:50 UTC on December 14,
2026. It counts only native journal records (`_TRANSPORT=audit`), not kernel
copies. The counts illustrate one workload mix, not expected rates for AKS.

## What generated the records?

Each record appears in one row. A launch check (`BPRM_CHECK`) and an
executable memory mapping (`MMAP`) are different checks. Starting one program
can generate both, plus a mapping for each library it loads.

| Source | Launch checks | Memory mappings | Total | Share |
|---|---:|---:|---:|---:|
| [Container layers](#container-layers) | 15,972 | 80,140 | 96,112 | 91.83% |
| [Host scripts and binaries](#host-scripts-and-binaries) | 7,143 | 24 | 7,167 | 6.85% |
| [System extensions](#system-extensions) | 400 | 444 | 844 | 0.81% |
| [Known caller, unknown file source](#known-caller-unknown-file-source) | 187 | 232 | 419 | 0.40% |
| [Runtime-generated code](#runtime-generated-code) | 0 | 120 | 120 | 0.11% |
| **Total** | **23,702** | **80,960** | **104,662** | **100%** |

To [identify the workload and file](ipe.md#did-the-denial-come-from-the-node-or-a-container),
check both the process and its view of the filesystem. In this sample,
several containers shared the same `curl` path and inode. Neither identified
the caller. Matching the audit ID to the `PATH` record for the loader gave
a device number to compare with the container's root mount. The audit device
uses hexadecimal (`00:258`); `/proc/<pid>/mountinfo` uses decimal (`0:600`).
Process ancestry and control groups provided a separate check where available.

## Container layers

Three Azure Security Linux Agent containers accounted for **85.4% of all
records**. For example, `scheduled-events-watcher` launched `curl` and
`sleep` 1,774 times each. Their executable and library mappings brought the
total to 40,800 records.

| Container | Records | Observed activity |
|---|---:|---|
| `scheduled-events-watcher` | 40,800 | `curl` and `sleep` |
| `azsecpack-disk-cleanup` | 28,173 | `sleep`, `cat`, `find`, `du` and `awk` |
| `azsecpack-cleanup-sidecar` | 20,402 | `sleep`, `nsenter` and `awk` |
| `azfilesrefresh` | 3,360 | `azfilesauthmanager` starting Python through `env` |
| `kube-proxy` | 1,925 | `iptables` and `ip6tables` through `xtables-nft-multi` |
| `rsyslog-container` | 420 | 60 shell launches and their mappings |
| `azsecd-container` | 420 | 60 shell launches and their mappings |
| `mdsdmgr-container` | 420 | 60 shell launches and their mappings |
| `stale-pod-cleanup` (likely) | 192 | Shell and cleanup commands during two job starts |

The three sets of 60 shell launches matched the cadence of one-minute
liveness probes. The two cleanup jobs had exited before inspection. Their
attribution is based on timing, not a surviving container mount.

The matching files in running containers came from loop-backed EROFS layers
without active signed dm-verity mappings. **This describes runtime verification,
not whether the publisher signed the image.** Check the layers on your node
rather than inferring trust from an image tag.

<details>
<summary>Image references for the containers in this sample</summary>

All references below are relative to `mcr.microsoft.com/`.

| Image | Containers |
|---|---|
| `microsoft.azuresecuritylinuxagent/containerimages/azsecpack-azl3-image:1.0.036274-f9aa818b` | `scheduled-events-watcher`, `azsecpack-disk-cleanup`, `azsecpack-cleanup-sidecar`, `rsyslog-container`, `azsecd-container`, `stale-pod-cleanup` |
| `oss/v2/kubernetes-csi/azurefile-csi:v1.35.11-21` | `azfilesrefresh` |
| `oss/v2/kubernetes/kube-proxy:v1.36.5-19` | `kube-proxy` |
| `geneva/mdsd:recommended` | `mdsdmgr-container` |

</details>

**Startup can look different.** A separate boot capture on December 9 showed
nine `jq` launches per node. The first on each node occurred within one second
of the Azure Security Linux Agent's `init-package-installer` starting. Its
script uses `jq` to parse node metadata. That makes it a likely caller, but
the capture lacked a direct process-to-container match. No `jq` launches
appeared in the 20-minute sample above.

## Host scripts and binaries

Node Problem Detector (NPD) ran from a system extension, but its plugins
ran from the host's `/etc` overlay. Verifying the NPD binary would not
verify these separate scripts.

| Source | Records | File or command |
|---|---:|---|
| NPD plugin | 2,040 | `check_scheduledevent.sh` |
| NPD plugin | 1,800 | `check_preempt.sh` |
| NPD plugin | 1,800 | `check_scheduledevent_consolidated.sh` |
| Other NPD plugins | 1,425 | Kubelet, runtime, network and other node checks |
| AKS telemetry | 52 | `/opt/scripts/service-execution-telemetry.sh` |
| CNI binaries under `/opt/cni/bin` | 48 | `azure-vnet`, `loopback` and `portmap` (16 each) |
| AKS log collection | 2 | `/opt/azure/containers/aks-log-collector.sh` |

## System extensions

These files matched system extension (sysext) devices. The signature on the
[base `/usr` filesystem](ipe.md#signed-usr-is-a-separate-check) does not
establish trust for files supplied by a separate extension.

| Extension | Records | File or command |
|---|---:|---|
| `containerd` | 676 | `/usr/bin/runc` (664) and `containerd-shim-runc-v2` (12) |
| `node-problem-detector-kubernetes` | 96 | `npd-log-counter` |
| `oem-azure` | 48 | Python (4) and its libraries (44) during AKS log collection |
| `kubectl` | 24 | `kubectl` |

## Known caller, unknown file source

Process ancestry identified the callers below, but the recorded files could
not be matched to a specific mount. These records are separate from the
confirmed container and sysext rows above.

| Caller | Records | Why the source remains unknown |
|---|---:|---|
| `containerd.service` | 368 | `runc` re-executed as `/runc`. Its inode matched `/usr/bin/runc`, but the device was not confirmed. |
| `azsecd-container` | 51 | The paths and inodes for `openssl` (30) and `azsecd` (21) did not match the live container roots inspected later. |

## Runtime-generated code

In 120 records, `comm="grep"` and `ipe_hook=MMAP` referred to
`/memfd:sljit (deleted)`, not the `grep` executable. This is consistent with
a regular expression engine compiling a search pattern into machine code at
runtime. The parent workload was not identified.

A [memory-backed file](https://man7.org/linux/man-pages/man2/memfd_create.2.html)
can remain open without a directory entry. The `(deleted)` suffix does not
mean someone removed `grep`. Signing the packaged binary does not cover
code generated later in memory.
