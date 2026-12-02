import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:flutter_test/flutter_test.dart';

String _rustConst(String file, String name) {
  final source = File('services/helper/src/service/$file').readAsStringSync();
  final match = RegExp(
    r'^\s*(?:pub(?:\([^)]*\))?\s+)?const ' + name + r': &str = r?"([^"]+)";',
    multiLine: true,
  ).firstMatch(source);
  if (match == null) {
    fail('$name is not a string constant in $file');
  }
  return match.group(1)!;
}

void main() {
  test('the registry keys the app reads are the ones the Helper registers', () {
    final service = _rustConst('windows.rs', 'SERVICE_NAME');

    expect(helperServiceKey, 'SYSTEM\\CurrentControlSet\\Services\\$service');
    expect(helperPortKey, _rustConst('peer.rs', 'PORT_KEY'));
  });
}
