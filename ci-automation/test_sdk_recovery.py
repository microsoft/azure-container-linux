"""Exercise run_sdk_container's recovery path without a registry or a Docker daemon."""

import gzip
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
IMAGE = "ghcr.io/flatcar/flatcar-sdk-all:4459.0.0"
PAYLOAD = b"complete test image\n" * 100


class RecoveryTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for path in ("run_sdk_container", "sdk_lib/sdk_container_common.sh",
                     "ci-automation/ci-config.env", "ci-automation/ci_automation_common.sh",
                     "sdk_container/.repo/manifests/version.txt"):
            target = self.root / path
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / path, target)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.command("git", 'echo stable-4459.0.0')
        self.command("sleep", ':')
        self.command("docker", '''
echo "$*" >> docker.calls
case "$1" in
    pull) [[ $MODE == registry ]] ;;
    load) cat > loaded; [[ $MODE != load-fails ]] || exit 47 ;;
    images)
        if [[ -f loaded && $MODE != wrong-image && $2 == "$IMAGE" ]]; then echo "$IMAGE"; fi ;;
esac
''')
        self.command("curl", '''
for url; do :; done
name=${url##*/}
out=$name
while (($#)); do
    if [[ $1 == --output ]]; then out=$2; shift; fi
    shift
done
echo "$url" >> curl.calls
if [[ $url == https://bincache.* || ( $MODE == legacy && $name == *.zst ) ]]; then
    printf 404; exit 22
fi
case "$name" in
    *.DIGESTS)
        if [[ $MODE == missing-digest ]]; then printf 404; exit 22; fi
        hash=$(sha512sum "$archive" | cut -d' ' -f1)
        [[ $MODE != wrong-digest ]] || hash=$(printf '%0128d' 0)
        printf '# SHA512 HASH\\n%s  %s\\n' "$hash" "${name%.DIGESTS}" > "$out" ;;
    *)
        if [[ -s $out ]]; then echo 'partial file reused' >&2; exit 23; fi
        if [[ $MODE == reset || ( $MODE == recover && ! -f attempted ) ]]; then
            touch attempted; head -c 8 "$archive" > "$out"; printf 200; exit 92
        fi
        cp "$archive" "$out" ;;
esac
printf 200
''')
        self.archive = self.root / "source"
        self.archive.write_bytes(subprocess.check_output(["zstd", "-qc"], input=PAYLOAD))

    def command(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/bash\n" + body + "\n")
        path.chmod(0o755)

    def run_case(self, mode, rc):
        proc = subprocess.run(
            ["bash", "./run_sdk_container", "-U", "--", "hostname"], cwd=self.root,
            env={"PATH": f"{self.bin}:{os.defpath}", "HOME": str(self.root),
                 "IMAGE": IMAGE, "MODE": mode, "archive": str(self.archive)},
            capture_output=True, text=True, timeout=15)
        self.assertEqual(proc.returncode, rc, proc.stderr)
        self.assertFalse(list(self.root.glob(".buildcache.*")), "temporary download left behind")
        docker = (self.root / "docker.calls").read_text().splitlines()
        self.assertEqual(docker.count("pull " + IMAGE), 1)
        creates = [c for c in docker if c.startswith("create ")]
        if rc:
            self.assertFalse(creates)
        else:
            self.assertEqual(len(creates), 1)
            self.assertIn("--pull=never", creates[0].split())
            if mode != "registry":
                self.assertEqual((self.root / "loaded").read_bytes(), PAYLOAD)
        curl = self.root / "curl.calls"
        return docker, curl.read_text().splitlines() if curl.exists() else []

    def test_registry_success_skips_recovery(self):
        docker, urls = self.run_case("registry", 0)
        self.assertNotIn("load", docker)
        self.assertFalse(urls)

    def test_persistent_reset(self):
        docker, urls = self.run_case("reset", 92)
        self.assertNotIn("load", docker)
        self.assertEqual(len(urls), 4)  # cache 404, three mirror attempts
        self.assertEqual(urls[1:], [urls[1]] * 3)

    def test_retry_uses_only_complete_file(self):
        docker, urls = self.run_case("recover", 0)
        self.assertEqual(docker.count("load"), 1)
        self.assertEqual(len(urls), 4)  # cache 404, mirror reset, success, digest

    def test_bad_digest(self):
        docker, _ = self.run_case("wrong-digest", 1)
        self.assertNotIn("load", docker)

    def test_missing_digest(self):
        docker, urls = self.run_case("missing-digest", 1)
        self.assertNotIn("load", docker)
        self.assertFalse(any(".tar.gz" in u for u in urls))

    def test_truncated_frame_even_with_matching_digest(self):
        self.archive.write_bytes(self.archive.read_bytes()[:-2])
        docker, _ = self.run_case("corrupt", 1)
        self.assertNotIn("load", docker)

    def test_docker_load_error_is_preserved(self):
        docker, _ = self.run_case("load-fails", 47)
        self.assertEqual(docker.count("load"), 1)

    def test_wrong_image(self):
        self.run_case("wrong-image", 1)

    def test_legacy_gzip_after_two_404s(self):
        self.archive.write_bytes(gzip.compress(PAYLOAD))
        docker, urls = self.run_case("legacy", 0)
        self.assertEqual(docker.count("load"), 1)
        self.assertTrue(urls[-1].endswith(".tar.gz.DIGESTS"))


if __name__ == "__main__":
    unittest.main()
