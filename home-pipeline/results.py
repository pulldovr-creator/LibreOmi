"""The results contract: what the rig writes back to Drive.

These shapes are the rig half of the contract defined in the app's
`lib/session/home_transcription.dart`; the two must move together or
not at all.

Results folder, per recording id `<id>`:

* `<id>.result.json` — written on success only:
  `{"version": 1, "recording_id": ..., "status": "done",
    "model": ..., "segments": [{"text", "speaker_id", "start",
    "end", "is_user"}, ...]}`
  Times are seconds relative to the recording's start — the one
  output shape every transcription route in the app produces; the
  phone stamps wall-clock times from the recording's own start.
* `<id>.status.json` — progress and failure:
  `{"version": 1, "recording_id": ..., "state":
    "received"|"transcribing"|"done"|"failed", "error": ...,
    "updated_at_ms": ...}`
  On failure the phone reads `state`/`error` from here; there is no
  result file for a failed recording.
"""

from __future__ import annotations

import json
import time
from pathlib import Path


def build_result(recording_id: str, segments: list[dict],
                 model: str) -> dict:
    """The success result document for one recording.

    Segments are normalized to the output shape: stripped text,
    float seconds, an int speaker id. Empty segments are dropped —
    the phone treats a done result with no segments as a failure,
    and padding it with blanks would only hide that.
    """
    normalized = []
    for segment in segments:
        text = str(segment["text"]).strip()
        if not text:
            continue
        normalized.append({
            "text": text,
            "speaker_id": int(segment.get("speaker_id", 0)),
            "start": round(float(segment["start"]), 3),
            "end": round(float(segment["end"]), 3),
            "is_user": bool(segment.get("is_user", False)),
        })
    normalized.sort(key=lambda s: s["start"])
    return {
        "version": 1,
        "recording_id": recording_id,
        "status": "done",
        "model": model,
        "segments": normalized,
    }


def build_status(recording_id: str, state: str,
                 error: str | None = None,
                 now_ms: int | None = None) -> dict:
    """The status document for one recording."""
    status = {
        "version": 1,
        "recording_id": recording_id,
        "state": state,
        "updated_at_ms": now_ms if now_ms is not None
        else int(time.time() * 1000),
    }
    if error is not None:
        status["error"] = error
    return status


def result_file_name(recording_id: str) -> str:
    return f"{recording_id}.result.json"


def status_file_name(recording_id: str) -> str:
    return f"{recording_id}.status.json"


def audio_file_name(recording_id: str) -> str:
    return f"{recording_id}.age"


def manifest_file_name(recording_id: str) -> str:
    return f"{recording_id}.json"


def write_json_atomic(path: Path, document: dict) -> Path:
    """Writes JSON via a temp file + rename, so a reader (rclone, the
    phone) never sees a half-written document."""
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(document, indent=2), encoding="utf-8")
    tmp.replace(path)
    return path


def parse_manifest(raw: bytes) -> dict:
    """Parses and minimally validates a drop manifest.

    The manifest is the rig's first look at a recording; anything
    missing here means the upload was not the app's, and the pipeline
    should fail the recording loudly rather than guess.
    """
    manifest = json.loads(raw.decode("utf-8"))
    for key in ("recording_id", "recorded_at_ms", "format", "encryption"):
        if key not in manifest:
            raise ValueError(f"manifest is missing {key!r}")
    if manifest["format"] != "opus-framed":
        raise ValueError(f"unsupported audio format: {manifest['format']!r}")
    if manifest["encryption"] != "age-x25519":
        raise ValueError(
            f"unsupported encryption: {manifest['encryption']!r}")
    return manifest
