# CLAUDE.md

Guidance for AI coding assistants (and humans) working on Trrn. Read [README.md](README.md) first: it holds the architecture, ports, protocols, project status and the list of approaches already tried. This file only adds the working rules that are easy to miss.

## What Trrn is

One Flutter app with two roles:

- **Host (SIM phone, Android only):** holds the SIM, listens to Telecom and SMS, serves the client over local Wi-Fi (WebSocket `:47800`, UDP voice `:47804`, mDNS `_trrn._tcp`).
- **Client (carried phone, iOS or Android):** pairs with a 6-digit PIN, shows calls (CallKit on iOS), SMS, contacts and recents.

Call *audio* is the unsolved part. Only the ESP32 board (Bluetooth car kit on USB) is proven. Root and Shizuku paths exist but are unverified; see "Call audio: the hard problem" in the README.

## Build and test

```bash
flutter pub get
flutter analyze      # must be clean, CI fails on warnings
flutter test
flutter build apk --release
flutter build ios --release --no-codesign
```

CI (`.github/workflows/build.yml`) runs the same steps with Flutter 3.50.1 and Java 17 on every push and pull request. There is no emulator test for telephony: anything touching calls, SMS or audio needs a real device, so say in the PR what was and was not tested on hardware.

Firmware (`firmware/trrn-bridge/`) builds with ESP-IDF v5.4.2. When you change it, bump `TRRN_FW_VERSION`, copy the built `.bin` to `assets/firmware/trrn-bridge.bin` and update `assets/firmware/version.txt`.

Releases: push a `vX.Y.Z` tag, or run the Build & Release workflow with `release_tag`. The app version comes from the tag.

## Where things live

- `lib/protocol.dart`: every WebSocket message type. Add new messages here with a comment giving the fields, and keep old clients working (ignore unknown types, default missing fields).
- `lib/host_service.dart` / `lib/client_service.dart`: the two roles. Host talks to Kotlin through method channels.
- `android/.../TrrnApplication.kt`: host engine, Telecom, SMS, contacts, SIM channels.
- `android/.../TrrnInCallService.kt`: companion InCallService (call state, DTMF, mute, hold).
- `android/.../CallAudioBridge.kt` + `CallAudioHelper.kt`: starts and runs the privileged audio helper. The helper runs in a separate `app_process`, as uid 0 (root via `su`) or uid 2000 (Shizuku). It is not the app process: no app context, no Flutter, talk to it over its local socket only.
- `ios/Runner/AppDelegate.swift`: CallKit, BLE wake link, VoiceEngine, SwiftUI in-call UI.

## Rules

- **Android API levels:** `minSdk` is 28 and the `NewApi` lint is an error. Guard every newer API with `Build.VERSION.SDK_INT` and keep a fallback. Hidden/System APIs go through reflection and must fail soft.
- **Root is never required.** Every feature must work (or degrade clearly) without root, Shizuku or the ESP32 board.
- **Rejected on purpose, do not reintroduce:** the acoustic "speaker trick" (playing the caller's voice from the SIM phone speaker into its own mic). See "Rejected on purpose" and "Ideas we explored and dropped" in the README before proposing an audio approach.
- **Design:** iOS uses Apple's real Liquid Glass (clear, translucent); Android uses standard Material. Don't invent a custom cross-platform look.
- **Language:** user-facing strings are in Egyptian Arabic. Code, comments, commit messages and docs are in English (README also has `README.ar.md`; update both when behaviour changes).
- **Licensing:** Apache-2.0. Never paste code from GPL projects (android-voice-sip-agent, SimBridge, ShizuCallRecorder). Reimplement from platform APIs and docs.
- **Never commit:** signing material, `key.properties`, your Apple `DEVELOPMENT_TEAM` id in `project.pbxproj`, Wi-Fi passwords, phone numbers, IMEIs, call recordings, logs with personal data, `build/`, `firmware/**/build/`, `sdkconfig`.
- Keep pull requests focused on one change and describe how you tested: device, chipset, Android/iOS version, audio method.

## Debugging on a device

- Android logs: `adb logcat -s Trrn TrrnAudio TrrnInCall TrrnBle TrrnBoardUsb TrrnBoardBt` (`TrrnAudio` covers the root/Shizuku audio helper). The host screen also has an in-app log (السجل).
- Audio routing: `adb shell dumpsys media.audio_policy` and `adb shell dumpsys audio`.
- Samsung kills Shizuku when the screen locks unless `adb shell settings put secure block_usb_lock 0`.
