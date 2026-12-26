<div align="center">

<img src="assets/icon/icon-1024.png" width="104" height="104" alt="Trrn logo" />

# Trrn (تررن)

**Use the SIM in one phone from another phone.**
A cheap Android phone holds the SIM and stays at home; Trrn relays its calls, SMS, contacts and call log to the phone you actually carry, over Wi-Fi.

> Formerly published as **TRN**. Old links to `/Trn` still redirect here, and the code identifiers (package `trrn`, `_trrn._tcp`, `TRRN_FW_VERSION`) never changed.

**English** · [العربية](README.ar.md)

[![Build & Release](https://github.com/UserJoo9/Trrn/actions/workflows/build.yml/badge.svg)](https://github.com/UserJoo9/Trrn/actions/workflows/build.yml)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache%202.0-blue.svg)](LICENSE)
![Flutter](https://img.shields.io/badge/Flutter-Dart%203.14%2B-02569B?logo=flutter&logoColor=white)
![Android](https://img.shields.io/badge/Android-9%2B%20(API%2028)-3DDC84?logo=android&logoColor=white)
![iOS](https://img.shields.io/badge/iOS-15%2B-000000?logo=apple&logoColor=white)
![ESP32](https://img.shields.io/badge/ESP32%20bridge-1.9.6-E7352C?logo=espressif&logoColor=white)
![Status](https://img.shields.io/badge/status-experimental-orange)

</div>

> [!IMPORTANT]
> **Trrn is an experimental, unfinished project, published so others can continue it.**
> Calls (ringing, answer, hang up, dial, caller ID), SMS, contacts, recents and per-SIM control work today without any extra hardware.
> **Live two-way call *audio* works two ways:** the optional ESP32 board on a USB cable, or **Shizuku with no root and no hardware** on a phone whose firmware allows it. The root method is implemented but has **not** been verified end to end. Read [Project status](#project-status) and [What we could not achieve](#what-we-could-not-achieve) before you build anything.

---

## Why Trrn exists

Some phones cannot use the cellular network where their owner lives. The case that started this project is Egypt, where an imported phone whose customs duty has not been paid is blocked by IMEI about 90 days after first use on a local network, but keeps working on Wi-Fi. The duty on a flagship can be close to the price of the phone itself.

Trrn's idea: put your SIM in a second, cheap, legally registered Android phone (the **SIM phone**, or *host*), leave it at home on a charger, and use your main phone (the **carried phone**, or *client*, usually an iPhone) as if the SIM were inside it: incoming calls ring on it, you answer and dial from it, read and send SMS, see contacts and recents.

The same setup is useful anywhere you want one line on two devices, for example a work SIM in a drawer phone.

Trrn is meant to work **both ways** (Android SIM phone to iPhone, and later iPhone/any phone as host), but today only the **Android SIM phone to iPhone or Android client** direction is built.

---

## How it works

```mermaid
flowchart LR
    subgraph Home["SIM phone (Android, stays home)"]
        Tel["Android Telecom + SMS<br/>TrrnApplication / TrrnInCallService"]
        Host["HostService<br/>WebSocket :47800 · UDP :47804"]
        Audio["Call audio source<br/>ESP32 board · root helper · Shizuku helper"]
        Ble["BLE wake beacon"]
        Tel <--> Host
        Audio <--> Host
        Host --> Ble
    end

    subgraph Carry["Carried phone (iPhone or Android)"]
        Client["ClientService"]
        CK["CallKit + native in-call UI (iOS)"]
        Voice["VoiceEngine + jitter buffer"]
        Client <--> CK
        Client <--> Voice
    end

    Host <-->|"WebSocket :47800<br/>signalling, contacts, SMS, recents"| Client
    Host <-->|"UDP :47804, 16 kHz PCM<br/>encrypted call audio"| Voice
    Ble -.->|"wake on call / SMS"| Client
```

1. The **SIM phone** runs the Trrn Android app in *host* mode. A foreground service keeps a Flutter engine alive, listens to Android Telecom and SMS, and serves the client over the local network (mDNS `_trrn._tcp`).
2. The **carried phone** runs the same app in *client* mode, discovers the host on the same Wi-Fi or hotspot, and pairs with a 6-digit PIN.
3. Signalling (ring, answer, hang up, dial, DTMF, mute, hold), contacts, recents and SMS go over a WebSocket. Call audio, when a working audio method exists, goes over UDP as 16 kHz mono PCM.
4. On iOS the client uses **CallKit**, so calls look like normal iPhone calls, and a Bluetooth LE channel tries to wake the app when a call or SMS arrives.

> [!NOTE]
> Trrn works **only on a local network** today (same Wi-Fi, or the carried phone joined to the SIM phone's hotspot). There is no internet relay yet. See [Open problems](#open-problems-how-you-can-get-a-better-result).

---

## Features

| Area | What works today | Notes |
| --- | --- | --- |
| Incoming calls | Ring on the carried phone with caller name, answer / decline | iOS uses CallKit (native call screen, lock screen, Dynamic Island) |
| Outgoing calls | iPhone-style keypad, dial from contacts or recents, SIM picker | |
| In-call controls | Hang up, mute, hold, DTMF keypad, call timer synced to real call state | Via a companion `InCallService` on the SIM phone |
| Caller name | iPhone contact name first, then SIM-phone contact name, then the number | |
| Contacts and recents | SIM phone's contacts and call log, synced to the client | |
| SMS | Receive and send, threaded chat view | See SMS caveat in [limitations](#known-limitations-and-weaknesses) |
| USSD codes | Dial a code like `*100#` from the client; the SIM phone runs it and the network's reply is shown on the client | One-shot codes only; multi-step USSD menus are not possible with public Android APIs |
| Dual SIM | Per SIM: relay calls yes/no, relay SMS yes/no; default SIM or "ask every time" | |
| Reconnect | Client finds the host again after a Wi-Fi change using a stable host id | |
| Wake on call (iOS) | BLE GATT beacon on the SIM phone tries to wake the iPhone app | Not reliable on its own, see [iOS limitations](#ios-background-limits) |
| Call recording | Saves recorded calls as 16 kHz mono WAV on the client | Only records when call audio is flowing |
| SIM-phone overlay | Dim black screen with caller and timer on the SIM phone during relayed calls | |
| ESP32 board management | Bluetooth/Wi-Fi setup, firmware update over USB cable or Wi-Fi, logs | From the Android app, no computer needed (USB update has been flaky, see below) |
| **Live call audio** | **ESP32 board on a USB OTG cable, or Shizuku with no hardware** | Root method still unproven; Shizuku needs a phone whose firmware allows it, see below |

UI language: the app's interface is currently **Arabic only** (strings are hard-coded). Localisation is an open task.

---

## Project status

| Component | Status |
| --- | --- |
| Android host: calls, SMS, contacts, recents, per-SIM | ✅ Working, used daily during development |
| iOS client (CallKit, keypad, contacts, recents, SMS) | ✅ Working **while the app is open** |
| Android client | ✅ Implemented, less tested than iOS |
| Call audio via ESP32 board + USB OTG cable | ✅ Working (both directions, clear audio); ⚠️ needs a cable, board has restarted on weak OTG power |
| Call audio via ESP32 board over Wi-Fi | ❌ Failed (up to 90% packet loss, see below) |
| Call audio via ESP32 over Bluetooth only | ❌ Failed (throughput far too low) |
| Call audio via root | ⚠️ Implemented, **never verified** on a rooted phone |
| Call audio via Shizuku (no root) | ✅ Working: a full-duplex call in both directions, no extra hardware | Our S21 Ultra only carried audio after its CSC was changed from the T-Mobile firmware to `XAA`; see [the CSC note](#method-3-shizuku-no-root-works-no-hardware) |
| Android 8 (API 26) support | 🧪 Patch exists, not merged (main is Android 9+) |
| iOS background without the app open | ❌ Needs a paid Apple Developer account (not available to us) |
| Internet (away-from-home) relay | ❌ Not started |
| Host on iPhone (reverse direction) | ❌ Not started (and largely impossible, see below) |

---

## Call audio: the hard problem

Everything about a call except its audio is available to a normal Android app. **The audio of a cellular call is not.** Since Android 10, normal apps cannot record the far-end voice of a phone call, and no Android version lets a normal app inject audio into the uplink (what the other person hears). That is a platform security decision, not a bug in Trrn.

So the host needs *some* privileged or external path to the call audio. Trrn has three, which the user chooses between. Root is never required.

### Method 1: ESP32 board as a Bluetooth car kit (works, with a cable)

An original **ESP32** (WROOM-32 or WROVER; ESP32-S2/S3/C3/C6 and ESP8266 have no Classic Bluetooth and **cannot** do this) runs the `trrn-bridge` firmware and pairs with the SIM phone as a **Bluetooth hands-free device (HFP)**, exactly like a car kit. Android happily sends call audio to a car kit and takes the "car microphone" as the uplink. The board then moves that audio to the Trrn app on the SIM phone, which relays it to the carried phone.

```
caller ⇄ cellular ⇄ SIM phone ⇄ (Bluetooth HFP) ⇄ ESP32 ⇄ (USB OTG cable) ⇄ SIM phone app ⇄ (Wi-Fi) ⇄ iPhone
```

What we found:

- **Over USB OTG cable (current design): works.** With firmware 1.8.0+ the far-end voice arrived with 0% loss; calls were clear in both directions. The SIM phone powers the board through the cable.
- **Over the board's own Wi-Fi: failed.** The original ESP32 has one 2.4 GHz radio and one antenna shared between Bluetooth and Wi-Fi. During an HFP call, Wi-Fi packet loss reached about 90% even with Wi-Fi given priority. Wi-Fi is now used only for setup and firmware updates, and is switched off during calls.
- **Bluetooth only (SPP data link beside the HFP call): failed** (tested 2026-12-04). We tried to drop the cable by sending audio back to the phone over a Bluetooth serial channel next to the call. During a live call the board delivered only ~4-19 kbit/s (50 of 750 frames) against the ~64 kbit/s needed even for compressed G.722, and phone writes stalled for up to 3.3 s. Not viable on a classic ESP32.
- **Weaknesses of the board method:**
  - It depends on a **cable** between the board and the SIM phone (mess, phone battery drain, OTG port wear).
  - The board has **restarted mid-call** at least once; weak OTG bus power (brown-out) is the main suspect. The app now survives a board restart (it keeps the call on the board for 20 s and follows the new packet counters), and the board logs its reset reason.
  - **In-app firmware update over the USB cable** has failed midway in earlier versions. App 1.0.1 fixes a crash in the updater when the board is slow to acknowledge a chunk; flashing from a computer (below) always works.
  - Users must buy an ESP32 and **flash it themselves** (instructions below). Nothing is sold pre-flashed.
  - Firmware 1.9.6 is the current stable version. It has no power saving (the 1.9.4 Eco mode is gone) and keeps Wi-Fi off while on the USB cable: with Wi-Fi up on the cable (1.9.5), the SIM phone's codec negotiation at the start of a call timed out and the call fell back to the phone's own microphone.

### Method 2: root (implemented, unverified)

On a rooted SIM phone, a helper process runs as `uid 0` (`app_process` via `su`) and:

- on Android 13+, first tries the call-audio-interception API (`getCallUplinkInjectionAudioTrack` / `getCallDownlinkExtractionAudioRecord`, in `MODE_CALL_REDIRECT`) when `isPstnCallAudioInterceptable()` is true;
- otherwise records the far-end voice with `AudioRecord(VOICE_DOWNLINK)` (fallback `VOICE_CALL`);
- and plays your voice into the call with an `AudioTrack` routed to an output device of type `AudioDeviceInfo.TYPE_TELEPHONY` (the modem's TX path), if the phone's audio HAL exposes one;
- grants `MANAGE_ONGOING_CALLS` and registers Trrn's companion `InCallService`.

The app has a "prepare and test root" button that triggers the superuser prompt ahead of time and reports whether a `TYPE_TELEPHONY` output or the interception API is available. On KernelSU / APatch, grant Trrn root in the manager app first: `su` is invisible to apps that weren't granted.

What we found:

- **It has never been verified end to end**, because we never had a rooted phone with the right audio path.
- Root alone does **not** guarantee uplink. Whether you can inject audio depends on the phone's audio HAL and policy. One device we checked (Huawei Mate 10 Lite, Android 8, Kirin 659) loads a legacy `audio_policy.conf` with **no `TELEPHONY_TX` output** at all, so even with root it could only listen, not talk. We advised against unlocking and rooting it.
- Our main test SIM phone (Samsung Galaxy S21 Ultra **SM-G998U**, US Snapdragon) **cannot be rooted**: the US carrier models have no OEM-unlock option (bootloader locked by eFuse), flashing another region's firmware does not unlock it (and Exynos firmware would brick it), and there is no public exploit for current builds. Samsung also removed OEM unlock on new devices with One UI 8 (2025).
- Rooting usually wipes the phone, trips Samsung Knox permanently, and may break banking/wallet apps. Root is optional for a reason.

### Method 3: Shizuku, no root (works, no hardware)

[Shizuku](https://shizuku.rikka.app/) lets an app run code as the `shell` user (uid 2000) after a one-time wireless-debugging setup, without root. The shell user holds some privileges normal apps don't.

- **A full-duplex call via Shizuku: works.** The helper runs as the `shell` user through Shizuku, captures the far-end voice and injects your voice back into the call, so both directions are carried with no extra hardware. `MANAGE_ONGOING_CALLS` adds DTMF and mute. The mode is picked from the audio list on the SIM phone screen (restoring the visible switch is in the open pull request; until it lands, long-press the root tile to reach it).
- **Uplink via the Android 13+ call-audio-interception API** (`AudioManager.getCallUplinkInjectionAudioTrack()`, gated by `CALL_AUDIO_INTERCEPTION`, which `com.android.shell` holds): tested on the S21 Ultra (Android 15, Shizuku 13.6) on 2026-12-05.
  - `isPstnCallAudioInterceptable()` returned `true`, the track was routed to `TELEPHONY_TX`, ~35 s of audio was written with **zero errors**, but **the far end heard nothing** (beep test). The Samsung HAL accepts the writes and drops them ("Playback Started: 0").
  - A second attempt in `MODE_CALL_REDIRECT` also failed: downlink extraction threw `UnsupportedOperationException` and no beeps reached the far end. The phone was restored to normal mode.
  - **What this test missed was the phone, not the method.** It ran on an S21 Ultra carrying US T-Mobile firmware with a changed CSC. After the CSC was set to `XAA` the carrier lock lifted and the same Shizuku path carries a full-duplex call. See the note below. The test code is not in this repository yet.
- **Samsung kills Shizuku when the screen locks** if "block USB when locked" is on (it restarts `adbd`). Workaround: `adb shell settings put secure block_usb_lock 0`.
- **Unverified lead from another project:** [sparkcyf/android-voice-sip-agent](https://github.com/sparkcyf/android-voice-sip-agent) (GPL-2.0, Shizuku, no root) reports working two-way PSTN audio on MediaTek and other non-Samsung phones, including **Galaxy A15 5G, Redmi Note 13 Pro 4G, POCO F6**, POCO F3, vivo V30 Lite and a Pixel. Their notes say the far end heard nothing until the `AudioTrack` was created with an attribution context of `com.android.shell` (uid 2000), usage `17` (`USAGE_CALL_ASSISTANT`), `CONTENT_TYPE_SPEECH`, call-redirection mode PSTN and `MODE_CALL_REDIRECT`. **We have not reproduced this.** If you have one of those phones, this is the most valuable experiment you can run (see [Open problems](#open-problems-how-you-can-get-a-better-result)). Their code is GPL-2.0: do not copy it into this Apache-2.0 project; reimplement from the platform APIs.

> [!TIP]
> **If Shizuku mode is silent, check the phone's firmware region before blaming the method.** A carrier-locked phone, or one whose CSC was changed to another carrier's, can refuse the call-audio path while Shizuku itself runs fine. Ours did: a US T-Mobile `SM-G998U` carried no audio at all until the CSC was set to `XAA`, and then a relayed call was full duplex in both directions. To check yours on Samsung, look at Settings → About phone → Software information → Service provider software version, and compare the CSC code with an unlocked firmware for the same model. Changing the CSC wipes the phone, so do it before you set it up.

### Rejected on purpose

- **The acoustic "speaker trick"** (playing the caller from the SIM phone's speaker and your voice into its microphone): rejected. Poor quality and echo, and it broadcasts both sides of the call into the room. Do not submit it.
- **Making the iPhone the Bluetooth hands-free device**: impossible, iOS cannot act as an HFP hands-free unit.
- **Screen/media capture (MediaProjection), default-dialer role, self-managed `ConnectionService`**: none of these give access to cellular call audio.

---

## Supported platforms and test devices

| Role | Platform | Minimum | Notes |
| --- | --- | --- | --- |
| SIM phone (host) | Android | **Android 9 (API 28)** on `main` | Android 8 (API 26) patch exists, not merged; see [open problems](#open-problems-how-you-can-get-a-better-result) |
| Carried phone (client) | iOS | iOS 15 | Liquid Glass UI on iOS 26, material blur earlier |
| Carried phone (client) | Android | Android 9 | Material UI |
| Audio board | ESP32 (original, Classic BT) | ESP-IDF 5.4.2 | WROOM-32 / WROVER, 4 MB flash |

Devices the maintainers actually tested on:

| Device | Role | Result |
| --- | --- | --- |
| Samsung Galaxy S21 Ultra SM-G998U (US, T-Mobile firmware, Android 15) | SIM phone | Calls, contacts, recents work. Audio via the ESP32 board, and via Shizuku once the CSC was changed to `XAA`. Cannot be rooted. Outgoing SMS on an Egyptian (WE) SIM returned `resultCode=1`, probably because US firmware lacks IMS/VoWiFi config for that carrier. |
| iPhone 17 Pro Max | Client | Works with the app open. |
| Huawei Mate 10 Lite RNE-L21 (Android 8, Kirin 659) | SIM phone (Android 8 patch) | App launches; no `TELEPHONY_TX` path, so root would not help. Host features not fully tested. Huawei needs "Manage manually" app-launch settings. |
| ESP32-WROOM-32 DevKit with CP2102 USB-serial | Audio board | Firmware 1.9.6, works over USB OTG. |

**Recommendation for a SIM phone:** an Android 13+ phone that is not carrier-locked, preferably a MediaTek or Pixel device, which is where Shizuku works best, or an unlockable Xiaomi/Redmi if you want root. Check the CSC before you buy a used Samsung: a carrier firmware can block the no-hardware audio path even when the hardware is capable. Buy from a seller with a return window and run the beep test first.

---

## Getting started

### Prerequisites

- Flutter (stable) with Dart `^3.14.0` (CI uses Flutter 3.50.1)
- Android SDK, Java 17 (`compileSdk 36`, `minSdk 28`)
- Xcode for iOS builds (a free Apple ID works for testing, see [iOS limits](#ios-background-limits))
- Optional: ESP-IDF v5.4.2 and `esptool` for the board

### Build and test

```bash
git clone https://github.com/UserJoo9/Trrn.git
cd Trrn
flutter pub get
flutter analyze
flutter test
```

### SIM phone (Android host)

```bash
flutter build apk --release
adb install -r build/app/outputs/flutter-apk/app-release.apk
```

Then on the SIM phone:

1. Open Trrn and choose **SIM phone**. Grant phone, call log, contacts, SMS, microphone, notifications, Bluetooth and "display over other apps".
2. Exclude Trrn from battery optimisation (and on Huawei/Xiaomi/Samsung, allow background/auto-start). The foreground service must survive.
3. Note the 6-digit pairing PIN.
4. Pick a call-audio method (ESP32 board or root). Without one, calls still ring and can be answered or placed from the carried phone, but there is no voice relay.

> Play Protect may block side-loaded installs; installing with `adb` avoids that. Release builds are currently signed with the **debug key** (see `android/app/build.gradle.kts`); set up your own signing for distribution.

### Carried phone (iOS client)

1. Open `ios/Runner.xcworkspace` in Xcode, select **Runner → Signing & Capabilities**, and choose **your own team**. Do not commit your team id.
2. Build and run on the device (`flutter run --release`, or Xcode). With a free Apple ID the app expires after **7 days** and must be re-installed.
3. Join the same Wi-Fi as the SIM phone (or its hotspot), choose **Carried phone**, select the SIM phone, enter the PIN.

CI also produces an unsigned `.ipa` you can side-load with AltStore, SideStore or Sideloadly.

### Carried phone (Android client)

Install the same APK and choose **Carried phone**.

### Pre-built binaries

Download the latest version from the [Releases page](https://github.com/UserJoo9/Trrn/releases/latest). Each release has four files, named after its version tag (for example `v1.0.0`):

| File | What it is |
| --- | --- |
| `trrn-android-vX.Y.Z.apk` | Android app (SIM phone and carried phone) |
| `trrn-ios-unsigned-vX.Y.Z.ipa` | iOS app, unsigned: install with AltStore, SideStore or Sideloadly (a signed `trrn-ios-vX.Y.Z.ipa` is produced instead if the `IOS_P12_BASE64`, `IOS_P12_PASSWORD`, `IOS_PROVISION_BASE64` and `IOS_TEAM_ID` secrets are set) |
| `trrn-bridge-merged-vX.Y.Z.bin` | ESP32 full flash image for a new board |
| `trrn-bridge-vX.Y.Z.bin` | ESP32 app image for over-the-air updates |

**Publishing a release (maintainers):** tag a commit on `main` and push the tag. [`.github/workflows/build.yml`](.github/workflows/build.yml) builds all three with that version and creates the release. A tag with a suffix (`v1.1.0-beta.1`) is published as a pre-release. You can also release without git: **Actions → Build & Release → Run workflow**, and enter the version (for example `v1.0.1`).

```bash
git tag v1.0.0
git push origin v1.0.0
```

The app's version name comes from the tag and its build number from the CI run. The ESP32 firmware keeps its own version (`TRRN_FW_VERSION`), because the app compares it with the board to decide when to offer an update. Pushes to `main` and pull requests are built and tested but not released.

---

## ESP32 bridge firmware

Source: [`firmware/trrn-bridge/`](firmware/trrn-bridge) (ESP-IDF C project). Bundled binary for in-app updates: [`assets/firmware/trrn-bridge.bin`](assets/firmware) (version in `assets/firmware/version.txt`, currently **1.9.6**). Full guide: [`firmware/README.md`](firmware/README.md).

### Hardware

- An **original ESP32** dev board (ESP32-WROOM-32 or WROVER, 4 MB flash) with a USB-serial chip (CP2102 tested; CH340 is supported by the USB library but untested).
- A short, good-quality **USB OTG** connection to the SIM phone (for example a USB-C-to-A OTG adapter plus a short micro-USB data cable). Short, thick cables reduce voltage drop, the suspected cause of board restarts.

### Flash it (first time)

Download `trrn-bridge-merged-vX.Y.Z.bin` from the [latest release](https://github.com/UserJoo9/Trrn/releases/latest), then from any computer:

```bash
pip install esptool
esptool.py --chip esp32 --baud 460800 write_flash 0x0 trrn-bridge-merged-vX.Y.Z.bin
# On some boards hold BOOT while the upload starts.
```

Later updates can be done from the Android app (USB cable or Wi-Fi OTA, SHA-256 verified, automatic rollback).

### Build it yourself

```bash
. ~/esp/esp-idf-v5.4.2/export.sh
cd firmware/trrn-bridge
idf.py set-target esp32
idf.py build
idf.py -p <serial-port> flash monitor
```

### Pair and use

1. On the SIM phone, pair Bluetooth with **Trrn Bridge** and allow call/contacts access.
2. Connect the board to the SIM phone with the OTG cable.
3. In Trrn, choose **ESP mode** and open **ESP board setup** to check status, update firmware or set Wi-Fi (for OTA only).

> [!WARNING]
> If the board cannot join a configured Wi-Fi it falls back to a network named `Trrn` with password `trrn12345` (compile-time default in `Kconfig.projbuild`). This is a publicly known password. Change `CONFIG_TRRN_WIFI_PASSWORD` in `idf.py menuconfig` for your own builds, and set Wi-Fi from the app.

---

## Architecture and protocols

### Ports

| Port | Transport | Purpose |
| --- | --- | --- |
| `47800` | TCP, WebSocket | Host ⇄ client control: call state, contacts, recents, SMS, audio negotiation (mDNS `_trrn._tcp`) |
| `47804` | UDP | Host ⇄ client call audio, 16 kHz mono PCM16, 20 ms frames, encrypted |
| `47801` | UDP | ESP32 ⇄ host audio and commands over Wi-Fi (legacy, not used for calls) |
| `47802` | UDP broadcast | ESP32 discovery beacon `TRRN-BRIDGE v1 <name> port=47801` |
| `47803` | TCP | ESP32 Wi-Fi OTA |

### Voice packets (`lib/voice_udp.dart`)

```text
[ 'V' | direction (1 B) | seq (4 B LE) | encrypted payload | HMAC-SHA256 tag (8 B) ]
```

Key = `sha256("trrn-voice|<PIN>")`; keystream and tag from HMAC-SHA256. Directions: 1 host→client, 2 client→host, 3 client hello, 4 host hello reply. Packets are marked DSCP EF (Android) / `NET_SERVICE_TYPE_VO` (iOS). The client uses an adaptive jitter buffer (60-280 ms).

### ESP32 ⇄ SIM phone (USB)

UART0 at 921600 baud over the CP2102, frames `A5 5A | len (2 B LE) | payload | CRC-8`. HFP audio is 8 kHz CVSD or 16 kHz mSBC; Bluetooth modem sleep is disabled; Wi-Fi is stopped during calls.

### BLE wake channel

GATT service `6F1D0001-6A4E-4C5A-9B1E-7472726E0001` (event `…0002`, command `…0003`). Service data carries the first 4 bytes of `SHA-256(PIN)`. Events: `1|<number>` ringing, `2|<from>|<body>` SMS, `3|` ended. Commands: `A` answer, `E` end.

---

## Repository layout

```text
lib/                      Flutter app (both roles)
  main.dart               role selection, background bootstrap
  host_service.dart       SIM phone server: calls, SMS, SIMs, audio routing, UDP voice
  client_service.dart     carried phone: discovery, pairing, CallKit and voice sync
  protocol.dart           WebSocket messages
  voice_udp.dart          voice packet encryption
  board_link.dart         ESP32 transport (USB OTG / Wi-Fi / BT SPP) and stats
  board_updater.dart      ESP32 OTA over USB or Wi-Fi
  screens/, ui/           host, client, board setup and in-call UI
android/app/src/main/kotlin/app/trrn/trrn/
  TrrnApplication.kt      host engine, telephony, SMS, contacts channels
  TrrnInCallService.kt    companion InCallService (call phase, DTMF, mute, hold)
  CallAudioBridge.kt      starts root / Shizuku audio helper
  CallAudioHelper.kt      privileged helper: downlink capture, TELEPHONY uplink
  BoardUsb.kt, BoardSerial.kt   ESP32 over USB OTG / Bluetooth SPP
  BleBeacon.kt            BLE wake server
ios/Runner/AppDelegate.swift   CallKit, BLE link, VoiceEngine, SwiftUI in-call UI
firmware/trrn-bridge/     ESP32 firmware (ESP-IDF)
firmware/tools/           bridge_test.py diagnostic tool
assets/firmware/          firmware bundled into the app for updates
.github/workflows/        CI: firmware, APK, IPA; release on version tags
```

---

## Known limitations and weaknesses

### General

- **Same network only.** Both phones must be on the same Wi-Fi or hotspot. Away from home, Trrn does nothing today.
- **No working call audio without extra hardware** on the phones we tested. The ESP32 board is the only proven method, and it needs a cable.
- **Arabic-only UI**, hard-coded strings.
- **Small test matrix**: essentially one SIM phone (S21 Ultra US), one iPhone, one ESP32. Expect device-specific breakage, especially on Xiaomi/Huawei/Samsung battery management.
- **Few automated tests** (`test/` covers the protocol and recorder only). No integration tests on real telephony.
- **Release APK signed with the debug key.**

### iOS background limits

- iOS suspends apps in the background. Trrn's BLE wake channel (CoreBluetooth state restoration) helps but is **not reliable**, and it stops entirely if the user force-quits the app. **In practice the app must be open** to receive calls.
- The proper fixes need a **paid Apple Developer Program account (US$99/year)**: either the **Local Push Connectivity** entitlement (`NEAppPushProvider`, works on a local Wi-Fi without a server, entitlement must be requested from Apple) or **VoIP push (PushKit)** through a small server that the SIM phone notifies.
- With a free Apple ID, apps expire after **7 days**, and VoIP push / Local Push are unavailable.
- iOS gives no API to add mute/keypad buttons inside the CallKit Dynamic Island; tapping it opens Trrn's own in-call screen.

### Android SIM phone

- Must stay powered, on Wi-Fi, with Trrn's foreground service alive. Aggressive OEM battery managers can kill it.
- US carrier-locked phones can misbehave with foreign SIMs (SMS failures on the S21 Ultra with an Egyptian SIM) and cannot be rooted.
- Samsung kills Shizuku on screen lock unless `block_usb_lock` is disabled.
- The SIM phone's own earpiece volume is lowered during relayed calls rather than truly silenced in some modes.

### ESP32 board

- Needs a cable to the SIM phone; Wi-Fi and Bluetooth-only transports failed on the original ESP32.
- Has restarted mid-call (suspected OTG power brown-out).
- In-app USB firmware updates have failed midway in the past.
- Users must source and flash the board themselves.

---

## Security model (read this)

Trrn was built as a home prototype. Before trusting it on an untrusted network, know that:

- **Pairing is a 6-digit PIN**, sent in the `hello` message over a **plain (`ws://`) WebSocket**. Anyone on the same network can sniff it.
- **The control channel is not encrypted**: contacts, call log, SMS text and phone numbers travel in clear text on the LAN.
- **Voice encryption is homemade** (HMAC-SHA256 keystream + truncated 8-byte tag) with a key derived directly from the 6-digit PIN, so captured audio can be brute-forced offline (10⁶ keys).
- The BLE wake beacon broadcasts a 4-byte PIN hash.
- The ESP32 fallback Wi-Fi password is public (`trrn12345`).

Use Trrn only on a network you control. Replacing this with TLS / a PAKE (e.g. SPAKE2) or Noise handshake is a top open task. Report vulnerabilities as described in [SECURITY.md](SECURITY.md).

---

## What we could not achieve

1. **Two-way call audio with no hardware, for as long as our S21 Ultra carried T-Mobile firmware.** Shizuku was silent on it until the CSC was changed to `XAA`, and then it carried a full-duplex call. Root stays impossible on that model.
2. **A cable-free ESP32 board.** Wi-Fi on the same chip as the Bluetooth call failed (shared antenna); Bluetooth SPP next to the call was ~10x too slow.
3. **Root audio on a real device.** Never verified; the one rootable candidate (Mate 10 Lite) has no telephony TX path.
4. **Reliable iPhone background operation** without a paid Apple account.
5. **Android 8 support on `main`** (patch tested only for launching on the Mate 10 Lite).
6. **Using Trrn outside the home network.**
7. **The reverse direction** (SIM in an iPhone, used from Android): iOS exposes no call-control or call-audio APIs to apps, so an iPhone cannot be a host.

---

## Ideas we explored and dropped

- **Standalone SIM kit (ESP32 + SIMCom A7670E LTE module)** instead of a cheap phone: the module has PCM audio and AT-command call control, so a small board could replace the SIM phone, the ESP32 car kit and the cable. Prototype cost estimated at ~1,800-2,600 EGP (LilyGO T-A7670E + battery + case). **Dropped as too complex** for now, and with a legal risk: the module has its own IMEI, and it is **unconfirmed** whether Egypt's IMEI registration would block it. Commercial import of radio devices also needs NTRA type approval.
- **IKOS-style SIM adapters** (e.g. IKOS K1S): existing commercial products; GSM/2G-only on the cheap models, rely on a companion app kept open, with reports of audio bugs. They carry their own IMEIs.
- **A server holding users' SIMs (SIM box / GSM gateway)**: rejected. It requires a telecom licence in Egypt (Law 10/2003), operators block SIM-box patterns, and users would have to mail their SIMs.
- **Wi-Fi calling on the blocked phone**: Egyptian operators launched Wi-Fi calling in 2025; whether it works on an IMEI-blocked phone is **untested** (probably not, but it is a free 5-minute test).
- **ESP32-C5 (5 GHz Wi-Fi) next to the ESP32, or an OTG hub with charging**: considered to remove the cable/power issues; declined by the maintainer for complexity. Still valid ideas for contributors.
- **Acoustic speaker/mic trick**: rejected (see above).

---

## Open problems: how you can get a better result

Ordered by expected impact. If you take one on, open an issue first so others know.

1. **Collect more Shizuku results from other phones.** It works on ours (S21 Ultra, after the CSC change) and on a Galaxy A34 reported in issue #11, so what is missing is breadth: which Android 13+ phones carry a full-duplex call with no hardware, and which do not. If you try it, report the model, the CSC or region firmware, the Android version and a **beep test** result in an issue. That turns a one-phone success into a list people can check before they buy a SIM phone.
2. **Root on a phone with a telephony TX path.** On a rooted non-Samsung device, check `dumpsys media.audio_policy` for a `TELEPHONY_TX` output and test `CallAudioHelper`'s uplink; for HALs without it, explore `tinymix`/`tinyalsa` routing (one report exists for a Samsung A52).
3. **Remove the ESP32 cable.** Options: ESP32 (Bluetooth only) + ESP32-C5 on 5 GHz Wi-Fi wired over UART; or a USB-C OTG Y-cable/hub with charge input so the board has stable power. Measure loss and latency during real calls.
4. **Internet relay** so Trrn works away from home: WireGuard/Tailscale-style tunnel, or a small relay server with TURN-like forwarding. Must keep latency low.
5. **iOS background**: with a paid developer account, implement Local Push Connectivity (local network) and/or PushKit VoIP push via a minimal server.
6. **Security hardening**: TLS or Noise for the control channel, a PAKE for pairing, standard AEAD (e.g. ChaCha20-Poly1305) for voice, per-session keys.
7. **Merge Android 8 (API 26) support**: the patch uses hidden `ITelephony.endCall`, per-SIM `PhoneStateListener` binding by reflection before Android 10, and window-flag fallbacks for the call overlay; it also needs lint fixes (`AudioTrack.Builder.setContext` needs API 34, `Call.Details.state` needs API 31). Ask in an issue for the patch.
8. **Localisation**: move Arabic strings to ARB files and add English.
9. **SIM-kit (A7670E) host**: firmware that speaks the existing client protocol, so the iPhone app works unchanged. First check whether the module's IMEI is blocked (register it in the Telefony app).
10. **Test on more phones** and report results (model, Android version, chipset, which audio method worked) in an issue.

---

## Contributing

Contributions are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md) for the workflow. Short version:

- Branch from `main`, keep pull requests focused.
- Run `flutter analyze && flutter test` before pushing. `NewApi` lint is an error: every API above `minSdk` needs a version check.
- Never commit signing material, your Apple team id (`DEVELOPMENT_TEAM`), `key.properties`, keystores, Wi-Fi passwords, phone numbers or IMEIs.
- When changing firmware, bump the version, rebuild, copy `build/trrn-bridge.bin` to `assets/firmware/trrn-bridge.bin` and update `assets/firmware/version.txt`.
- For audio experiments, report the device model, chipset, Android version, method and the exact result of a beep test.

---

## License and disclaimer

Trrn is licensed under the [Apache License 2.0](LICENSE). Third-party components keep their own licenses (see [NOTICE](NOTICE)).

Trrn relays your own SIM's calls and messages between your own devices. You are responsible for complying with the laws and operator terms where you live, including rules on device registration, telecom services and call recording. The software is provided "as is", without warranty of any kind.
