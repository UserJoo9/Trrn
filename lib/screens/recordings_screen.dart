import 'package:material_ui/material_ui.dart';

import '../call_recorder.dart';
import '../client_service.dart';

/// Lists call recordings saved on this phone (Android & iOS), with playback,
/// sharing, deletion, and an auto-record toggle.
class RecordingsScreen extends StatefulWidget {
  const RecordingsScreen({super.key, required this.client});
  final ClientService client;

  @override
  State<RecordingsScreen> createState() => _RecordingsScreenState();
}

class _RecordingsScreenState extends State<RecordingsScreen> {
  CallRecorder get _recorder => widget.client.recorder;

  @override
  void dispose() {
    _recorder.stopPlayback();
    super.dispose();
  }

  static String _fmtDuration(int ms) {
    final totalSec = (ms / 1000).round();
    final m = totalSec ~/ 60;
    final s = totalSec % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  static String _fmtDate(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.day}/${t.month}/${t.year} · ${two(t.hour)}:${two(t.minute)}';
  }

  static String _fmtSize(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / 1024).ceil()} KB';
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _recorder,
      builder: (context, _) {
        final items = _recorder.items;
        return Directionality(
          textDirection: TextDirection.rtl,
          child: Scaffold(
            appBar: AppBar(title: const Text('تسجيلات المكالمات')),
            body: ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
              children: [
                Card.outlined(
                  child: SwitchListTile(
                    secondary: const Icon(Icons.fiber_manual_record_outlined),
                    title: const Text('تسجيل المكالمات تلقائياً'),
                    subtitle: const Text(
                      'يسجل صوت المكالمة في الاتجاهين على التليفون ده أول ما المكالمة تفتح',
                    ),
                    value: _recorder.autoRecord,
                    onChanged: _recorder.setAutoRecord,
                  ),
                ),
                const SizedBox(height: 16),
                if (items.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 48),
                    child: Center(
                      child: Text('مفيش مكالمات متسجلة لسه'),
                    ),
                  ),
                for (final rec in items) ...[
                  _RecordingCard(
                    rec: rec,
                    recorder: _recorder,
                    fmtDuration: _fmtDuration,
                    fmtDate: _fmtDate,
                    fmtSize: _fmtSize,
                  ),
                  const SizedBox(height: 10),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

class _RecordingCard extends StatelessWidget {
  const _RecordingCard({
    required this.rec,
    required this.recorder,
    required this.fmtDuration,
    required this.fmtDate,
    required this.fmtSize,
  });

  final CallRecording rec;
  final CallRecorder recorder;
  final String Function(int ms) fmtDuration;
  final String Function(DateTime t) fmtDate;
  final String Function(int bytes) fmtSize;

  @override
  Widget build(BuildContext context) {
    final active = recorder.playingId == rec.id;
    final playing = active && recorder.playing;
    final dur = active && recorder.durationMs > 0
        ? recorder.durationMs
        : rec.durationMs;
    final pos = active ? recorder.positionMs.clamp(0, dur) : 0;
    final title = rec.name.isNotEmpty
        ? rec.name
        : (rec.number.isNotEmpty ? rec.number : 'رقم مجهول');
    final meta = [
      fmtDate(rec.started),
      fmtDuration(dur),
      _fmtSim(rec.sim),
      fmtSize(rec.sizeBytes),
    ].where((s) => s.isNotEmpty).join(' · ');

    return Card.outlined(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
        child: Column(
          children: [
            Row(
              children: [
                IconButton.filledTonal(
                  onPressed: () =>
                      playing ? recorder.pause() : recorder.play(rec),
                  icon: Icon(playing ? Icons.pause : Icons.play_arrow),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            rec.outgoing
                                ? Icons.call_made
                                : Icons.call_received,
                            size: 16,
                          ),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              title,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        meta,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'مشاركة',
                  icon: const Icon(Icons.share_outlined),
                  onPressed: () => recorder.share(rec),
                ),
                IconButton(
                  tooltip: 'حذف',
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () async {
                    final confirm = await showDialog<bool>(
                      context: context,
                      builder: (context) => Directionality(
                        textDirection: TextDirection.rtl,
                        child: AlertDialog(
                          title: const Text('حذف التسجيل؟'),
                          content: Text('هيمسح تسجيل "$title" نهائياً.'),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(context, false),
                              child: const Text('إلغاء'),
                            ),
                            FilledButton(
                              onPressed: () => Navigator.pop(context, true),
                              child: const Text('احذف'),
                            ),
                          ],
                        ),
                      ),
                    );
                    if (confirm == true) await recorder.deleteRecording(rec.id);
                  },
                ),
              ],
            ),
            if (active && dur > 0)
              Row(
                children: [
                  Text(fmtDuration(pos), style: Theme.of(context).textTheme.labelSmall),
                  Expanded(
                    child: Slider(
                      value: pos.toDouble(),
                      max: dur.toDouble(),
                      onChanged: (v) => recorder.seek(v.round()),
                    ),
                  ),
                  Text(fmtDuration(dur), style: Theme.of(context).textTheme.labelSmall),
                ],
              ),
          ],
        ),
      ),
    );
  }

  static String _fmtSim(String sim) => sim.isEmpty ? '' : 'الخط $sim';
}
