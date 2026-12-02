"""The home transcription puller: Drive drop in, results out.

One run:

1. Pull the drop folder (rclone) into a local staging dir.
2. For each complete pair (manifest `<id>.json` + audio `<id>.age`):
   decrypt with the rig's age identity, decode the framed Opus to
   WAV, transcribe locally, and upload the result (or a failure
   status) to the results folder.
3. Clean the drop: a recording's pair is deleted from Drive once its
   outcome — result or failure status — is uploaded. If the outcome
   cannot be uploaded, the pair stays for the next run.

Crash posture: the outcome upload happens *before* the drop cleanup,
and a run that finds a recording's result already in the results
folder skips straight to cleanup. So a crash anywhere leaves the
system in a state the next run finishes, and no recording is
transcribed twice unless its result never landed.

Everything external — rclone, the age tool, ffmpeg — goes through
the Commands seam, so the state machine is testable with local
folders standing in for Drive. Nothing in this file runs at import
time; `main()` is the entry point.
"""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import framing
import results
import transcribe as transcribe_mod

DEFAULT_CONFIG = {
    # The rclone remote name for the Google account (the rig's own
    # rclone config holds the credentials; see README).
    "rclone_remote": "gdrive",
    "drop_folder": "LibreOmi Drop",
    "results_folder": "LibreOmi Results",
    # Where staging and the run state live on the rig.
    "work_dir": "~/.local/share/libreomi-home-pipeline",
    # The rig's age identity file (the private key; never leaves the
    # rig). Generated once with `age-keygen` — see README.
    "age_identity_file": "~/.config/libreomi/age-identity.txt",
    "whisper_model": "large-v3",
    "language": None,
    # "none" or "pyannote" (the latter needs hf_token).
    "diarization": "none",
    "hf_token": None,
    # Local-LLM summaries are the design's end-state for this stage,
    # deliberately not integrated yet: the key is reserved so the
    # config shape does not change when the seam is filled in.
    "summary_llm": None,
    "rclone_binary": "rclone",
    "age_binary": "age",
    "ffmpeg_binary": "ffmpeg",
    "poll_seconds": 300,
}


def load_config(path: Path | None) -> dict:
    """Defaults overlaid with the config file's values."""
    config = dict(DEFAULT_CONFIG)
    if path is not None:
        with open(path, encoding="utf-8") as f:
            config.update(json.load(f))
    return config


# --- The external-commands seam --------------------------------------


class Commands:
    """The subprocess surface, faked in tests."""

    def pull_folder(self, remote_folder: str, local_dir: Path) -> None:
        raise NotImplementedError

    def list_remote(self, remote_folder: str) -> list[str]:
        raise NotImplementedError

    def upload_file(self, local_path: Path, remote_folder: str) -> None:
        raise NotImplementedError

    def delete_remote(self, remote_folder: str, name: str) -> None:
        raise NotImplementedError

    def decrypt(self, encrypted: Path, out: Path) -> None:
        raise NotImplementedError


class ShellCommands(Commands):
    """rclone + age, as subprocesses. rclone is the Drive transport
    (per the design: not Drive for Desktop); the age CLI decrypts
    what the phone encrypted with dartage — the age format is the
    interop contract between them."""

    def __init__(self, config: dict):
        self._rclone = config["rclone_binary"]
        self._age = config["age_binary"]
        self._remote = config["rclone_remote"]
        self._identity = str(
            Path(config["age_identity_file"]).expanduser())

    def _remote_path(self, folder: str) -> str:
        return f"{self._remote}:{folder}"

    def _run(self, argv: list[str]) -> str:
        completed = subprocess.run(
            argv, check=True, capture_output=True, text=True)
        return completed.stdout

    def pull_folder(self, remote_folder: str, local_dir: Path) -> None:
        local_dir.mkdir(parents=True, exist_ok=True)
        self._run([self._rclone, "copy", self._remote_path(remote_folder),
                   str(local_dir)])

    def list_remote(self, remote_folder: str) -> list[str]:
        out = self._run([self._rclone, "lsf", self._remote_path(remote_folder)])
        return [line.strip() for line in out.splitlines() if line.strip()]

    def upload_file(self, local_path: Path, remote_folder: str) -> None:
        self._run([self._rclone, "copyto", str(local_path),
                   f"{self._remote_path(remote_folder)}/{local_path.name}"])

    def delete_remote(self, remote_folder: str, name: str) -> None:
        self._run([self._rclone, "deletefile",
                   f"{self._remote_path(remote_folder)}/{name}"])

    def decrypt(self, encrypted: Path, out: Path) -> None:
        self._run([self._age, "-d", "-i", self._identity,
                   "-o", str(out), str(encrypted)])


# --- The folder state machine -----------------------------------------

# Per recording, a run decides one of three actions from two facts:
# is the drop pair here, and did an outcome already reach the results
# folder in an earlier run (the crash-recovery case)?
ACTION_PROCESS = "process"
ACTION_CLEANUP_ONLY = "cleanup_only"
ACTION_SKIP = "skip"


def next_action(*, drop_pair_present: bool,
                outcome_already_uploaded: bool) -> str:
    if outcome_already_uploaded:
        return ACTION_CLEANUP_ONLY if drop_pair_present else ACTION_SKIP
    return ACTION_PROCESS if drop_pair_present else ACTION_SKIP


