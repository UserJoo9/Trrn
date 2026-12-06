# Contributing to Trrn

Thanks for helping. Trrn is an experimental project: the most useful contributions are real-device results and fixes for the open problems listed in the [README](README.md#open-problems-how-you-can-get-a-better-result).

## Before you start

- Open an issue describing what you want to do, especially for call-audio work, so efforts don't overlap.
- Read [Project status](README.md#project-status) and [What we could not achieve](README.md#what-we-could-not-achieve). Please don't resubmit approaches already rejected there (for example the acoustic speaker/microphone trick).

## Workflow

1. Fork and branch from `main`.
2. Keep each pull request focused on one change.
3. Run before pushing:
   ```bash
   flutter pub get
   flutter analyze
   flutter test
   ```
4. Android: `minSdk` is 28 and the `NewApi` lint is an error. Guard every newer API with `Build.VERSION.SDK_INT` checks and keep a fallback.
5. Firmware: build with ESP-IDF v5.4.2. When you change it, bump the version, copy `firmware/trrn-bridge/build/trrn-bridge.bin` to `assets/firmware/trrn-bridge.bin` and update `assets/firmware/version.txt`.
6. Describe how you tested: device model, chipset, Android/iOS version, audio method.

## Reporting audio test results

Please include:

- Phone model, chipset (e.g. MediaTek Dimensity 6100+), Android version, security patch
- Method (ESP32 board, root, Shizuku) and app/firmware version
- Beep test result: did the far end hear a tone injected by Trrn? Did the carried phone hear the caller?
- Relevant lines from the in-app Log screen and, if possible, `adb shell dumpsys media.audio_policy`

## Never commit

- Signing material: keystores, `key.properties`, `.p12`, provisioning profiles
- Your Apple team id (`DEVELOPMENT_TEAM` in `ios/Runner.xcodeproj/project.pbxproj`): set it locally in Xcode only
- Wi-Fi passwords, phone numbers, IMEIs, device serials, call recordings, logs with personal data
- Build output (`build/`, `firmware/**/build/`, `sdkconfig`)

## Licensing

By contributing you agree that your contribution is licensed under the Apache License 2.0. Do not paste code from GPL projects (for example ShizuCallRecorder or android-voice-sip-agent); reimplement from public platform APIs and documentation instead.
