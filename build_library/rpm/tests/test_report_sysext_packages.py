#!/usr/bin/env python3
# Copyright (c) Microsoft Corporation.
# Licensed under the MIT License.

import contextlib
import csv
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import report_image_packages as report


class SysextReportTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.base = report.Package("base-lib", "1", "1", "noarch", 100)
        self.tool = report.Package("tool", "1", "1", "x86_64", 20)
        self.service = report.Package("service", "1", "1", "x86_64", 30)
        self.packages = [self.base, self.tool, self.service]
        self.graph = {
            self.base.nvra: {self.tool.nvra, self.service.nvra},
            self.tool.nvra: set(),
            self.service.nvra: set(),
        }

    def run_report(self, inherited_tool=False):
        baseline = self.root / "base.txt"
        baseline.write_text("base-lib-1:1-1.noarch\n" + (self.tool.nvra + "\n" if inherited_tool else ""))
        policy = self.root / "policy.toml"
        policy.write_text(
            '[base-lib]\ndecision = "remove-top-level"\n'
            '[tool]\ndecision = "remove-top-level"\n'
            '[service]\ndecision = "keep"\nreason = "Guest service"\n'
        )
        with (
            patch.object(report, "native_architecture", return_value="x86_64"),
            patch.object(report, "native_tools", return_value=("rpm", "dnf5")),
            patch.object(report, "validate_current_paths",
                         return_value=(self.root, self.root / "work", self.root / "out")),
            patch.object(report, "current_image_snapshot",
                         return_value=contextlib.nullcontext((self.root, {}))),
            patch.object(report, "query_database", return_value=(self.packages, self.graph, "x86_64")),
            patch.object(report, "validate_removal") as validate,
            contextlib.redirect_stdout(io.StringIO()),
            contextlib.redirect_stderr(io.StringIO()) as stderr,
        ):
            report.main([
                "--build-hook", "--root-dir", str(self.root),
                "--work-dir", str(self.root / "work"), "--output-dir", str(self.root / "out"),
                "--package-decisions-file", str(policy),
                "--sysext-base-packages-file", str(baseline),
            ])
        return validate, stderr.getvalue()

    def test_scopes_reports_but_checks_combined_database(self):
        validate, stderr = self.run_report()
        self.assertEqual(validate.call_args.args[0], ["tool"])
        with (self.root / "out/package-decisions.csv").open(newline="") as stream:
            rows = list(csv.DictReader(stream))
        self.assertEqual({row["NVRA"] for row in rows}, {self.tool.nvra, self.service.nvra})
        self.assertEqual((self.root / "out/packages-selected-for-removal.txt").read_text(), "tool\n")
        provenance = json.loads((self.root / "out/package-decisions-provenance.json").read_text())
        self.assertEqual(provenance["sysext_base"]["protected_package_names"], ["base-lib"])
        self.assertEqual(provenance["decisions"], {"service": "keep", "tool": "remove-top-level"})
        self.assertNotIn("base-lib", stderr)

    def test_inherited_removal_candidate_is_never_selected(self):
        validate, _ = self.run_report(inherited_tool=True)
        validate.assert_not_called()
        self.assertEqual((self.root / "out/packages-selected-for-removal.txt").read_text(), "")
        with (self.root / "out/package-decisions.csv").open(newline="") as stream:
            self.assertEqual([row["NVRA"] for row in csv.DictReader(stream)], [self.service.nvra])

    def test_containerd_policy_accepts_installed_runtime_packages(self):
        policy = Path(__file__).resolve().parents[3] / "acl/package-decisions-sysext-containerd.toml"
        decisions, _ = report.load_decision_files([policy])
        for architecture in ("x86_64", "aarch64"):
            packages = [self.base] + [
                report.Package(name, version, release, architecture, 1)
                for name, version, release in (
                    ("containerd2", "2.3.7", "3.azl3"),
                    ("runc", "1.4.4", "1.azl3"),
                    ("erofs-utils", "1.8.5", "3.azl3"),
                    ("xxhash-libs", "0.8.2", "2.azl3"),
                )
            ]
            with (
                self.subTest(architecture=architecture),
                patch.object(report, "current_image_snapshot",
                             return_value=contextlib.nullcontext((self.root, {}))),
                patch.object(report, "query_database",
                             return_value=(packages, {p.nvra: set() for p in packages}, architecture)),
                contextlib.redirect_stdout(io.StringIO()),
            ):
                report.collect_current_inventory(
                    self.root, self.root / "work", "rpm", "dnf5", "dnf5", decisions,
                    require_all_policy_packages=True, sysext_base_inventory=self.base.nvra + "\n",
                )
                with (
                    patch.object(report, "query_database",
                                 return_value=([p for p in packages if p.name != "runc"], {}, architecture)),
                    self.assertRaisesRegex(report.InventoryError, "not installed in the image: runc"),
                ):
                    report.collect_current_inventory(
                        self.root, self.root / "work", "rpm", "dnf5", "dnf5", decisions,
                        require_all_policy_packages=True, sysext_base_inventory=self.base.nvra + "\n",
                    )

    def test_changed_base_is_rejected_before_removal_validation(self):
        with (
            patch.object(report, "current_image_snapshot",
                         return_value=contextlib.nullcontext((self.root, {}))),
            patch.object(report, "query_database", return_value=(self.packages, self.graph, "x86_64")),
            patch.object(report, "validate_removal") as validate,
            self.assertRaisesRegex(report.InventoryError, "not in image inventory"),
        ):
            report.collect_current_inventory(
                self.root, self.root / "work", "rpm", "dnf5", "dnf5",
                {"tool": report.Decision.REMOVE_TOP_LEVEL},
                require_all_policy_packages=True, sysext_base_inventory="base-lib-2-1.noarch\n",
            )
        validate.assert_not_called()

    def test_base_reverse_dependency_still_blocks_extension_removal(self):
        graph = {
            self.base.nvra: set(),
            self.tool.nvra: {self.base.nvra},
            self.service.nvra: set(),
        }
        with self.assertRaisesRegex(report.InventoryError, "retained or undecided dependents"):
            report.report_dependents(
                self.packages, graph, {"tool": report.Decision.REMOVE_DEPENDENCY},
            )

    def test_malformed_baseline_cannot_bypass_package_protection(self):
        for inventory in ("", "No data available\n", " tool-1-1.x86_64\n", "tool-1-1.x86_64\n\n"):
            with self.subTest(inventory=inventory), self.assertRaises(report.InventoryError):
                report.sysext_base_package_names(inventory)


if __name__ == "__main__":
    unittest.main()
