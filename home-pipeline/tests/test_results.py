"""Results-contract tests: shapes the phone parses, manifest
validation, atomic writes."""

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import results  # noqa: E402


class BuildResultTest(unittest.TestCase):
    def test_normalizes_segments(self):
        result = results.build_result("rec-1", [
            {"text": "  second  ", "start": 5.0, "end": 6.0,
             "speaker_id": 1},
            {"text": "first", "start": 0.0, "end": 1.25},
            {"text": "   ", "start": 2.0, "end": 3.0},
        ], model="large-v3")
        self.assertEqual(result["status"], "done")
        self.assertEqual(result["recording_id"], "rec-1")
        self.assertEqual(result["model"], "large-v3")
        segments = result["segments"]
        # Sorted by start, whitespace-only dropped, text stripped,
        # speaker defaulted, is_user defaulted.
        self.assertEqual([s["text"] for s in segments], ["first", "second"])
        self.assertEqual(segments[0]["speaker_id"], 0)
        self.assertEqual(segments[0]["is_user"], False)
        self.assertEqual(segments[1]["speaker_id"], 1)

    def test_file_names_match_the_app_contract(self):
        self.assertEqual(results.result_file_name("x"), "x.result.json")
        self.assertEqual(results.status_file_name("x"), "x.status.json")
        self.assertEqual(results.audio_file_name("x"), "x.age")
        self.assertEqual(results.manifest_file_name("x"), "x.json")


class BuildStatusTest(unittest.TestCase):
    def test_failure_carries_the_error(self):
        status = results.build_status("rec-1", "failed", error="boom",
                                      now_ms=123)
        self.assertEqual(status["state"], "failed")
        self.assertEqual(status["error"], "boom")
        self.assertEqual(status["updated_at_ms"], 123)

    def test_progress_status_has_no_error_key(self):
        status = results.build_status("rec-1", "transcribing", now_ms=1)
        self.assertNotIn("error", status)


class ManifestTest(unittest.TestCase):
    def _manifest(self, **overrides):
        base = {
            "version": 1,
            "recording_id": "rec-1",
            "recorded_at_ms": 1700000000000,
            "format": "opus-framed",
            "encryption": "age-x25519",
        }
        base.update(overrides)
        return json.dumps(base).encode()

    def test_valid_manifest_parses(self):
        manifest = results.parse_manifest(self._manifest())
        self.assertEqual(manifest["recording_id"], "rec-1")

    def test_missing_key_fails(self):
        raw = self._manifest()
        doc = json.loads(raw)
        del doc["encryption"]
        with self.assertRaises(ValueError):
            results.parse_manifest(json.dumps(doc).encode())

    def test_wrong_format_fails(self):
        with self.assertRaises(ValueError):
            results.parse_manifest(self._manifest(format="wav"))

    def test_wrong_encryption_fails(self):
        with self.assertRaises(ValueError):
            results.parse_manifest(self._manifest(encryption="none"))


class AtomicWriteTest(unittest.TestCase):
    def test_write_leaves_valid_json_and_no_temp(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "x.result.json"
            results.write_json_atomic(path, {"a": 1})
            self.assertEqual(json.loads(path.read_text()), {"a": 1})
            self.assertEqual(list(Path(tmp).glob("*.tmp")), [])


if __name__ == "__main__":
    unittest.main()
