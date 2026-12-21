import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from friday_voice.mimo import mimo_api_key


class MiMoKeyFileTests(unittest.TestCase):
    def test_private_file_and_mode(self):
        with tempfile.TemporaryDirectory() as home:
            keyfile = Path(home) / ".config/friday-voice/mimo-api-key.md"
            keyfile.parent.mkdir(parents=True)
            keyfile.write_text("dummy-key", encoding="utf-8")
            keyfile.chmod(0o600)
            with patch.dict(os.environ, {"HOME": home, "MIMO_API_KEY": ""}):
                self.assertEqual(mimo_api_key(), "dummy-key")
                keyfile.chmod(0o644)
                self.assertIsNone(mimo_api_key())

    def test_symlink_is_not_read(self):
        with tempfile.TemporaryDirectory() as home:
            keyfile = Path(home) / ".config/friday-voice/mimo-api-key.md"
            keyfile.parent.mkdir(parents=True)
            target = Path(home) / "target"
            target.write_text("dummy-key", encoding="utf-8")
            target.chmod(0o600)
            keyfile.symlink_to(target)
            with patch.dict(os.environ, {"HOME": home, "MIMO_API_KEY": ""}):
                with patch("friday_voice.mimo.subprocess.run") as run:
                    run.return_value.returncode = 1
                    run.return_value.stdout = ""
                    self.assertIsNone(mimo_api_key())

    def test_environment_takes_precedence(self):
        with patch.dict(os.environ, {"MIMO_API_KEY": "env-dummy"}):
            self.assertEqual(mimo_api_key(), "env-dummy")

