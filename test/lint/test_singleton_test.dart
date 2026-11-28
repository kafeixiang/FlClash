import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const _self = 'test/lint/test_singleton_test.dart';

final _coreControllerTest = RegExp(r'(?<![\w.])CoreController\.test\s*\(');

void main() {
  test(
    'tests inject CoreController via coreHandlerProvider, not CoreController.test',
    () {
      final directory = Directory('test');
      if (!directory.existsSync()) {
        fail('test directory no longer exists.');
      }

      final offenders = <String>[];
      for (final entity in directory.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) {
          continue;
        }
        final relative = p.posix.joinAll(p.split(p.relative(entity.path)));
        if (relative == _self) {
          continue;
        }
        final lines = entity.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final line = lines[i];
          if (line.trimLeft().startsWith('//')) {
            continue;
          }
          if (_coreControllerTest.hasMatch(line)) {
            offenders.add(
              '$relative:${i + 1} — use '
              'coreHandlerProvider.overrideWithValue(CoreController.scoped(...)) '
              'instead of CoreController.test(...)',
            );
          }
        }
      }

      expect(offenders, isEmpty, reason: offenders.join('\n'));
    },
  );
}
