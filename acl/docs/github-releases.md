# GitHub releases for Azure Container Linux

The [publish-acl-release skill](../../.github/skills/publish-acl-release/SKILL.md)
helps a maintainer draft and publish a GitHub Release for each **published
image version**. A new image version still needs a release when it reuses an
earlier ACL source commit. The skill is a review procedure, not an automatic
release workflow: it does not publish on merge or on a schedule.

## Before starting

- From the published image's release record, copy the **publisher pipeline
  run URL**. Supply that link to the skill; it resolves the image version
  and ACL source commit from the run and its linked producer records. You
  need not provide both manually. Identify the intended release branch if
  the records cannot establish it.
- Have access to the exact AMD64 and ARM64 build/publisher records and
  shipped-image artifacts, including package os-manifests where available.
  Keep restricted build evidence outside this public repository.
- Authenticate `gh` to the GitHub account authorized to publish releases in
  `microsoft/azure-container-linux`. Use Git, Python, and `mdformat` to
  inspect the source range and format the draft. Missing evidence is a reason
  to stop or disclose uncertainty, not to invent release facts.

## Prepare and review

Ask a Copilot agent with this repository checked out:

> Use the publish-acl-release skill to prepare a GitHub Release draft for
> the published image associated with publisher run `<publisher run URL>`.
> Resolve and verify its version and ACL source commit from the run and
> linked producer records.
> Do not create a tag or release. Put the public draft and private evidence
> note outside the repository and show me both for review.

The publisher run URL belongs in the private evidence note, **not** in the
public release body. A successful run by itself is not proof of publication;
if the agent cannot confirm the shipped record, provide that record for
review rather than guessing.
The agent verifies the publication, source pins, version, last shipped
baseline, and package evidence before drafting. If there is no established
shipped baseline, choose one explicitly or approve an **initial release**
with no release-to-release comparison. An initial release may summarize a
clearly labeled source-development range, but must not present it as a
comparison between shipped versions. If the preceding shipped publication
cannot be resolved from the available records, provide its publisher run
link rather than guessing a baseline.

Review the draft's changes, packages for both architectures, missing
coverage, compare link, full PR/commit inventory, and any thanks to external
contributors. The public file must not contain private build records or
restricted links. The separate evidence note contains provenance and
uncertainties for the maintainer; **do not commit or publish it**.
Edit the draft directly if needed. Preparing or reviewing it does not
authorize publication.

## Publish after approval

In a later turn, explicitly approve the **reviewed draft file, version,
shipped baseline (or initial release), and target SHA**, for example:

> I approve publishing the reviewed file `<draft path>` as version
> `<version>` for target `<full SHA>`, compared with shipped version
> `<baseline version>`. Use the publish-acl-release skill.

For an initial release, replace the baseline clause with "initial release:
no prior shipped baseline." The agent rechecks the publication and the
reviewed file, then creates the release with `gh release create` at the
approved commit, and verifies its tag and body. If the facts or draft have
changed materially, review and approve the revised version first. Do not
approve a draft solely because its source commit matches a shipped build:
the release identifies a specific **image version**, not just source code.

The skill does not create a PR. Propose changes to the skill or this guide
through a normal PR against `aclmain`; publishing a release remains a
separate, explicit maintainer action.

## Executable verification

The skill invokes
[verify_release.py](../../.github/skills/publish-acl-release/scripts/verify_release.py)
for deterministic checks. It requires Python 3.10+ and Git, with no third-party
Python dependencies. Run the examples from the repository root. All commands
are read-only with respect to the repository, tags, releases, and input evidence;
they never fetch, switch branches, or publish. Redirect their JSON output into
the local **private evidence directory**, outside the checkout.

Exit codes are **0** for a completed comparison/accounting check, **1** for
incomplete package coverage or failed commit accounting, and **2** for invalid
input or command failure (including Git errors). Package changes and cross-arch
differences do not themselves cause failure. Exit 0 does **not** establish that
the artifacts shipped, that the inventory lists every shipped sysext, that the
packages have a particular origin, or that publication is approved.

### Package inventories and comparisons

Prepare one JSON inventory for each confirmed publication. This minimal
example includes the two OS images; add **every selected Azure sysext** from
the publication's artifact inventory as its own entry. The supported components
are `os`, `containerd`, individual `nvidia-*` names, and `oem-azure`. Other
components (including `docker`, `lisa-testing`, and QEMU companions) are rejected.
Do not filter package names within selected manifests.

