"""Generated in-memory fixtures only. No desktop, device, planner or files."""

import io
from pathlib import Path
import random
import struct
import sys
import unittest
from unittest.mock import patch
import zlib

with patch.object(sys, "path", [str(Path(__file__).resolve().parents[1]), *sys.path]):
    from cloudy_portable.scroll_feedback import verify_scroll


def chunk(tag, payload):
    return (struct.pack(">I", len(payload)) + tag + payload
            + struct.pack(">I", zlib.crc32(tag + payload)))


def png(rows, *, kind=0, filters=(0,), level=1):
    width, height = len(rows[0]), len(rows)
    channels = {0: 1, 2: 3, 4: 2, 6: 4}[kind]
    raw = bytearray()
    prev = bytes(width * channels)
    for y, pixels in enumerate(rows):
        row = b"".join(bytes([v]) * (3 if kind in (2, 6) else 1)
                       + (b"\xff" if kind in (4, 6) else b"") for v in pixels) if kind else pixels
        mode = filters[y % len(filters)]
        raw.append(mode)
        if mode:
            for i, value in enumerate(row):
                a = row[i - channels] if i >= channels else 0
                b = prev[i]
                c = prev[i - channels] if i >= channels else 0
                if mode == 4:
                    predictor = min((a, b, c), key=lambda p: abs(a + b - c - p))
                else:
                    predictor = {1: a, 2: b, 3: (a + b) // 2}[mode]
                raw.append((value - predictor) % 256)
        else:
            raw.extend(row)
        prev = row
    header = struct.pack(">IIBBBBB", width, height, 8, kind, 0, 0, 0)
    body = zlib.compress(raw, level)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", body[:5])
            + chunk(b"IDAT", body[5:]) + chunk(b"IEND", b""))


