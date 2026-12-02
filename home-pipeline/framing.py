"""Framed-Opus handling for the home pipeline.

The phone stores recordings as a framed packet stream: a sequence of
records, each a 4-byte little-endian unsigned length followed by one
Opus packet (see RecordingStore in the app). The sample rate is
16 kHz, mono. This module parses that framing, wraps the packets in
an Ogg Opus container (computing granule positions from each
packet's TOC, RFC 6716 section 3.1, so ffmpeg sees true timings),
and decodes to WAV through ffmpeg.

Decoding mirrors the app's own importer: a packet that cannot be
parsed contributes no audio rather than failing the recording.
"""

from __future__ import annotations

import struct
import subprocess
import wave
from pathlib import Path

# Frame durations in 48 kHz samples (Opus always runs its timing at
# 48 kHz internally), indexed by TOC configuration. RFC 6716 table 2:
# SILK configs 0-11 cycle 10/20/40/60 ms, hybrid 12-15 cycle 10/20,
# CELT 16-31 cycle 2.5/5/10/20.
_SILK = [480, 960, 1920, 2880]
_HYBRID = [480, 960]
_CELT = [120, 240, 480, 960]


def _frame_duration_48k(config: int) -> int:
    if config < 12:
        return _SILK[config % 4]
    if config < 16:
        return _HYBRID[config % 2]
    return _CELT[config % 4]


def _read_frame_size(data: bytes, offset: int) -> tuple[int, int]:
    """One Opus frame-size field (RFC 6716 section 3.2.1).

    Returns (size, next_offset). A first byte below 252 encodes the
    size directly; otherwise a second byte adds 4 * its value.
    """
    first = data[offset]
    if first < 252:
        return first, offset + 1
    return first + 4 * data[offset + 1], offset + 2