def discover_recordings(drop_dir: Path) -> tuple[list[str], list[str]]:
    """Splits the pulled drop folder into (complete, incomplete)
    recording ids. A pair is complete when both the manifest and the
    encrypted audio are present; a lone half is an upload still in
    flight (or abandoned), and waits for a later run."""
    manifests = {p.name[:-len(".json")] for p in drop_dir.glob("*.json")}
    audios = {p.name[:-len(".age")] for p in drop_dir.glob("*.age")}
    return sorted(manifests & audios), sorted(manifests ^ audios)


# --- One recording ------------------------------------------------------


def _upload_status(cmds: Commands, config: dict, staging: Path,
                   recording_id: str, state: str,
                   error: str | None = None) -> None:
    status = results.build_status(recording_id, state, error=error)
    path = results.write_json_atomic(
        staging / results.status_file_name(recording_id), status)
    cmds.upload_file(path, config["results_folder"])


def process_recording(cmds: Commands, config: dict, drop_dir: Path,
                      staging: Path, recording_id: str,
                      diarizer) -> str:
    """Runs one recording through decrypt → decode → transcribe →
    upload. Returns "done" or "failed"; failures are reported to the
    phone as a failed status, never raised — one bad recording must
    not stop the run. Raises only when the outcome itself could not
    be uploaded, which the caller treats as "leave for next run"."""
    try:
        # Validation only: a manifest that does not parse fails the
        # recording here rather than confusing a later stage.
        results.parse_manifest(
            (drop_dir / results.manifest_file_name(recording_id))
            .read_bytes())
        _upload_status(cmds, config, staging, recording_id, "received")
        with tempfile.TemporaryDirectory(dir=staging) as tmp:
            tmp = Path(tmp)
            framed_path = tmp / "audio.framed"
            cmds.decrypt(
                drop_dir / results.audio_file_name(recording_id),
                framed_path)
            wav_path = framing.decode_framed_to_wav(
                framed_path.read_bytes(), tmp / "audio.wav",
                ffmpeg=config["ffmpeg_binary"])
            _upload_status(cmds, config, staging, recording_id,
                           "transcribing")
            segments = transcribe_mod.transcribe_wav(
                wav_path, config["whisper_model"],
                language=config.get("language"))
            segments = diarizer.diarize(wav_path, segments)
        if not segments:
            raise ValueError("no speech recognized")
        result = results.build_result(
            recording_id, segments, model=config["whisper_model"])
        path = results.write_json_atomic(
            staging / results.result_file_name(recording_id), result)
        cmds.upload_file(path, config["results_folder"])
        _upload_status(cmds, config, staging, recording_id, "done")
        return "done"
    except Exception as e:  # noqa: BLE001 - reported, not raised
        _upload_status(cmds, config, staging, recording_id, "failed",
                       error=str(e)[:500])
        return "failed"


def cleanup_drop(cmds: Commands, config: dict, drop_dir: Path,
                 recording_id: str) -> None:
    """Removes a recording's pair from the Drive drop and locally.
    The retention rule (README): the drop holds a recording only
    until its outcome is uploaded."""
    for name in (results.audio_file_name(recording_id),
                 results.manifest_file_name(recording_id)):
        cmds.delete_remote(config["drop_folder"], name)
        (drop_dir / name).unlink(missing_ok=True)


# --- One run -------------------------------------------------------------


def run_once(config: dict, cmds: Commands,
             diarizer=None) -> dict:
    """One pull-process-clean pass. Returns a summary dict."""
    work_dir = Path(config["work_dir"]).expanduser()
    drop_dir = work_dir / "drop"
    staging = work_dir / "staging"
    staging.mkdir(parents=True, exist_ok=True)
    if diarizer is None:
        diarizer = transcribe_mod.make_diarizer(config)

    cmds.pull_folder(config["drop_folder"], drop_dir)
    complete, incomplete = discover_recordings(drop_dir)
    already = set(cmds.list_remote(config["results_folder"]))

    summary = {"done": 0, "failed": 0, "cleaned": 0,
               "waiting": len(incomplete)}
    for recording_id in complete:
        # Only a result file counts as an uploaded outcome: a lone
        # status file may be a crashed run's mid-flight 'transcribing',
        # and reprocessing is the correct recovery for that.
        action = next_action(
            drop_pair_present=True,
            outcome_already_uploaded=(
                results.result_file_name(recording_id) in already))
        if action == ACTION_CLEANUP_ONLY:
            cleanup_drop(cmds, config, drop_dir, recording_id)
            summary["cleaned"] += 1
            continue
        outcome = process_recording(
            cmds, config, drop_dir, staging, recording_id, diarizer)
        cleanup_drop(cmds, config, drop_dir, recording_id)
        summary[outcome] += 1
    return summary


def main(argv: list[str] | None = None) -> int:
    import argparse

    parser = argparse.ArgumentParser(
        description="LibreOmi home transcription puller")
    parser.add_argument("--config", type=Path, default=None)
    parser.add_argument("--once", action="store_true",
                        help="run one pass and exit (for cron/systemd)")
    args = parser.parse_args(argv)

    config = load_config(args.config)
    cmds = ShellCommands(config)
    while True:
        summary = run_once(config, cmds)
        print(f"run complete: {summary}", flush=True)
        if args.once:
            return 0
        time.sleep(int(config["poll_seconds"]))


if __name__ == "__main__":
    sys.exit(main())