def document(offset=0, *, w=128, h=144, salt=0):
    # Stationary chrome and sidebar, scrolling lines of different lengths.
    rows = []
    for y in range(h):
        if y < h // 9 or y >= h - h // 16:
            rows.append(bytes([96 + y % 7]) * w)
            continue
        line = offset + y
        rng = random.Random(line + salt)
        end = w - 6 - (line // 12 * 17) % (w // 3)
        row = bytearray([156] * (w // 8) + [240] * (w - w // 8))
        if 2 <= line % 12 <= 9:
            for x in range(w // 8 + 3, end):
                if rng.randrange(3):
                    row[x] = rng.randrange(15, 115)
        rows.append(bytes(row))
    return rows


class ScrollFeedbackTests(unittest.TestCase):
    def test_dense_texture_moves_in_consecutive_frames_under_fixed_chrome(self):
        def dense(offset):
            rows = []
            for y in range(184):
                line = y - offset
                if y < 19 or y > 165:
                    rows.append(bytes([202]) * 128)
                else:
                    rows.append(bytes((line * (line + 17) * 43 ^ ((x // 9 + 3) * 91)) & 255
                                      for x in range(128)))
            return png(rows)
        first, second, third = map(dense, (0, 17, 35))
        for start, end in ((first, second), (second, third)):
            self.assertTrue(verify_scroll(start, end, 4))
            self.assertTrue(verify_scroll(end, start, -4))
            self.assertFalse(verify_scroll(start, end, -4))

    def test_positive_wheel_moves_content_down_and_negative_moves_it_up(self):
        start = png(document())
        for distance in (3, 13, 24, 47, 68):
            end = png(document(distance))
            for amount in (1, 4):
                with self.subTest(distance=distance, amount=amount):
                    self.assertTrue(verify_scroll(start, end, -amount))
                    self.assertTrue(verify_scroll(end, start, amount))
                    self.assertFalse(verify_scroll(start, end, amount))
                    self.assertFalse(verify_scroll(end, start, -amount))

    def test_all_png_filters_across_idat_chunks_and_opaque_color_formats(self):
        start = png(document(w=65, h=81))
        for kind in (0, 2, 4, 6):
            with self.subTest(kind=kind):
                end = png(document(14, w=65, h=81), kind=kind, filters=(0, 1, 2, 3, 4))
                self.assertTrue(verify_scroll(start, end, -4))

    def test_same_pixels_different_encodings_and_one_pixel_resize(self):
        start = png(document())
        for after in (start, png(document(), level=0), png(document(), kind=2),
                      png(document(25, w=129)), png(document(25, h=143))):
            self.assertFalse(verify_scroll(start, after, -4))

    def test_unrelated_repaint_horizontal_motion_or_small_animated_region(self):
        rows, moved = document(), document(23)
        start = png(rows)
        cases = [
            document(salt=9000),
            [row[9:] + row[:9] for row in rows],
            [b[:14] + a[14:] for a, b in zip(rows, moved)],
            [a[:-15] + b[-15:] for a, b in zip(rows, moved)],
            rows[:60] + moved[60:78] + rows[78:],
            [bytes([255 - v for v in row]) for row in rows],
        ]
        for index, repaint in enumerate(cases):
            for amount in (-4, 4):
                with self.subTest(case=index, amount=amount):
                    self.assertFalse(verify_scroll(start, png(repaint), amount))

    def test_blank_and_repeated_rows_or_opposing_panes_are_inconclusive(self):
        blank = [bytes(96)] * 128
        self.assertFalse(verify_scroll(png(blank), png([b"\xff" * 96] * 128), 1))
        pattern = [bytes([30 if y % 10 < 5 else 210]) * 96 for y in range(128)]
        for amount in (-1, 1):
            self.assertFalse(verify_scroll(png(pattern), png(pattern[3:] + pattern[:3]), amount))
            a, b, c = document(), document(24), document(48)
            split = [x + z for x, z in zip(a, c)]
            self.assertFalse(verify_scroll(png([y + y for y in b]), png(split), amount))

    def test_fixed_header_does_not_break_a_tie_between_periodic_offsets(self):
        rng = random.Random(903)
        for pattern in ([bytes([20]) * 96, bytes([230]) * 96],
                        [rng.randbytes(96) for _ in range(19)]):
            def frame(phase):
                return png([pattern[(y + phase) % len(pattern)] if 18 <= y < 125 else bytes(96)
                            for y in range(144)])
            for amount in (-4, 4):
                self.assertFalse(verify_scroll(frame(0), frame(1), amount))
                self.assertFalse(verify_scroll(frame(0), frame(len(pattern) - 1), amount))

    def test_small_intensity_noise_does_not_hide_real_motion(self):
        rng = random.Random(111)
        after = [bytes(v + rng.randrange(-9, 10) for v in row) for row in document(29)]
        self.assertTrue(verify_scroll(png(document()), png(after), -1))

    def test_invalid_or_excessive_input_gives_no_evidence(self):
        start = png(document())
        end = png(document(12))
        for amount in (0, True, "4", None):
            self.assertFalse(verify_scroll(start, end, amount))
        for ihdr, data in (((65535, 65535), b""), ((16, 16), b"\0" * 65536),
                           ((16, 16), b"\x05" + bytes(271))):
            header = struct.pack(">IIBBBBB", *ihdr, 8, 0, 0, 0, 0)
            bad = start[:8] + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(data)) + chunk(b"IEND", b"")
            self.assertFalse(verify_scroll(start, bad, -4))
        for bad in (None, b"", b"bad", end[:20], end[:-1], end + b"!", end[:45] + b"!" + end[46:]):
            self.assertFalse(verify_scroll(start, bad, -4))
            self.assertFalse(verify_scroll(bad, start, -4))

    def test_engine_jpeg_quality_when_visual_capture_is_installed(self):
        try:
            from PIL import Image
        except ImportError:
            self.skipTest("Optional Portable screenshot dependency is absent")
        def encode(offset):
            output = io.BytesIO()
            frame = Image.frombytes("L", (128, 144), b"".join(document(offset)))
            frame.convert("RGB").save(output, "JPEG", quality=82)
            return output.getvalue()
        before, after = encode(0), encode(23)
        self.assertTrue(verify_scroll(before, after, -4))
        self.assertFalse(verify_scroll(before, after, 4))
        self.assertFalse(verify_scroll(before, after[:-2], -4))
