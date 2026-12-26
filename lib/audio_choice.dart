import 'package:material_ui/material_ui.dart';

/// What the SIM phone knows about the ESP32 board.
class BoardState {
  const BoardState({
    this.found = false,
    this.bluetooth = '',
    this.wifi = '',
    this.firmware = '',
  });

  factory BoardState.fromJson(Object? json) {
    final m = json is Map ? json : const {};
    return BoardState(
      found: m['found'] == true,
      bluetooth: '${m['bluetooth'] ?? ''}',
      wifi: '${m['wifi'] ?? ''}',
      firmware: '${m['firmware'] ?? ''}',
    );
  }

  final bool found;

  /// connected, known or unpaired.
  final String bluetooth;
  final String wifi;
  final String firmware;
}

/// One of the supported call-audio modes on the SIM phone:
///  - `root`: direct two-way audio using root privileges on the SIM phone.
///  - `shizuku`: the same audio helper, run as the shell user through
///    Shizuku (no root).
///  - `board`: ESP32 Classic Bluetooth HFP bridge (USB OTG or Wi-Fi).
class AudioChoice {
  const AudioChoice(this.value, this.title, this.icon, this.info);
  final String value;
  final String title;
  final IconData icon;

  /// What the choice does and its limits, shown from the (i) button.
  final String info;

  static const all = [
    AudioChoice(
      'root',
      'وضع Root',
      Icons.admin_panel_settings_outlined,
      'صوت المكالمة في الاتجاهين من تليفون الخط مباشرة بصلاحية الروت '
          '(تسمع المتصل على تليفونك التاني، ولو الجهاز بيدعم Telephony TX صوتك يوصل للمكالمة كمان)، '
          'مع لوحة الأرقام والكتم والانتظار بدون هاردوير إضافي.\n\n'
          'محتاج تليفون عليه روت (Magisk أو KernelSU).',
    ),
    AudioChoice(
      'shizuku',
      'وضع Shizuku',
      Icons.shield_outlined,
      'صوت المكالمة من تليفون الخط من غير روت ومن غير هاردوير، '
          'عن طريق تطبيق Shizuku (أو Shizuku Next) اللي بيدّي Trrn صلاحية adb.\n\n'
          'نزّل Shizuku وشغّله (Wireless debugging أو كابل)، وبعدين اسمح لـ Trrn فيه. '
          'على سامسونج اقفل "حظر USB وهو مقفول" عشان Shizuku ما يقفش لما الشاشة تتقفل.\n\n'
          'إن صوتك يدخل المكالمة بيعتمد على التليفون نفسه، ولسه بنجربه.',
    ),
    AudioChoice(
      'board',
      'وضع ESP',
      Icons.memory_outlined,
      'بوردة ESP32 بتتوصل بتليفون الخط كأنها سماعة بلوتوث (HFP)، '
          'فصوت المكالمة بيعدّي عليها في الاتجاهين وتليفون الخط بيفضل ساكت.\n\n'
          'تقدر توصّلها بكابل OTG أو واي فاي، وتقدر تظبطها وتحدّثها من "إعداد بوردة ESP".',
    ),
  ];

  /// A one-line state under the choice, given the SIM phone's state.
  static String status(
    String value,
    bool root, [
    BoardState board = const BoardState(),
    bool rootGranted = false,
    bool rootTelephonyTx = false,
    String shizuku = 'not_installed',
  ]) => switch (value) {
    'root' =>
      !root
          ? 'مفيش روت، أو Trrn مش واخد صلاحية روت (Magisk / KernelSU)'
          : rootGranted && rootTelephonyTx
          ? 'جاهز · الصوت في الاتجاهين'
          : rootGranted
          ? 'الروت شغال · استماع فقط (جرب أثناء مكالمة لفحص Telephony TX)'
          : 'متاح · اضغط تجهيز واختبار الروت',
    'shizuku' => switch (shizuku) {
      'ready' => 'جاهز · Shizuku شغال وTrrn مسموحله',
      'no_permission' => 'Shizuku شغال · اسمح لـ Trrn فيه',
      'not_running' => 'Shizuku متسطّب بس مش شغال · شغّله من التطبيق بتاعه',
      'too_old' => 'نسخة Shizuku قديمة · حدّثها',
      _ => 'Shizuku مش متسطّب',
    },
    'board' =>
      !board.found
          ? 'بانتظار توصيل البوردة (افتح إعداد بوردة ESP)'
          : board.bluetooth == 'connected'
          ? 'جاهزة · الصوت في الاتجاهين'
          : 'البوردة متوصلة · اربطها بالبلوتوث من إعداد ESP',
    _ => '',
  };

  static bool usable(
    String value,
    bool root, [
    BoardState board = const BoardState(),
    String shizuku = 'not_installed',
  ]) => switch (value) {
    'root' => root,
    'shizuku' => shizuku == 'ready' || shizuku == 'no_permission',
    'board' => true,
    _ => false,
  };
}
