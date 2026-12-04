# Omi Notes

Omi Notes connects directly to an Omi pendant over Bluetooth LE. Start a clip from the iPhone, stop it within 30 seconds, and review the English transcript before saving it to the inbox. The app holds audio in memory while it needs it for transcription or retry. It uses Apple Speech with on-device recognition required. If the on-device recognizer is unavailable, capture or transcription reports the problem.

Saved notes and unfinished transcript drafts live in the iPhone’s app container with file protection and backup exclusion. The receiver pairing lives in the device-only Keychain. A saved note stays on the iPhone until you open it and choose **Send to Mac**. Pending deliveries retry while the app is active and when connectivity returns. The receiver verifies the pairing key over pinned HTTPS and stores one JSON file per note ID.

## Build and install on the iPhone

Install Xcode, CMake, and Bun on the Mac you build from. Clone Omi Notes and the public Exact SDK into sibling directories:

```sh
git clone https://github.com/rami-maalouf/omi-notes.git
git clone https://github.com/expo/exact.git
git -C exact checkout --detach f00647bc8c71d0b2d1093c2c581163aab8684fb6
cd omi-notes
```

If Exact is already checked out elsewhere, set `EXACT` to its absolute path when you run `bun exact.mjs`. To install on your own iPhone under a different development team, use your own bundle identifier in both `id` and `app.id` in `app.json`.

Build locally from the Omi Notes directory:

```sh
./tools/prepare-opus.sh
EXACT_FEEDBACK=0 bun exact.mjs ios --device --phone "<iPhone name or UDID>"
```

The first command builds the pinned libopus dependency for iPhone and the local iPhone simulator. It downloads the source once and checks its SHA-256 digest. The iPhone needs Developer Mode and an Exact-compatible development signing identity and provisioning profile on the Mac. Use the signed development app path printed by Exact. If Exact has only built the bundle, install it and open **Omi Notes** on the phone:

```sh
xcrun devicectl device install app --device "<iPhone UDID>" "<signed .app path>"
```

For simulator UI checks, use `EXACT_FEEDBACK=0 bun exact.mjs ios --sim "<simulator name or UDID>"`. The simulator displays the no-device state.

## First physical capture

1. Turn on the pendant and disconnect any other app currently using its BLE stream. Open **Omi Notes**, choose **Connect Pendant**, and select your pendant from the discovered devices. Allow Bluetooth when prompted.
2. Check that **Connected** appears alongside a codec ID. The app reads the GATT codec byte and shows the Device Information model when the firmware exposes it. Omi CV1 normally reports 21 (Opus, 20 ms). DevKit normally reports 20 (Opus, 10 ms).
3. With Wi-Fi and cellular off and Bluetooth on, tap **Start Capture**, speak for several seconds, and tap **Stop Capture**. Allow Speech Recognition when prompted. Check that a transcript arrives, correct it, save it, and reopen it from the inbox. Reopen the app and confirm the note is still there.
4. In **Settings**, enable **Button Capture**. Lock the phone, double-press the pendant button, speak, and double-press again. Unlock and check the draft, or let transcription retry on unlock if iOS deferred recognition. Repeat once using the 30-second limit. Check that the pendant doesn’t start another clip while a transcript draft is waiting for review.
5. Test restoration after iOS terminates the app while Bluetooth is active. Trigger a pendant event and check that the remembered connection and button subscription return and that a new capture starts only after a deliberate button gesture. A swipe-up force quit suppresses Bluetooth relaunch on iOS. If the app is terminated mid-clip, the in-memory clip is lost and the previous recording does not resume.

The [Omi BLE protocol](https://github.com/BasedHardware/omi/blob/main/sdks/device/PROTOCOL.md) describes the codec characteristic. The [Omi firmware](https://github.com/BasedHardware/omi/blob/main/omi/firmware/omi/src/lib/core/button.c) defines the double-press event used for capture. Exact derives the iOS permission strings and `bluetooth-central` background mode from the [app’s grants](https://exact.expo.dev/reference/developer/generate-typescript-data-source-types#bluetooth-in-a-native-module).

## First Mac mini delivery

Copy `receiver/server.ts` to a folder on the Mac mini with Bun installed. On the Mac mini, run the following from the directory containing `receiver/`. Replace `mac-mini.local` with its actual local hostname or private IPv4 address. Use the same address in both commands.

```sh
bun receiver/server.ts serve mac-mini.local
```

In a second terminal, print the pairing details. The pairing key is private.

```sh
bun receiver/server.ts pairing mac-mini.local
```

Connect the iPhone to the same home network. In **Settings**, enter the printed HTTPS address, SHA-256 fingerprint, and pairing key. Tap **Pair Receiver** and allow Local Network access if prompted. If macOS asks whether to allow incoming connections for Bun, allow it on the Mac mini.

1. Save a test note on the phone and confirm the Mac inbox stays empty until you choose **Send to Mac**.
2. Stop the receiver before sending. The note should show **Queued for Mac**. Restart the receiver, then use **Retry Delivery** or wait for a retry while the app is active.
3. Check that the phone shows **Delivered to Mac** and that the inbox has one JSON file for the note. The file contains the note ID, UTC creation time, and transcript.

```sh
ls -l "$HOME/Library/Application Support/Omi Notes Receiver/inbox"
```

The receiver also keeps its key and certificate under `~/Library/Application Support/Omi Notes Receiver`. Keep this directory on the Mac’s local disk. The server runs in the foreground and listens on TCP 8443 by default. `OMI_BIND` can restrict the listening interface, and `OMI_PORT` can change the port. Run with the same port when printing the pairing details.

## Local checks

```sh
bun exact.mjs contract build app.contract --json
bun test receiver
```

The receiver tests use ephemeral loopback TLS and a temporary inbox. They cover rejected credentials, invalid payloads, concurrent retries, and conflicting note IDs.

With the host libopus development files available through `pkg-config`, run `./tools/test-audio.sh` to exercise the Swift decoder with generated 10 and 20 ms Opus frames, fragmentation, packet loss, and PCM.

## License

Omi Notes is licensed under [MIT](LICENSE). The Exact-generated scaffold carries the upstream Expo copyright notice. The iPhone build links [libopus 1.5.2](https://github.com/xiph/opus/tree/v1.5.2), which is distributed under its own BSD license.
