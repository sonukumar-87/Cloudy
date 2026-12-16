"""Exercise optional recognition setup with no model data or network access."""
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

class SpeechSetupTests(unittest.TestCase):
    def setUp(self):
        parent=Path(__file__).resolve().parents[1]/".build"
        parent.mkdir(exist_ok=True)
        self.work=tempfile.TemporaryDirectory(prefix="speech setup ",dir=parent)
        self.addCleanup(self.work.cleanup)
        self.home=Path(self.work.name)
        self.bin=self.home/"command path"
        self.bin.mkdir()
        self.script=self.home/"Applications/Cloudy.app/Contents/Resources/setup-local-speech"
        self.script.parent.mkdir(parents=True)
        shutil.copyfile(Path(__file__).with_name("setup-local-speech"),self.script)
        self.speech=self.home/"Library/Application Support/Cloudy/LocalSpeech"
        self.env={"HOME":str(self.home),"PATH":str(self.bin),"TMPDIR":str(self.home)}

    def stub(self,filename,code):
        filename.parent.mkdir(parents=True,exist_ok=True)
        filename.write_text("#!/bin/sh\n"+code+"\n")
        filename.chmod(0o700)

    def check(self,option,reason,pretend_other_version=False):
        # A temporary script running under a simulated non-3.12 Python
        # exercises offline discovery on developer machines with 3.12.
        if pretend_other_version:
            self.script.write_text(self.script.read_text().replace(
                "if sys.version_info[:2]==(3,12):","if False:"))
        argv=[sys.executable,"-IB",self.script,option]
        if sys.platform=="darwin":
            argv=["/usr/bin/sandbox-exec","-p","(version 1)(allow default)(deny network*)"]+argv
        result=subprocess.run(argv,env=self.env,capture_output=True,text=True,timeout=12)
        self.assertNotEqual(result.returncode,0)
        self.assertIn(reason,result.stderr)
        self.assertFalse(list(self.home.rglob("*.partial")))
        self.assertFalse(list(self.home.rglob("*.onnx")))
        self.assertFalse((self.script.parents[2]/"Build").exists())

    def test_missing_uv_stops_before_models(self):
        self.check("--download","Install uv before downloading")

    def test_missing_python_stops_before_models(self):
        self.stub(self.bin/"uv",'''[ "$UV_PYTHON_DOWNLOADS" = never ] && [ "$*" = "python find --offline 3.12" ] && : > "$HOME/checked"
exit 1''')
        self.check("--download","Install Python 3.12",True)
        self.assertTrue((self.home/"checked").is_file())

    def test_incompatible_existing_runtime_is_kept(self):
        self.stub(self.bin/"uv",'''echo unexpected > "$HOME/uv-was-used"; exit 1''')
        python=self.speech/"runtime/bin/python"
        self.stub(python,"exit 1")
        previous=python.read_bytes()
        self.check("--download","working Python 3.12")
        self.assertEqual(python.read_bytes(),previous)
        self.assertFalse((self.home/"uv-was-used").exists())

    def test_offline_check_requires_neither_uv_nor_setup_directory(self):
        self.check("--check","Missing or incorrect config.json")
        self.assertFalse(self.speech.exists())

if __name__=="__main__":
    unittest.main()
