"""Exercise optional recognition setup with no model data or network access."""
from pathlib import Path
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

class SpeechSetupTests(unittest.TestCase):
    def setUp(self):
        parent=Path(__file__).resolve().parents[1]/".build/FridayRun/ModelFix"
        parent.mkdir(exist_ok=True,parents=True)
        self.work=tempfile.TemporaryDirectory(prefix="speech setup ",dir=parent)
        self.addCleanup(self.work.cleanup)
        self.home=Path(self.work.name)
        self.bin=self.home/"command path"
        self.bin.mkdir()
        self.script=self.home/"Applications/Owner's Cloudy $Preview.app/Contents/Resources/setup-local-speech"
        self.script.parent.mkdir(parents=True)
        shutil.copyfile(Path(__file__).with_name("setup-local-speech"),self.script)
        self.speech=self.home/"Library/Application Support/Cloudy/LocalSpeech"
        self.env={"HOME":str(self.home),"PATH":str(self.bin),"TMPDIR":str(self.home)}

    def stub(self,filename,code):
        filename.parent.mkdir(parents=True,exist_ok=True)
        filename.write_text("#!/bin/sh\n"+code+"\n")
        filename.chmod(0o700)

    def check(self,option,reason=None,pretend_other_version=False):
        # A temporary script running under a simulated non-3.12 Python
        # exercises offline discovery on developer machines with 3.12.
        if pretend_other_version:
            self.script.write_text(self.script.read_text().replace(
                "if sys.version_info[:2]==(3,12):","if False:"))
        argv=[sys.executable,"-IB",self.script,option]
        if sys.platform=="darwin":
            argv=["/usr/bin/sandbox-exec","-p","(version 1)(allow default)(deny network*)"]+argv
        result=subprocess.run(argv,env=self.env,capture_output=True,text=True,timeout=12)
        if reason:
            self.assertNotEqual(result.returncode,0)
            self.assertIn(reason,result.stderr)
        else:
            self.assertEqual(result.returncode,0,result.stderr)
            self.assertIn("Verified Parakeet",result.stdout)
        self.assertFalse(list(self.home.rglob("*.partial")))
        self.assertFalse(list(self.home.rglob("*.onnx")))
        if self.script.parent.name=="Resources":
            self.assertFalse((self.script.parents[2]/"Build").exists())

    def fixture(self,developer=False):
        if developer:
            self.script=self.home/"project/tools/setup-local-speech"
            self.script.parent.mkdir(parents=True)
            shutil.copyfile(Path(__file__).with_name("setup-local-speech"),self.script)
            self.speech=self.home/"project/Build/LocalSpeech"
        # Only a tiny pinned config is needed. Never invoke curl, even on a regression.
        model=self.speech/"parakeet/config.json"
        model.parent.mkdir(parents=True)
        model.write_bytes(b"fixture")
        pins={"config.json":hashlib.sha256(model.read_bytes()).hexdigest()}
        self.script.write_text(self.script.read_text().replace(
            "def digest(path):",f"FILES={pins!r}\ndef digest(path):").replace(
            "/usr/bin/curl","/usr/bin/false"))
        self.pending=self.speech/".setup-pending"
        self.sources=self.script.parent/"local-speech"
        self.stub(self.bin/"uv",'''[ "$1" = pip ] && [ -f "$SPEECH_ROOT/.setup-pending" ] || exit 2
: > "$HOME/pip-called"
[ ! -f "$HOME/fail-pip" ]''')
        self.stub(self.speech/"runtime/bin/python",'''[ "$1" = -ISB ] && exit 0
[ "$1" = -IBu ] && [ -f "$2" ] && [ -f parakeet/config.json ] && [ -d tmp ] || exit 5
[ ! -e "$SPEECH_ROOT/start" ] || : > "$HOME/saw-live-launcher"
printf '%s' "$REPLY"''')
        self.stub(self.sources/"start",'''cd -P "${0%/*}" || exit 1
exec ./runtime/bin/python -IBu ./recognize.py''')
        for name in ("recognize.py","NOTICE.md","requirements.txt"):
            (self.sources/name).write_text("fixture")
        self.env.update(SPEECH_ROOT=str(self.speech),REPLY="PAR3")

    def test_failed_probe_does_not_publish_and_can_be_retried(self):
        self.fixture()
        self.env["REPLY"]="wrong"
        self.check("--download","Could not initialize local speech")
        self.assertTrue(self.pending.is_file())
        self.assertFalse((self.speech/"start").exists())
        self.check("--check","Run --download again")
        self.env["REPLY"]="PAR3"
        self.check("--download")
        self.assertFalse(self.pending.exists())
        self.assertFalse((self.home/"saw-live-launcher").exists())
        self.assertTrue(os.access(self.speech/"start",os.X_OK))
        self.env["PATH"]=str(self.home/"empty")
        self.check("--check")

    def test_fresh_runtime_and_interruption_before_marker_removal(self):
        self.fixture()
        (self.speech/"runtime/bin/python").rename(self.home/"python312")
        self.stub(self.bin/"uv",'''case "$1" in
    python) echo "$HOME/python312" ;;
    venv) [ -f "$SPEECH_ROOT/.setup-pending" ] &&
          /bin/ln -s "$HOME/python312" "$SPEECH_ROOT/runtime/bin/python" ;;
    pip) [ -f "$SPEECH_ROOT/.setup-pending" ] ;;
    *) exit 1 ;;
esac''')
        self.check("--download",pretend_other_version=True)
        self.assertFalse(self.pending.exists())
        # Simulate a stop after replacing start but before clearing the marker.
        self.pending.touch()
        self.check("--check","Run --download again")
        self.check("--download")
        self.assertFalse(self.pending.exists())
        self.check("--check")

    def test_failed_repair_keeps_old_launcher_and_blocks_incomplete_runtime(self):
        self.fixture()
        launcher=self.speech/"start"
        self.stub(launcher,"exit 1")
        original=launcher.read_bytes()
        (self.home/"fail-pip").touch()
        self.check("--download","CalledProcessError")
        self.assertTrue(self.pending.is_file())
        (self.home/"fail-pip").unlink()
        self.env["REPLY"]="PAR3-extra"
        self.check("--download","Could not initialize local speech")
        self.assertEqual(launcher.read_bytes(),original)
        self.assertTrue(self.pending.is_file())
        self.check("--check","Run --download again")
        self.env["REPLY"]="PAR3"
        self.check("--download")
        self.assertEqual(launcher.read_bytes(),(self.sources/"start").read_bytes())
        self.assertFalse(self.pending.exists())

    def test_existing_developer_install_needs_no_marker_or_reinstall(self):
        self.fixture(developer=True)
        (self.speech/"tmp").mkdir()
        for name in ("start","recognize.py","NOTICE.md"):
            shutil.copy2(self.sources/name,self.speech/name)
        launcher=self.speech/"start"
        before=launcher.stat().st_ino
        self.check("--check")
        self.assertFalse((self.home/"project/.build/VoiceModelQA").exists())
        self.check("--download")
        self.assertEqual(launcher.stat().st_ino,before)
        self.assertFalse(self.pending.exists())
        self.assertFalse((self.home/"pip-called").exists())
        self.env["PATH"]=str(self.home/"empty")
        self.check("--download","Install uv before downloading")
        self.assertFalse(self.pending.exists())
        self.check("--check")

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
