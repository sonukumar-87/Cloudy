"""Local evidence of vertical page motion. No capture, storage or I/O."""

from __future__ import annotations

import struct
import zlib


_PNG = b"\x89PNG\r\n\x1a\n"
_MAX_BYTES = 16 * 1024 * 1024
_COLUMNS = 32
_ROW_BITS = 2 * _COLUMNS
_NOISE = 15


def _size(width, height):
    return 16 <= width <= 4096 and 16 <= height <= 2048 and width * height <= 4_194_304


def _unfilter(row, prior, mode, channels):
    if mode == 0:
        return row
    if mode == 2:
        return bytes((a + b) & 255 for a, b in zip(row, prior))
    if mode not in (1, 3, 4):
        raise ValueError
    out = bytearray(row)
    for i, value in enumerate(row):
        left = out[i - channels] if i >= channels else 0
        if mode == 1:
            prediction = left
        elif mode == 3:
            prediction = (left + prior[i]) >> 1
        else:  # PNG Paeth predictor
            above = prior[i]
            corner = prior[i - channels] if i >= channels else 0
            dl, da = abs(above - corner), abs(left - corner)
            dc = abs(left + above - 2 * corner)
            prediction = left if dl <= min(da, dc) else above if da <= dc else corner
        out[i] = (value + prediction) & 255
    return out


