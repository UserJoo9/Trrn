<div align="center">

<img src="assets/icon/icon-1024.png" width="96" height="96" alt="Trrn Logo" />

# Trrn (تررن)

**Turn a SIM-holding Android phone into a home cellular gateway and take calls, two-way voice, and SMS seamlessly on your iPhone.**

**English** · [العربية](README.ar.md)

[![Build & Release](https://github.com/UserJoo9/Trrn/actions/workflows/build.yml/badge.svg)](https://github.com/UserJoo9/Trrn/actions/workflows/build.yml)
![Flutter](https://img.shields.io/badge/Flutter-Dart%203.14+-02569B?logo=flutter&logoColor=white)
![Android](https://img.shields.io/badge/Android-API%2028%2B-3DDC84?logo=android&logoColor=white)
![iOS](https://img.shields.io/badge/iOS-15%2B%20%C2%B7%20CallKit%20%C2%B7%20Liquid%20Glass-000000?logo=apple&logoColor=white)
![ESP32](https://img.shields.io/badge/ESP32-Bridge%201.9.3%20(Optional)-E7352C?logo=espressif&logoColor=white)
![Visibility](https://img.shields.io/badge/Repo-Private%20Collaboration-555555)

</div>

---

## Table of Contents

- [Key Features](#key-features)
- [Architecture Overview](#architecture-overview)
- [Repository Layout](#repository-layout)
- [Call Audio Modes](#call-audio-modes)
- [Networking & Wire Protocols](#networking--wire-protocols)
- [Android Host Details](#android-host-details)
- [iOS Client Details](#ios-client-details)
- [Optional ESP32 Bridge Firmware](#optional-esp32-bridge-firmware)
- [Setup, Build & Deploy](#setup-build--deploy)
- [Contributing Guidelines](#contributing-guidelines)
- [Current Status & Known Limitations](#current-status--known-limitations)

---

## Key Features

- **Single Flutter codebase, two roles (`RoleGate`):** Acts as the **SIM Phone (Host)** on Android and **Carried Phone (Client)** on iOS or Android.
- **Native iOS Integration:** System **CallKit** incoming/outgoing calls + background wake via **Bluetooth LE** (`CoreBluetooth` state restoration) + **SwiftUI Liquid Glass** UI (`InCallView`, `KeypadView`, `ChatView`).
- **Dual-SIM Support:** Per-SIM call and SMS relay toggles plus default SIM or "ask every time" selection.
- **Low-Latency Encrypted Voice:** Two-way 16 kHz mono PCM16 over UDP `:47804`, encrypted and authenticated with `HMAC-SHA256` derived from the pairing PIN, smoothed by an adaptive `JitterBuffer`.
- **Full In-Call Control:** Answer, reject/hang up, mute, hold, DTMF keypad tones, and accurate call timer sync via Android Telecom call phases.
- **Root Primary Mode:** Direct two-way cellular call audio on a rooted SIM phone (`VOICE_DOWNLINK` + `AudioDeviceInfo.TYPE_TELEPHONY`) without external hardware; the ESP32 bridge remains available as an optional fallback.

---

## Architecture Overview

```mermaid
flowchart LR
    subgraph SIM["SIM Phone (Android Host)"]
        Telecom["Android Telecom & SMS\n(TrrnApplication / TrrnInCallService)"]
        AudioHelper["Privileged Audio Helper\n(Root su / Shizuku)"]
        Host["HostService\n(WS :47800 · UDP :47804)"]
        BleServer["BleBeacon\n(GATT Wake Server)"]
        Telecom <--> Host
        AudioHelper <-->|"127.0.0.1 Socket\n16 kHz PCM16"| Host
        Host --> BleServer
    end

    subgraph Client["Carried Phone (iPhone / Android)"]
        ClientSvc["ClientService"]
        Voice["VoiceEngine\n(AVAudioEngine + JitterBuffer)"]
        CallKit["CallKit + SwiftUI InCallView\n(iOS Native UI)"]
        BleClient["BleLink\n(CoreBluetooth Wake)"]
        ClientSvc <--> Voice
        ClientSvc <--> CallKit
        BleClient --> ClientSvc
    end

    Host <-->|"WebSocket :47800\nSignaling · Contacts · SMS"| ClientSvc
    Host <-->|"Encrypted UDP :47804\nTwo-Way 16 kHz PCM16"| Voice
    BleServer -.->|"BLE Wake (Call / SMS / Answer / End)"| BleClient
```

1. **Host — SIM Phone (`HostService` in `lib/host_service.dart`, Android only):**
   - Runs inside a persistent `FlutterEngine` owned by `TrrnApplication` (`TrrnApplication.kt`), kept alive by `TrrnHostService` (`START_STICKY`) and `BootReceiver`.
   - Advertises `_trrn._tcp` via mDNS on TCP `:47800` and authenticates paired clients with a 6-digit PIN.
2. **Client — Carried Phone (`ClientService` in `lib/client_service.dart`, iOS or Android):**
   - Discovers the Host via Bonsoir/mDNS (or manual `IP:port`) on local Wi-Fi or hotspot.
   - On iOS, `BleLink` (`AppDelegate.swift`) stays connected in the background via CoreBluetooth state restoration to wake Trrn instantly when a call or SMS arrives.

---

## Repository Layout

`main` is the single active branch holding the Android Host, iOS Client, bundled firmware (`assets/firmware/`), ESP32 C firmware source (`firmware/trrn-bridge/`), and GitHub Actions workflows (`.github/workflows/`).

### Key Files

```text
lib/
├── main.dart                     # RoleGate, background Host/Client bootstrap
├── protocol.dart                 # WebSocket JSON & binary frame definitions (:47800, :47804)
├── host_service.dart             # SIM phone server: calls, SMS, SIMs, audio routing, UDP voice
├── client_service.dart           # Carried phone client: discovery, pairing, CallKit/Voice sync
├── voice.dart                    # Dart wrapper around native trrn/voice channel
├── voice_udp.dart                # VoiceCipher (HMAC-SHA256 stream encryption) & DSCP/VO marking
├── callkit.dart                  # Dart wrapper around iOS CallKit (trrn/callkit)
├── audio_choice.dart             # Audio transport definitions (root, shizuku, board, none)
├── board_link.dart               # Optional ESP32 transport (USB OTG, UDP Wi-Fi, BT SPP) & stats
├── board_updater.dart            # OTA updater for ESP32 over USB cable or TCP :47803
├── contact_book.dart / recents.dart / messages.dart / sims.dart
├── screens/
│   ├── host_screen.dart          # SIM phone dashboard, SIM toggles, audio mode, root probe, log page
│   ├── client_screen.dart        # Carried phone tabs (Recents, Contacts, Keypad, Messages) & pairing
│   └── board_setup_screen.dart   # Optional ESP32 BT/Wi-Fi setup & firmware update UI
└── ui/
    ├── glass.dart                # iOS SwiftUI Liquid Glass platform views / Android Material 3 fallback
    ├── incall_ui.dart            # Bridges ClientService state to native SwiftUI InCallView
    ├── audio_ui.dart             # Client-side audio method picker sheet
    └── phone_views.dart / messages_ui.dart / sim_ui.dart

android/app/src/main/
├── AndroidManifest.xml
├── aidl/app/trrn/trrn/ICallAudioHelper.aidl
└── kotlin/app/trrn/trrn/
    ├── TrrnApplication.kt        # Host engine, telephony/SMS/Contacts channels, Telecom APIs
    ├── TrrnHostService.kt        # Foreground service keeping the host server alive
    ├── TrrnInCallService.kt      # Companion InCallService (phase, DTMF, mute, hold, BT audio route)
    ├── CallAudioBridge.kt        # Host audio orchestrator (Root su / Shizuku / probeRoot / uplink)
    ├── CallAudioHelper.kt        # Privileged process: VOICE_DOWNLINK + TYPE_TELEPHONY uplink + quiet
    ├── CallOverlayActivity.kt    # Dim black lock-screen overlay on the SIM phone during relayed calls
    ├── BleBeacon.kt              # BLE GATT server waking the paired iPhone on call/SMS
    ├── VoiceEngine.kt            # Android-as-client AudioTrack/AudioRecord engine
    ├── BoardUsb.kt               # CP2102 USB OTG framed serial link (921600 baud)
    ├── BoardSerial.kt            # Bluetooth SPP setup channel to ESP32
    └── BootReceiver.kt / MainActivity.kt

ios/Runner/
├── AppDelegate.swift             # Flutter engine, BleLink, CallKitController, VoiceEngine,
│                                 # InCallView, KeypadView, Contacts/Recents/Chat SwiftUI
├── SceneDelegate.swift
└── Info.plist                    # background modes: audio, voip, bluetooth-central

assets/firmware/
├── trrn-bridge.bin               # Bundled ESP32 firmware (currently 1.9.3)
└── version.txt

firmware/
├── README.md                     # Hardware wiring & Phase 0 bridge notes
├── tools/bridge_test.py          # Host-side bridge diagnostic script
└── trrn-bridge/                  # ESP-IDF v5.4.2 C project (HFP, USB, UDP, OTA)

.github/workflows/
└── build.yml                     # CI/CD: ESP32 firmware, Android APK, iOS IPA & rolling release
```

---

## Call Audio Modes

| Mode | Role | Downlink (Remote -> Client) | Uplink (Client -> Call) | In-Call Controls | Requirements |
| --- | --- | --- | --- | --- | --- |
| **`root`** | **Primary** (default when `su` exists) | `AudioRecord` (`VOICE_DOWNLINK` with `VOICE_CALL` fallback) | `AudioTrack` (`USAGE_VOICE_COMMUNICATION`) routed to `AudioDeviceInfo.TYPE_TELEPHONY` | DTMF, Mute, Hold via `TrrnInCallService` | Rooted Android (`Magisk` / `KernelSU`) + HAL exposing `TYPE_TELEPHONY` |
| **`shizuku`** | No-root listen-only | `VOICE_DOWNLINK` via Shizuku (`com.android.shell`) | Stays on SIM phone mic | DTMF, Mute, Hold via `TrrnInCallService` | Shizuku running on SIM phone |
| **`board`** | **Optional** external hardware | ESP32 Classic BT HFP (`SCO` -> USB OTG or UDP) | ESP32 Classic BT HFP (`USB OTG` or `UDP` -> `SCO`) | Via `TrrnInCallService` if Shizuku/Root enabled | Original ESP32 paired over BT + USB OTG (recommended) or Wi-Fi |
| **`none`** | Signaling only | Stays on SIM phone | Stays on SIM phone | Answer / Hangup only | None |

### How Root Two-Way Audio Works (`CallAudioHelper.kt` & `CallAudioBridge.kt`)

1. **Upfront Probe (`probeRoot` / "تجهيز واختبار الروت"):**
   Executes `su -c "CLASSPATH=$apk app_process /system/bin app.trrn.trrn.CallAudioProbe <pkg>"` from the Host screen to:
   - Trigger the Superuser prompt ahead of time.
   - Grant `MANAGE_ONGOING_CALLS`, `SYSTEM_ALERT_WINDOW`, and register `TrrnInCallService` as a Telecom companion app.
   - Inspect `AudioManager.getDevices(GET_DEVICES_OUTPUTS)` for `AudioDeviceInfo.TYPE_TELEPHONY` and `/proc/asound/pcm` nodes.
2. **During an Active Relayed Call:**
   - `CallAudioBridge.startRoot()` spawns `CallAudioMain` as `uid=0` (`root`), which connects to `CallAudioBridge`'s loopback socket and reports `<token>|uplink=0|1\n`.
   - Downlink streams continuously as raw 640-byte frames (16 kHz, mono, PCM16, 20 ms).
   - App -> Helper stream carries `'M'` (hold `STREAM_VOICE_CALL` at minimum step via `cmd media_session volume`), `'m'` (restore volume), `'Q'` (clean shutdown), and `'U' + uint16_le(len) + pcm` (written via an `ArrayBlockingQueue` to the `TYPE_TELEPHONY` `AudioTrack`).

---

## Networking & Wire Protocols

### Ports

| Port | Transport | Purpose |
| --- | --- | --- |
| `47800` | TCP (WebSocket) | Host <-> Client control, call state, contacts, recents, SMS, audio negotiation (`_trrn._tcp` mDNS) |
| `47804` | UDP | Host <-> Client encrypted two-way call audio (`VoiceCipher`) |
| `47801` | UDP | Optional ESP32 bridge <-> Host audio & commands (Wi-Fi fallback) |
| `47802` | UDP broadcast | Optional ESP32 discovery beacon (`TRRN-BRIDGE v1 <name> port=47801`) |
| `47803` | TCP | Optional ESP32 Wi-Fi OTA firmware update |

### UDP Voice Encryption (`lib/voice_udp.dart`)

```text
[ 0x56 ('V') | direction (1B) | seq (4B LE) | encrypted payload | HMAC-SHA256 tag (8B) ]
```

- **Key:** `sha256("trrn-voice|<6-digit PIN>")`.
- **Cipher & Auth:** HMAC-SHA256 counter-mode keystream + 8-byte HMAC-SHA256 authentication tag.
- **Directions:** `1` Host -> Client downlink, `2` Client -> Host mic uplink, `3` Client hello, `4` Host hello reply.
- **QoS:** `IP_TOS = 0xB8` (`DSCP EF`) on Android; `SO_NET_SERVICE_TYPE = NET_SERVICE_TYPE_VO` on iOS.

### BLE Wake Channel (`BleBeacon.kt` <-> `AppDelegate.swift`)

- **GATT Service:** `6F1D0001-6A4E-4C5A-9B1E-7472726E0001` (`Event`: `...0002`, `Command`: `...0003`).
- **Auth Tag:** First 4 bytes of `SHA-256(PIN)` in `Service Data`.
- **Events:** `1|<number>` (ringing), `2|<from>|<body>` (SMS), `3|` (ended).
- **Commands:** `A` (answer), `E` (end/decline).

---

## Android Host Details

- **Min/Compile SDK:** `minSdk = 28` (Android 9+), `compileSdk = 36`, Java 17, `NewApi` lint treated as an error.
- **`TrrnInCallService`:** Provides live call phases (`dialing` -> `active`), `dtmf`, `mute`, `hold`, and Bluetooth SCO routing.
- **`CallOverlayActivity`:** 1%-brightness overlay showing caller name and timer on the SIM phone during relayed calls.

---

## iOS Client Details

Implemented in `ios/Runner/AppDelegate.swift`:

- **`CallKitController`:** Native `CXProvider` lock-screen/background calls, Dynamic Island integration, `CXSetMutedCallAction`, `CXSetHeldCallAction`, and `CXPlayDTMFCallAction`.
  - *Apple OS Limitation:* iOS controls CallKit/LiveCommunicationKit Dynamic Island layouts and provides no API to add Mute/Keypad/Hold buttons inside the Dynamic Island card; tapping it opens Trrn's in-call screen.
- **`InCallView` (`NativeInCall`):** Full-screen SwiftUI Liquid Glass call screen with Mute, Keypad, Speaker toggle, real `AVAudioSession` Audio Route menu (`آيفون`, `سبيكر`, Bluetooth/AirPods/Headsets synced via `AVAudioSession.routeChangeNotification`), Hold, and End Call.
- **`VoiceEngine` + `JitterBuffer`:** `AVAudioEngine` (`.playAndRecord`, `.voiceChat`) with echo cancellation, adaptive jitter buffer (60–280 ms), and automatic engine restart on hardware route changes.
- **`TrrnGlass`:** Native SwiftUI Liquid Glass platform views (`.glassEffect` on iOS 26+, `.ultraThinMaterial` earlier).

---

## Optional ESP32 Bridge Firmware

Located in `firmware/trrn-bridge/` (version `1.9.3`, merged into `main`), targeting the **original ESP32** (`WROOM-32`/`WROVER` for Classic Bluetooth HFP):

- **USB OTG (`bridge_usb.c` <-> `BoardUsb.kt`):** UART0 @ `921600` baud, framed `A5 5A | len (2B LE) | payload | CRC-8`. Stops Wi-Fi asynchronously from `usb_task` (Core 1) with a 15s grace delay after call end so the radio stays dedicated to Bluetooth HFP.
- **Bluetooth HFP (`bridge_hfp.c`):** Pairs as `"Trrn Bridge"` (8 kHz CVSD / 16 kHz mSBC over HCI), `CONFIG_BTDM_CTRL_MODEM_SLEEP=n`, fast 2–5s reconnect.
- **Diagnostics:** Reports `up`, `reset` (`esp_reset_reason()`), `heap`, and `hfp_state` to the Host app's log screen.
- **OTA (`bridge_ota.c` <-> `BoardUpdater`):** SHA-256 verified updates over USB OTG or Wi-Fi (TCP `:47803`) with automatic rollback.

---

## Setup, Build & Deploy

### Prerequisites

- **Flutter** (Dart SDK `^3.14.0`)
- **Xcode** (for iOS build & wireless `devicectl` deploy)
- **Android Studio / Android SDK** (`minSdk 28`, `compileSdk 36`, Java 17)
- *(Optional)* **ESP-IDF v5.4.2** for ESP32 firmware builds

### 1. Install Dependencies & Verify

```bash
flutter pub get
flutter analyze
flutter test
```

### 2. Android (SIM Phone)

```bash
flutter build apk --release
adb install -r build/app/outputs/flutter-apk/app-release.apk
```

### 3. iOS (Carried Phone, Wired or Wireless via Xcode)

Open `ios/Runner.xcworkspace` in Xcode -> **Runner** -> **Signing & Capabilities** -> select your Development Team.

```bash
flutter build ios --release
xcrun devicectl list devices
xcrun devicectl device install app --device <UDID> build/ios/iphoneos/Runner.app
```

### 4. ESP32 Firmware (Optional)

```bash
source ~/esp/esp-idf-v5.4.2/export.sh
cd firmware/trrn-bridge
idf.py reconfigure build
idf.py -p /dev/cu.usbserial-0001 flash
```

### 5. Automated GitHub Actions Builds (`main`)

Every push to `main` runs [`.github/workflows/build.yml`](.github/workflows/build.yml) and updates the rolling **`latest`** GitHub Release + workflow artifacts with all three outputs:

- `trrn-android.apk` — Android Host/Client release APK
- `trrn-ios-unsigned.ipa` (or signed `trrn-ios.ipa` if `IOS_P12_BASE64`, `IOS_P12_PASSWORD`, `IOS_PROVISION_BASE64`, and `IOS_TEAM_ID` secrets are set in repo settings) — installable via AltStore/SideStore/Sideloadly when unsigned
- `trrn-bridge.bin` & `trrn-bridge-merged.bin` — ESP32 app/OTA and full 4MB flash binaries

---

## Contributing Guidelines

- Branch from `main` for both app work and ESP32 firmware (`firmware/trrn-bridge/`).
- Do not commit personal `DEVELOPMENT_TEAM` edits in `ios/Runner.xcodeproj/project.pbxproj`.
- Run `flutter analyze && flutter test` before opening a PR or pushing.
- When updating firmware, copy `build/trrn-bridge.bin` to `assets/firmware/trrn-bridge.bin` and bump `assets/firmware/version.txt`.

---

## Current Status & Known Limitations

- **Root Two-Way Audio (`root` primary):** Implemented and ready for live testing on a rooted Android device. Downlink (`VOICE_DOWNLINK` / `VOICE_CALL`), Telecom controls, and the dim overlay are standard across rooted devices; uplink injection depends on `AudioDeviceInfo.TYPE_TELEPHONY` support in the device's Audio HAL (use **"تجهيز واختبار الروت"** and the in-app **Log** to inspect `/proc/asound/pcm` if a chipset-specific ALSA/`tinymix` path is needed).
- **US Carrier-Locked Phones (e.g., T-Mobile `SM-G998U`):** May fail on local carrier shortcodes (e.g., WE Egypt) and have a locked bootloader; a rootable non-US Android phone is recommended.
- **iOS Background Wake:** Requires not force-quitting Trrn from the iOS app switcher.
- **ESP32 OTG Power:** Firmware `1.9.3` resolves BT modem sleep and Wi-Fi contention, though weak OTG ports/cables can still trigger brownout resets (logged in the Host app's **Log**).
