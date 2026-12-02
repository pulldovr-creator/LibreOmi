"""Speaker attribution: the pure half of the diarization seam."""

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import transcribe  # noqa: E402


class AssignSpeakersTest(unittest.TestCase):
    def test_no_turns_means_speaker_zero(self):
        segments = [{"text": "a", "start": 0, "end": 1}]
        out = transcribe.assign_speakers(segments, [])
        self.assertEqual(out[0]["speaker_id"], 0)

    def test_greatest_overlap_wins(self):
        segments = [{"text": "a", "start": 0.0, "end": 10.0}]
        turns = [(0.0, 3.0, 1), (3.0, 10.0, 2)]
        out = transcribe.assign_speakers(segments, turns)
        self.assertEqual(out[0]["speaker_id"], 2)

    def test_no_overlap_takes_the_nearest_turn(self):
        segments = [{"text": "a", "start": 10.0, "end": 11.0}]
        turns = [(0.0, 5.0, 1), (30.0, 35.0, 2)]
        out = transcribe.assign_speakers(segments, turns)
        self.assertEqual(out[0]["speaker_id"], 1)

    def test_input_segments_are_not_mutated(self):
        segments = [{"text": "a", "start": 0, "end": 1}]
        transcribe.assign_speakers(segments, [(0.0, 1.0, 7)])
        self.assertNotIn("speaker_id", segments[0])


class MakeDiarizerTest(unittest.TestCase):
    def test_default_is_the_null_diarizer(self):
        diarizer = transcribe.make_diarizer({"diarization": "none"})
        out = diarizer.diarize(Path("x.wav"),
                               [{"text": "a", "start": 0, "end": 1}])
        self.assertEqual(out[0]["speaker_id"], 0)

    def test_pyannote_without_a_token_is_a_setup_error(self):
        with self.assertRaises(ValueError):
            transcribe.make_diarizer({"diarization": "pyannote"})


if __name__ == "__main__":
    unittest.main()
