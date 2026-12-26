<div align="center">

<img src="assets/icon/icon-1024.png" width="104" height="104" alt="Trrn logo" />

# Trrn (تررن)

**Use the SIM in one phone from another phone.** A cheap Android phone holds the SIM and stays at home; Trrn relays its calls, SMS, contacts and recents to the phone you actually carry, over your own Wi-Fi. It started from a real case: in Egypt an imported phone whose customs duty is unpaid is blocked by IMEI after about 90 days, but keeps working on Wi-Fi.

**English** · [العربية](README.ar.md)

[![Build & Release](https://github.com/UserJoo9/Trrn/actions/workflows/build.yml/badge.svg)](https://github.com/UserJoo9/Trrn/actions/workflows/build.yml)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache%202.0-blue.svg)](LICENSE)
![Flutter](https://img.shields.io/badge/Flutter-Dart%203.14%2B-02569B?logo=flutter&logoColor=white)
![Android](https://img.shields.io/badge/Android-9%2B%20(API%2028)-3DDC84?logo=android&logoColor=white)
![iOS](https://img.shields.io/badge/iOS-15%2B-000000?logo=apple&logoColor=white)
![Status](https://img.shields.io/badge/status-experimental-orange)

</div>

> [!IMPORTANT]
> Experimental and unfinished. Calls, SMS, contacts, recents and per-SIM control work with no extra hardware. **Call audio works two ways:** Shizuku (no root, no hardware) on a phone whose firmware allows it, or the optional ESP32 board on a USB cable. Root audio is written but never verified.
> Ports, protocols, the ESP32 bridge, the security model and the tested devices: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## What you need

- **SIM phone:** a cheap Android 9+ phone that stays home on a charger with your SIM in it. Not carrier-locked, and not on another carrier's CSC (see [gotchas](#gotchas)).
- **Carried phone:** iPhone (iOS 15+) or Android, running the same app.
- Both on the same Wi-Fi, or the carried phone on the SIM phone's hotspot.
- **Optional, for audio without Shizuku:** an ESP32 board and a USB OTG cable.

## Get it and run it

1. Install the app on both phones: `trrn-android-vX.Y.Z.apk` from [Releases](https://github.com/UserJoo9/Trrn/releases/latest). To build it yourself: `flutter pub get && flutter build apk --release` (Flutter 3.14+; the ESP32 firmware needs ESP-IDF v5.4.2, see [firmware/README.md](firmware/README.md)).
2. **SIM phone:** open Trrn, choose **SIM phone**, grant phone, SMS, contacts, microphone, notifications and "display over other apps", and exclude it from battery optimisation. Note the 6-digit PIN.
3. **Carried phone:** open Trrn, choose **Carried phone**, pick the host, enter the PIN.
4. **Audio:** choose Shizuku (install Shizuku, allow Trrn in it, no root) or ESP mode (board on the OTG cable). Without one of them calls still ring and can be answered, but there is no voice.

iPhone clients are sideloaded (AltStore, SideStore, Sideloadly). With a free Apple ID the app expires after 7 days and calls only arrive while it is open.

## What works, what does not

| | Status |
| --- | --- |
| Calls: ring, answer, dial, hang up, caller name | ✅ |
| In-call controls: mute, hold, DTMF, timer | ✅ |
| SMS, contacts, recents, per-SIM switches, USSD one-shot codes | ✅ |
| iOS client (CallKit, lock screen) | ✅ while the app is open |
| **Call audio via Shizuku, no root** | ✅ full duplex, no hardware, on a phone whose firmware allows it |
| **Call audio via ESP32 board** | ✅ with the USB OTG cable |
| Call audio over Wi-Fi or Bluetooth from the board | ❌ packet loss, see below |
| Call audio via root | ⚠️ written, never verified |
| iPhone in the background, or as host | ❌ needs a paid Apple account; iOS has no call APIs |
| Away from home (internet relay) | ❌ not built |

## Gotchas

- **A carrier-locked phone, or one whose CSC was changed to another carrier's, can stay silent in Shizuku mode while everything else looks healthy.** Ours did: a US T-Mobile `SM-G998U` carried no call audio at all until the CSC was set to `XAA`. Check yours (Samsung: Settings → About phone → Software information → Service provider software version) against an unlocked firmware for the same model. Changing the CSC wipes the phone.
- **Same network only.** There is no relay yet; away from home nothing works.
- **iOS needs the app open.** BLE wake helps but is not reliable, and a paid Apple developer account is required for the real fix.
- **The interface is Arabic only** for now; the strings are hard-coded.
- **Samsung kills Shizuku when the screen locks** unless `block_usb_lock` is off: `adb shell settings put secure block_usb_lock 0`.
- **US carrier firmware can break SMS on a foreign SIM** (seen with an Egyptian SIM: `resultCode=1`).
- **The board can brown out on weak OTG power** during a call.

## What we tried and dropped

One line each, detail in [ARCHITECTURE](docs/ARCHITECTURE.md#call-audio-the-hard-problem):

- **ESP32 audio over Wi-Fi:** up to 90% packet loss, the Wi-Fi radio shares the antenna with the Bluetooth call. Replaced by the USB cable.
- **ESP32 over Bluetooth only:** throughput far too low for call audio. Replaced by the USB cable.
- **Root audio:** works only where the audio HAL exposes a `TELEPHONY_TX` path, which most phones do not, and we never verified it on a device that does. Shizuku replaced it as the no-hardware path.
- **Acoustic speaker-and-microphone trick:** echo, poor quality, and it broadcasts both sides of the call into the room. Rejected.
- **iPhone as the host:** iOS exposes no call-control or call-audio APIs to apps. Android host only.
- **Internet relay:** not built. Needs a tunnel or a relay, and latency has to stay low to be usable.

## How to help

Real-device results are worth more than code right now: try it on a phone you have, and report the model, the CSC, the Android version and a beep-test result in an issue. [CONTRIBUTING.md](CONTRIBUTING.md) has the workflow and the reporting template, and [ARCHITECTURE](docs/ARCHITECTURE.md#open-problems-how-you-can-get-a-better-result) lists what is actually open.

## License

[Apache 2.0](LICENSE); third-party components keep their own terms ([NOTICE](NOTICE)). Trrn relays your own SIM between your own devices, and you are responsible for the rules where you live, including device registration, telecom services and call recording. The software is provided "as is".
