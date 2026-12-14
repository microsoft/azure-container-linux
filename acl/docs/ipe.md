# Integrity Policy Enforcement (IPE)

This guide is for Azure Container Linux (ACL) users and operators enabling,
verifying, or troubleshooting IPE audit mode on Azure VMs and AKS nodes.

**Audit mode logs policy denials without blocking execution. Enforcing mode
is not supported by the current ACL integration.** Enabling audit also changes
containerd's configuration.

## Before you begin

| Requirement | Details |
|---|---|
| Image | Azure Unified Kernel Image (UKI) with an IPE-enabled kernel and a signed policy bound to the UKI |
| Trust | Kernel trust for the policy signer and any required root-hash signer |
| Runtime | containerd with EROFS and dm-verity referrer support |
| Access | Azure CLI access to the VM or AKS pool, and root access to the node |

Use Bash, Azure CLI, and `jq`; for AKS, also use `kubectl` with the target
cluster's kubeconfig. Run diagnostics as root on the node. On AKS, if
authorized to create a privileged debug pod, run from your workstation:

```bash
kubectl get nodes -o wide
read -rp 'Affected node name: ' NODE
kubectl debug "node/$NODE" -it --profile=sysadmin \
  --image=mcr.microsoft.com/azurelinux/busybox:1.36 -- chroot /host /bin/bash
```

