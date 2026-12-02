"""Local transcription on the rig: faster-whisper, plus the
diarization seam.

faster-whisper is imported lazily, inside the function that uses it:
this module (and the pipeline's tests) must load on a machine
without the GPU stack installed. The model is configurable;
`large-v3` is the target on the RTX 3090.

Diarization (SPEC section 6, decision 1: full diarization) sits
behind the Diarizer seam. The pyannote implementation is written but
can only run where pyannote and a Hugging Face token are set up;
until then the null diarizer attributes everything to speaker 0,
which keeps the output shape honest (a speaker id on every segment)
without inventing speakers that were never identified.
"""

from __future__ import annotations

from pathlib import Path


def transcribe_wav(wav_path: Path, model_name: str,
                   language: str | None = None) -> list[dict]:
    """Transcribes a WAV with faster-whisper.

    Returns raw segments: {"text", "start", "end"} in seconds. The
    import is deliberately local — see the module docstring.
    """
    from faster_whisper import WhisperModel

    model = WhisperModel(model_name, device="cuda", compute_type="float16")
    segments, _info = model.transcribe(
        str(wav_path),
        language=language,
        vad_filter=True,
    )
    return [
        {"text": segment.text, "start": segment.start, "end": segment.end}
        for segment in segments
    ]


def assign_speakers(segments: list[dict],
                    turns: list[tuple[float, float, int]]) -> list[dict]:
    """Attributes each segment to the diarization turn it overlaps
    most. Turns are (start, end, speaker_id) in seconds.

    Pure, so the attribution rule is testable without pyannote: a
    segment takes the speaker of the turn with the greatest overlap;
    ties and no overlap at all resolve to the nearest turn's speaker,
    and with no turns everything is speaker 0.
    """
    if not turns:
        return [dict(s, speaker_id=0) for s in segments]
    out = []
    for segment in segments:
        start, end = float(segment["start"]), float(segment["end"])
        best_speaker, best_overlap = None, 0.0
        nearest_speaker, nearest_gap = None, float("inf")
        for t_start, t_end, speaker in turns:
            overlap = min(end, t_end) - max(start, t_start)
            if overlap > best_overlap:
                best_speaker, best_overlap = speaker, overlap
            gap = max(t_start - end, start - t_end, 0.0)
            if gap < nearest_gap:
                nearest_speaker, nearest_gap = speaker, gap
        out.append(dict(
            segment,
            speaker_id=best_speaker if best_speaker is not None
            else nearest_speaker,
        ))
    return out


class NullDiarizer:
    """The no-diarization diarizer: one speaker for everything."""

    def diarize(self, wav_path: Path,
                segments: list[dict]) -> list[dict]:
        return assign_speakers(segments, [])


class PyannoteDiarizer:
    """pyannote speaker diarization, when the rig has it set up.

    Speaker labels are numbered by first appearance, so ids are
    stable within a recording and comparable to the app's other
    routes (which number speakers the same way). Requires the
    `pyannote.audio` package and a Hugging Face token with access to
    the diarization model; construction raises if either is missing,
    and the pipeline treats that as a setup error, not a recording
    failure.
    """

    def __init__(self, hf_token: str,
                 model: str = "pyannote/speaker-diarization-3.1"):
        from pyannote.audio import Pipeline

        self._pipeline = Pipeline.from_pretrained(model, token=hf_token)

    def diarize(self, wav_path: Path,
                segments: list[dict]) -> list[dict]:
        annotation = self._pipeline(str(wav_path))
        labels: dict[str, int] = {}
        turns = []
        for turn, _track, label in annotation.itertracks(yield_label=True):
            if label not in labels:
                labels[label] = len(labels)
            turns.append((turn.start, turn.end, labels[label]))
        return assign_speakers(segments, turns)


def make_diarizer(config: dict):
    """Builds the diarizer the config asks for.

    `diarization: "pyannote"` with an `hf_token` gets the real one;
    anything else gets the null diarizer. A pyannote request that
    cannot be built raises — silently downgrading a diarization the
    user configured would misattribute every speaker in the result.
    """
    if config.get("diarization") == "pyannote":
        token = config.get("hf_token")
        if not token:
            raise ValueError(
                "diarization is 'pyannote' but no hf_token is configured")
        return PyannoteDiarizer(token)
    return NullDiarizer()
