# Pocket Libre on Mac mini and iPhone

Pocket records to its own storage. The Mac mini pulls finished files over Bluetooth and saves them under `~/Pocket Libre`. The same library in Safari lets you trigger a Pocket sync, upload audio from the iPhone, play recordings, and save the originals, transcripts, and summaries. Safari uses the Mac mini's Bluetooth connection. For audio already on the iPhone, use the Files picker. In Voice Memos, use **Share → Save to Files** first.

Whisper transcribes audio on the Mac mini. Ollama summarizes the transcript there. The optional Cloudflare Tunnel carries HTTPS requests between Safari and the Mac mini. The Mac is the permanent library. Use the save buttons for copies you need when the Mac is offline. Keep the Mac awake and signed in for the login services to run.

## Prepare the Mac

From this checkout, with Homebrew and Python 3.12 available:

```sh
brew install ffmpeg cloudflared
python3.12 -m venv "$HOME/Library/Application Support/Pocket Libre/venv"
source "$HOME/Library/Application Support/Pocket Libre/venv/bin/activate"
pip install .
```

Install and start the Ollama Mac app, then run:

```sh
ollama pull llama3.2:latest
python -c 'import whisper; whisper.load_model("base")'
pocket-libre mobile
```

Open [the local library](http://127.0.0.1:8266). Sign in as `pocket` with the password in `~/.pocket-libre/mobile-password`. The app generates that file the first time it starts. Stop the foreground command before installing the login service:

```sh
python scripts/macos-service.py
```

Original imports are stored by content under `~/Pocket Libre/imports`; a repeated upload of the same bytes reuses the original. A Pocket sync preserves recordings on the device. Failed processing keeps the audio and any transcript already written. The dashboard lets you retry after fixing the issue on the Mac, and the worker resumes unfinished files on restart. Logs are under `~/Library/Application Support/Pocket Libre`. Keep that directory and the library out of Git.

## Connect the iPhone over Cloudflare

1. In Cloudflare Zero Trust, create a **self-hosted Access application** for a hostname on your Cloudflare-managed domain. Allow only your sign-in email. Require HTTPS and set the hostname to bypass Cloudflare cache.
2. Create a **named, remotely managed Tunnel**. Add a public hostname route for that same hostname, targeting `http://127.0.0.1:8266`. Enable **Protect with Access** for the route and select the Access application's audience. Keep the original `pocket-libre web` port (8265) local.
3. Copy the tunnel connector token into an owner-only file outside the checkout, then pass its path to `python scripts/macos-service.py --tunnel-token-file /absolute/path/to/token`. The launcher stores a private copy for the connector's login service.
4. Open the HTTPS address in iPhone Safari. Sign in to Cloudflare Access and then to Pocket Libre. Use **Share → Add to Home Screen** for quick access.
5. Upload a short M4A from Files. Check that the audio plays and that both text files appear. Imports support up to 90 MB per file. Keep Safari open until each upload finishes. Processing continues on the Mac after the upload is accepted.

See [Cloudflare's Access application guide](https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/self-hosted-public-app/), [Tunnel setup](https://developers.cloudflare.com/tunnel/get-started/), and [Protect with Access](https://developers.cloudflare.com/tunnel/reference/origin-parameters/#access).

## Pair when the recorder arrives

1. Identify your recorder model and firmware. For a fresh compatible Pocket, follow [the Pocket pairing instructions](../README.md#pairing-without-the-vendor-app). For one already paired to the vendor app, follow [the session key instructions](../README.md#getting-your-session-key) if you want to preserve that pairing.
2. Run `pocket-libre scan` from Terminal and grant macOS Bluetooth permission if prompted. Run `pocket-libre status` after pairing to check the firmware, connection, and clock. Close the vendor app while the Mac syncs.
3. Make a short recording, stop it, and keep the Pocket near the Mac. Tap **Sync Pocket** on the phone. Check the result in both browsers and in Finder. The service also checks nearby automatically once per minute.

The sync copies recordings saved by the device. How long it can record and how it behaves at capacity depend on the Pocket model, firmware, and settings.