def packet_frame_sizes(packet: bytes) -> list[int] | None:
    """The payload sizes of the frames inside one Opus packet.

    Returns None for a packet too malformed to parse; callers treat
    that as "no audio", matching the app decoder's drop-bad-frame
    behaviour.
    """
    if not packet:
        return None
    toc = packet[0]
    code = toc & 0x03
    payload = len(packet) - 1
    try:
        if code == 0:
            return [payload]
        if code == 1:
            if payload % 2 != 0:
                return None
            return [payload // 2, payload // 2]
        if code == 2:
            size, used = _read_frame_size(packet, 1)
            rest = payload - (used - 1)
            if size > rest:
                return None
            return [size, rest - size]
        # Code 3: a count byte follows the TOC. Bit 7 marks VBR, bit 6
        # marks padding; the low 6 bits are the frame count.
        count_byte = packet[1]
        vbr = bool(count_byte & 0x80)
        has_padding = bool(count_byte & 0x40)
        count = count_byte & 0x3F
        if count == 0:
            return None
        offset = 2
        if has_padding:
            pad_len = 0
            while True:
                b = packet[offset]
                offset += 1
                pad_len += b
                if b < 255:
                    break
            payload -= pad_len
        if not vbr:
            body = payload - (offset - 1)
            if body % count != 0:
                return None
            return [body // count] * count
        sizes = []
        for _ in range(count - 1):
            size, offset = _read_frame_size(packet, offset)
            sizes.append(size)
        remaining = len(packet) - offset - sum(sizes)
        if has_padding:
            remaining -= pad_len
        if remaining < 0:
            return None
        sizes.append(remaining)
        return sizes
    except IndexError:
        return None


def packet_duration_48k(packet: bytes) -> int:
    """The packet's duration in 48 kHz samples (0 if unparseable)."""
    sizes = packet_frame_sizes(packet)
    if sizes is None or not packet:
        return 0
    config = (packet[0] >> 3) & 0x1F
    return _frame_duration_48k(config) * len(sizes)


def parse_framed(data: bytes) -> list[bytes]:
    """Splits a stored framed-Opus file into its packets.

    Raises ValueError on a truncated tail: a partial record means the
    file itself is damaged, which the pipeline should report rather
    than transcribe around.
    """
    packets = []
    offset = 0
    while offset < len(data):
        if offset + 4 > len(data):
            raise ValueError("truncated frame header at end of file")
        (length,) = struct.unpack_from("<I", data, offset)
        offset += 4
        if offset + length > len(data):
            raise ValueError("truncated frame payload at end of file")
        packets.append(data[offset:offset + length])
        offset += length
    return packets


# --- Ogg Opus muxing -------------------------------------------------

_OGG_CRC_POLY = 0x04C11DB7


def _ogg_crc(data: bytes) -> int:
    """The Ogg CRC-32 (polynomial 0x04c11db7, MSB-first, init 0)."""
    crc = 0
    for byte in data:
        crc ^= byte << 24
        for _ in range(8):
            if crc & 0x80000000:
                crc = ((crc << 1) ^ _OGG_CRC_POLY) & 0xFFFFFFFF
            else:
                crc = (crc << 1) & 0xFFFFFFFF
    return crc


def _ogg_page(serial: int, sequence: int, granule: int,
              packets: list[bytes], header_type: int) -> bytes:
    """One Ogg page carrying the given whole packets."""
    segments: list[int] = []
    body = bytearray()
    for packet in packets:
        body.extend(packet)
        remaining = len(packet)
        while remaining >= 255:
            segments.append(255)
            remaining -= 255
        segments.append(remaining)
    header = bytearray()
    header.extend(b"OggS")
    header.append(0)  # version
    header.append(header_type)
    header.extend(struct.pack("<q", granule))
    header.extend(struct.pack("<I", serial))
    header.extend(struct.pack("<I", sequence))
    header.extend(b"\x00\x00\x00\x00")  # CRC placeholder
    header.append(len(segments))
    header.extend(bytes(segments))
    page = bytes(header) + bytes(body)
    crc = _ogg_crc(page)
    page = page[:22] + struct.pack("<I", crc) + page[26:]
    return page


def mux_ogg_opus(packets: list[bytes], serial: int = 0x4C4F4D49) -> bytes:
    """Wraps Opus packets in a minimal Ogg Opus stream.

    Granule positions accumulate each packet's true duration, so the
    decoded timeline matches the recording even where the encoder
    used DTX or long frames. Unparseable packets are still muxed
    (with zero duration); ffmpeg drops them at decode, as the app
    does.
    """
    head = (
        b"OpusHead"
        + bytes([1, 1])                    # version, channels
        + struct.pack("<H", 0)             # pre-skip
        + struct.pack("<I", 16000)         # input sample rate (info)
        + struct.pack("<h", 0)             # output gain
        + bytes([0])                       # mapping family
    )
    vendor = b"LibreOmi home-pipeline"
    tags = (
        b"OpusTags"
        + struct.pack("<I", len(vendor)) + vendor
        + struct.pack("<I", 0)             # no comments
    )
    out = bytearray()
    out.extend(_ogg_page(serial, 0, 0, [head], header_type=2))
    out.extend(_ogg_page(serial, 1, 0, [tags], header_type=0))
    sequence = 2
    granule = 0
    page_packets: list[bytes] = []
    page_size = 0
    for packet in packets:
        page_packets.append(packet)
        page_size += len(packet)
        granule += packet_duration_48k(packet)
        if page_size >= 32768:
            out.extend(_ogg_page(serial, sequence, granule, page_packets, 0))
            sequence += 1
            page_packets = []
            page_size = 0
    if page_packets:
        out.extend(_ogg_page(serial, sequence, granule, page_packets, 4))
    return bytes(out)


def decode_framed_to_wav(framed: bytes, wav_path: Path,
                         ffmpeg: str = "ffmpeg") -> Path:
    """Decodes a framed-Opus recording to a 16 kHz mono WAV file."""
    packets = parse_framed(framed)
    ogg = mux_ogg_opus(packets)
    opus_path = wav_path.with_suffix(".opus")
    opus_path.write_bytes(ogg)
    try:
        subprocess.run(
            [ffmpeg, "-y", "-loglevel", "error", "-i", str(opus_path),
             "-ar", "16000", "-ac", "1", str(wav_path)],
            check=True, capture_output=True, text=True,
        )
    finally:
        opus_path.unlink(missing_ok=True)
    return wav_path


def wav_duration_seconds(wav_path: Path) -> float:
    with wave.open(str(wav_path), "rb") as wav:
        return wav.getnframes() / wav.getframerate()
