# Trrn (ترن)

Carry your iPhone (or secondary phone) and leave your SIM Android phone at home or in a drawer — receive and place cellular calls, read and send SMS, and use full two-way call audio remotely over local Wi-Fi / hotspot with Bluetooth LE wake.

---

## Table of Contents

- [Architecture Overview](#architecture-overview)
- [Branches & Repository Layout](#branches--repository-layout)
- [Call Audio Modes](#call-audio-modes)
- [Networking & Wire Protocols](#networking--wire-protocols)
- [Android Host Details](#android-host-details)
- [iOS Client Details](#ios-client-details)
- [ESP32 Bridge Firmware (Optional)](#esp32-bridge-firmware-optional)
- [Setup, Build & Deploy](#setup-build--deploy)
- [Current Status & Known Limitations](#current-status--known-limitations)

---

## Architecture Overview

Trrn ships as a single Flutter application (`lib/`) with two roles selected on first launch (`RoleGate` in `lib/main.dart`), backed by platform-native Swift/SwiftUI on iOS and Kotlin/AIDL on Android:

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

    subgraph Client["Carried Phone (iPhone / Android Client)"]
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

### Roles

1. **Host — SIM Phone (`HostService` in `lib/host_service.dart`, Android only):**
   - Runs the Flutter engine inside `TrrnApplication` (`android/app/src/main/kotlin/app/trrn/trrn/TrrnApplication.kt`) so the server outlives the UI Activity.
   - Kept alive in the background by `TrrnHostService` (`FOREGROUND_SERVICE_TYPE_SPECIAL_USE`, `START_STICKY`) and `BootReceiver`.
   - Broadcasts mDNS `_trrn._tcp` on port `47800` and serves paired clients authenticated with a 6-digit PIN.
   - Relays per-SIM call states, call logs, contacts, SMS threads/sending/delivery status, and call audio.

2. **Client — Carried Phone (`ClientService` in `lib/client_service.dart`, iOS or Android):**
   - Discovers the Host via Bonsoir/mDNS (`_trrn._tcp`) or manual `IP:port` entry and pairs via 6-digit PIN.
   - On iOS, runs an always-on engine in `AppDelegate.swift` with CoreBluetooth state restoration (`trrn-central`) so incoming calls and SMS wake the suspended app and trigger CallKit or local notifications immediately.

---

## Branches & Repository Layout

| Branch | Purpose |
| --- | --- |
| `ios-liquid-glass` | **Active app branch.** Android Host (Root two-way audio, Shizuku, optional ESP32 USB/Wi-Fi, Telecom companion, BLE beacon) + iOS Client (CallKit, SwiftUI Liquid Glass UI, `AVAudioEngine`, BLE wake) + bundled ESP32 binary (`assets/firmware/`). |
| `firmware-phase0` | **ESP32 firmware branch.** C source for the optional Classic Bluetooth HFP bridge (`firmware/trrn-bridge/`) built with ESP-IDF v5.4. |
| `main` | Initial phase-0 demo baseline. |

### Key Files (`ios-liquid-glass`)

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
    ├── phone_views.dart / messages_ui.dart / sim_ui.dart

android/app/src/main/
├── AndroidManifest.xml
├── aidl/app/trrn/trrn/ICallAudioHelper.aidl
└── kotlin/app/trrn/trrn/
    ├── TrrnApplication.kt        # Host engine, telephony/SMS/SIM/contacts channels, Telecom APIs
    ├── TrrnHostService.kt        # Foreground service keeping the host server alive
    ├── TrrnInCallService.kt      # Companion InCallService (phase, DTMF, mute, hold, BT audio route)
    ├── CallAudioBridge.kt        # Host audio orchestrator (Root su / Shizuku / probe / uplink)
    ├── CallAudioHelper.kt        # Privileged process: VOICE_DOWNLINK + TYPE_TELEPHONY uplink + quiet
    ├── CallOverlayActivity.kt    # Dim black lock-screen overlay on the SIM phone during relayed calls
    ├── BleBeacon.kt              # BLE GATT server waking the paired iPhone on call/SMS
    ├── VoiceEngine.kt            # Android-as-client AudioTrack/AudioRecord engine
    ├── BoardUsb.kt               # CP2102 USB OTG framed serial link (921600 baud)
    ├── BoardSerial.kt            # Bluetooth SPP setup channel to ESP32
    └── BootReceiver.kt / MainActivity.kt

ios/Runner/
├── AppDelegate.swift             # Flutter engine, BleLink, CallKitController, VoiceEngine,
│                                 # InCallView, KeypadView, Contacts/Recents/Chat SwiftUI views
├── SceneDelegate.swift
└── Info.plist                    # background modes: audio, voip, bluetooth-central

assets/firmware/
├── trrn-bridge.bin               # Bundled ESP32 firmware (currently 1.9.3)
└── version.txt
```

---

## Call Audio Modes

Configured on the SIM phone in `lib/audio_choice.dart` and `lib/host_service.dart` (also switchable remotely from the client):

| Mode | Role | Downlink (Remote -> Client) | Uplink (Client -> Call) | In-Call Controls | Requirements |
| --- | --- | --- | --- | --- | --- |
| **`root`** | **Primary** (default when `su` is present) | `AudioRecord` (`VOICE_DOWNLINK` with `VOICE_CALL` fallback) | `AudioTrack` (`USAGE_VOICE_COMMUNICATION`) routed to `AudioDeviceInfo.TYPE_TELEPHONY` | DTMF, Mute, Hold via `TrrnInCallService` | Rooted Android (`su` via Magisk / KernelSU) + HAL exposing `TYPE_TELEPHONY` |
| **`shizuku`** | No-root listen-only | `VOICE_DOWNLINK` via Shizuku (`com.android.shell`) | Stays on SIM phone mic | DTMF, Mute, Hold via `TrrnInCallService` | Shizuku running on SIM phone |
| **`board`** | Optional hardware fallback | ESP32 Classic BT HFP (`SCO` -> USB OTG or UDP) | ESP32 Classic BT HFP (`USB OTG` or `UDP` -> `SCO`) | Via `TrrnInCallService` if Shizuku/Root enabled | Original ESP32 paired over BT + USB OTG (recommended) or Wi-Fi |
| **`none`** | Signaling only | Stays on SIM phone | Stays on SIM phone | Answer / Hangup only | None |

### How Root Two-Way Audio Works (`CallAudioHelper.kt` & `CallAudioBridge.kt`)

1. **`probeRoot` ("تجهيز واختبار الروت"):** Runs `su -c "CLASSPATH=$apk app_process /system/bin app.trrn.trrn.CallAudioProbe <pkg>"` from the Host screen to:
   - Trigger the Superuser grant upfront.
   - Grant `MANAGE_ONGOING_CALLS`, register `TrrnInCallService` as a Telecom companion app, and allow `SYSTEM_ALERT_WINDOW` (for `CallOverlayActivity`).
   - Check `AudioManager.getDevices(GET_DEVICES_OUTPUTS)` for `AudioDeviceInfo.TYPE_TELEPHONY` and dump `/proc/asound/pcm` info for diagnostics.
2. **During an active relayed call:**
   - `CallAudioBridge.startRoot()` spawns `CallAudioMain` as `uid=0` (`root`).
   - `CallAudioCapture` opens `AudioDeviceInfo.TYPE_TELEPHONY` (if exposed by the device's Audio HAL) and connects to `CallAudioBridge`'s loopback `ServerSocket`, sending `<token>|uplink=0|1\n`.
   - Downlink streams continuously as raw 640-byte frames (16 kHz, mono, PCM16, 20 ms).
   - App -> Helper commands on the same socket: `'M'` (hold `STREAM_VOICE_CALL` at minimum step via `cmd media_session volume` so the SIM phone stays quiet), `'m'` (restore volume), `'Q'` (quit cleanly), and `'U' + uint16_le(len) + pcm` (queued to an `ArrayBlockingQueue` and written to the `TYPE_TELEPHONY` `AudioTrack`).

---

## Networking & Wire Protocols

### Ports

| Port | Transport | Direction / Purpose |
| --- | --- | --- |
| `47800` | TCP (WebSocket) | Host <-> Client control, call state, contacts, recents, SMS, audio negotiation (`_trrn._tcp` mDNS) |
| `47804` | UDP | Host <-> Client encrypted two-way call audio (`VoiceCipher`) |
| `47801` | UDP | Optional ESP32 bridge <-> Host audio & commands (Wi-Fi fallback) |
| `47802` | UDP broadcast | Optional ESP32 bridge discovery beacon (`TRRN-BRIDGE v1 <name> port=47801`) |
| `47803` | TCP | Optional ESP32 Wi-Fi OTA firmware update |

### UDP Voice Encryption (`lib/voice_udp.dart`)

Every UDP packet on `:47804` has the layout:

```text
[ 0x56 ('V') | direction (1B) | seq (4B LE) | encrypted payload | HMAC-SHA256 tag (8B) ]
```

- Key: `sha256("trrn-voice|<6-digit PIN>")`.
- Payload encrypted using HMAC-SHA256 in counter mode over `(direction, seq, blockIndex)`.
- Directions: `1` Host -> Client downlink, `2` Client -> Host mic uplink, `3` Client hello (every 1s), `4` Host hello reply.
- QoS marking: `IP_TOS = 0xB8` (DSCP EF) on Android; `SO_NET_SERVICE_TYPE = NET_SERVICE_TYPE_VO` on iOS.

### WebSocket Control Protocol (`lib/protocol.dart`)

- **Client -> Host:** `hello`, `answer`, `hang_up`, `dial`, `send_sms`, `speaker`, `contacts_get`, `recents_get`, `sim_settings`, `threads_get`, `thread_get`, `audio_settings`, `dtmf`, `mute`, `hold`, `unpair`.
- **Host -> Client:** `welcome`, `denied`, `call` (`state` + Telecom `phase`: `dialing`/`ringing`/`active`/`holding`/`ending`), `sms`, `sms_status`, `status` (battery), `contacts`, `recents`, `sims`, `threads`, `thread`, `audio`, `controls` (`available`, `muted`, `held`, `canHold`, `phase`), `result`.

### BLE Wake Channel (`BleBeacon.kt` <-> `AppDelegate.swift`)

- GATT Service UUID: `6F1D0001-6A4E-4C5A-9B1E-7472726E0001`
  - Event Characteristic (Notify/Read): `6F1D0002-6A4E-4C5A-9B1E-7472726E0001`
  - Command Characteristic (Write/Write-No-Response): `6F1D0003-6A4E-4C5A-9B1E-7472726E0001`
- Service Data carries the first 4 bytes of `SHA-256(PIN)` so only the paired iPhone connects.
- Notifications: `1|<number>` (ringing), `2|<from>|<body>` (SMS), `3|` (ended).
- Commands from iPhone CallKit: `A` (answer), `E` (end/decline).

---

## Android Host Details

- **Min/Compile SDK:** `minSdk = 28` (Android 9+), `compileSdk = 36`, `Java 17`, lint treats `NewApi` as an error.
- **Companion Call Control (`TrrnInCallService`):** Bound silently by Android Telecom once `MANAGE_ONGOING_CALLS` is allowed and the app is registered via `cmd telecom add-or-remove-call-companion-app app.trrn.trrn 1` (automated via Root or Shizuku). Provides real call phase (`dialing` vs `active` so iPhone's call timer starts when the far party actually answers), DTMF, mute, hold, and Bluetooth SCO routing.
- **Dim Overlay (`CallOverlayActivity`):** Displays caller name and timer at 1% brightness on the SIM phone during relayed calls so its dialer doesn't light up the room.
- **Multi-SIM:** Supports per-SIM call/SMS relay toggles and default calling/SMS SIM selection (`SimSettings`).

---

## iOS Client Details

Implemented in `ios/Runner/AppDelegate.swift`:

- **CallKit (`CallKitController`):** Uses `CXProvider` for lock-screen/background incoming calls (`reportNewIncomingCall`), outgoing call registration (`CXStartCallAction`), mute (`CXSetMutedCallAction`), hold (`CXSetHeldCallAction`), and DTMF (`CXPlayDTMFCallAction`).
  - *Apple OS Constraint:* CallKit/LiveCommunicationKit Dynamic Island buttons are fully system-rendered by iOS SpringBoard; third-party apps cannot add Mute/Keypad/Hold buttons to the Dynamic Island card. Tapping the Dynamic Island opens Trrn's in-call screen.
- **In-Call UI (`InCallView` / `InCallController`):** SwiftUI full-screen call screen presented during active calls (`NativeInCall`), featuring Mute, Keypad, Speaker toggle, a live `AVAudioSession` Audio Route menu (`آيفون`, `سبيكر`, Bluetooth/AirPods/Headsets synced via `AVAudioSession.routeChangeNotification`), Hold, and End Call.
- **Voice Engine (`VoiceEngine` + `JitterBuffer`):** `AVAudioEngine` configured inside CallKit's `.playAndRecord` + `.voiceChat` audio session with voice processing (echo cancellation), adaptive jitter buffering (60–280 ms target, packet loss concealment), and automatic engine rebuild on hardware route changes.
- **Liquid Glass UI (`TrrnGlass`):** Native SwiftUI views embedded via `UiKitView` for the tab bar, buttons, dialpad, contacts, recents, and SMS chat view (with RTL/LTR per-message alignment and one-tap OTP copy). Uses `.glassEffect` on iOS 26+ and `.ultraThinMaterial` on older iOS versions.

---

## ESP32 Bridge Firmware (Optional)

Located on the `firmware-phase0` branch (`firmware/trrn-bridge/`, currently version `1.9.3`), target **original ESP32** (`ESP32-D0WD` WROOM-32/WROVER — Classic BT is required for HFP; S2/S3/C3/C6 lack Classic BT):

- **USB OTG Link (`bridge_usb.c` <-> `BoardUsb.kt`):** UART0 at `921600` baud framed with `A5 5A | len (2B LE) | payload | CRC-8`. Automatically stops ESP32 Wi-Fi during calls (`usb_task` on Core 1 with a 15s grace delay on call end) so the single 2.4 GHz radio is dedicated to Bluetooth HFP/eSCO.
- **Bluetooth HFP (`bridge_hfp.c`):** Pairs as `"Trrn Bridge"` hands-free device (HCI audio data path, 8 kHz CVSD or 16 kHz mSBC), `CONFIG_BTDM_CTRL_MODEM_SLEEP=n` for call stability, fast 2–5s reconnect on drop, and an adaptive jitter buffer + soft limiter.
- **Diagnostics:** Status events include `up` (uptime), `reset` (`esp_reset_reason()`), `heap`, and `hfp_state`, which `BoardLink` surfaces directly inside the Android app's **السجل (Log)** screen.
- **OTA Updates (`bridge_ota.c` <-> `BoardUpdater`):** Bundled firmware in `assets/firmware/trrn-bridge.bin` can be flashed from the Android app over the USB OTG cable (`'U'` packets) or over Wi-Fi (TCP `:47803`), SHA-256 verified with automatic bootloader rollback.

---

## Setup, Build & Deploy

### Prerequisites

- **Flutter** (Dart SDK `^3.14.0`)
- **Xcode** (for iOS build & wireless `devicectl` deploy)
- **Android Studio / Android SDK** (`minSdk 28`, `compileSdk 36`, Java 17)
- *(Optional)* **ESP-IDF v5.4.2** if modifying/flashing the ESP32 firmware

### First-Time Setup

```bash
flutter pub get
```

For iOS signing, open `ios/Runner.xcworkspace` in Xcode -> **Runner** -> **Signing & Capabilities** -> select your Development Team (do not commit personal `DEVELOPMENT_TEAM` changes if collaborating).

### Verify (Lint, Test, Build)

```bash
flutter analyze
flutter test
```

### Android (SIM Phone)

```bash
flutter build apk --release
adb install -r build/app/outputs/flutter-apk/app-release.apk
```

Open **Trrn** -> choose **"تليفون الخط"** -> grant all requested permissions -> exempt from battery optimization when prompted.

### iOS (Carried Phone, Wired or Wireless via Xcode)

```bash
flutter build ios --release
# Find device UDID:
xcrun devicectl list devices
# Install wirelessly or over USB:
xcrun devicectl device install app --device <UDID> build/ios/iphoneos/Runner.app
```

Open **Trrn** -> choose **"تليفوني اللي معايا"** -> allow Local Network, Bluetooth, Microphone, Contacts, and Notifications -> pair with the Host's 6-digit PIN.

### ESP32 Firmware (`firmware-phase0` branch, optional)

```bash
source ~/esp/esp-idf-v5.4.2/export.sh
cd firmware/trrn-bridge
idf.py reconfigure build
idf.py -p /dev/cu.usbserial-0001 flash
```

After building new firmware, copy `build/trrn-bridge.bin` into `assets/firmware/trrn-bridge.bin` and update `assets/firmware/version.txt` on `ios-liquid-glass`.

---

## Current Status & Known Limitations

- **Root Two-Way Audio (`root` primary):** Implemented and ready for live testing on a rooted Android device. Downlink (`VOICE_DOWNLINK` / `VOICE_CALL`), Telecom controls, and dim overlay are standard across rooted devices; uplink injection relies on `AudioDeviceInfo.TYPE_TELEPHONY`, whose availability varies by SoC/Audio HAL. Use **"تجهيز واختبار الروت"** and **"السجل"** on the target rooted phone to verify `TYPE_TELEPHONY` or inspect `/proc/asound/pcm` if an ALSA/`tinymix` mixer path is needed for that chipset.
- **Carrier SMS on US Carrier-Locked Phones:** Tested US T-Mobile `SM-G998U` failed to receive/send certain local shortcodes (e.g., WE Egypt) and has a locked bootloader; a non-US rootable Android device is recommended for the SIM phone.
- **iOS Background Wake:** Requires iOS `bluetooth-central` + `voip` permissions and NOT force-quitting Trrn from the app switcher.
- **ESP32 OTG Stability:** Firmware `1.9.3` eliminates BT modem sleep and Wi-Fi contention during calls, though phone OTG power limits can still cause brownout resets on weak cables/ports (logged in the Host app's **السجل** screen as `ضعف كهربا/Brownout`).
