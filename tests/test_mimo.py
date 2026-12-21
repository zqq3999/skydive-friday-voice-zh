import base64
import io
import json
import os
import unittest
from unittest.mock import patch
from friday_voice import backends, mimo
from friday_voice.config import Config, MimoSettings

WAV = b"RIFF\x04\x00\x00\x00WAVE"

class MimoTests(unittest.TestCase):
    def test_disabled_never_requests_key_or_network(self):
        with patch("friday_voice.mimo.mimo_api_key") as key, patch("friday_voice.mimo.urllib.request.urlopen") as network:
            backend = backends.choose(Config(backend="mimo"), allow_cloud=False)
            with self.assertRaises(backends.SpeechError):
                backend.synthesize("test")
            key.assert_not_called()
            network.assert_not_called()

    def test_request_and_response(self):
        payload = {"choices": [{"message": {"audio": {"data": base64.b64encode(WAV).decode()}}}]}
        with patch("friday_voice.mimo.urllib.request.urlopen", return_value=io.BytesIO(json.dumps(payload).encode())) as network:
            result = mimo.MimoBackend(MimoSettings(), "fake-key").synthesize("你好")
        self.assertEqual(result, WAV)
        req = network.call_args.args[0]
        self.assertEqual(req.full_url, mimo.API_URL)
        self.assertEqual(req.get_header("Api-key"), "fake-key")
        body = json.loads(req.data)
        self.assertEqual(body["messages"], [{"role": "assistant", "content": "你好"}])
        self.assertEqual(body["audio"]["format"], "wav")
        self.assertEqual(body["audio"]["voice"], MimoSettings().voice)

    def test_invalid_response_raises(self):
        with patch("friday_voice.mimo.urllib.request.urlopen", return_value=io.BytesIO(b"{}")):
            with self.assertRaises(backends.SpeechError):
                mimo.MimoBackend(MimoSettings(), "fake-key").synthesize("test")

    def test_playback_temporary_file_removed(self):
        paths = []
        def play(argv, wait):
            paths.append(argv[1])
            self.assertTrue(wait)
            self.assertTrue(os.path.exists(argv[1]))
        backend = mimo.MimoBackend(MimoSettings(), "fake-key")
        with patch.object(backend, "synthesize", return_value=WAV), patch("friday_voice.mimo._play", side_effect=play):
            backend.speak("test")
        self.assertEqual(len(paths), 1)
        self.assertFalse(os.path.exists(paths[0]))

