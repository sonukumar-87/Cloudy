#!/usr/bin/env python3
"""Prepare the optional local LibriSpeech fixture from the official test-clean archive."""
from collections import Counter
import hashlib
from pathlib import Path
import re
import sys
import tarfile

if len(sys.argv) != 2:
    sys.exit("Pass the local LibriSpeech test-clean.tar.gz from https://www.openslr.org/12/")
archive = Path(sys.argv[1])
root = Path(__file__).resolve().parents[1]
folder = root / ".build/voice-control/office/libri-test"
with archive.open("rb") as stream:
    checksum = hashlib.file_digest(stream, "md5").hexdigest() if hasattr(hashlib, "file_digest") else None
    if checksum is None:
        h = hashlib.md5()
        for block in iter(lambda: stream.read(1024*1024), b""):
            h.update(block)
        checksum = h.hexdigest()
if checksum != "32fa31d27d2e1cad72775fee3f4849a9":
    sys.exit("The archive does not match the published test-clean checksum.")
folder.mkdir(parents=True, exist_ok=True)
counts = Counter()
with tarfile.open(archive, "r:gz") as collection:
    for member in collection:
        if not member.isfile() or member.size>2_000_000:
            continue
        filename = Path(member.name).name
        if not re.fullmatch(r"\d+-\d+-\d+\.flac", filename):
            continue
        speaker = filename.partition("-")[0]
        if counts[speaker]>=8:
            continue
        data = collection.extractfile(member).read()
        (folder / filename).write_bytes(data)
        counts[speaker]+=1
if len(counts)!=40 or any(count != 8 for count in counts.values()):
    sys.exit("Incomplete fixture.")
print("Prepared 320 human recordings from 40 public readers under .build. No network requests.")
