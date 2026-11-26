import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../audio_choice.dart';
import '../client_service.dart';
import 'glass.dart';

/// Asks how call audio should travel; the choice is saved on the SIM phone.
/// An iOS action sheet on the iPhone, a Material sheet on Android.
Future<String?> pickAudioMethod(BuildContext context, ClientService client) {
  String status(AudioChoice c) => AudioChoice.status(
    c.value,
    client.audioShizuku,
    client.audioRoot,
    client.board,
    client.audioRootGranted,
    client.audioRootTelephonyTx,
  );
  bool usable(AudioChoice c) => AudioChoice.usable(
    c.value,
    client.audioShizuku,
    client.audioRoot,
    client.board,
  );

  if (useNativeGlass) {
    return showCupertinoModalPopup<String>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: const Text('طريقة الصوت'),
        message: const Text('إزاي صوت المكالمة يوصل بين التليفونين'),
        actions: [
          for (final c in AudioChoice.all)
            CupertinoActionSheetAction(
              onPressed: usable(c)
                  ? () => Navigator.pop(context, c.value)
                  : () {},
              isDefaultAction: client.audioMethod == c.value,
              child: Column(
                children: [
                  Text(
                    client.audioMethod == c.value ? '✓ ${c.title}' : c.title,
                    style: TextStyle(
                      color: usable(c)
                          ? null
                          : CupertinoColors.inactiveGray.resolveFrom(context),
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    status(c),
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12,
                      color: CupertinoColors.secondaryLabel.resolveFrom(
                        context,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context),
          child: const Text('إلغاء'),
        ),
      ),
    );
  }
  return showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (context) => Directionality(
      textDirection: TextDirection.rtl,
      child: SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(
                'طريقة الصوت',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            for (final c in AudioChoice.all)
              ListTile(
                leading: Icon(
                  client.audioMethod == c.value
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                ),
                title: Text(c.title),
                subtitle: Text(status(c)),
                enabled: usable(c),
                onTap: () => Navigator.pop(context, c.value),
              ),
          ],
        ),
      ),
    ),
  );
}
