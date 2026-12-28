"""Verify bundled Python runtime libraries keep portable signed Mach-O install names."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]


@unittest.skipUnless(sys.platform == "darwin", "Uses macOS Mach-O signing tools")
class RuntimePackagingTests(unittest.TestCase):
    def test_bundled_dylib_keeps_a_portable_signed_install_name(self):
        # This runtime library has a short ID with insufficient space for
        # Homebrew's longer absolute prefix: use the real failing binary. The
        # version moves with the pinned runtime, so find it rather than name it.
        candidates = sorted((ROOT / "App/.build/Runtime/lib").glob("itcl*/libitcl*.dylib"))
        if not candidates:
            self.skipTest("Bundled runtime is not prepared")
        original = candidates[0]
        with tempfile.TemporaryDirectory() as directory:
            library = Path(directory) / original.name
            shutil.copy2(original, library)
            subprocess.run([sys.executable, "-I", "-B", str(ROOT / "Tools/sign_runtime.py"), directory], check=True)
            identifier = subprocess.check_output(["/usr/bin/otool", "-D", str(library)], text=True).splitlines()[1].strip()
            self.assertEqual(identifier, "@rpath/" + library.name)
            subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(library)], check=True)
