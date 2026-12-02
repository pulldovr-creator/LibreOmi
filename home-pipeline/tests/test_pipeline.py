"""The folder state machine, end to end over local folders standing
in for Drive: pull, process, upload, cleanup, crash recovery."""

import json
import shutil
import sys
import tempfile
import unittest
import wave
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import framing  # noqa: E402
import pipeline  # noqa: E402
import results  # noqa: E402
import transcribe as transcribe_mod  # noqa: E402


class FakeCommands(pipeline.Commands):
    """Drive as two local folders; 'encryption' as a wrapper the
    fake decrypt strips."""

    def __init__(self, remote_drop: Path, remote_results: Path):
        self.remote_drop = remote_drop
        self.remote_results = remote_results

    def pull_folder(self, remote_folder: str, local_dir: Path) -> None:
        local_dir.mkdir(parents=True, exist_ok=True)
        for path in self.remote_drop.iterdir():
            shutil.copy2(path, local_dir / path.name)

    def list_remote(self, remote_folder: str) -> list[str]:
        return sorted(p.name for p in self.remote_results.iterdir())

    def upload_file(self, local_path: Path, remote_folder: str) -> None:
        shutil.copy2(local_path, self.remote_results / local_path.name)

    def delete_remote(self, remote_folder: str, name: str) -> None:
        (self.remote_drop / name).unlink(missing_ok=True)

    def decrypt(self, encrypted: Path, out: Path) -> None:
        data = encrypted.read_bytes()
        if not (data.startswith(b"AGE[") and data.endswith(b"]")):
            raise ValueError("not a fake-age file")
        out.write_bytes(data[4:-1])


def fake_decode(framed_bytes: bytes, wav_path: Path,
                ffmpeg: str = "ffmpeg") -> Path:
    """Stands in for the Opus decode: validates the framing parses,
    writes a real (silent) WAV of matching packet count."""
    packets = framing.parse_framed(framed_bytes)
    with wave.open(str(wav_path), "wb") as wav:
        wav.setnchannels(1)
        wav.setsampwidth(2)
        wav.setframerate(16000)
        wav.writeframes(b"\x00\x00" * 160 * max(1, len(packets)))
    return wav_path


class PipelineRunTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.remote_drop = self.tmp / "remote-drop"
        self.remote_results = self.tmp / "remote-results"
        self.remote_drop.mkdir()
        self.remote_results.mkdir()
        self.cmds = FakeCommands(self.remote_drop, self.remote_results)
        self.config = dict(pipeline.DEFAULT_CONFIG)
        self.config["work_dir"] = str(self.tmp / "work")
        self.transcribe_calls = []
        self.segments = [{"text": "hello home", "start": 0.0, "end": 1.0}]

        original_transcribe = transcribe_mod.transcribe_wav
        original_decode = framing.decode_framed_to_wav

        def fake_transcribe(wav_path, model_name, language=None):
            self.transcribe_calls.append(wav_path)
            return list(self.segments)

        transcribe_mod.transcribe_wav = fake_transcribe
        framing.decode_framed_to_wav = fake_decode
        self.addCleanup(setattr, transcribe_mod, "transcribe_wav",
                        original_transcribe)
        self.addCleanup(setattr, framing, "decode_framed_to_wav",
                        original_decode)

    def seed_drop(self, recording_id: str, with_audio: bool = True):
        manifest = {
            "version": 1,
            "recording_id": recording_id,
            "recorded_at_ms": 1700000000000,
            "duration_seconds": 3.0,
            "format": "opus-framed",
            "sample_rate": 16000,
            "channels": 1,
            "encryption": "age-x25519",
        }
        (self.remote_drop / f"{recording_id}.json").write_text(
            json.dumps(manifest))
        if with_audio:
            framed = b"\x04\x00\x00\x00" + b"\xf8\x00\x00\x00"
            (self.remote_drop / f"{recording_id}.age").write_bytes(
                b"AGE[" + framed + b"]")

    def run_pipeline(self):
        return pipeline.run_once(
            self.config, self.cmds,
            diarizer=transcribe_mod.NullDiarizer())

    def test_full_pass(self):
        self.seed_drop("rec-1")
        summary = self.run_pipeline()
        self.assertEqual(summary["done"], 1)
        result = json.loads(
            (self.remote_results / "rec-1.result.json").read_text())
        self.assertEqual(result["status"], "done")
        self.assertEqual(result["segments"][0]["text"], "hello home")
        self.assertEqual(result["segments"][0]["speaker_id"], 0)
        status = json.loads(
            (self.remote_results / "rec-1.status.json").read_text())
        self.assertEqual(status["state"], "done")
        # Retention rule: the drop pair is gone once the outcome is up.
        self.assertEqual(list(self.remote_drop.iterdir()), [])

    def test_result_already_uploaded_is_cleanup_only(self):
        self.seed_drop("rec-1")
        (self.remote_results / "rec-1.result.json").write_text("{}")
        summary = self.run_pipeline()
        self.assertEqual(summary["cleaned"], 1)
        self.assertEqual(self.transcribe_calls, [])
        self.assertEqual(list(self.remote_drop.iterdir()), [])

    def test_incomplete_pair_waits(self):
        self.seed_drop("rec-1", with_audio=False)
        summary = self.run_pipeline()
        self.assertEqual(summary["waiting"], 1)
        self.assertEqual(summary["done"], 0)
        self.assertEqual(self.transcribe_calls, [])
        # The lone manifest stays in the drop for a later run.
        self.assertEqual(len(list(self.remote_drop.iterdir())), 1)

    def test_no_speech_is_a_failed_status_and_a_cleaned_drop(self):
        self.seed_drop("rec-1")
        self.segments = []
        summary = self.run_pipeline()
        self.assertEqual(summary["failed"], 1)
        status = json.loads(
            (self.remote_results / "rec-1.status.json").read_text())
        self.assertEqual(status["state"], "failed")
        self.assertIn("no speech", status["error"])
        self.assertFalse((self.remote_results / "rec-1.result.json").exists())
        self.assertEqual(list(self.remote_drop.iterdir()), [])

    def test_bad_manifest_fails_the_recording_not_the_run(self):
        self.seed_drop("rec-1")
        self.seed_drop("rec-2")
        (self.remote_drop / "rec-1.json").write_text(
            json.dumps({"recording_id": "rec-1"}))
        summary = self.run_pipeline()
        self.assertEqual(summary["failed"], 1)
        self.assertEqual(summary["done"], 1)
        status = json.loads(
            (self.remote_results / "rec-1.status.json").read_text())
        self.assertEqual(status["state"], "failed")


class NextActionTest(unittest.TestCase):
    def test_the_four_cases(self):
        self.assertEqual(
            pipeline.next_action(drop_pair_present=True,
                                 outcome_already_uploaded=False),
            pipeline.ACTION_PROCESS)
        self.assertEqual(
            pipeline.next_action(drop_pair_present=True,
                                 outcome_already_uploaded=True),
            pipeline.ACTION_CLEANUP_ONLY)
        self.assertEqual(
            pipeline.next_action(drop_pair_present=False,
                                 outcome_already_uploaded=True),
            pipeline.ACTION_SKIP)
        self.assertEqual(
            pipeline.next_action(drop_pair_present=False,
                                 outcome_already_uploaded=False),
            pipeline.ACTION_SKIP)


class DiscoverTest(unittest.TestCase):
    def test_complete_and_incomplete_split(self):
        with tempfile.TemporaryDirectory() as tmp:
            drop = Path(tmp)
            (drop / "a.json").write_text("{}")
            (drop / "a.age").write_bytes(b"x")
            (drop / "b.json").write_text("{}")
            (drop / "c.age").write_bytes(b"x")
            complete, incomplete = pipeline.discover_recordings(drop)
            self.assertEqual(complete, ["a"])
            self.assertEqual(incomplete, ["b", "c"])


if __name__ == "__main__":
    unittest.main()
