"""Framing tests: the stored packet format, TOC math, the Ogg mux,
and (where ffmpeg with an Opus encoder exists) a real decode."""

import struct
import subprocess
import sys
import unittest
import wave
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import framing  # noqa: E402


def frame(*packets: bytes) -> bytes:
    out = bytearray()
    for packet in packets:
        out.extend(struct.pack("<I", len(packet)))
        out.extend(packet)
    return bytes(out)


def toc(config: int, code: int) -> int:
    return (config << 3) | code


class ParseFramedTest(unittest.TestCase):
    def test_round_trip(self):
        data = frame(b"\x01\x02", b"\x03", b"")
        self.assertEqual(framing.parse_framed(data), [b"\x01\x02", b"\x03", b""])

    def test_empty_file_is_no_packets(self):
        self.assertEqual(framing.parse_framed(b""), [])

    def test_truncated_header_raises(self):
        with self.assertRaises(ValueError):
            framing.parse_framed(b"\x05\x00")

    def test_truncated_payload_raises(self):
        with self.assertRaises(ValueError):
            framing.parse_framed(struct.pack("<I", 10) + b"short")


class PacketShapeTest(unittest.TestCase):
    def test_code_0_single_frame(self):
        packet = bytes([toc(16, 0)]) + b"abcde"
        self.assertEqual(framing.packet_frame_sizes(packet), [5])

    def test_code_1_two_equal_frames(self):
        packet = bytes([toc(16, 1)]) + b"aabb"
        self.assertEqual(framing.packet_frame_sizes(packet), [2, 2])
        odd = bytes([toc(16, 1)]) + b"aab"
        self.assertIsNone(framing.packet_frame_sizes(odd))

    def test_code_2_vbr_pair(self):
        # First frame size 3 (single-byte size field), then 4 bytes.
        packet = bytes([toc(16, 2), 3]) + b"abc" + b"defg"
        self.assertEqual(framing.packet_frame_sizes(packet), [3, 4])

    def test_code_2_two_byte_size_field(self):
        # Size 252 + 4*1 = 256 needs the two-byte form: [252, 1].
        packet = bytes([toc(16, 2), 252, 1]) + b"x" * 256 + b"yy"
        self.assertEqual(framing.packet_frame_sizes(packet), [256, 2])

    def test_code_3_cbr(self):
        # Count byte: 3 frames, no VBR, no padding.
        packet = bytes([toc(16, 3), 3]) + b"aabbcc"
        self.assertEqual(framing.packet_frame_sizes(packet), [2, 2, 2])

    def test_code_3_vbr(self):
        # Count byte: VBR bit set, 3 frames; sizes 2 and 3, rest 4.
        packet = bytes([toc(16, 3), 0x80 | 3, 2, 3]) + b"ab" + b"cde" + b"fghi"
        self.assertEqual(framing.packet_frame_sizes(packet), [2, 3, 4])

    def test_empty_packet_is_unparseable(self):
        self.assertIsNone(framing.packet_frame_sizes(b""))


class DurationTest(unittest.TestCase):
    def test_celt_20ms(self):
        # Config 19 = CELT, 20 ms -> 960 samples at 48 kHz.
        packet = bytes([toc(19, 0)]) + b"x"
        self.assertEqual(framing.packet_duration_48k(packet), 960)

    def test_silk_60ms_two_frames(self):
        # Config 3 = SILK 60 ms; code 1 = two frames -> 2 * 2880.
        packet = bytes([toc(3, 1)]) + b"xx"
        self.assertEqual(framing.packet_duration_48k(packet), 5760)

    def test_unparseable_packet_has_zero_duration(self):
        self.assertEqual(framing.packet_duration_48k(b""), 0)


