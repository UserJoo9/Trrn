import 'package:material_ui/material_ui.dart';

/// One choice of how call audio reaches the other phone.
class AudioChoice {
  const AudioChoice(this.value, this.title, this.icon);
  final String value;
  final String title;
  final IconData icon;

  static const all = [
    AudioChoice('none', 'بدون صوت', Icons.volume_off_outlined),
    AudioChoice('shizuku', 'Shizuku: صوت اللي بيكلمك بس', Icons.bolt_outlined),
    AudioChoice(
      'root',
      'روت: صوت اللي بيكلمك بس',
      Icons.admin_panel_settings_outlined,
    ),
    AudioChoice('board', 'بوردة ESP32: الاتجاهين', Icons.memory_outlined),
  ];

  /// What the choice needs or does, given the SIM phone's state.
  static String status(String value, String shizuku, bool root) =>
      switch (value) {
        'none' => 'صوت المكالمة كله يفضل على تليفون الخط',
        'shizuku' => switch (shizuku) {
          'ready' => 'جاهز. صوت اللي بيكلمك بس بيوصل للتليفون التاني. صوتك إنت بيفضل على مايك تليفون الخط',
          'no_permission' => 'Shizuku شغال بس محتاج تسمح لـ Trrn',
          'not_running' => 'افتح تطبيق Shizuku وشغّله (Wireless debugging)',
          'too_old' => 'حدّث تطبيق Shizuku',
          _ => 'نزّل Shizuku من Play Store',
        },
        'root' =>
          root
              ? 'صوت اللي بيكلمك بس بيوصل للتليفون التاني (زي Shizuku)'
              : 'مفيش روت على التليفون ده',
        _ => 'قريبًا: الصوت في الاتجاهين بجودة كاملة',
      };

  static bool usable(String value, String shizuku, bool root) =>
      switch (value) {
        'none' => true,
        'shizuku' => shizuku == 'ready' || shizuku == 'no_permission',
        'root' => root,
        _ => false,
      };
}
