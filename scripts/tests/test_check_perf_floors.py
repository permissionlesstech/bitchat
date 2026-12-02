from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
SCRIPT = REPOSITORY_ROOT / "scripts/check-perf-floors.sh"


class CheckPerfFloorsTests(unittest.TestCase):
    def run_gate(self, output_path: Path, floors_path: Path, env_extra: dict[str, str] | None = None):
        env = os.environ.copy()
        env.pop("BITCHAT_SKIP_PERF_BASELINES", None)
        env.pop("BITCHAT_ALLOW_EMPTY_PERF", None)
        env["BITCHAT_PERF_GATE_ATTEMPTS"] = "1"
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["bash", str(SCRIPT), str(output_path), str(floors_path)],
            capture_output=True,
            text=True,
            env=env,
            check=False,
        )

    def test_fails_closed_when_output_file_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            floors = Path(tmp) / "floors.json"
            floors.write_text(json.dumps({"floors": {"demo.metric": 100}}), encoding="utf-8")
            missing = Path(tmp) / "missing.log"
            res = self.run_gate(missing, floors)
            self.assertEqual(res.returncode, 2)
            self.assertIn("refusing to fail open", res.stderr)

            allowed = self.run_gate(missing, floors, {"BITCHAT_ALLOW_EMPTY_PERF": "1"})
            self.assertEqual(allowed.returncode, 0)

    def test_fails_closed_when_no_perf_lines_present(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            floors = Path(tmp) / "floors.json"
            floors.write_text(json.dumps({"floors": {"demo.metric": 100}}), encoding="utf-8")
            log = Path(tmp) / "empty.log"
            log.write_text("Test Suite passed with 0 PERF output\n", encoding="utf-8")
            res = self.run_gate(log, floors)
            self.assertEqual(res.returncode, 2)
            self.assertIn("refusing to fail open", res.stderr)

    def test_passes_when_above_floor_and_fails_when_below_or_missing_metric(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            floors = Path(tmp) / "floors.json"
            floors.write_text(json.dumps({"floors": {"a.fast": 100, "b.fast": 50}}), encoding="utf-8")

            ok_log = Path(tmp) / "ok.log"
            ok_log.write_text("PERF[a.fast]: 250 ops/sec\nPERF[b.fast]: 80 ops/sec\n", encoding="utf-8")
            self.assertEqual(self.run_gate(ok_log, floors).returncode, 0)

            low_log = Path(tmp) / "low.log"
            low_log.write_text("PERF[a.fast]: 50 ops/sec\nPERF[b.fast]: 80 ops/sec\n", encoding="utf-8")
            self.assertEqual(self.run_gate(low_log, floors).returncode, 1)

            dropped_log = Path(tmp) / "dropped.log"
            dropped_log.write_text("PERF[a.fast]: 250 ops/sec\n", encoding="utf-8")
            self.assertEqual(self.run_gate(dropped_log, floors).returncode, 3)


if __name__ == "__main__":
    unittest.main()
