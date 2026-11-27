<div align="center">

<img src="assets/icon/icon-1024.png" width="96" height="96" alt="Trrn Logo" />

# Trrn — تررن

**حوّل تليفونك الأندرويد اللي فيه الشريحة لـ "تليفون خط" ثابت في البيت، واستقبل مكالماتك ورسايلك واتصل بالصوت الكامل في الاتجاهين على الآيفون.**

[English](README.md) · **العربية**

[![Build & Release](https://github.com/UserJoo9/Trrn/actions/workflows/build.yml/badge.svg)](https://github.com/UserJoo9/Trrn/actions/workflows/build.yml)
![Flutter](https://img.shields.io/badge/Flutter-Dart%203.14+-02569B?logo=flutter&logoColor=white)
![Android](https://img.shields.io/badge/Android-API%2028%2B-3DDC84?logo=android&logoColor=white)
![iOS](https://img.shields.io/badge/iOS-15%2B%20%C2%B7%20CallKit%20%C2%B7%20Liquid%20Glass-000000?logo=apple&logoColor=white)
![ESP32](https://img.shields.io/badge/ESP32-Bridge%201.9.3%20(Optional)-E7352C?logo=espressif&logoColor=white)
![Visibility](https://img.shields.io/badge/Repo-Private%20Collaboration-555555)

</div>

---

## جدول المحتويات

- [المميزات الأساسية](#المميزات-الأساسية)
- [المعمارية العامة](#المعمارية-العامة)
- [هيكل المشروع](#هيكل-المشروع)
- [طرق نقل صوت المكالمة](#طرق-نقل-صوت-المكالمة)
- [الشبكة والبروتوكولات والتشفير](#الشبكة-والبروتوكولات-والتشفير)
- [تفاصيل تليفون الخط (Android Host)](#تفاصيل-تليفون-الخط-android-host)
- [تفاصيل الآيفون (iOS Client)](#تفاصيل-الآيفون-ios-client)
- [بوردة ESP32 الاختيارية](#بوردة-esp32-الاختيارية)
- [متطلبات التشغيل والبناء](#متطلبات-التشغيل-والبناء)
- [إرشادات المساهمة (Contributors)](#إرشادات-المساهمة-contributors)
- [الوضع الحالي والقيود المعروفة](#الوضع-الحالي-والقيود-المعروفة)

---

## المميزات الأساسية

- **تطبيق Flutter واحد بدورين (`RoleGate`):** دور **تليفون الخط** على أندرويد ودور **التليفون اللي معاك** على iOS أو أندرويد.
- **تكامل أصلي مع الآيفون:** شاشة رنين ومكالمات **CallKit** + إيقاظ في الخلفية عبر **Bluetooth LE** (`CoreBluetooth` state restoration) + واجهة **SwiftUI Liquid Glass** (`InCallView`, `KeypadView`, `ChatView`).
- **دعم شريحتين (Dual-SIM):** تحكم منفصل في تحويل المكالمات والرسائل لكل شريحة واختيار الشريحة الافتراضية أو السؤال قبل الاتصال/الإرسال.
- **صوت مشفّر بزمن تأخير منخفض:** نقل الصوت على UDP منفذ `47804` بتشفير وتوقيع `HMAC-SHA256` مشتق من كود الربط + `JitterBuffer` متكيّف في الاتجاهين.
- **تحكم كامل في المكالمة:** رد، رفض/إنهاء، كتم (`Mute`)، انتظار (`Hold`)، نغمات لوحة الأرقام (`DTMF`)، ومزامنة التايمر مع حالة المكالمة الحقيقية (`Telecom phase`).
- **وضع الروت كأساس (Root Primary):** صوت في الاتجاهين عبر `su` (`VOICE_DOWNLINK` + `AudioDeviceInfo.TYPE_TELEPHONY`) بدون الحاجة لأي هاردوير خارجي، مع بقاء بوردة ESP32 كخيار جانبي اختياري.

---

## المعمارية العامة

```mermaid
flowchart LR
    subgraph SIM["تليفون الخط (Android Host)"]
        Telecom["Android Telecom & SMS\n(TrrnApplication / TrrnInCallService)"]
        AudioHelper["مساعد الصوت\n(Root su / Shizuku)"]
        Host["HostService\n(WS :47800 · UDP :47804)"]
        BleServer["BleBeacon\n(خادم GATT للإيقاظ)"]
        Telecom <--> Host
        AudioHelper <-->|"127.0.0.1 Socket\n16 kHz PCM16"| Host
        Host --> BleServer
    end

    subgraph Client["التليفون اللي معاك (iPhone / Android)"]
        ClientSvc["ClientService"]
        Voice["VoiceEngine\n(AVAudioEngine + JitterBuffer)"]
        CallKit["CallKit + SwiftUI InCallView\n(واجهة iOS الأصلية)"]
        BleClient["BleLink\n(CoreBluetooth Wake)"]
        ClientSvc <--> Voice
        ClientSvc <--> CallKit
        BleClient --> ClientSvc
    end

    Host <-->|"WebSocket :47800\nإشارات · أسماء · سجل · رسايل"| ClientSvc
    Host <-->|"UDP مشفّر :47804\nصوت 16 kHz في الاتجاهين"| Voice
    BleServer -.->|"إيقاظ BLE (رنين / SMS / رد / إنهاء)"| BleClient
```

1. **تليفون الخط (`HostService` في `lib/host_service.dart` — أندرويد فقط):**
   - محرك Flutter يعيش داخل `TrrnApplication` (`TrrnApplication.kt`) وليس داخل Activity، فتظل الخدمة شغالة حتى بعد إغلاق الواجهة، ومحمي بـ `TrrnHostService` (`START_STICKY`) و`BootReceiver`.
   - يعلن عن نفسه عبر mDNS/Bonsoir باسم `_trrn._tcp` على المنفذ `47800`، ويربط الأجهزة بكود من 6 أرقام.
2. **التليفون اللي معاك (`ClientService` في `lib/client_service.dart` — iOS أو أندرويد):**
   - يكتشف تليفون الخط تلقائياً على نفس الواي فاي أو الهوتسبوت (أو عبر كتابة `IP:port` يدوياً).
   - على الآيفون يشتغل `BleLink` (`AppDelegate.swift`) في الخلفية دائماً لإيقاظ التطبيق فور وصول مكالمة أو رسالة.

---

## هيكل المشروع

`main` هو الفرع الرئيسي الوحيد النشط ويضم تطبيق الأندرويد (Host)، وتطبيق الآيفون (Client)، وفيرموير البوردة المدمج (`assets/firmware/`)، وكود فيرموير ESP32 بلغة C (`firmware/trrn-bridge/`)، وملفات GitHub Actions (`.github/workflows/`).

### خريطة الملفات

```text
lib/
├── main.dart                     # RoleGate وتشغيل Host/Client في الخلفية
├── protocol.dart                 # بروتوكول WebSocket (JSON + binary fallback) وموديلات البيانات
├── host_service.dart             # سيرفر تليفون الخط: مكالمات، SMS، خطوط، صوت UDP، بوردة
├── client_service.dart           # عميل التليفون التاني: اكتشاف، ربط، CallKit، مزامنة الصوت
├── voice.dart                    # قناة trrn/voice لالتقاط المايك وتشغيل الصوت
├── voice_udp.dart                # تشفير VoiceCipher (HMAC-SHA256) وعلامات QoS (DSCP/VO)
├── callkit.dart                  # قناة trrn/callkit للآيفون
├── audio_choice.dart             # تعريفات طرق الصوت (root, shizuku, board, none)
├── board_link.dart               # رابط بوردة ESP32 الاختياري (USB OTG / UDP / BT SPP) والإحصائيات
├── board_updater.dart            # تحديث فيرموير البوردة بالكابل أو الواي فاي (TCP :47803)
├── contact_book.dart / recents.dart / messages.dart / sims.dart
├── screens/
│   ├── host_screen.dart          # لوحة تليفون الخط، إعداد الشرائح، اختيار الصوت، اختبار الروت، السجل
│   ├── client_screen.dart        # تبويبات الآيفون (الأخيرة، الأسماء، لوحة الأرقام، الرسايل) والربط
│   └── board_setup_screen.dart   # إعداد بوردة ESP32 (اختياري)
└── ui/
    ├── glass.dart                # تضمين واجهات SwiftUI Liquid Glass على iOS وMaterial 3 على أندرويد
    ├── incall_ui.dart            # مزامنة ClientService مع شاشة المكالمة الأصلية InCallView
    ├── audio_ui.dart             # قائمة اختيار طريقة الصوت من الآيفون
    └── phone_views.dart / messages_ui.dart / sim_ui.dart

android/app/src/main/
├── AndroidManifest.xml
├── aidl/app/trrn/trrn/ICallAudioHelper.aidl
└── kotlin/app/trrn/trrn/
    ├── TrrnApplication.kt        # محرك Host، قنوات Telephony/SMS/Contacts، واجهات Telecom
    ├── TrrnHostService.kt        # Foreground Service لإبقاء السيرفر حياً
    ├── TrrnInCallService.kt      # Companion InCallService (phase, DTMF, mute, hold, BT route)
    ├── CallAudioBridge.kt        # إدارة عمليات الصوت (Root su / Shizuku / probeRoot / uplink)
    ├── CallAudioHelper.kt        # العملية المميزة: VOICE_DOWNLINK + TYPE_TELEPHONY uplink + تكتيم الهاتف
    ├── CallOverlayActivity.kt    # شاشة سوداء خافتة فوق القفل أثناء المكالمة المحوّلة
    ├── BleBeacon.kt              # خادم BLE GATT لإيقاظ الآيفون
    ├── VoiceEngine.kt            # محرك الصوت لو العميل أندرويد
    ├── BoardUsb.kt               # اتصال USB OTG بالسيريال (CP2102 @ 921600)
    ├── BoardSerial.kt            # قناة أوامر إعداد عبر Bluetooth SPP
    └── BootReceiver.kt / MainActivity.kt

ios/Runner/
├── AppDelegate.swift             # BleLink، CallKitController، VoiceEngine + JitterBuffer،
│                                 # InCallView، KeypadView، Contacts/Recents/Chat SwiftUI
├── SceneDelegate.swift
└── Info.plist                    # background modes: audio, voip, bluetooth-central

assets/firmware/
├── trrn-bridge.bin               # فيرموير ESP32 المدمج (نسخة 1.9.3)
└── version.txt

firmware/
├── README.md                     # ملاحظات الهاردوير وبناء Phase 0
├── tools/bridge_test.py          # أداة اختبار وفحص البوردة من الكمبيوتر
└── trrn-bridge/                  # مشروع ESP-IDF v5.4.2 بلغة C (HFP / USB / UDP / OTA)

.github/workflows/
└── build.yml                     # بناء تلقائي مع كل تحديث: ESP32 وAndroid APK وiOS IPA
```

---

## طرق نقل صوت المكالمة

| الطريقة | الدور | صوت المتصل (Downlink) | صوتك للمكالمة (Uplink) | التحكم في المكالمة | المتطلبات |
| --- | --- | --- | --- | --- | --- |
| **`root`** | **الأساسي** (افتراضي مع وجود `su`) | `AudioRecord` (`VOICE_DOWNLINK` مع بديل `VOICE_CALL`) | `AudioTrack` (`USAGE_VOICE_COMMUNICATION`) موجّه إلى `AudioDeviceInfo.TYPE_TELEPHONY` | DTMF، كتم، انتظار عبر `TrrnInCallService` | أندرويد عليه روت (`Magisk` / `KernelSU`) وHAL بيدعم `TYPE_TELEPHONY` |
| **`shizuku`** | بدون روت (استماع فقط) | `VOICE_DOWNLINK` عبر Shizuku (`com.android.shell`) | يظل على مايك تليفون الخط | DTMF، كتم، انتظار عبر `TrrnInCallService` | تشغيل خدمة Shizuku على تليفون الخط |
| **`board`** | **اختياري** (هاردوير خارجي) | ESP32 Bluetooth HFP (`SCO` ← USB OTG أو UDP) | ESP32 Bluetooth HFP (`USB OTG` أو `UDP` ← `SCO`) | عبر `TrrnInCallService` مع Shizuku/Root | بوردة ESP32 أصلية مربوطة بالبلوتوث + OTG أو واي فاي |
| **`none`** | إشارات وتحكم فقط | يظل على تليفون الخط | يظل على تليفون الخط | رد وإنهاء فقط | لا يوجد |

### كيف يعمل صوت الروت في الاتجاهين (`CallAudioHelper.kt` و`CallAudioBridge.kt`)

1. **التجهيز المسبق (`probeRoot` / زر "تجهيز واختبار الروت"):**
   ينفّذ `su -c "CLASSPATH=$apk app_process /system/bin app.trrn.trrn.CallAudioProbe <pkg>"` من شاشة تليفون الخط:
   - يطلب إذن الـ Superuser مرة واحدة قبل المكالمات.
   - يمنح صلاحيات `MANAGE_ONGOING_CALLS` و`SYSTEM_ALERT_WINDOW` ويسجّل `TrrnInCallService` كـ companion app في Telecom.
   - يفحص مخارج الصوت المتاحة (`AudioDeviceInfo.TYPE_TELEPHONY`) ويطبع مخارج `/proc/asound/pcm` في **"السجل"**.
2. **أثناء المكالمة النشطة:**
   - يفتح `CallAudioMain` بصلاحية `uid=0` على loopback socket مع `CallAudioBridge`.
   - يلتقط `VOICE_DOWNLINK` (أو `VOICE_CALL`) بمعدل `16 kHz mono PCM16` (إطارات `640` بايت / `20 ms`).
   - عند وجود `TYPE_TELEPHONY` يرسل الهيلبر `<token>|uplink=1`، فيبدأ الآيفون بإرسال المايك (`'U' + uint16_le(len) + pcm`) عبر `ArrayBlockingQueue` إلى `AudioTrack` الموجّه للـ Telephony TX.
   - الأمر `'M'` يثبّت صوت مكالمة تليفون الخط على أقل درجة (`cmd media_session volume --stream 0`) ويعرض `CallOverlayActivity`، و`'m'` / `'Q'` يعيدان كل شيء لطبيعته عند انتهاء المكالمة.

---

## الشبكة والبروتوكولات والتشفير

### المنافذ (Ports)

| المنفذ | البروتوكول | الاستخدام |
| --- | --- | --- |
| `47800` | TCP (WebSocket) | الإشارات، الأسماء، السجل، الرسايل، حالة الشرائح والصوت (`_trrn._tcp` mDNS) |
| `47804` | UDP | صوت المكالمة المشفّر في الاتجاهين (`VoiceCipher`) |
| `47801` | UDP | صوت وأوامر بوردة ESP32 الاختيارية على الواي فاي |
| `47802` | UDP Broadcast | إعلان البوردة عن نفسها (`TRRN-BRIDGE v1 <name> port=47801`) |
| `47803` | TCP | تحديث فيرموير البوردة عبر الواي فاي (OTA) |

### تشفير الصوت على UDP (`lib/voice_udp.dart`)

```text
[ 0x56 ('V') | direction (1B) | seq (4B LE) | encrypted payload | HMAC-SHA256 tag (8B) ]
```

- **المفتاح:** `sha256("trrn-voice|<6-digit PIN>")`.
- **التشفير والتحقق:** HMAC-SHA256 counter-mode keystream مع tag بطول 8 بايت على كامل الحزمة.
- **الاتجاهات:** `1` من تليفون الخط للآيفون، `2` مايك الآيفون لتليفون الخط، `3` hello دوري من العميل، `4` رد الخادم.
- **أولوية الشبكة (QoS):** `IP_TOS = 0xB8` (`DSCP EF`) على أندرويد، و`NET_SERVICE_TYPE_VO` (`4`) على iOS.

### قناة إيقاظ BLE (`BleBeacon.kt` ↔ `AppDelegate.swift`)

- **Service UUID:** `6F1D0001-6A4E-4C5A-9B1E-7472726E0001` (`Event`: `...0002`، `Command`: `...0003`).
- **التمييز:** أول 4 بايت من `SHA-256(PIN)` في `Service Data` لضمان اتصال الآيفون المربوط فقط.
- **الأحداث:** `1|<number>` (رنين)، `2|<from>|<body>` (رسالة)، `3|` (انتهاء المكالمة).
- **الأوامر:** `A` (رد)، `E` (إنهاء/رفض).

---

## تفاصيل تليفون الخط (Android Host)

- **`minSdk = 28` (Android 9+)**، **`compileSdk = 36`**، Java 17، و`NewApi` مضبوط كـ error في Lint.
- **`TrrnInCallService`:** يوفر حالة المكالمة الفعلية (`dialing` قبل رد الطرف التاني، ثم `active` لبدء التايمر على الآيفون) مع `dtmf`، `mute`، `hold`، وتحويل مسار الصوت (`ROUTE_BLUETOOTH` / `ROUTE_EARPIECE`).
- **`CallOverlayActivity`:** شاشة سوداء بسطوع `1%` تظهر اسم المتصل والعداد أثناء المكالمة المحوّلة.

---

## تفاصيل الآيفون (iOS Client)

مبني في `ios/Runner/AppDelegate.swift`:

- **`CallKitController`:** شاشة المكالمات الواردة، الرد من شاشة القفل، الـ Dynamic Island، و`CXSetMutedCallAction` / `CXSetHeldCallAction` / `CXPlayDTMFCallAction`.
  - *قيد من نظام iOS:* أبل تتحكم بالكامل في أزرار الـ Dynamic Island لتطبيقات CallKit ولا تتيح API لإضافة أزرار إضافية هناك؛ الضغط على الـ Dynamic Island يفتح شاشة المكالمة الكاملة داخل Trrn.
- **`InCallView` (`NativeInCall`):** شاشة مكالمة SwiftUI كاملة داخل التطبيق (كتم، لوحة أرقام، سبيكر، قائمة مسار الصوت الحقيقية عبر `AVAudioSession` ومتزامنة مع `routeChangeNotification`، انتظار، وإنهاء).
- **`VoiceEngine` + `JitterBuffer`:** تشغيل والتقاط 16 kHz عبر `AVAudioEngine` داخل جلسة CallKit (`.playAndRecord`, `.voiceChat`) مع إلغاء الصدى، و`JitterBuffer` متكيّف (60–280 ms)، وإعادة بناء المحرك تلقائياً عند تبديل مسار الصوت (سماعة/سبيكر/بلوتوث).
- **`TrrnGlass`:** واجهات SwiftUI أصلية بتأثير Liquid Glass على iOS 26+ (و`.ultraThinMaterial` قبل ذلك) للشريط السفلي، الأزرار، لوحة الأرقام، الأسماء، المكالمات، والرسايل (مع دعم نسخ كود OTP بضغطة).

---

## بوردة ESP32 الاختيارية

الكود موجود الآن في `firmware/trrn-bridge/` على `main` (النسخة الحالية `1.9.3`) لبوردة **ESP32 الأصلية** فقط (WROOM-32/WROVER لاحتياجها إلى Classic Bluetooth HFP):

- **كابل USB OTG (`bridge_usb.c` ↔ `BoardUsb.kt`):** UART0 بسرعة `921600` بإطارات `A5 5A | len (2B LE) | payload | CRC-8`. يوقف الواي فاي أثناء المكالمة (من `usb_task` على Core 1 مع مهلة 15 ثانية قبل التشغيل بعد الإغلاق) لتفريغ الهوائي لـ Bluetooth HFP.
- **Bluetooth HFP (`bridge_hfp.c`):** يتعرف كجهاز `"Trrn Bridge"` (8 kHz CVSD أو 16 kHz mSBC عبر HCI)، مع تعطيل `CONFIG_BTDM_CTRL_MODEM_SLEEP` وإعادة اتصال سريعة (2–5 ثوانٍ).
- **تشخيص الأعطال:** يرسل `up`، `reset` (`esp_reset_reason()`)، و`hfp_state` ليظهر سبب أي ريستارت أو فصلة مباشرة في **"السجل"** بتطبيق الأندرويد.
- **تحديث OTA (`bridge_ota.c` ↔ `BoardUpdater`):** عبر كابل الـ OTG أو الواي فاي (`TCP :47803`) بتحقق `SHA-256` وrollback تلقائي.

---

## متطلبات التشغيل والبناء

### المتطلبات على الماك

- **Flutter** (Dart SDK `^3.14.0`)
- **Xcode** (لبناء iOS والتثبيت اللاسلكي عبر `devicectl`)
- **Android Studio / Android SDK** (`minSdk 28`, `compileSdk 36`, Java 17)
- *(اختياري)* **ESP-IDF v5.4.2** لتعديل أو تفليش فيرموير الـ ESP32

### 1. تجهيز التبعيات والفحص

```bash
flutter pub get
flutter analyze
flutter test
```

### 2. بناء وتثبيت نسخة الأندرويد (تليفون الخط)

```bash
flutter build apk --release
adb install -r build/app/outputs/flutter-apk/app-release.apk
```

> افتح Trrn ← اختار **"تليفون الخط"** ← اسمح بكل الصلاحيات واستثناء البطارية ← لو معاك روت اضغط **"تجهيز واختبار الروت"**.

### 3. بناء وتثبيت نسخة الآيفون (سلكياً أو لاسلكياً)

1. افتح `ios/Runner.xcworkspace` في Xcode ← **Runner** ← **Signing & Capabilities** ← اختار حساب الـ Team الخاص بيك.
2. ابني وثبّت:

```bash
flutter build ios --release
xcrun devicectl list devices
xcrun devicectl device install app --device <UDID> build/ios/iphoneos/Runner.app
```

> افتح Trrn ← اختار **"تليفوني اللي معايا"** ← وافق على الشبكة المحلية، البلوتوث، المايكروفون، الأسماء، والإشعارات ← أدخل كود الربط المكون من 6 أرقام.

### 4. بناء وتفليش فيرموير الـ ESP32 (اختياري)

```bash
source ~/esp/esp-idf-v5.4.2/export.sh
cd firmware/trrn-bridge
idf.py reconfigure build
idf.py -p /dev/cu.usbserial-0001 flash
```

### 5. البناء التلقائي على GitHub Actions (`main`)

مع كل تحديث يُرفع على `main`، يقوم [`.github/workflows/build.yml`](.github/workflows/build.yml) ببناء الثلاث نسخ أوتوماتيك وتحديث صفحة **`latest`** في GitHub Releases (بجانب الـ Artifacts):

- `trrn-android.apk` — نسخة تطبيق الأندرويد
- `trrn-ios-unsigned.ipa` (أو `trrn-ios.ipa` موقّعة تلقائياً إذا أُضيفت أسرار التوقيع `IOS_P12_BASE64` و`IOS_P12_PASSWORD` و`IOS_PROVISION_BASE64` و`IOS_TEAM_ID` في إعدادات الريبو) — تُثبّت النسخة غير الموقّعة عبر AltStore أو SideStore أو Sideloadly
- `trrn-bridge.bin` و`trrn-bridge-merged.bin` — فيرموير ESP32 للـ OTA والتفليش الكامل 4MB

---

## إرشادات المساهمة (Contributors)

- اشتغل دايماً على فرع من `main` سواء لتعديلات التطبيق أو فيرموير الـ ESP32 (`firmware/trrn-bridge/`).
- لا تعمل commit لتعديل `DEVELOPMENT_TEAM` في `ios/Runner.xcodeproj/project.pbxproj` عشان كل مطوّر يستخدم حسابه في Xcode بدون تعارض.
- قبل أي PR أو push شغّل:
  ```bash
  flutter analyze && flutter test
  ```
- لو عدّلت فيرموير الـ ESP32، انسخ `build/trrn-bridge.bin` إلى `assets/firmware/trrn-bridge.bin` وحدّث `assets/firmware/version.txt`.

---

## الوضع الحالي والقيود المعروفة

- **الصوت بالروت (`root` الأساسي):** التنفيذ مكتمل وجاهز للتجربة الفعلية على موبايل أندرويد عليه Root. الصوت الوارد (`VOICE_DOWNLINK` / `VOICE_CALL`) والتحكم والـ Overlay قياسيون على معظم الأجهزة، بينما إرسال صوتك (`AudioDeviceInfo.TYPE_TELEPHONY`) يعتمد على دعم الـ Audio HAL للجهاز. لو جهاز معيّن لم يُظهر `TYPE_TELEPHONY`، مخرجات **"تجهيز واختبار الروت"** و`/proc/asound/pcm` في السجل تحدد مسار الـ ALSA/`tinymix` المطلوب له.
- **الأجهزة الأمريكية المقفولة على شركات الاتصالات (مثل US T-Mobile `SM-G998U`):** قد تعاني من حجب رسائل الشورت كود المحلية (مثل WE) وقفل الـ Bootloader؛ يُنصح بجهاز أندرويد غير أمريكي قابل للروت.
- **إيقاظ الخلفية على الآيفون:** يتطلب عدم قفل التطبيق بـ force-quit من مبدّل التطبيقات.
- **استقرار ESP32 على الـ OTG:** نسخة `1.9.3` تعالج تعارض الواي فاي والـ Modem Sleep، لكن ضعف تيار الـ OTG في بعض الهواتف أو الكابلات قد يسبب brownout reset (يظهر بوضوح في **"السجل"**).