```json
{
  "image": "azure",
  "artifacts": [
    {
      "architecture": "AMD64",
      "component": "os",
      "status": "available",
      "artifact": "<exact published producer artifact identity>",
      "path": "amd64/package-manifest.spdx.json",
      "provenance": "final-manifest",
      "evidence": "<private record connecting this final manifest to the publication>"
    },
    {
      "architecture": "ARM64",
      "component": "os",
      "status": "available",
      "artifact": "<exact published producer artifact identity>",
      "path": "arm64/package-manifest.spdx.json",
      "provenance": "final-manifest",
      "evidence": "<private record connecting this final manifest to the publication>"
    }
  ]
}
```

Paths are absolute or relative to the inventory file. Use the actual final
`package-manifest.spdx.json` or `package-manifest.<sysext>.spdx.json`, not a
filesystem-scanned SBOM or a pre-cleanup RPM listing. The parser accepts the
SPDX 2.2/2.3 RPM purls emitted by the manifest generator, checks names,
architectures and EVRs against `versionInfo`, and rejects unsupported evidence.
The inventory's provenance/evidence fields are **maintainer-verified assertions**,
not facts the tool can independently authenticate.

For unavailable evidence, use an entry with `architecture`, `component`,
`"status": "unavailable"` and a nonempty `reason`; omit `path`. Use
`"status": "not-built"` and a reason only for a verified unbuilt/unshipped
component/architecture, not for missing evidence. Both OS architectures are
required and cannot be `not-built`. A component present on only one side of
a comparison must have an explicit entry on the other side. A missing entry or
an unavailable manifest yields `unverified`, **not** package additions/removals
or "no changes." Sysexts omitted from both inventories cannot be detected:
verify the inventories against the publication records before running.

If final manifests are unavailable, the skill permits only **exact final
manifest-generation inputs verified as consumed by the pinned build**.
For a verified `container-manifest-2` input, convert it locally with the existing
generator, using the confirmed artifact identity/version and creation epoch:

```powershell
python build_library/rpm/generate_package_manifest.py --packages-file <verified-final-input> --manifest-file <local-derived.spdx.json> --manifest-name <artifact-name> --manifest-version <version> --created-epoch <epoch>
```

Use `"provenance": "verified-final-inputs"` and record the original input
path/digest, pinned code, and consumption evidence in `evidence` and the private
note. This conversion is not extraction from a shipped image; disclose the
indirect inventory provenance publicly. If consumption cannot be verified,
mark the component `unavailable`. Final Azure images have no rpmdb:
finalization writes the os-manifest after package cleanup, then deletes `/var`.

```powershell
python .github/skills/publish-acl-release/scripts/verify_release.py packages --baseline <baseline-inventory.json> --target <target-inventory.json> > <private-package-diff.json>
python .github/skills/publish-acl-release/scripts/verify_release.py parity --inventory <target-inventory.json> > <private-architecture-diff.json>
```

The first command compares each architecture/component independently, retaining
full RPM epoch/version/release and RPM architecture identities. Absent and
explicit zero epochs compare equally. Document metadata, the described SPDX
root, and `gpg-pubkey` entries are ignored. Distinct installed versions are
preserved; repeated identical NEVRAs are counted in `duplicate_entries` and
deduplicated, not mistaken for additional installed versions. Exact unchanged
identities are matched first. Remaining versions are paired oldest-first using
RPM ordering (including numeric segments, `~`, and `^`); excess versions are
additions/removals. RPM-equivalent spellings use a textual ordering tie-breaker
so the output is reproducible across processes. This pairing describes an inventory delta,
**not** the package manager's actual upgrade transaction. RPM-equivalent but
differently spelled EVRs are labeled `equivalent`, not upgrades/downgrades.

The output includes per-manifest SHA-256 digests, paths, unique package counts,
artifact/provenance evidence, coverage, and sorted changes. It distinguishes
verified component additions/removals, unchanged components, and missing evidence.
Use these results for the public component subsections, coalescing matching
transitions across architectures only within the same component. Do not copy
the raw JSON into public notes: paths, artifact identities, and evidence can
be private.

