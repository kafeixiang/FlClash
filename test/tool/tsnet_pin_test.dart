import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import '../../tool/src/package/tsnet_pin.dart';

void main() {
  test('a Core passes only with the SHA-256 of the library beside it', () {
    final library = utf8.encode('library');
    final pinned = utf8.encode('core ${sha256.convert(library)} core');

    expect(unpinnedHash(core: pinned, library: library), isNull);
    expect(
      unpinnedHash(core: pinned, library: utf8.encode('rebuilt')),
      sha256.convert(utf8.encode('rebuilt')).toString(),
    );
  });
}
