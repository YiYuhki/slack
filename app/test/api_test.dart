import 'package:flutter_test/flutter_test.dart';
import 'package:maru/api.dart';

void main() {
  test('server addresses', () {
    expect(parseServer(' chat.example.com/ '), 'https://chat.example.com');
    expect(parseServer('http://10.0.2.2:8080/x'), 'http://10.0.2.2:8080');
    expect(parseServer(''), isNull);
    expect(parseServer('ftp://a.kr'), isNull);
  });
}
