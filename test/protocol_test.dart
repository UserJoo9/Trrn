import 'package:trrn/protocol.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('encode and decode round trip', () {
    final frame = TrrnProtocol.encode(TrrnProtocol.sms, {
      'from': '+201000000000',
      'body': 'كود 1234',
    });
    final msg = TrrnProtocol.decode(frame)!;
    expect(msg['t'], TrrnProtocol.sms);
    expect(msg['body'], 'كود 1234');
  });

  test('decode rejects junk', () {
    expect(TrrnProtocol.decode('not json'), isNull);
    expect(TrrnProtocol.decode('{"x":1}'), isNull);
    expect(TrrnProtocol.decode(42), isNull);
  });
}