def parse_ogg_pages(data: bytes):
    """A minimal Ogg reader for asserting the muxer's output."""
    pages = []
    offset = 0
    while offset < len(data):
        assert data[offset:offset + 4] == b"OggS", "missing OggS capture"
        header_type = data[offset + 5]
        granule = struct.unpack_from("<q", data, offset + 6)[0]
        n_segments = data[offset + 26]
        segments = list(data[offset + 27: offset + 27 + n_segments])
        body_len = sum(segments)
        body_start = offset + 27 + n_segments
        body = data[body_start: body_start + body_len]
        crc_stored = struct.unpack_from("<I", data, offset + 22)[0]
        zeroed = (data[offset:offset + 22] + b"\x00\x00\x00\x00"
                  + data[offset + 26: body_start + body_len])
        pages.append({
            "header_type": header_type,
            "granule": granule,
            "segments": segments,
            "body": body,
            "crc_ok": framing._ogg_crc(zeroed) == crc_stored,
        })
        offset = body_start + body_len
    return pages


class OggMuxTest(unittest.TestCase):
    def test_pages_are_well_formed(self):
        packets = [bytes([toc(19, 0)]) + b"aa", bytes([toc(19, 0)]) + b"bb"]
        pages = parse_ogg_pages(framing.mux_ogg_opus(packets))
        self.assertTrue(all(p["crc_ok"] for p in pages))
        self.assertEqual(pages[0]["header_type"], 2)  # BOS
        self.assertTrue(pages[0]["body"].startswith(b"OpusHead"))
        self.assertTrue(pages[1]["body"].startswith(b"OpusTags"))
        # Two 20 ms packets: final granule is 1920 (48 kHz samples).
        self.assertEqual(pages[-1]["granule"], 1920)
        self.assertEqual(pages[-1]["header_type"], 4)  # EOS

    def test_packet_bytes_survive_the_mux(self):
        packet = bytes([toc(19, 0)]) + b"payload"
        pages = parse_ogg_pages(framing.mux_ogg_opus([packet]))
        self.assertIn(packet, pages[-1]["body"])


def _ffmpeg_has_opus() -> bool:
    try:
        out = subprocess.run(
            ["ffmpeg", "-hide_banner", "-encoders"],
            capture_output=True, text=True, timeout=30).stdout
    except (OSError, subprocess.SubprocessError):
        return False
    return "libopus" in out


def extract_packets(data: bytes) -> list[bytes]:
    """All packets from an Ogg stream, headers included."""
    packets = []
    current = bytearray()
    for page in parse_ogg_pages(data):
        offset = 0
        for seg in page["segments"]:
            current.extend(page["body"][offset: offset + seg])
            offset += seg
            if seg < 255:
                packets.append(bytes(current))
                current = bytearray()
    return packets


@unittest.skipUnless(_ffmpeg_has_opus(), "ffmpeg with libopus unavailable")
class RealDecodeTest(unittest.TestCase):
    def test_sine_round_trip_through_framing_and_mux(self):
        import math
        import tempfile

        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            # 1 second of 440 Hz at 16 kHz.
            pcm_path = tmp / "in.wav"
            with wave.open(str(pcm_path), "wb") as wav:
                wav.setnchannels(1)
                wav.setsampwidth(2)
                wav.setframerate(16000)
                frames = b"".join(
                    struct.pack("<h", int(8000 * math.sin(
                        2 * math.pi * 440 * i / 16000)))
                    for i in range(16000))
                wav.writeframes(frames)
            subprocess.run(
                ["ffmpeg", "-y", "-loglevel", "error", "-i", str(pcm_path),
                 "-c:a", "libopus", "-b:a", "32k", "-frame_duration", "20",
                 str(tmp / "in.opus")],
                check=True)
            packets = extract_packets((tmp / "in.opus").read_bytes())
            # Drop the two header packets; the rest are audio.
            audio_packets = [p for p in packets
                             if not p.startswith((b"OpusHead", b"OpusTags"))]
            self.assertGreater(len(audio_packets), 10)

            wav_path = framing.decode_framed_to_wav(
                frame(*audio_packets), tmp / "out.wav")
            duration = framing.wav_duration_seconds(wav_path)
            self.assertAlmostEqual(duration, 1.0, delta=0.15)


if __name__ == "__main__":
    unittest.main()
