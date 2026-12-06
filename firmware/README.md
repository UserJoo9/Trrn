# Trrn bridge firmware (ESP32)

[العربية](#بالعربي) · Back to the [main README](../README.md)

The bridge makes an **original ESP32** pair with the SIM phone as a **Bluetooth hands-free device (HFP)**, like a car kit. Android sends the call audio to it and takes its "microphone" as your voice. The board passes that audio to the Trrn app on the SIM phone over a **USB OTG cable**, and the app relays it to your carried phone.

Current version: **1.9.4** (`main/bridge.h`, `TRRN_FW_VERSION`). Build system: **ESP-IDF v5.4.2**.

## Hardware

| Item | Notes |
| --- | --- |
| ESP32 dev board | **Original ESP32 only** (ESP32-WROOM-32 or WROVER, 4 MB flash). ESP32-S2/S3/C3/C6 and ESP8266 lack Classic Bluetooth and will not work. |
| USB-serial chip | CP2102 tested. CH340/FTDI are supported by the Android USB library but untested. |
| OTG connection | USB-C-to-A OTG adapter + a **short, thick** micro-USB **data** cable. Long or thin cables cause voltage drop; the board has restarted mid-call on weak OTG power. |

## Flashing (first time)

1. Download `trrn-bridge-merged-vX.Y.Z.bin` (full 4 MB image) from the [latest release](https://github.com/UserJoo9/Trrn/releases/latest) or from the CI artifacts.
2. Connect the board to a computer by USB and run:

   ```bash
   pip install esptool
   esptool.py --chip esp32 --baud 460800 write_flash 0x0 trrn-bridge-merged-vX.Y.Z.bin
   ```

   If the upload doesn't start, hold the **BOOT** button while it connects. On macOS the port is usually `/dev/cu.usbserial-*`, on Linux `/dev/ttyUSB0`, on Windows `COMx` (add `-p <port>` if auto-detection fails).
3. After this, updates can be done from the Android app (**ESP board setup → update**) over the USB cable or Wi-Fi OTA. Updates are SHA-256 verified and roll back automatically if the new image doesn't boot. (USB updates from the app have failed midway in older versions; if one fails, re-flash from a computer.)

`trrn-bridge-vX.Y.Z.bin` (app only) is the OTA image; `trrn-bridge-merged-vX.Y.Z.bin` contains the bootloader, partition table and app for a blank board.

## Building

```bash
. ~/esp/esp-idf-v5.4.2/export.sh
cd firmware/trrn-bridge
idf.py set-target esp32
idf.py menuconfig        # optional: "Trrn bridge" menu (fallback Wi-Fi)
idf.py build
idf.py -p <port> flash monitor
idf.py merge-bin -o trrn-bridge-merged.bin   # full image, as CI does
```

When you ship a new version: bump `TRRN_FW_VERSION`, copy `build/trrn-bridge.bin` to `../../assets/firmware/trrn-bridge.bin`, and update `../../assets/firmware/version.txt`.

## Using it

1. On the SIM phone, pair Bluetooth with **Trrn Bridge** and allow calls/contacts.
2. Plug the board into the SIM phone with the OTG cable (the phone powers it).
3. In Trrn on the SIM phone, choose **ESP mode**. The board setup screen shows Bluetooth/Wi-Fi state, firmware version, heap and reset reason, and can update the firmware or give the board Wi-Fi details (for OTA only).

> **Fallback Wi-Fi:** if the board has no working Wi-Fi settings it tries a network called `Trrn` with password `trrn12345` (compile-time defaults in `main/Kconfig.projbuild`). This password is public. Change it in `menuconfig` for your builds.

## What we learned (please read before changing the transport)

- **Wi-Fi during a call fails.** The ESP32 shares one antenna/radio between Bluetooth and Wi-Fi. During an HFP call, Wi-Fi loss reached ~90% even with Wi-Fi priority. Wi-Fi is therefore stopped during calls (with a 15 s grace period after the call) and used only for setup/OTA.
- **Bluetooth SPP beside the call fails.** Measured 4-19 kbit/s with multi-second stalls during a live call, against ~64 kbit/s needed even with G.722.
- **USB OTG works**: 0% downlink loss in tests since 1.8.0. Bluetooth modem sleep is disabled (`CONFIG_BTDM_CTRL_MODEM_SLEEP=n`) and the UART ISR is in IRAM so the link keeps receiving during flash writes.
- **Heap is tight.** Wi-Fi buffers eat RAM; in a 1.9.4 work-in-progress build the UART driver failed to allocate at boot until the serial link was started before Wi-Fi and Wi-Fi buffers were trimmed. Check `heap` in the app's log after any change.
- **Restarts.** The board reports `esp_reset_reason()`; brown-out on weak OTG power is the main suspect for mid-call restarts. The app keeps the call on the board for 20 s and resynchronises sequence numbers after a restart.

Ideas to remove the cable (not built): ESP32 for Bluetooth + an ESP32-C5 on 5 GHz Wi-Fi wired over UART; an OTG Y-cable/hub with a charging input; or a standalone LTE module host. See the main README's open problems.

## Protocols

### USB (current)

UART0 at **921600** baud, frames `A5 5A | len (2 B LE) | payload | CRC-8`. HFP audio is 8 kHz CVSD or 16 kHz mSBC (wideband speech), carried as PCM16 mono.

### UDP over Wi-Fi (legacy, used by `tools/bridge_test.py`)

| Port | Use |
| --- | --- |
| 47801 | audio and commands between app and board |
| 47802 | board broadcast every 2 s: `TRRN-BRIDGE v1 <name> port=47801` |
| 47803 | TCP, Wi-Fi OTA |

First byte of each UDP message:

| Byte | Direction | Content |
| --- | --- | --- |
| `H` | app → board | hello: board sends audio to the last sender of hello |
| `A` | both | PCM 16-bit mono little-endian audio (8 or 16 kHz) |
| `C` | app → board | text command: `ANSWER`, `HANGUP`, `DIAL:<number>`, `STATUS` |
| `E` | board → app | JSON event: `call`, `audio`, `phone`, `ring`, `status`, `signal`, `phone_battery` |

### Desktop test tool

`tools/bridge_test.py` talks to the board over Wi-Fi from a computer (plays the caller, sends your mic). Use headphones (no echo cancellation). Because Wi-Fi fails during calls on the original ESP32, expect heavy loss; it is kept for diagnostics.

```bash
pip install sounddevice numpy
python3 tools/bridge_test.py            # auto-discover
python3 tools/bridge_test.py <board-ip>
```

---

## بالعربي

البوردة دي **ESP32 أصلية** (WROOM-32 أو WROVER) بتتوصل بتليفون الخط كأنها سماعة عربية بلوتوث (HFP)، وبتنقل صوت المكالمة للتطبيق على تليفون الخط عن طريق **كابل OTG**. الإصدار الحالي **1.9.4**.

**التفليش أول مرة:** نزّل `trrn-bridge-merged-vX.Y.Z.bin` من [آخر Release](https://github.com/UserJoo9/Trrn/releases/latest)، ووصّل البوردة بالكمبيوتر وشغّل:

```bash
pip install esptool
esptool.py --chip esp32 --baud 460800 write_flash 0x0 trrn-bridge-merged-vX.Y.Z.bin
```

لو مابدأش، اضغط زرار **BOOT** وانت بتوصل. بعد كده التحديثات تقدر تعملها من التطبيق.

**مهم:** الواي فاي أثناء المكالمة فشل (نفس الأنتنا للبلوتوث والواي فاي، فقد لحد 90%)، والبلوتوث لوحده بطيء جدًا، فالكابل هو الطريقة الوحيدة اللي شغالة. الباسورد الاحتياطي للواي فاي `trrn12345` معروف للكل، غيّره لو بتبني بنفسك. التفاصيل الكاملة في [README بالعربي](../README.ar.md).
