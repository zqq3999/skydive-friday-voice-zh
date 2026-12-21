# MiMo TTS (opt-in)

MiMo sends selected spoken text to Xiaomi's API. No key is included or enabled by this change. Review the account's current pricing before use.

Set `[voice] backend = "mimo"` only when ready. The `say --cloud` flag enables a single cloud call. For Friday app and hook replies, `[hook] allow_cloud = true` opts in to sending those replies to the selected cloud provider. Leave it false to block cloud requests.

The adapter looks for `MIMO_API_KEY` or a macOS Keychain generic password with service `friday-mimo` and account `api-key`. Do not put keys in the TOML file or command history.

Defaults are model `mimo-v2.5-tts`, voice `苏打`, WAV output. Other documented MiMo voices can be set in `[mimo]`. Missing permission or key raises an error instead of falling back to an English voice. Temporary audio is deleted after playback.

Run `PYTHONPATH=src python3 -m unittest discover -s tests` for offline tests. They mock the API and do not verify live audio or billing.

## Optional local key file

Friday can read a plaintext key from `~/.config/friday-voice/mimo-api-key.md` outside the project. It must be owned by your user, be a regular file, and have no group or other permissions (for example mode 0600). This avoids Keychain prompts but other processes running as your user can read it. Never share or commit this file. The environment variable takes precedence, followed by the file, then Keychain.

When the Friday key file is absent, the legacy private Jarvis key file is checked before Keychain. Never commit it.
