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

/// One choice of how call audio reaches the other phone.
///
/// The value 'shizuku' is shown as the basic option without naming the
/// tool that powers it.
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
      'روت (الأساسي)',
      Icons.admin_panel_settings_outlined,
      'الوضع الأساسي: صوت المكالمة في الاتجاهين من تليفون الخط مباشرة بصلاحية الروت '
          '(تسمع المتصل على الآيفون، ولو الجهاز بيدعم Telephony TX صوتك يوصل للمكالمة كمان)، '
          'مع لوحة الأرقام والكتم والانتظار من غير ما تحتاج بوردة ESP32.\n\n'
          'محتاج تليفون عليه روت (Magisk أو KernelSU).',
    ),
    AudioChoice(
      'shizuku',
      'بدون روت (استماع فقط)',
      Icons.graphic_eq,
      'صوت اللي بيكلمك بيوصل للتليفون التاني وتسمعه فيه، وتقدر من التليفون التاني '
          'تستخدم لوحة الأرقام في المكالمة وتعمل كتم.\n\n'
          'صوتك إنت لسه بيتسمع من مايك تليفون الخط، لأن أندرويد من غير روت مش بيسمح لأي تطبيق '
          'يدخّل صوت جوه المكالمة.\n\n'
          'مش محتاج روت، بس محتاج تشغيل خدمة الصوت مرة على تليفون الخط.',
    ),
    AudioChoice(
      'board',
      'بوردة ESP32 (اختياري)',
      Icons.memory_outlined,
      'خيار جانبي للتليفونات اللي من غير روت: قطعة بتتوصل بتليفون الخط كأنها سماعة بلوتوث، '
          'فصوت المكالمة بيعدّي عليها في الاتجاهين وتليفون الخط بيفضل ساكت.\n\n'
          'تقدر توصّلها بكابل OTG أو واي فاي، ولازم تكون مربوطة بالبلوتوث. الإعداد من '
          '"إعداد بوردة ESP32 (اختياري)".',
    ),
    AudioChoice(
      'none',
      'بدون صوت',
      Icons.volume_off_outlined,
      'صوت المكالمة كله يفضل على تليفون الخط. التليفون التاني بيعرض المكالمة '
          'ويرد ويقفل بس، ومن غير لوحة أرقام ولا كتم.',
    ),
  ];

  /// A one-line state under the choice, given the SIM phone's state.
  static String status(
    String value,
    String service,
    bool root, [
    BoardState board = const BoardState(),
    bool rootGranted = false,
    bool rootTelephonyTx = false,
  ]) => switch (value) {
    'root' =>
      !root
          ? 'مفيش روت على التليفون ده'
          : rootGranted && rootTelephonyTx
          ? 'جاهز · الصوت في الاتجاهين'
          : rootGranted
          ? 'الروت شغال · استماع فقط (جرب أثناء مكالمة لفحص Telephony TX)'
          : 'متاح · اضغط تجهيز الروت',
    'shizuku' => switch (service) {
      'ready' => 'جاهز',
      'no_permission' => 'محتاج تسمح لـ Trrn',
      'not_running' => 'خدمة الصوت مش شغالة على تليفون الخط',
      'too_old' => 'خدمة الصوت محتاجة تحديث',
      _ => 'خدمة الصوت مش متسطّبة على تليفون الخط',
    },
    'board' =>
      !board.found
          ? 'مش لاقي البوردة (اختياري)'
          : board.bluetooth == 'connected'
          ? 'جاهزة · الصوت في الاتجاهين'
          : 'لقيتها على الواي فاي، بس مش مربوطة بالبلوتوث',
    _ => 'الصوت على تليفون الخط',
  };

  static bool usable(
    String value,
    String service,
    bool root, [
    BoardState board = const BoardState(),
  ]) => switch (value) {
    'none' => true,
    'shizuku' => service == 'ready' || service == 'no_permission',
    'root' => root,
    'board' => board.found,
    _ => false,
  };
}
