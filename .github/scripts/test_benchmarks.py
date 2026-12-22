import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


SCRIPTS = Path(__file__).resolve().parent


def metric(**fields):
    return {
        "scenario": "scrollBurst__sdkCapture",
        "metric": "payload_gzip_bytes",
        "value": 1024,
        "run_id": "71",
        "platform": "android",
        "device_label": "Pixel",
        **fields,
    }


class Benchmarks(unittest.TestCase):
    def extract(self, log):
        return subprocess.run(
            [sys.executable, SCRIPTS / "extract_benchmark_results.py",
             "71", "android", "redfin", "30", "Pixel 5"],
            input=log, capture_output=True,
            env=dict(os.environ, PYTHONIOENCODING="utf-8:strict"),
        )

    def test_log_and_pulled_file_are_one_run(self):
        first = metric(suite_start_us=20, sample_index=1)
        second = metric(suite_start_us=20, sample_index=2)
        rows = [metric(), first, second, first, metric(suite_start_us=10),
                metric(suite_start_us=30, run_id="72")]
        log = "unrelated\nBENCHMARK_RESULT:{truncated\n" + "".join(
            f"flutter: BENCHMARK_RESULT:{json.dumps(row)}\n" for row in rows
        )
        result = self.extract(log.encode())
        self.assertEqual(result.returncode, 0, result.stderr)
        samples = [json.loads(line) for line in result.stdout.splitlines()]
        self.assertEqual(samples, [
            dict(row, device="redfin", api_level="30", device_label="Pixel 5")
            for row in (first, second)
        ])

    def test_legacy_sample_inside_a_binary_log(self):
        row = b"BENCHMARK_RESULT:" + json.dumps(metric(ts="2026-03-04")).encode()
        result = self.extract(row + b"\xfe\n" + row + b"\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["ts"], "2026-03-04")

    def test_only_stale_backup_fails(self):
        row = b"BENCHMARK_RESULT:" + json.dumps(metric(run_id="70")).encode()
        result = self.extract(row)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b"")
        self.assertIn(b"run 71", result.stderr)

    def report(self, *rows):
        with tempfile.TemporaryDirectory() as work:
            data = Path(work) / "device.jsonl"
            data.write_text("".join(json.dumps(row) + "\n" for row in rows))
            subprocess.run(
                ["dart", SCRIPTS / "parse_benchmark_results.dart", work],
                cwd=work, check=True, stdout=subprocess.PIPE,
            )
            return (Path(work) / "benchmark_summary.md").read_text()

    def test_large_matrix_fits_in_a_job_summary(self):
        # Raw measurements remain available as JSONL in the report artifact.
        summary = self.report(*[metric(branch="é" * 1000)] * 550)
        self.assertLessEqual(len(summary.encode()), 1024 * 1024)
        self.assertIn("| SDK + capture | - / 550.0 KiB |", summary)
        self.assertIn("JSONL", summary)
        self.assertIn("<details>", self.report(metric()))

    def test_gzip_only_attempts_are_summed_per_device(self):
        summary = self.report(metric(), metric(), metric(device_label="Tablet", value=512))
        self.assertIn("| SDK + capture | - / 2.0 KiB | - / 0.5 KiB |", summary)

    def test_incomplete_pairs_do_not_hide_data_or_crash(self):
        summary = self.report(metric(metric="payload_raw_bytes"), metric(platform="ios"))
        self.assertIn("| SDK + capture | 1.0 KiB / - |", summary)
        self.assertIn("| SDK + capture | - / 1.0 KiB |", summary)


class PubArchive(unittest.TestCase):
    def check_archive(self, listing):
        with tempfile.TemporaryDirectory() as work:
            flutter = Path(work) / "flutter"
            flutter.write_text('#!/bin/sh\n[ "$*" = "pub publish --dry-run" ] || exit 1\ncat\n')
            flutter.chmod(0o755)
            return subprocess.run(
                ["bash", SCRIPTS.parents[1] / "tool" / "check_pub_archive.sh"],
                env=dict(os.environ, PATH=work + os.pathsep + os.environ["PATH"]),
                input=listing, capture_output=True, text=True,
            )

    def test_long_archive_listing_cannot_hide_benchmark_files(self):
        # A match near the beginning used to close the pipe before printf
        # finished, making pipefail override grep's successful match.
        tail = "│   │   ├── checkout_recording_fixture.json (<1 KB)\n" * 4096
        for path in ("integration_test", "benchmark_harness_test.dart (4 KB)"):
            with self.subTest(path=path):
                result = self.check_archive(
                    f"├── example\n│   ├── {path}\n{tail}Total compressed archive size: 590 KB.\n"
                )
                self.assertEqual(result.returncode, 1)
                self.assertIn("what .pubignore should keep out", result.stderr)

    def test_example_widget_tests_are_allowed_within_the_size_limit(self):
        listing = "├── example\n│   ├── test\n│   │   └── widget_test.dart (1 KB)\n"
        result = self.check_archive(listing + "Total compressed archive size: 700 KB.\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.check_archive(listing + "Total compressed archive size: 701 KB.\n").returncode, 1)
        self.assertEqual(self.check_archive(listing).returncode, 1)


if __name__ == "__main__":
    unittest.main()
