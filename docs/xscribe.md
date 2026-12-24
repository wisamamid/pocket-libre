# XScribe for iPhone and Mac mini

XScribe downloads finished Pocket recordings over Bluetooth, copies them to private iPhone storage, and sends them to the Mac library when the app is active and a connection is available. You can also import audio from Files. It keeps the original on the iPhone after the Mac confirms receipt. Swipe left on a sent recording to remove the iPhone copy. Keep the app open during Bluetooth transfers and uploads.

The Mac permanently stores the audio, timestamped transcript, summary, personal notes, and Markdown export under `~/Pocket Libre`. Whisper and Ollama run locally. The web library serves both the Mac browser and the iPhone app's Library tab. It supports full-text transcript search, audio playback, handwritten notes, and timestamped Q&A from the local model.

## Cloudflare setup

Use `xscribe.wisamamid.com` in the Cloudflare account that manages `wisamamid.com`.

1. Open [Cloudflare Zero Trust](https://one.dash.cloudflare.com/) and choose the account with the domain. Complete Zero Trust onboarding if prompted.
2. In **Access controls → Applications**, add a **Self-hosted** application called **XScribe**. Set the public hostname to `xscribe.wisamamid.com` and leave the path blank.
3. Add an **Allow** policy with an **Emails** rule containing only your own email. Enable **One-time PIN** as a sign-in method, then save.
4. In **Networks → Connectors → Cloudflare Tunnels**, create a **Cloudflared** tunnel called `xscribe-macmini`. Add a **Published application route** with subdomain `xscribe`, domain `wisamamid.com`, type **HTTP**, and origin `127.0.0.1:8266`.
5. In the route's **Additional application settings**, enable **Protect with Access** and select the XScribe application or its audience. Save the route. If the zone uses custom cache rules, add a bypass rule for this hostname.
6. Copy just the tunnel connector token from the connector setup command. Give it to the agent using a private credential field, or put it in an owner-only file outside the checkout and run `python scripts/macos-service.py --tunnel-token-file /absolute/path/to/token` from your Pocket Libre environment. The connector runs after login.
7. Open `https://xscribe.wisamamid.com` in a private window. You should see the Cloudflare sign-in prompt. After Access authentication, the library accepts username `pocket` and the password in `~/.pocket-libre/mobile-password` on your Mac.

[Access setup](https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/self-hosted-public-app/) · [Tunnel setup](https://developers.cloudflare.com/tunnel/get-started/) · [Protect with Access](https://developers.cloudflare.com/tunnel/reference/origin-parameters/#access)

## Install on an iPhone

For internal TestFlight access on the Xische team, open TestFlight with your invited
Apple Account, select **X-Scribe**, and install the latest build. Continue with
step 3 below. The beta is managed in [App Store Connect](https://appstoreconnect.apple.com/apps/6839596559/testflight/ios).

For a local development install from this checkout:

1. Open `ios/XScribe.xcodeproj` in Xcode on the Mac. Add your Apple Account in Xcode Settings and choose your team under **XScribe → Signing & Capabilities**.
2. Connect your iPhone, approve the trust prompt, and enable Developer Mode if prompted. Select the iPhone as the run destination and press **Run**.
3. In XScribe, open **Settings**, confirm the HTTPS library address, and enter the Mac library password and the same Pocket session key you use on the Mac. Keys are stored in iPhone Keychain.
4. Open **Library** once and complete the Cloudflare sign-in. Go to **Recordings** and import a short audio file to check the upload and processing workflow.
5. When the Pocket arrives, pair it on the Mac, stop any active recording, and disconnect the vendor app. On iPhone, tap **Find nearby Pocket**, select the device, and verify that a short recording appears in the offline queue. Then send it to the Mac and check the result in Library.

Xcode's free Personal Team is suitable for initial testing and requires periodic reprovisioning. [Apple developer account overview](https://developer.apple.com/help/account/basics/about-your-developer-account/) · [Enable Developer Mode](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)

## Enable speaker labels

1. Sign in to Hugging Face and accept the [Community-1 model conditions](https://huggingface.co/pyannote/speaker-diarization-community-1), then create a read token with access to the model.
2. Install the optional local dependency with `pip install '.[speaker-labels]'`. Store the token in the Mac's Pocket Libre configuration under `[api]` as `hf_token`, or send it using the private credential flow so the agent can configure it. Keep the token out of the repository.
3. The worker downloads the gated model once and adds speaker labels to existing and new transcripts. A two-person test recording is the best way to check the result. Labels describe voices within a recording. They do not identify people by name.

## Current limits

- iPhone uploads use the library's 90 MB per-file limit. The app keeps unsent originals for retry.
- The iPhone Bluetooth path supports the Pocket device family described in `PROTOCOL.md`. Firmware and transfer behavior need to be verified on the actual device.
- Live meeting capture from the Mac, calendar integration, and assigning real names across recordings are future work.

## Verify on an iPhone 17 simulator

Select **iPhone 17** in Xcode and run the XScribe scheme. Keep normal simulator signing enabled because XScribe stores its password in Keychain. The ordinary test run checks that a pending recording survives reopening the queue.

For the Mac integration test, use a disposable iPhone simulator and a loopback TLS certificate for `localhost`. Install the test CA in that simulator with `xcrun simctl keychain DEVICE add-root-cert CA.pem`. With speaker labels configured on the Mac, run `python scripts/ios-simulator-origin.py TWO-VOICE.wav TEST-DIR` in the Pocket Libre environment. Use a fresh test directory containing the TLS certificate and key as `server.pem` and `server.key`.

Set `XSCRIBE_SIM_ORIGIN` to `https://localhost:18443` and `XSCRIBE_SIM_PASSWORD` to the generated `TEST-DIR/test-password` value in the test target's environment. Run `testReconnectUploadsAndProcessesRecordingOnMac`. The test uses an isolated Mac library and a simulated Access cookie, and checks that the received audio matches the original with two speaker labels and a summary.
