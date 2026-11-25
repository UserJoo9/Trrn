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
      'shizuku',
      'الأساسي',
      Icons.graphic_eq,
      'صوت اللي بيكلمك بيوصل للتليفون التاني وتسمعه فيه، وتقدر من التليفون التاني '
          'تستخدم لوحة الأرقام في المكالمة وتعمل كتم.\n\n'
          'صوتك إنت لسه بيتسمع من مايك تليفون الخط، لأن أندرويد مش بيسمح لأي تطبيق '
          'يدخّل صوت جوه المكالمة. علشان الاتجاهين محتاج البوردة.\n\n'
          'مش محتاج روت، بس محتاج تشغيل خدمة الصوت مرة على تليفون الخط.',
    ),
    AudioChoice(
      'root',
      'روت',
      Icons.admin_panel_settings_outlined,
      'زي الأساسي بالظبط (صوت اللي بيكلمك ولوحة الأرقام والكتم)، بس شغال بصلاحية '
          'الروت فمش محتاج تشغيل خدمة الصوت بعد كل ريستارت.\n\n'
          'بيظهر بس على التليفونات اللي عليها روت.',
    ),
    AudioChoice(
      'board',
      'بوردة ESP32',
      Icons.memory_outlined,
      'قطعة صغيرة بتتوصل بتليفون الخط كأنها سماعة بلوتوث، فصوت المكالمة كله '
          'بيعدّي عليها في الاتجاهين: صوت اللي بيكلمك وصوتك إنت، بجودة المكالمة '
          'العادية، وتليفون الخط بيفضل ساكت خالص.\n\n'
          'الأحسن توصّلها بتليفون الخط بكابل (وصلة OTG): الصوت بيعدّي في الكابل '
          'والكابل بيشحنها. أو على واي فاي يوصلها بتليفون الخط. ولازم تكون مربوطة '
          'بيه بالبلوتوث. الإعداد من "إعداد البوردة".',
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
  ]) => switch (value) {
    'shizuku' => switch (service) {
      'ready' => 'جاهز',
      'no_permission' => 'محتاج تسمح لـ Trrn',
      'not_running' => 'خدمة الصوت مش شغالة على تليفون الخط',
      'too_old' => 'خدمة الصوت محتاجة تحديث',
      _ => 'خدمة الصوت مش متسطّبة على تليفون الخط',
    },
    'root' => root ? 'متاح' : 'مفيش روت على التليفون ده',
    'board' =>
      !board.found
          ? 'مش لاقي البوردة على الشبكة'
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
