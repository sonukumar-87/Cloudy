#!/usr/bin/env python3
"""Restore fixed Core ML data for local voice matching. Not run by the app."""
import hashlib
from pathlib import Path
import sys
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
DEST = ROOT/'App'/'Resources'/'VoiceMatch'
REVISION = '7eab74f3463c736418d0eb10296261ae581146c9'
BASE = 'https://huggingface.co/FluidInference/speaker-diarization-coreml/resolve/'+REVISION+'/'
MODEL = 'wespeaker_v2.mlmodelc/'
# Hugging Face LFS objects use SHA-256. The smaller files are regular Git blobs.
OBJECTS = {
    MODEL+'analytics/coremldata.bin': (243, 'd2b1fcde6121aea3ff0e14c1dc50d09dacb0314a2e89156353c31804230a422f'),
    MODEL+'coremldata.bin': (359, '6feb2472a71fa9d8a84020c85206138a4f6261c565c9884bf518d59dd5838da7'),
    MODEL+'metadata.json': (2738, '5cda8cc14897fb37b01552a0fb9fefca31a6c00f'),
    MODEL+'model.mil': (706900, '977dcf031d18b18fb5096d3e943ff8aa18754e21'),
    MODEL+'weights/weight.bin': (7243904, '34004f6798d35cad7071e2fdc67e63faaa782f53697e1cb49bcb452cf81ae151'),
    'LICENSE': (19759, '176bb6930255c9859428728b4b5bdeb2ee40ae21'),
    'NOTICE.md': (4247, '1b6d5baabf814d90eec34902dee3ab512e522f6f')
}

def valid(data, size, digest):
    if len(data) != size:
        return False
    actual = (hashlib.sha256(data).hexdigest() if len(digest)==64 else
              hashlib.sha1(('blob '+str(size)+'\0').encode()+data).hexdigest())
    return actual == digest

def check(directory):
    for name, (size, digest) in OBJECTS.items():
        path = directory/name
        if not path.is_file() or not valid(path.read_bytes(),size,digest):
            raise ValueError('Missing or invalid voice model object '+name)

if __name__ == '__main__':
    if sys.argv[1:] == ['--fetch']:
        for name,(size,digest) in OBJECTS.items():
            path = DEST/name
            if path.exists() and valid(path.read_bytes(),size,digest):
                continue
            with urllib.request.urlopen(BASE+name,timeout=45) as response:
                data = response.read(size+1)
            if not valid(data,size,digest):
                raise ValueError('Downloaded voice model checksum failed for '+name)
            path.parent.mkdir(parents=True,exist_ok=True)
            path.write_bytes(data)
            print('Verified',name,len(data),flush=True)
    elif sys.argv[1:]:
        sys.exit('Use --fetch to restore or no arguments to verify.')
    check(DEST)
    print('Voice model and upstream notices verified.')
