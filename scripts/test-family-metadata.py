#!/usr/bin/env python3

"""Check the package metadata rendered by the family build script."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class FamilyMetadata(unittest.TestCase):
    def render(self, group, registry):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            cli = work / "crossplane"
            cli.write_text(
                """#!/usr/bin/env python3
import os
from pathlib import Path
import sys

root = Path(sys.argv[sys.argv.index("--package-root") + 1])
Path(os.environ["METADATA_FILE"]).write_text((root / "crossplane.yaml").read_text())
"""
            )
            cli.chmod(0o700)
            metadata = work / "metadata.yaml"
            env = dict(
                os.environ,
                PACKAGE_REGISTRY=registry,
                PACKAGE_SOURCE="https://github.com/hops-ops/provider-upjet-cloudflare",
                METADATA_FILE=str(metadata),
            )
            subprocess.run(
                [
                    "bash", str(ROOT / "scripts/build-family.sh"), group, "v2.999.0",
                    str(work), str(cli), "build-registry", "amd64", "linux_amd64",
                ],
                check=True,
                capture_output=True,
                env=env,
            )
            return metadata.read_text()

    def test_release_inventory_matches_all_crd_groups(self):
        groups = subprocess.check_output(
            ["make", "-s", "--no-print-directory", "print.family.groups"],
            cwd=ROOT, text=True,
        ).splitlines()
        crd_groups = {
            crd.name.partition("upjet-cloudflare.")[0].rstrip(".") or "config"
            for crd in (ROOT / "package" / "crds").glob("*.yaml")
        }
        self.assertEqual(len(groups), len(set(groups)))
        self.assertIn("config", groups)
        self.assertEqual(set(groups), crd_groups)

    def test_subproviders_depend_on_family_from_same_registry(self):
        for registry in ("ghcr.io/hops-ops", "ecr.example/hops-e2e/123"):
            with self.subTest(registry=registry):
                metadata = self.render("workers", registry)
                self.assertIn(f"provider: {registry}/provider-family-cloudflare", metadata)
                self.assertIn('version: ">= v2.999.0"', metadata)
                self.assertIn("pkg.crossplane.io/provider-family: provider-family-cloudflare", metadata)
                self.assertIn("https://github.com/hops-ops/provider-upjet-cloudflare", metadata)

    def test_family_does_not_depend_on_itself(self):
        metadata = self.render("config", "ghcr.io/hops-ops")
        self.assertIn("name: provider-family-cloudflare", metadata)
        self.assertNotIn("dependsOn:", metadata)


if __name__ == "__main__":
    unittest.main()
