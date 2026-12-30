"""Round-trip publishing data through the command that writes the manifest."""

import json
from pathlib import Path
import subprocess
import sys
import tomllib
import unittest


WRITER = Path(__file__).resolve().parents[1] / "scripts" / "toml.py"


class ManifestTest(unittest.TestCase):
    def test_sibling_names_survive_a_manifest_rewrite(self):
        document = {
            "package": [{
                "name": "demo",
                "siblings": {"lib.ui": "v1.2.3", "café": "v4", "tool/cli": "v5"},
                "allow_stale": False,
            }],
        }
        result = subprocess.run(
            [sys.executable, WRITER, "write", "--bare"],
            input=json.dumps(document), text=True, capture_output=True, check=True,
        )
        self.assertEqual(tomllib.loads(result.stdout), document)
