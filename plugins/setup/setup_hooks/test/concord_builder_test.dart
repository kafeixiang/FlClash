import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:setup_hooks/src/concord_builder.dart';
import 'package:setup_hooks/src/error.dart';
import 'package:setup_hooks/src/fingerprint.dart';
import 'package:test/test.dart';

void main() {
  test('build directories beside target are no part of the fingerprint', () {
    final workspace = Directory.systemTemp.createTempSync('concord_sources_');
    addTearDown(() => workspace.deleteSync(recursive: true));
    void write(String path) {
      File(p.join(workspace.path, path))
        ..createSync(recursive: true)
        ..writeAsStringSync(path);
    }

    String fingerprint() => (FingerprintBuilder(
      rootDir: workspace.path,
    )..addFiles(concordSources(workspace.path))).finish();

    write('Cargo.toml');
    final before = fingerprint();

    write('target/release/concord');
    write('target-b/debug/concord');
    write('target-cfg/debug/concord');
    expect(fingerprint(), before);

    write('crates/target-spec/src/lib.rs');
    expect(fingerprint(), isNot(before));
  });

  test('the Core Info.plist carries the bundle identifier', () {
    expect(
      coreInfoPlist('com.follow.clash.core'),
      contains('<string>com.follow.clash.core</string>'),
    );
  });

  test('a bundle identifier without a dot is refused', () {
    for (final id in ['FlClashCore', 'a..b', '.core', 'core.', 'a.b<c']) {
      expect(
        () => coreInfoPlist(id),
        throwsA(isA<BuildException>()),
        reason: id,
      );
    }
  });

  test('every linker flag reaches ld through its own -Xlinker', () {
    expect(infoPlistLinkArguments('/a b/core-info.plist'), [
      for (final argument in [
        '-sectcreate',
        '__TEXT',
        '__info_plist',
        '/a b/core-info.plist',
      ]) ...['-C', 'link-arg=-Xlinker', '-C', 'link-arg=$argument'],
    ]);
  });
}