`parity` compares package name/EVR sets between AMD64 and ARM64, ignoring RPM
architecture suffixes only in this cross-architecture view. It reports all
differences for review and explicitly distinguishes verified
architecture-specific component availability. It does not decide which
package differences are expected, prove equal image contents, or infer CVEs.

### Complete commit accounting

After fetching the relevant public refs without changing the working tree:

```powershell
python .github/skills/publish-acl-release/scripts/verify_release.py commits --repository <checkout> --baseline <baseline> --target <target> > <private-commits.json>
```

The command resolves tags/refs to full commit SHAs, requires ancestry and a
non-shallow checkout, enumerates the complete `baseline..target` range, and
cross-checks `git rev-list --count`. It includes merges, side-branch commits,
reverts, direct commits, full commit bodies, parent SHAs, and first-parent
file changes (without rename detection). Equal endpoints produce an honest
zero-commit range. Invalid/divergent refs fail, rather than producing an empty
inventory. It does not choose a shipped baseline. For an approved initial
release, use only its approved, clearly labeled source-development range;
if no such range was chosen, the comparison is not applicable.

Use the skill's paginated GitHub commit-to-PR lookups to verify each association
and merged PR's authorship, body, and changed files. Create a private JSON
ledger grouping commits by verified public PR or direct commit:

```json
{
  "entries": [
    {
      "reference": "https://github.com/microsoft/azure-container-linux/pull/123",
      "commits": ["<full SHA belonging to this PR>", "<another full SHA in this PR>"]
    },
    {
      "reference": "https://github.com/microsoft/azure-container-linux/commit/<full SHA>",
      "commits": ["<same full SHA>"]
    }
  ]
}
```

```powershell
python .github/skills/publish-acl-release/scripts/verify_release.py commits --repository <checkout> --baseline <baseline> --target <target> --accounting <private-accounting.json> --notes <public-draft.md> > <private-accounting-result.json>
```

Every inventoried SHA must appear exactly once, with no out-of-range SHAs.
Each ledger entry's canonical public PR/commit URL must occur as a Markdown
link in a single-line bullet under `## Pull requests and commits`. References
in that section must also appear in the ledger, without repeated public
references or repeated ledger entries for one reference. Direct
commit URLs must match their ledger SHA. Empty ranges use `"entries": []`.

The checker deliberately accepts a **restricted Markdown grammar**, not
arbitrary rendered Markdown. Use exactly one top-level
`## Pull requests and commits` heading. The inventory ends at the next
level-one or level-two heading (or end of file). Within it, use unindented,
single-line `- ` bullets with plain-text descriptions and nonempty inline
links such as `[PR #123](https://github.com/microsoft/azure-container-linux/pull/123)`.
Each bullet must contain at least one canonical public ACL PR/commit link;
multiple distinct links in a bullet are supported. Both directions of
accounting use the same parsed destinations. Plain introductory paragraphs
and an optional inline ACL `/compare/` link are supported, but source links
must be in inventory bullets. Other link destinations, bare URLs, images,
reference-style links, inline code, escapes, nested lists, and task checkboxes
are unsupported in this section and fail accounting rather than being ignored.

To keep headings and bullets unambiguously visible, the **entire public
draft** must be free of HTML (including HTML comments), angle-bracket autolinks,
backslash escapes, reference-link definitions, and fenced/indented code blocks.
Outside the inventory section, single-backtick code spans are supported only
when opened and closed on the same line, for example package names/versions
in **Packages**. Unsupported syntax or duplicate inventory headings produces
explicit accounting errors and exit **1**, never `complete: true`.
These restrictions apply only to the public release draft, not this guide,
the PR description, or the separate private evidence note. If a reviewed
draft needs reformatting to pass, preserve its substantive edits and obtain
renewed approval before publication.

The tool checks exact ledger coverage and reference presence, **not** the
truth of PR membership, affiliation, prose, or links' network availability.
Those remain evidence-based agent/maintainer checks. Repeat these commands
against the reviewed files before publishing, without regenerating the draft.

### Testing the tooling

```powershell
python -m unittest discover -s .github/skills/publish-acl-release/scripts -p "test_*.py" -v
```

The tests use temporary Git repositories and manifests from the existing
generator; they do not need build credentials or release permissions. The
`Release verification tooling` GitHub workflow runs them on relevant PRs and
changes to `aclmain`. Image builds and runtime behavior are unaffected.
