# Friday for Skydive

[简体中文](README.md) · **English** | [MiMo setup](docs/MIMO.md) · [License](LICENSE)

Friday is one manually launched macOS menu bar app for voice activation, spoken replies and idle muting. There is no login item or separate wake app. Voice control is experimental. Phrase and simulated timer checks passed, but live wake and mute behavior still needs verification.

## Install

Use an Apple silicon Mac with macOS 14.2 or newer, Xcode command line tools and a ChatGPT desktop account with Skydive access. Development builds were tested on macOS 26. Speech playback needs Python 3.14. From the extracted project root:

```bash
chmod +x bin/friday-voice friday/build.sh friday/probe/build.sh friday/trials/esc-trials.sh
bash friday/build.sh --install
open ~/Applications/Friday.app
```

Keep this folder in place for the speech scripts. Move an existing Friday.app aside before reinstalling. Quit older Jarvis helpers to avoid duplicate hotkeys. Grant Friday Accessibility, Microphone and Speech Recognition access. Enable offline English and Chinese speech recognition on the Mac. Launch Friday manually when needed.

## Use

- Say “Sky Dive” to request voice input. With no launcher visible, Friday tries Control + Space. Check for conflicting shortcuts.
- Say “休息一下” to mute Skydive. After 300 seconds without new recognized speech Friday also tries the mute button. This does not send Esc. The separate walk-away Auto-Stop feature can end tasks and defaults to off.
- Confirm the actual mic icon. Background speech, recognition errors, UI changes and exhausted usage can affect results.
- Use Control + Option + J to speak text and Control + Option + period to stop playback. Optional [Skydive instructions](skydive/custom-instructions.md) can route replies to Friday.
- Wake recognition is on-device only. Friday does not write wake audio or transcripts to disk. Its local mic stays open after Skydive is muted. Pause it in the menu or quit Friday. To stop both microphones, also mute Skydive.
- [MiMo](docs/MIMO.md) sends selected text to Xiaomi and may incur charges. No key is included. Local alternatives include macOS speech and Kokoro.

## Optional local English speech
**1. Local voice** (inside the project; git-ignored):

```bash
/opt/homebrew/bin/python3.13 -m venv .venv-tts && .venv-tts/bin/pip install kokoro-onnx soundfile
```

```bash
mkdir -p models/tts && cd models/tts && curl -LO https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.1/kokoro-v1.0.onnx && curl -LO https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.1/voices-v1.0.bin
```

Check it:

```bash
bin/friday-voice say "Good evening, sir. Diagnostics are complete."
```


## Credits

Maintained by [zqq3999](https://github.com/zqq3999). Based on [Jarvis for Skydive by plazatm](https://github.com/plazatm/skydive-jarvis-voice), with Chinese MiMo support, voice activation and integrated mute controls. Original copyright and [MIT license](LICENSE) retained. Independent of OpenAI and Xiaomi.

## Contributing

Fork the repository, work on a branch and open a pull request against main. Include test results and keep credentials and personal data out of commits. [Contribution guide in Chinese](CONTRIBUTING.md).
