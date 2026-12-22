import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:maru/api.dart';

void main() {
  test('server addresses', () {
    expect(parseServer(' chat.example.com/ '), 'https://chat.example.com');
    expect(parseServer('http://10.0.2.2:8080/x'), 'http://10.0.2.2:8080');
    expect(parseServer(''), isNull);
    expect(parseServer('ftp://a.kr'), isNull);
  });

  test('file cache keeps recent files and retries failures', () async {
    final fetched = <String>[];
    var fail = false;
    final cache = FileCache((id) async {
      fetched.add(id);
      if (fail) throw ApiException(0, 'offline');
      return Uint8List(40);
    }, maxBytes: 100);
    await cache.get('a');
    await cache.get('b');
    await cache.get('a'); // now b is the oldest
    await cache.get('c');
    await cache.get('a');
    expect(fetched, ['a', 'b', 'c']);
    await cache.get('b');
    expect(fetched, ['a', 'b', 'c', 'b']);
    fail = true;
    await expectLater(cache.get('d'), throwsA(isA<ApiException>()));
    fail = false;
    expect(await cache.get('d'), hasLength(40));
  });
}
