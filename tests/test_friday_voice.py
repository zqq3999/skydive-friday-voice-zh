"""Offline tests. All text is synthetic; the network is never touched."""

from __future__ import annotations

import io
import json
import os
import tempfile
import unittest
import urllib.error
from pathlib import Path
from unittest import mock

from friday_voice import backends, config, hook
from friday_voice.speechify import speechify

SYNTHETIC_REPLY = (
    "## Done\n"
    "I've **tidied** the `Downloads` folder.\n\n"
    "- Moved 12 files to /Users/test/Archive/2026\n"
    "- See [the report](https://example.com/report)\n\n"
    "```python\nprint('hello')\n```\n"
)


class TempHome(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self._env = mock.patch.dict(os.environ, {"FRIDAY_VOICE_HOME": self._tmp.name})
        self._env.start()
        # Any accidental network call fails loudly.
        self._net = mock.patch(
            "urllib.request.urlopen", side_effect=AssertionError("network used in test")
        )
        self._net.start()

    def tearDown(self) -> None:
        self._net.stop()
        self._env.stop()
        self._tmp.cleanup()


class SpeechifyTests(unittest.TestCase):
    def test_markdown_becomes_plain_speech(self) -> None:
        out = speechify(SYNTHETIC_REPLY)
        self.assertNotIn("#", out)
        self.assertNotIn("**", out)
        self.assertNotIn("```", out)
        self.assertNotIn("https://", out)
        self.assertNotIn("/Users/test", out)
        self.assertIn("tidied the Downloads folder.", out)
        self.assertIn("the report", out)
        self.assertIn("the file path on screen", out)
        self.assertIn("I've left the code on screen, sir.", out)

    def test_empty_and_whitespace_say_nothing(self) -> None:
        self.assertEqual(speechify(""), "")
        self.assertEqual(speechify("   \n "), "")

    def test_truncates_at_sentence_boundary(self) -> None:
        text = " ".join(f"Sentence number {i} is here." for i in range(50))
        out = speechify(text, max_chars=120)
        self.assertLessEqual(len(out), 120)
        self.assertTrue(out.endswith("The rest is on screen, sir."))
        self.assertIn("Sentence number 0 is here.", out)

    def test_long_inline_code_is_replaced(self) -> None:
        out = speechify("Run `git rebase --onto main feature-branch` now.")
        self.assertIn("that snippet", out)

    def test_address_can_be_blank(self) -> None:
        out = speechify("```\nx\n```", address="")
        self.assertEqual(out, "I've left the code on screen.")


class ConfigTests(TempHome):
    def test_defaults_without_file(self) -> None:
        cfg = config.load()
        self.assertEqual(cfg.backend, "auto")
        self.assertFalse(cfg.hook.allow_cloud)

    def test_file_overrides_and_int_to_float(self) -> None:
        Path(self._tmp.name, "friday-voice.toml").write_text(
            '[voice]\nbackend = "say"\n[elevenlabs]\nspeed = 1\n[say]\nrate = 200\n'
        )
        cfg = config.load()
        self.assertEqual(cfg.backend, "say")
        self.assertEqual(cfg.elevenlabs.speed, 1.0)
        self.assertEqual(cfg.say.rate, 200)

    def test_rejects_bad_values(self) -> None:
        for raw in (
            {"voice": {"backend": "robot"}},
            {"say": {"rate": "fast"}},
            {"say": {"pitch": 3}},
            {"hook": {"max_chars": 5}},
        ):
            with self.subTest(raw=raw), self.assertRaises(config.ConfigError):
                config.parse(raw)


class ChooseBackendTests(TempHome):
    def setUp(self) -> None:
        super().setUp()
        # Decide each case explicitly instead of depending on what's installed.
        patcher = mock.patch.object(backends, "neural_available", return_value=False)
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_hook_never_uses_cloud_without_consent(self) -> None:
        cfg = config.parse({"voice": {"backend": "elevenlabs"}, "elevenlabs": {"voice_id": "v"}})
        with mock.patch.object(backends, "elevenlabs_api_key", return_value="k"):
            chosen = backends.choose(cfg, allow_cloud=False)
        self.assertIsInstance(chosen, backends.SayBackend)

    def test_cloud_with_consent_key_and_voice(self) -> None:
        cfg = config.parse({"elevenlabs": {"voice_id": "v"}})
        with mock.patch.object(backends, "elevenlabs_api_key", return_value="k"):
            chosen = backends.choose(cfg, allow_cloud=True)
        self.assertIsInstance(chosen, backends.FallbackBackend)

    def test_missing_key_falls_back_to_say(self) -> None:
        cfg = config.parse({"elevenlabs": {"voice_id": "v"}})
        with mock.patch.object(backends, "elevenlabs_api_key", return_value=None):
            chosen = backends.choose(cfg, allow_cloud=True)
        self.assertIsInstance(chosen, backends.SayBackend)

    def test_none_backend(self) -> None:
        chosen = backends.choose(config.parse({"voice": {"backend": "none"}}), allow_cloud=True)
        self.assertIsInstance(chosen, backends.NoneBackend)

    def test_neural_is_local_voice_when_installed(self) -> None:
        with mock.patch.object(backends, "neural_available", return_value=True):
            chosen = backends.choose(config.Config(), allow_cloud=False)
        self.assertIsInstance(chosen, backends.FallbackBackend)
        self.assertIsInstance(chosen.primary, backends.NeuralBackend)
        self.assertIsInstance(chosen.secondary, backends.SayBackend)

    def test_neural_never_replaced_by_cloud_without_consent(self) -> None:
        cfg = config.parse({"voice": {"backend": "elevenlabs"}, "elevenlabs": {"voice_id": "v"}})
        with mock.patch.object(backends, "neural_available", return_value=True), \
                mock.patch.object(backends, "elevenlabs_api_key", return_value="k"):
            chosen = backends.choose(cfg, allow_cloud=False)
        self.assertIsInstance(chosen.primary, backends.NeuralBackend)

    def test_cloud_falls_back_to_neural(self) -> None:
        cfg = config.parse({"elevenlabs": {"voice_id": "v"}})
        with mock.patch.object(backends, "neural_available", return_value=True), \
                mock.patch.object(backends, "elevenlabs_api_key", return_value="k"):
            chosen = backends.choose(cfg, allow_cloud=True)
        self.assertIsInstance(chosen.primary, backends.ElevenLabsBackend)
        self.assertIsInstance(chosen.secondary.primary, backends.NeuralBackend)

    def test_neural_selected_but_missing_uses_say(self) -> None:
        chosen = backends.choose(config.parse({"voice": {"backend": "neural"}}), allow_cloud=False)
        self.assertIsInstance(chosen, backends.SayBackend)

    def test_say_backend_ignores_neural(self) -> None:
        with mock.patch.object(backends, "neural_available", return_value=True):
            chosen = backends.choose(config.parse({"voice": {"backend": "say"}}), allow_cloud=True)
        self.assertIsInstance(chosen, backends.SayBackend)


class NeuralBackendTests(TempHome):
    def test_helper_failure_raises_speech_error(self) -> None:
        failed = mock.Mock(returncode=1, stderr="boom")
        with mock.patch.object(backends, "neural_available", return_value=True), \
                mock.patch.object(backends.subprocess, "run", return_value=failed):
            with self.assertRaises(backends.SpeechError):
                backends.NeuralBackend(config.NeuralSettings()).synthesize("Test, sir.")

    def test_not_installed_raises_speech_error(self) -> None:
        with mock.patch.object(backends, "neural_available", return_value=False):
            with self.assertRaises(backends.SpeechError):
                backends.NeuralBackend(config.NeuralSettings()).synthesize("Test, sir.")

    def test_text_goes_to_stdin_not_argv(self) -> None:
        seen: dict[str, object] = {}

        def fake_run(argv: list[str], **kwargs: object) -> mock.Mock:
            seen["argv"], seen["input"] = argv, kwargs.get("input")
            out = argv[argv.index("--out") + 1]
            open(out, "wb").close()
            return mock.Mock(returncode=0, stderr="")

        with mock.patch.object(backends, "neural_available", return_value=True), \
                mock.patch.object(backends.subprocess, "run", side_effect=fake_run):
            backends.NeuralBackend(config.NeuralSettings(voice="bm_lewis")).synthesize("Secret text, sir.")
        self.assertEqual(seen["input"], "Secret text, sir.")
        self.assertNotIn("Secret text, sir.", " ".join(seen["argv"]))
        self.assertIn("bm_lewis", seen["argv"])

    def _fake_warm(self, n: int):
        def fake(request: dict, timeout: float) -> mock.Mock:
            from pathlib import Path
            d = Path(request["stream_dir"])
            for i in range(n):
                (d / f"{i:03d}.wav").write_bytes(b"RIFF")
            (d / "done").touch()
            return mock.Mock()
        return fake

    def test_streaming_plays_every_chunk_in_order(self) -> None:
        played: list[str] = []
        def fake_play(argv: list[str], wait: bool) -> int:
            played.append(argv[-1].rsplit("/", 1)[-1]); return 0
        with mock.patch.object(backends, "neural_available", return_value=True), \
                mock.patch.object(backends, "_warm_voice_request", side_effect=self._fake_warm(3)), \
                mock.patch.object(backends, "_play", side_effect=fake_play):
            backends.NeuralBackend(config.NeuralSettings()).speak("One. Two. Three.")
        self.assertEqual(played, ["000.wav", "001.wav", "002.wav"])

    def test_streaming_stops_when_player_is_stopped(self) -> None:
        played: list[str] = []
        def fake_play(argv: list[str], wait: bool) -> int:
            played.append(argv[-1]); return -15   # killed by Stop
        with mock.patch.object(backends, "neural_available", return_value=True), \
                mock.patch.object(backends, "_warm_voice_request", side_effect=self._fake_warm(3)), \
                mock.patch.object(backends, "_play", side_effect=fake_play):
            backends.NeuralBackend(config.NeuralSettings()).speak("One. Two. Three.")
        self.assertEqual(len(played), 1)
        self.assertTrue((config.state_dir() / "stream" / "cancel").exists())

    def test_voice_choice_overrides_config_and_resets(self) -> None:
        settings = config.NeuralSettings(voice="bm_george")
        self.assertEqual(backends.chosen_neural_voice(settings), "bm_george")
        backends.set_neural_voice("bm_daniel")
        self.assertEqual(backends.chosen_neural_voice(settings), "bm_daniel")
        backends.set_neural_voice(None)
        self.assertEqual(backends.chosen_neural_voice(settings), "bm_george")

    def test_unknown_voice_rejected(self) -> None:
        with self.assertRaises(ValueError):
            backends.set_neural_voice("not_a_voice")

    def test_neural_config_parses(self) -> None:
        cfg = config.parse({"voice": {"backend": "neural"}, "neural": {"voice": "bm_fable", "speed": 1}})
        self.assertEqual(cfg.backend, "neural")
        self.assertEqual(cfg.neural.voice, "bm_fable")
        self.assertEqual(cfg.neural.speed, 1.0)


class ElevenLabsRequestTests(TempHome):
    def test_request_shape(self) -> None:
        captured: dict[str, object] = {}

        class FakeResponse(io.BytesIO):
            def __enter__(self) -> "FakeResponse":
                return self

            def __exit__(self, *exc: object) -> None:
                return None

        def fake_urlopen(request: object, timeout: float) -> FakeResponse:
            captured["request"] = request
            captured["timeout"] = timeout
            return FakeResponse(b"ID3fake-mp3")

        settings = config.ElevenLabsSettings(voice_id="voice/1", timeout_seconds=7.0)
        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
            audio = backends.ElevenLabsBackend(settings, "test-key").synthesize("Good evening.")

        req = captured["request"]
        assert isinstance(req, backends.urllib.request.Request)
        self.assertEqual(audio, b"ID3fake-mp3")
        self.assertEqual(captured["timeout"], 7.0)
        self.assertIn("/v1/text-to-speech/voice%2F1?output_format=mp3_44100_128", req.full_url)
        self.assertEqual(req.get_header("Xi-api-key"), "test-key")
        assert isinstance(req.data, bytes)
        body = json.loads(req.data)
        self.assertEqual(body["text"], "Good evening.")
        self.assertEqual(body["voice_settings"]["stability"], 0.55)

    def test_http_error_becomes_speech_error_and_falls_back(self) -> None:
        err = urllib.error.HTTPError("u", 401, "no", {}, None)  # type: ignore[arg-type]
        el = backends.ElevenLabsBackend(config.ElevenLabsSettings(voice_id="v"), "k")
        spare = backends.NoneBackend(spoken=[])
        with mock.patch("urllib.request.urlopen", side_effect=err):
            backends.FallbackBackend(el, spare).speak("Systems nominal.")
        self.assertEqual(spare.spoken, ["Systems nominal."])

    def test_missing_voice_id(self) -> None:
        with self.assertRaises(backends.SpeechError):
            backends.ElevenLabsBackend(config.ElevenLabsSettings(), "k").synthesize("x")


def _payload(**overrides: object) -> str:
    data: dict[str, object] = {
        "session_id": "s-1",
        "turn_id": "t-1",
        "hook_event_name": "Stop",
        "stop_hook_active": False,
        "last_assistant_message": "All systems are operational.",
    }
    data.update(overrides)
    return json.dumps(data)


class HookTests(TempHome):
    def test_speaks_synthetic_reply(self) -> None:
        spare = backends.NoneBackend(spoken=[])
        said = hook.handle(_payload(), config.Config(), backend=spare)
        self.assertEqual(said, "All systems are operational.")
        self.assertEqual(spare.spoken, ["All systems are operational."])

    def test_null_message_says_nothing(self) -> None:
        spare = backends.NoneBackend(spoken=[])
        self.assertIsNone(hook.handle(_payload(last_assistant_message=None), config.Config(), backend=spare))
        self.assertEqual(spare.spoken, [])

    def test_muted_says_nothing(self) -> None:
        hook.set_muted(True)
        spare = backends.NoneBackend(spoken=[])
        self.assertIsNone(hook.handle(_payload(), config.Config(), backend=spare))
        hook.set_muted(False)
        self.assertEqual(hook.handle(_payload(), config.Config(), backend=spare), "All systems are operational.")

    def test_other_events_ignored(self) -> None:
        spare = backends.NoneBackend(spoken=[])
        self.assertIsNone(hook.handle(_payload(hook_event_name="PreToolUse"), config.Config(), backend=spare))

    def test_probe_logs_metadata_not_text(self) -> None:
        self.assertIsNone(hook.handle(_payload(), config.Config(), probe=True))
        line = (config.state_dir() / "probe.jsonl").read_text().strip()
        record = json.loads(line)
        self.assertEqual(record["event"], "Stop")
        self.assertEqual(record["message_chars"], len("All systems are operational."))
        self.assertNotIn("operational", line)
        self.assertNotIn("s-1", line)

    def test_run_always_prints_json_and_exits_zero(self) -> None:
        for raw in ("not json", "[]", _payload(last_assistant_message=5)):
            out = io.StringIO()
            with self.subTest(raw=raw):
                code = hook.run(io.StringIO(raw), out, config.Config)
                self.assertEqual(code, 0)
                self.assertEqual(json.loads(out.getvalue()), {})

    def test_run_survives_config_error(self) -> None:
        def broken() -> config.Config:
            raise config.ConfigError("bad")

        out = io.StringIO()
        self.assertEqual(hook.run(io.StringIO(_payload()), out, broken), 0)
        self.assertEqual(out.getvalue().strip(), "{}")


class StopPlaybackTests(TempHome):
    def test_does_not_kill_unrelated_process(self) -> None:
        (config.state_dir() / "player.pid").write_text(str(os.getpid()))
        with mock.patch("os.kill") as kill:
            self.assertFalse(backends.stop_playback())
        kill.assert_not_called()

    def test_no_pid_file(self) -> None:
        self.assertFalse(backends.stop_playback())


if __name__ == "__main__":
    unittest.main()