This opens a node shell, not a shell in the workload. When done, `exit` and
delete only the debug pod named by `kubectl debug`, in the namespace where
you created it. See the [AKS node-access guide](https://learn.microsoft.com/azure/aks/node-access).

This integration supports Azure UKI images, not GRUB, QEMU, or ACL-T images.

IPE complements, rather than replaces, other protections:

- Secure Boot verifies boot components.
- dm-verity checks filesystem blocks against a root hash. A verified signature
  lets IPE trust that hash.
- SELinux controls what processes can access.
- IPE checks whether files used for execution are trusted.

Test images require trust in their test-signing certificates. Do not turn off
Secure Boot or bypass required root signatures to work around errors.

## Policy and packaging

The current [policy source](../../build_library/rpm/additional_files/ipe/acl-ipe-boot-policy.pol)
is:

```text
policy_name=acl_ipe_boot_policy policy_version=0.0.1

DEFAULT action=ALLOW

DEFAULT op=EXECUTE action=DENY
op=EXECUTE boot_verified=TRUE action=ALLOW
op=EXECUTE dmverity_signature=TRUE action=ALLOW
```

Execution is denied unless the file comes from the boot-verified initramfs or
a dm-verity volume with a verified root-hash signature. Executable memory
mappings are checked too. Other IPE operations default to ALLOW. In audit
mode, DENY decisions are logged, not blocked.

The policy ships as a **signed file alongside the UKI**, called a policy
credential. The UKI contains the kernel, early-boot filesystem (initramfs),
and kernel command line.

| Stage | Policy location |
|---|---|
| Source | `build_library/rpm/additional_files/ipe/acl-ipe-boot-policy.pol` |
| Build staging | `${BUILD_DIR}/acl-ipe-policy/acl-ipe-policy.p7b.cred` |
| EFI System Partition (ESP) | `EFI/Linux/<uki>.efi.extra.d/acl-ipe-policy.p7b.cred` |
| Initramfs | `/.extra/credentials/acl-ipe-policy.p7b.cred`, exposed by systemd-stub |
| Loaded kernel state | `/sys/kernel/security/ipe/policies/acl_ipe_boot_policy/` |

The signed file uses CMS/PKCS#7, which packages the policy and signature
together. The signed UKI command line records the file's SHA-256 as
`acl.ipe.policy_sha256=<hash>`. The loader checks this hash; the kernel
separately checks the signature. IPE-capable builds start with a test-signed
policy. For an `esrp` candidate, the production publisher replaces that policy
with the production-signed credential and updates the hash in the UKI.
It rejects `ephemeral` IPE bundles.
See the [build guide](BUILD_RPM_IMAGE_README.md#phase-3-build-the-image) for
builder and signing options.

After boot, read the loaded policy at
`/sys/kernel/security/ipe/policies/acl_ipe_boot_policy/policy`.
The policy and `/usr` root hash use separate signatures.

## Loading and activation during boot

Dracut includes `acl-ipe-load.service` and `/usr/bin/acl-ipe-load` in the
initramfs. The IPE loader runs before SELinux policy loading and installs
containerd's profile drop-in. Containerd starts later, during normal host
boot, using the selected profile.

On Azure, the [loader](../../build_library/rpm/additional_files/dracut-acl-ipe-load/acl-ipe-load.sh):

1. Checks the policy file and compares its SHA-256 with the hash in the UKI
   command line.
2. Checks that the kernel's IPE interface is available and stops if a policy
   is already loaded.
3. Writes the signed credential to `/sys/kernel/security/ipe/new_policy`.
   The kernel validates and loads it. **Loaded does not mean active.**
4. Reads the `ipe` entry of the `acl-node-security-profile` tag from the Azure
   Instance Metadata Service (IMDS).
5. For `ipe=audit`, sets `enforce=0`, sets the policy's `active=1`, verifies
   activation, and installs the containerd drop-in.

With `ipe=disabled` or `ipe=off`, a valid policy is loaded but remains
inactive. A missing or unrecognized IPE setting, or unavailable IMDS, does not
activate it. `ipe=enforcing` is rejected as unsupported and leaves it inactive.

Validation or loading errors are logged and skip activation without blocking
boot. Installing the containerd drop-in can fail **after** activation. Check
the kernel's `active` and `enforce` files, not whether the loader service is
running or stopped.

The mode is selected **at boot**. Changing the tag does not change a running
node's policy state or containerd configuration.

## Containerd configuration in audit mode

When IPE audit is activated, containerd uses the EROFS profile. EROFS is a
read-only filesystem used for container layers. The profile also enables
discovery of dm-verity metadata for signed layers.

An audit record can still say `dev="overlay"`: the container sees a merged
filesystem, while IPE checks the backing file for dm-verity trust. ACL can
also overlay the node's `/etc` and extend `/usr` with [system extensions](sysexts.md).
The word `overlay` identifies neither a container nor a signature.

The startup sequence is:

1. The IPE loader installs a systemd drop-in at
   `/run/systemd/system/containerd.service.d/90-acl-profile.conf`.
2. Before containerd starts, a profile selector combines the existing base
   config with `/usr/share/containerd/acl-erofs.toml`.
3. The selector writes `/run/containerd/acl-config.toml`, and containerd starts
   with `--config /run/containerd/acl-config.toml`.

**The base config is not overwritten.** The generated file imports it and adds
the IPE profile's overrides. On AKS, the base config is normally
`/etc/containerd/config.toml`.

The [IPE profile](../../build_library/rpm/additional_files/containerd2/containerd-acl-erofs.toml)
sets:

| Setting | Audit-mode value | Purpose |
|---|---|---|
| Container image snapshotter | `erofs` | Use EROFS for container layers |
| `enable_dmverity_referrers` | `true` | Find the dm-verity metadata used to verify signed layers |
| `ovl_mount_options` | `['context="system_u:object_r:container_file_t:s0"']` | Apply a fallback SELinux file label to the entire container mount, overriding individual file labels |
| Diff plugin order | `["erofs", "walking"]` | Try the EROFS diff plugin before the general-purpose walking plugin |

The mount label is not an IPE trust setting. It is a fallback for AKS with
CRI SELinux labeling disabled, not an option to combine with a per-workload
mount context supplied by CRI.

After IPE is disabled and the node reboots, the drop-in is no longer installed.
Containerd uses the base config directly, normally with `overlayfs` on AKS.

If containerd lacks the required support or the settings conflict, the selector
can fall back to the base config. It logs a warning and only allows this
fallback when IPE's `enforce` setting is `0`. IPE audit stays active, but the
signed EROFS profile is not enabled. If that setting is not `0` or cannot be
read, the selector fails and containerd does not start.

See [Containerd verification](#containerd) to check the running configuration.

## Enable or disable audit

Set the `acl-node-security-profile` tag to `ipe=audit` to enable audit, or
`ipe=disabled` to disable it. **Restart the node for the change to take effect.**

Keep any other entries in the profile. For example, change
`selinux=permissive,ipe=disabled` to `selinux=permissive,ipe=audit`.

### AKS

Update the **node pool's** tags, not the cluster's tags. First check the
existing tags:

```bash
SUB="<subscription-id>"
RG="<cluster-resource-group>"
CLUSTER="<cluster-name>"
POOL="<node-pool-name>"

az aks nodepool show --subscription "$SUB" -g "$RG" \
  --cluster-name "$CLUSTER" -n "$POOL" --query tags -o json
```

**`--tags` replaces all pool tags.** Add every existing tag you want to keep
to the command below, and retain other entries in the security profile:

```bash
az aks nodepool update --subscription "$SUB" -g "$RG" \
  --cluster-name "$CLUSTER" -n "$POOL" \
  --tags "acl-node-security-profile=ipe=audit"
```

Repeat for each pool that needs the change.

### Standalone Azure VM

Check the current tags, then update the profile. `Merge` keeps other VM tags,
but you must still retain other entries within `acl-node-security-profile`:

```bash
VM_ID="<full-vm-resource-id>"
az vm show --ids "$VM_ID" --query tags -o json
```

```bash
az tag update --resource-id "$VM_ID" --operation Merge \
  --tags "acl-node-security-profile=ipe=audit"
```

For either deployment, use `ipe=disabled` in the same command to turn audit off.

### Confirm the tag

Wait for the update to complete, then confirm the node sees the new IMDS tag:

```bash
curl --fail --silent --show-error --noproxy '*' \
  --connect-timeout 3 --max-time 20 -H Metadata:true \
  'http://169.254.169.254/metadata/instance/compute/tagsList?api-version=2021-02-01' |
  jq '.[] | select(.name == "acl-node-security-profile")'
```

## Restart and verify each affected node

For a standalone VM, follow your usual restart procedure, then verify IPE.
For AKS, provide spare capacity to move pods while respecting
PodDisruptionBudgets (PDBs), which limit how many pods can be unavailable.
A single-node cluster may need a temporary second node.

1. Select one node and obtain its Azure identity:

   ```bash
   NODE="<node-name>"
   kubectl get node "$NODE" -o jsonpath='{.spec.providerID}{"\n"}'
   ```

   Derive `NODE_RG`, `VMSS`, and `INSTANCE` from that provider ID, and confirm
   its subscription matches `SUB`. Do not guess an instance number.

2. Record its boot ID, drain it, and restart only that instance:

   ```bash
   BEFORE="$(kubectl get node "$NODE" -o jsonpath='{.status.nodeInfo.bootID}')" &&
   test -n "$BEFORE" &&
   kubectl drain "$NODE" --ignore-daemonsets --timeout=15m &&
   az vmss restart --subscription "$SUB" -g "$NODE_RG" \
     -n "$VMSS" --instance-ids "$INSTANCE"
   ```

   If drain fails, stop and resolve the blocker. Do not use `--force` or
   `--disable-eviction`. Pods with `emptyDir` storage may need
   `--delete-emptydir-data`; **review that data and approve its deletion
   before adding the flag**. DaemonSet pods stay on the node.

3. Wait until this returns a **different, nonempty** ID from `BEFORE`:

   ```bash
   kubectl get node "$NODE" -o jsonpath='{.status.nodeInfo.bootID}{"\n"}'
   ```

   Then wait for readiness:

   ```bash
   kubectl wait --for=condition=Ready "node/$NODE" --timeout=10m
   ```

4. Verify IPE and containerd as described below before `kubectl uncordon "$NODE"`.
   Check workload and system-pod health before moving to the next node.
   If verification fails, leave the node cordoned and investigate.

This is a manual drain and VMSS restart, not an AKS-managed upgrade. Repeat
it for each node: nodes can run different modes until all have restarted.

## Verify effective state

On the node, check the security modules and loaded policy.
`/sys/kernel/security` exposes the kernel's security state:

```bash
cat /sys/kernel/security/lsm
findmnt /sys/kernel/security
IPE=/sys/kernel/security/ipe
ls "$IPE/policies"
cat "$IPE/policies/acl_ipe_boot_policy/policy"
cat "$IPE/policies/acl_ipe_boot_policy/active"; echo
cat "$IPE/enforce"; echo
journalctl -b -u acl-ipe-load.service --no-pager
```

| State | Policy | `active` | `enforce` |
|---|---|---|---|
| Audit working | Expected policy loaded | `1` | `0` |
| Disabled | Loaded but inactive | `0` | May be `1`; check which policy is active |
| Missing or rejected policy | Not loaded | Unavailable | Does not prove IPE is working |

If other policies appear under `policies/`, check their `active` files too.
SELinux is independent: `cat /sys/fs/selinux/enforce` returns `1` when
SELinux is enforcing. It is possible to have SELinux enforcing and **no
active IPE policy**. An empty log query does not establish either mode.

### Containerd

Check which configuration containerd is running:

```bash
systemctl is-active containerd
PID="$(systemctl show containerd -p MainPID --value)"
tr '\0' ' ' < "/proc/$PID/cmdline"; echo
```

For the [audit profile](#containerd-configuration-in-audit-mode), expect
`--config /run/containerd/acl-config.toml`. Show its settings without printing
registry credentials:

```bash
containerd --config /run/containerd/acl-config.toml config dump |
  grep -E 'snapshotter =|enable_dmverity_referrers =|ovl_mount_options =|default ='
```

Compare the values with the [profile table](#containerd-configuration-in-audit-mode),
including the `container_file_t` mount context. If they differ, check the
containerd logs for a profile fallback and verify workload health.

### Audit events

**A `DENY` record is not necessarily a failed command.** On the
[node that logged it](#before-you-begin), find the event at the time of the
incident. For a recent incident, start with the current boot and last five
minutes. For an older one, use `journalctl --list-boots --utc` and set `boot`,
`since`, and `until` to the retained boot ID and incident times in UTC.

```bash
boot=$(tr -d '-' </proc/sys/kernel/random/boot_id)
since='5 minutes ago'; until='now'   # Or absolute times, e.g. '2026-11-27 05:10:00 UTC'
journalctl --boot="$boot" --utc --since="$since" --until="$until" \
  _TRANSPORT=audit _AUDIT_TYPE=1420 --grep='action=DENY' \
  -o verbose --output-fields=_HOSTNAME,_BOOT_ID,_AUDIT_ID,MESSAGE --no-pager
```

#### Did the operation fail?

Linux writes separate records for **what IPE decided** (`IPE_ACCESS`) and
**what the kernel actually did** (`SYSCALL`). Find the entry at the incident
time and copy its `_AUDIT_ID` (not the `pid` inside `MESSAGE`). This command
shows the records that Linux grouped under that ID:

```bash
read -rp 'Number after _AUDIT_ID=: ' id
if [[ $id =~ ^[0-9]+$ ]]; then
  journalctl --boot="$boot" _TRANSPORT=audit "_AUDIT_ID=$id" \
    _AUDIT_TYPE=1420 _AUDIT_TYPE=1300 _AUDIT_TYPE=1400 -o cat --no-pager
else
  echo 'Enter only the digits after _AUDIT_ID= and retry.' >&2
fi
```

For example, audit ID `71827` returned these records for one attempt to
start `sleep` (unrelated fields omitted):

```text
IPE_ACCESS ... enforcing=0 pid=107667 comm="sh" path="/usr/bin/sleep" dev="overlay" ino=622066 rule="DEFAULT op=EXECUTE action=DENY"
SYSCALL ... success=yes exit=0 ... pid=107667 ... comm="sleep" ...
```

**The shell started `sleep` successfully.** The first line says IPE would
deny that file but was only auditing (`enforcing=0`). The second says the
start succeeded (`success=yes`); it does not tell us whether `sleep` later
finished successfully. If you see `success=no`, the call failed. Look in
that same output for a SELinux `AVC` with `denied` and `permissive=0` before
attributing the failure to SELinux. Without a matching `SYSCALL`, the
outcome is unknown.

#### Did the denial come from the node or a container?

To identify the workload, use **`pid=107667` from the same record**. While
that process was alive, two node lookups answered two different questions:

| Question | Where to look | Result for this event |
|---|---|---|
| Who ran it? | `/proc/107667/cgroup` identifies the process's group. For a `kubepods` group, match its pod UID to `/var/log/pods/`. | Pod `kube-system/azuresecuritylinuxagent-hw2s8`. |
| Which `sleep` did it use? | Compare `/usr/bin/sleep` on the node with `/proc/107667/root/usr/bin/sleep`, the same path as the process saw it. | The pod's inode (file number) was **622066**, matching the event. The node's was **737** on a different device. |

This event was for **the pod's copy**. Neither the path nor `dev="overlay"`
alone tells you that. A host service can use an overlay, and a pod can mount
a host file.

For a worked example, see [Classify IPE audit denials on AKS](ipe-audit-example.md).
It shows how to distinguish container layers, host scripts, system extensions
and runtime-generated code, and when to leave the file's origin unknown.

<details>
<summary>Run the workload and file lookups for your event</summary>

Run this block in the node shell where you set `boot`, using the timestamp,
PID and path from **your** event. It skips the file lookup if `path=?` and
stops if the process exited or its PID was reused.

```bash
(
  stop() { echo "Stop: $*; live attribution is unknown." >&2; exit 1; }
  [[ -n ${boot:-} && $boot == "$(tr -d '-' </proc/sys/kernel/random/boot_id)" ]] || stop 'not the current boot'
  read -rp 'Event timestamp including date and UTC: ' at
  read -rp 'Event PID, digits only: ' pid
  read -rp 'Event path without quotes (or ?): ' path
  [[ $pid =~ ^[1-9][0-9]*$ ]] || stop 'invalid PID'
  [[ $path == /* || $path == '?' ]] || stop 'expected an absolute path or ?'
  [[ -n $at ]] || stop 'missing timestamp'
  export LC_ALL=C TZ=UTC
  event_s=$(date -d "$at" +%s) || stop 'invalid timestamp'
  cd -- "/proc/$pid" || stop 'PID has exited'
  start=$(ps -p "$pid" -o lstart=) || stop 'PID has exited'
  start_s=$(date -d "$start" +%s) || stop 'cannot read process start'
  (( start_s <= event_s )) || stop 'PID started after the event'

  cg=$(cat cgroup) || stop 'process ended during lookup'
  printf 'Control group: %s\n' "$cg"
  uid=$(sed -nE 's/.*pod([0-9a-f]{8}([-_][0-9a-f]{4}){3}[-_][0-9a-f]{12}).*/\1/p' <<<"$cg" | tr '_' '-')
  if [[ -n $uid ]]; then
    find /var/log/pods -mindepth 1 -maxdepth 1 -type d -name "*_$uid" -printf '%f\n'
  fi
  if [[ $path != '?' ]]; then
    stat -Lc 'device=%d inode=%i %n' -- "$path" "./root$path"
    findmnt -T "$path" -o TARGET,SOURCE,FSTYPE
    findmnt -N "$pid" -T "$path" -o TARGET,SOURCE,FSTYPE
  fi
  [[ . -ef /proc/$pid ]] || stop 'PID changed or exited; discard the live results'
)
```

- **Workload:** `kubepods` identifies a pod; the directory name gives
  `<namespace>_<pod-name>_<pod-uid>`. `system.slice/<name>.service` identifies
  a host service. If no pod name matches, don't guess from the process name.
- **File:** First match the process-view inode to the event's `ino` and check
  that its mount fits `dev` (`overlay` is not the numeric device from `stat`).
  Then compare device **and** inode in both views. If both match, the same
  file is visible in both. If the file changed or PID reuse in the same second
  cannot be ruled out (`ps` reports whole seconds), leave the origin unknown.

</details>

**If the PID is gone or the event is from an earlier boot**, use workload
evidence saved at that time. The syscall's parent PID (`ppid`) can identify
the launcher, not necessarily the file its child saw. Without that evidence,
leave the origin unknown. To catch a **new** occurrence, run
`journalctl -b --utc -f -n 0 --grep='ipe_op=.*action=DENY' -o verbose`
in a second node shell and use the new event's own timestamp and PID.

### Signed `/usr` is a separate check

```bash
findmnt -T /usr -o SOURCE,FSTYPE,OPTIONS
dmsetup table usr
dmsetup status usr
```

For a signed-root image, check for `root_hash_sig_key_desc` in the `/usr`
mapping. A `V` status reports valid dm-verity state; it does not prove that
a root signature or IPE policy is active.

Turning IPE off does **not** remove a required root-hash signature. Missing or
invalid required signatures can prevent boot even with `ipe=disabled`.

## Troubleshooting and limits

| Symptom | Check and action |
|---|---|
| Audit tag set, no policy | Check that the image includes IPE, then check the UKI policy hash and loader errors. Tags do not install a policy. |
| Policy loaded but inactive | Check the IMDS tag and boot ID. A missing tag, IMDS failure, unsupported mode, or pending restart can explain this. |
| Loader stopped, but policy active | Normal for a boot-time service. Check the policy's `active` file and global `enforce` value. |
| Incident missing from the structured audit query | Search all journal transports for the same boot and window: `journalctl --boot="$boot" --utc --since="$since" --until="$until" --grep='ipe_op=.*action=DENY' --no-pager`. A kernel copy may lack `_AUDIT_ID`; don't infer the syscall outcome from its PID alone. To check whether logging works now, [generate a known audit event](testing.md#generate-a-known-ipe-audit-event). |
| `path=? dev=? ino=?` | There is no backing file to match. Identify the workload by PID; [anonymous executable memory](https://docs.kernel.org/admin-guide/LSM/ipe.html#known-limitations) can produce this result. |
| Audit active, containerd uses base config | Check profile-selection logs and the running config. A fallback does not enable the signed EROFS profile. |
| A `/usr/...` path appears in a denial | First [identify which filesystem the process saw](#did-the-denial-come-from-the-node-or-a-container). For a host file, `systemd-sysext status` lists active extensions. A signed base `/usr` does not cover files supplied by unsigned extensions. If the file is from the base image, [check the root signature](#signed-usr-is-a-separate-check). |
| Node does not boot | Check boot logs for root-signature errors. Use the image's recovery or replacement procedure; turning off IPE does not bypass required root signatures. |
| Drain stalls | Check PDBs, replacement pods, spare capacity, and local data. Do not force eviction. |

These checks cover audit mode, not enforcing mode, signed-container
verification, or OS updates and rollback. Do not edit signed policy or UKI
files on a node.
