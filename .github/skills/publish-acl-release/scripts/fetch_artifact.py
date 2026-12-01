#!/usr/bin/env python3
"""Download small release-evidence files, never a whole PipelineArtifact. Output is PRIVATE."""

import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import sys

from verify_release import read_json, selected_component


def evidence_component(filename):
    if filename in {"acl_production_image_packages.txt", "package-manifest.spdx.json",
                    ".acl_production_image_manifest_packages.tmp"}:
        return "os"
    if filename.startswith("package-manifest.") and filename.endswith(".spdx.json"):
        component = filename[len("package-manifest."):-len(".spdx.json")]
    elif filename.startswith(".") and filename.endswith("_manifest_packages.tmp"):
        component = filename[1:-len("_manifest_packages.tmp")]
    elif filename.endswith("_packages.txt"):
        component = filename[:-len("_packages.txt")]
    else:
        return None
    return component if selected_component(component) else None


def file_id(value):
    if not isinstance(value, str) or not re.fullmatch(r"[a-fA-F0-9]{66}", value):
        raise ValueError("expected a PipelineArtifact blob ID")
    return value


def select_files(manifest, max_file_bytes, max_total_bytes):
    if manifest.get("manifestFormat") != "1.1.0" or manifest.get("manifestReferences"):
        raise ValueError("unsupported or referenced artifact manifest; file inventory is incomplete")
    selected, paths, total = [], set(), 0
    for item in manifest["items"]:
        raw_path = item["path"]
        if not isinstance(raw_path, str) or not raw_path.startswith("/"):
            raise ValueError("expected an absolute artifact-relative path")
        path = PurePosixPath(raw_path)
        if ("\\" in raw_path or any(part in {"", ".", ".."} for part in raw_path[1:].split("/"))
                or any(":" in part for part in path.parts[1:])):
            raise ValueError("unsafe artifact-relative path")
        key = raw_path.casefold()
        if key in paths:
            raise ValueError("duplicate or case-colliding artifact path")
        paths.add(key)
        component = evidence_component(path.name)
        if component is None:
            continue
        blob = item["blob"]
        size = blob["size"]
        if type(size) is not int or size < 0 or size > max_file_bytes:
            raise ValueError(f"{path.name}: evidence file exceeds the size limit or has invalid size")
        total += size
        if total > max_total_bytes:
            raise ValueError("selected evidence exceeds the total download limit")
        selected.append({"artifact_path": raw_path, "component": component,
                         "file_id": file_id(blob["id"]), "size": size})
    return sorted(selected, key=lambda entry: entry["artifact_path"])


def invoke(az, organization, project, build_id, artifact_name, destination, blob_id=None):
    query = [f"artifactName={artifact_name}"]
    if blob_id is not None:
        query += [f"fileId={file_id(blob_id)}", "fileName=evidence"]
    command = [az, "devops", "invoke", "--organization", organization,
               "--area", "build", "--resource", "artifacts", "--http-method", "GET",
               "--route-parameters", f"project={project}", f"buildId={build_id}",
               "--query-parameters", *query, "--api-version", "7.1",
               "--out-file", str(destination), "--only-show-errors"]
    result = subprocess.run(command, capture_output=True, encoding="utf-8", errors="replace")
    if result.returncode:
        raise ValueError(f"Azure artifact read failed ({result.returncode}): {result.stderr.strip()}")


def fetch(organization, project, build_id, artifact_name, output, max_file_bytes, max_total_bytes):
    if not re.fullmatch(r"https://dev\.azure\.com/[A-Za-z0-9-]+/?", organization):
        raise ValueError("organization must be an HTTPS dev.azure.com organization URL")
    for value in (project, artifact_name):
        if not re.fullmatch(r"[A-Za-z0-9_.-]+", value):
            raise ValueError("project/artifact name must use letters, digits, dot, underscore or hyphen")
    if build_id < 1 or min(max_file_bytes, max_total_bytes) < 1:
        raise ValueError("build ID and size limits must be positive")
    if output.resolve().is_relative_to(Path(__file__).resolve().parents[4]):
        raise ValueError("private release evidence must be saved outside the source checkout")
    az = shutil.which("az")
    if not az:
        raise ValueError("Azure CLI with the azure-devops extension is required")
    output.mkdir(parents=True, exist_ok=False)
    metadata = output / "artifact.private.json"
    invoke(az, organization, project, build_id, artifact_name, metadata)
    artifact = read_json(metadata)
    if artifact["name"] != artifact_name or artifact["resource"]["type"] != "PipelineArtifact":
        raise ValueError("response is not the selected PipelineArtifact")
    index = output / "file-index.private.json"
    invoke(az, organization, project, build_id, artifact_name, index,
           file_id(artifact["resource"]["data"]))
    files = select_files(read_json(index), max_file_bytes, max_total_bytes)
    for number, item in enumerate(files):
        # Do not let server paths become filesystem paths or command arguments.
        destination = output / f"{number:03d}-{PurePosixPath(item['artifact_path']).name}"
        invoke(az, organization, project, build_id, artifact_name, destination, item["file_id"])
        if destination.stat().st_size != item["size"]:
            raise ValueError(f"{destination.name}: downloaded size differs from the artifact index")
        item.update(path=str(destination.resolve()),
                    sha256=hashlib.sha256(destination.read_bytes()).hexdigest())
    return {"organization": organization, "project": project, "build_id": build_id,
            "artifact": artifact_name, "artifact_id": artifact["id"],
            "file_index_sha256": hashlib.sha256(index.read_bytes()).hexdigest(),
            "files": files, "publication_provenance_verified": False}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--organization", required=True)
    parser.add_argument("--project", required=True)
    parser.add_argument("--build-id", type=int, required=True)
    parser.add_argument("--artifact-name", required=True)
    parser.add_argument("--output-directory", type=Path, required=True)
    parser.add_argument("--max-file-bytes", type=int, default=16 * 1024 * 1024)
    parser.add_argument("--max-total-bytes", type=int, default=64 * 1024 * 1024)
    args = parser.parse_args()
    try:
        result = fetch(args.organization, args.project, args.build_id, args.artifact_name,
                       args.output_directory, args.max_file_bytes, args.max_total_bytes)
        print(json.dumps(result, indent=2, sort_keys=True))
        return 0
    except (OSError, ValueError, KeyError, TypeError) as error:
        print(f"release evidence download failed: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
