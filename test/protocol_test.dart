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

  test('USSD codes are told apart from numbers', () {
    const codes = ['*100#', '*888#', '#123#', '*#06#', '*100*1#', ' *100# '];
    for (final code in codes) {
      expect(isUssdCode(code), isTrue, reason: code);
    }
    const numbers = [
      '01012345678',
      '+201012345678',
      '*100',
      '100#',
      '#',
      '*#',
      '*100#,1',
      '',
    ];
    for (final number in numbers) {
      expect(isUssdCode(number), isFalse, reason: number);
    }
  });
}
