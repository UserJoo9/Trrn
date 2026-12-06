import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:trrn/recents.dart';

Map<String, Object?> call(int id, String number, String type, int ts) => {
  'id': id,
  'number': number,
  'name': '',
  'type': type,
  'ts': ts,
  'duration': 0,
};

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('lastDialed is the newest shown outgoing call', () async {
    final book = RecentsBook();
    await book.set([
      call(3, '0100', 'incoming', 300),
      call(2, '0111', 'outgoing', 200),
      call(1, '0122', 'outgoing', 100),
    ]);
    expect(book.lastDialed, '0111');
    await book.hide([2]);
    expect(book.lastDialed, '0122');
    await book.hide([1]);
    expect(book.lastDialed, '');
  });

  test('hide, undo, and forget calls the SIM phone deleted', () async {
    final book = RecentsBook();
    await book.set([
      call(2, '0111', 'missed', 200),
      call(1, '0122', 'outgoing', 100),
    ]);
    await book.hide([2]);
    expect(book.groups.map((g) => g.number), ['0122']);
    expect(book.deleted, {2});

    await book.unhide([2]);
    expect(book.groups.length, 2);
    expect(book.deleted, isEmpty);

    await book.hide([2]);
    // Still in the SIM phone's log: stays hidden and waiting to be deleted.
    await book.set([
      call(2, '0111', 'missed', 200),
      call(1, '0122', 'outgoing', 100),
    ]);
    expect(book.deleted, {2});
    // Gone from the log: nothing left to delete.
    await book.set([call(1, '0122', 'outgoing', 100)]);
    expect(book.deleted, isEmpty);

    // Survives a restart.
    await book.hide([1]);
    final again = RecentsBook();
    await again.load();
    expect(again.deleted, {1});
    expect(again.groups, isEmpty);
  });
}
