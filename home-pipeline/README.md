# LibreOmi home pipeline

The home half of the Phase 3 home system. It runs on the home rig
(the RTX 3090 machine), pulls encrypted recordings the phone dropped
in Google Drive, transcribes them locally, and writes the results
back for the phone to pick up. Nothing here talks to the phone
directly; Drive is the mailbox in both directions.

```
phone ──upload──▶ Drive "LibreOmi Drop" ──rclone pull──▶ rig
rig ──result──▶ Drive "LibreOmi Results" ──phone poll──▶ phone
```

## The contract

File names and JSON shapes are shared with the app and defined on
the app side in `lib/session/home_transcription.dart`; `results.py`
here mirrors them. They move together or not at all.

**Drop folder** — written by the phone, per recording id `<id>`:

| File | Contents |
| --- | --- |
| `<id>.json` | Manifest: `recording_id`, `recorded_at_ms`, `duration_seconds`, `format: "opus-framed"`, `sample_rate`, `channels`, `encryption: "age-x25519"`. |
| `<id>.age` | The phone's stored framed-Opus file (4-byte little-endian length + one Opus packet, repeated; 16 kHz mono), encrypted with age to the rig's recipient. Uploaded as stored — never decoded on the phone. |

A pair counts as complete only when both files are present; a lone
half is treated as an upload still in flight and waits.

**Results folder** — written by the rig, per recording id:

| File | Contents |
| --- | --- |
| `<id>.result.json` | Success only: `{"version": 1, "recording_id", "status": "done", "model", "segments": [{"text", "speaker_id", "start", "end", "is_user"}]}`. Times are seconds from the recording's start — the one output shape every route in the app produces. |
| `<id>.status.json` | `{"version": 1, "recording_id", "state": "received" \| "transcribing" \| "done" \| "failed", "error"?, "updated_at_ms"}`. On failure the phone reads the reason from here; there is no result file for a failed recording. |

**Retention rule:** the rig deletes a recording's drop pair from
Drive as soon as its outcome (result, or failure status) has been
uploaded. If the outcome cannot be uploaded, the pair stays for the
next run. Decrypted plaintext on the rig lives only in a per-run
temp directory and is never kept.

**Crash posture:** outcome upload happens before drop cleanup, and
a run that finds `<id>.result.json` already in the results folder
skips straight to cleanup. A crash anywhere is finished by the next
run; a recording is re-transcribed only if its result never landed.

## Setup on the rig

Prerequisites: Python 3.11+, `ffmpeg`, `rclone`, an `age` tool
(`age` or `rage` — the file format is the same), and an NVIDIA GPU
with CUDA for faster-whisper.

1. **The age identity (the private key).** Generate it once, on the
   rig only:

   ```sh
   mkdir -p ~/.config/libreomi
   age-keygen -o ~/.config/libreomi/age-identity.txt
   age-keygen -y ~/.config/libreomi/age-identity.txt   # prints age1…
   ```

   Paste the printed `age1…` public key into the phone app:
   Settings → Home System → "Home computer public key". The identity
   file itself never leaves the rig. The phone holds only the public
   key; Drive only ever holds ciphertext.

2. **rclone remote.** Configure a Google Drive remote named to
   match the config (`gdrive` by default):

   ```sh
   rclone config   # new remote → Google Drive, name: gdrive
   ```

   Use the same Google account the phone uploads from. The folders
   ("LibreOmi Drop", "LibreOmi Results") are created by the phone
   app's setup (Settings → Home System → Connect Drive); the rig
   only reads and writes inside them.

3. **Python deps:**

   ```sh
   pip install -r requirements.txt
   ```

   For diarization, also install `pyannote.audio` and set
   `"diarization": "pyannote"` plus an `hf_token` with access to
   `pyannote/speaker-diarization-3.1` in the config. Without it,
   segments are attributed to a single speaker (speaker 0) — the
   seam is `transcribe.py`'s diarizers.

4. **Config:** copy `config.example.json` to `config.json` and
   adjust paths if you moved anything. Every key has a default in
   `pipeline.py`'s `DEFAULT_CONFIG`; the file only needs the values
   that differ.

## Running

One pass (suited to cron or a systemd timer — the rig is on-demand,
so a timer that wakes it is the natural shape):

```sh
python3 pipeline.py --config config.json --once
```

Or as a resident loop (polls every `poll_seconds`, default 300):

```sh
python3 pipeline.py --config config.json
```

Each run prints a summary: `{'done': n, 'failed': n, 'cleaned': n,
'waiting': n}` — done/failed transcribed this run, cleaned =
crash-recovery cleanups, waiting = incomplete pairs left for later.

## The digest connection (day-tracking pipeline)

The phone's transcripts land back in the app's conversation store,
which is where the day digest reads from — no second source is
needed for conversations the phone ingests. For completeness, the
results folder doubles as a standalone transcript source with this
contract, for any consumer that reads Drive directly (the existing
`pull_transcripts.py` in the day-tracking pipeline lives outside
this repo; wiring it to this source means pointing it at these
rules):

- Source: the Drive folder named by `results_folder`
  (`LibreOmi Results`), files `<recording_id>.result.json` only.
- A file is a finished transcript iff its JSON has
  `"status": "done"` and a non-empty `segments` list.
- Segment times are seconds relative to the recording's start; the
  recording's wall-clock start is the matching drop manifest's
  `recorded_at_ms` while it survives, or the conversation the phone
  created from the same result.
- Consumed files may disappear at any time (the phone deletes what
  it ingests), so a consumer must treat the folder as a stream, not
  an archive: read, record the recording id, move on.

## Tests

Everything testable without a GPU, Drive, or the age tool:

```sh
python3 -m unittest discover -s tests
```

Framing decode (including a real ffmpeg/libopus round-trip when
available), result formatting, speaker attribution, and the folder
state machine over local folders standing in for Drive. The age
decrypt step is exercised only through the fake in the state-machine
tests — dartage↔age-CLI interop is verified on the rig's first real
run, not here.

## Not yet

- **Local-LLM summaries** on the rig are the design's end-state for
  this stage. The config reserves `summary_llm`; nothing reads it.
- **The phone side's Drive sign-in** has its own first-live-check
  list, documented in the app's `lib/services/drive_drop_client.dart`.