def _png(data):
    """Bounded, non-interlaced 8-bit gray or RGB screenshots, optionally opaque alpha."""
    if data[8:16] != b"\0\0\0\rIHDR":
        raise ValueError
    w, h, depth, kind, compression, filtering, interlace = struct.unpack_from(">IIBBBBB", data, 16)
    channels = {0: 1, 2: 3, 4: 2, 6: 4}.get(kind)
    if not (_size(w, h) and channels and depth == 8 and not (compression or filtering or interlace)):
        raise ValueError
    encoded = bytearray()
    pos = 8
    view = memoryview(data)
    while pos + 12 <= len(data):
        size, tag = struct.unpack_from(">I4s", data, pos)
        end = pos + 8 + size
        if end + 4 > len(data) or zlib.crc32(view[pos + 4:end]) != struct.unpack_from(">I", data, end)[0]:
            raise ValueError
        if tag == b"IDAT":
            encoded.extend(view[pos + 8:end])
        elif tag == b"IEND":
            if size or end + 4 != len(data):
                raise ValueError
            break
        elif tag == b"IHDR" and pos == 8:
            pass
        elif not (tag[0] & 32) or tag in (b"acTL", b"tRNS"):
            raise ValueError
        pos = end + 4
    else:
        raise ValueError

    stride = w * channels
    expected = (stride + 1) * h
    decoder = zlib.decompressobj()
    raw = decoder.decompress(encoded, expected + 1)
    if len(raw) != expected or not decoder.eof or decoder.unused_data:
        raise ValueError
    # Predictive filters depend on preceding pixels across the full row.
    # Use the capture library's native decoder when available for those.
    if any(raw[::stride + 1]):
        try:
            return _pillow(data, "PNG")
        except ImportError:
            pass
    indices = [((2 * i + 1) * w // (2 * _COLUMNS)) * channels for i in range(_COLUMNS)]
    samples = bytearray()
    row = bytes(stride)
    for start in range(0, expected, stride + 1):
        row = _unfilter(raw[start + 1:start + 1 + stride], row, raw[start], channels)
        if channels in (2, 4) and row[channels - 1::channels].count(255) != w:
            raise ValueError
        if channels <= 2:
            samples.extend(row[i] for i in indices)
        else:
            samples.extend((77 * row[i] + 150 * row[i + 1] + 29 * row[i + 2]) >> 8 for i in indices)
    return (w, h), samples


def _pillow(data, codec):
    from io import BytesIO
    from PIL import Image
    try:
        with Image.open(BytesIO(data), formats=(codec,)) as image:
            if not _size(*image.size):
                raise ValueError
            if "A" in image.getbands() and image.getchannel("A").getextrema() != (255, 255):
                raise ValueError
            strip = image.resize((_COLUMNS, image.height), Image.Resampling.NEAREST)
            return image.size, strip.convert("L").tobytes()
    except Image.DecompressionBombError:
        raise ValueError from None


def _samples(data):
    if data.startswith(_PNG):
        return _png(data)
    if data.startswith(b"\xff\xd8\xff") and data.endswith(b"\xff\xd9"):
        # Portable's visual capture emits JPEG and already requires Pillow.
        return _pillow(data, "JPEG")
    raise ValueError


def _edges(samples, other):
    # Two rows apart tolerates thumbnail resampling. Preserve the sign of each
    # contrast edge and ignore small codec noise. Pack all rows into one bitset.
    rows = bytearray()
    for start in range(2 * _COLUMNS, len(samples), _COLUMNS):
        bits = 0
        for x in range(_COLUMNS):
            end = start + x
            begin = end - 2 * _COLUMNS
            diff = samples[end] - samples[begin]
            if abs(diff) <= _NOISE:
                continue
            # Dense texture often replaces an edge with another of the same
            # sign. Compare both endpoint intensities to identify fixed chrome.
            if abs(samples[end] - other[end]) <= _NOISE and abs(samples[begin] - other[begin]) <= _NOISE:
                continue
            bits |= 1 << (x if diff > 0 else x + _COLUMNS)
        rows.extend(bits.to_bytes(8, "little"))
    return int.from_bytes(rows, "little")


def _translation(old, new, height):
    # Score both directions over their common rows. A reverse scroll or a
    # periodic pattern must not pass just because a requested offset fits.
    if not old or not new:
        return False
    # Dice similarity of the aligned edges, with a floor on support so a
    # near-empty overlap cannot win. Zero motion competes with both directions.
    total = old.bit_count() + new.bit_count()
    minimum = max(24, total // 4)
    scores = {0: 2 * (old & new).bit_count() / total}
    mask = (1 << (height * _ROW_BITS)) - 1
    for dy in range(1, 2 * height // 3 + 1):
        mask >>= _ROW_BITS
        for sign, first, second in ((1, old, new), (-1, new, old)):
            tail = second >> (dy * _ROW_BITS)
            overlap = (first & mask).bit_count() + tail.bit_count()
            scores[sign * dy] = 2 * (first & tail).bit_count() / max(minimum, overlap)

    best = max(scores, key=scores.get)
    if best <= 0 or scores[best] < 0.50:
        return False
    if any(score >= scores[best] * 0.88 for dy, score in scores.items()
           if dy <= 0 or abs(dy - best) > 2):
        return False

    # Require evidence distributed across both axes, not just a moving badge,
    # a caret, a scrollbar or one banner. The incoming strip has no counterpart.
    matched = old & (new >> (best * _ROW_BITS))
    columns = bands = 0
    for y, (bits,) in enumerate(struct.iter_unpack("<Q", matched.to_bytes(height * 8, "little"))):
        if bits:
            columns |= (bits | bits >> _COLUMNS) & 0xffffffff
            bands |= 1 << (8 * y // height)
    return columns.bit_count() >= 10 and bands.bit_count() >= 3


def verify_scroll(before: bytes, after: bytes, amount: int) -> bool:
    """True only for coherent motion in the requested wheel direction.

    Positive means scroll up (content moves down), negative means scroll down.
    False includes inconclusive or invalid images. Check target and window
    geometry separately before comparing thumbnails. Never retry input on False.
    """
    if (type(amount) is not int or not amount or not isinstance(before, bytes)
            or not isinstance(after, bytes) or not 0 < len(before) <= _MAX_BYTES
            or not 0 < len(after) <= _MAX_BYTES or before == after):
        return False
    try:
        size, a = _samples(before)
        other, b = _samples(after)
    except (ImportError, OSError, ValueError, SyntaxError, struct.error, zlib.error):
        return False
    if size != other or a == b:
        return False
    # Compare only the moving viewport. Including fixed headers and footers
    # penalizes the longer of two equally good offsets in a repeating pattern.
    changed = [y for y in range(size[1])
               if any(abs(a[i] - b[i]) > _NOISE for i in range(y * _COLUMNS, (y + 1) * _COLUMNS))]
    if not changed:
        return False
    top, bottom = changed[0], changed[-1] + 1
    if bottom - top < max(14, size[1] * 0.4):
        return False
    a = a[top * _COLUMNS:bottom * _COLUMNS]
    b = b[top * _COLUMNS:bottom * _COLUMNS]
    if amount < 0:
        a, b = b, a
    return _translation(_edges(a, b), _edges(b, a), bottom - top - 2)
