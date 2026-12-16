"""Local Parakeet TDT v3 recognizer, one in-memory 16 kHz PCM stream per process."""
import os
import struct
import sys
from pathlib import Path

import numpy as np
import onnxruntime as ort
import onnx_asr


def run():
    options = ort.SessionOptions()
    options.intra_op_num_threads = 4
    options.inter_op_num_threads = 1
    options.add_session_config_entry("session.intra_op.allow_spinning", "0")
    options.log_severity_level = 3
    model = onnx_asr.load_model("nemo-conformer-tdt", path=Path(__file__).resolve().parent/"parakeet",
                                providers=["CPUExecutionProvider"], quantization="int8", sess_options=options)
    source, sink = sys.stdin.buffer, sys.stdout.buffer
    sink.write(b"PAR3")
    sink.flush()
    while header := source.read(4):
        size, = struct.unpack("<I", header)
        if not 0 < size <= 16_000*2*16 or size % 2:
            return 2
        raw = source.read(size)
        if len(raw) != size:
            return 2
        signal = np.frombuffer(raw, dtype="<i2").astype(np.float32)/32768
        words = model.recognize(signal, sample_rate=16000).strip().encode("utf-8")
        if len(words) > 16384:
            return 2
        sink.write(struct.pack("<I", len(words))+words)
        sink.flush()
        del raw, signal, words
    return 0


if __name__ == "__main__":
    sys.exit(run())
