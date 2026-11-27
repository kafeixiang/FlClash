import 'package:fl_clash/common/mitm_module_file.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('only a local module has attachments', () {
    final module = MitmModule(
      id: 1,
      name: 'M',
      resources: const {
        'https://cdn.test/a.js': 'h1.js',
        'b.js': 'h2.js',
        '${mitmInlineResource}c': 'h3.txt',
      },
      lastUpdateTime: DateTime(2026),
    );

    expect(mitmAttachments(module), {'b.js': 'h2.js'});
    expect(
      mitmAttachments(module.copyWith(url: 'https://cdn.test/m')),
      isEmpty,
    );
  });
}
