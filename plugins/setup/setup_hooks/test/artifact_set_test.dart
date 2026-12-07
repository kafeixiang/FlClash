import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:setup_hooks/src/artifact_set.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late String dir;

  setUp(() {
    root = Directory.systemTemp.createTempSync('setup_artifact_set_');
    root = Directory(root.resolveSymbolicLinksSync());
    dir = p.join(root.path, 'libclash', 'linux-x64');
  });

  tearDown(() => root.deleteSync(recursive: true));

  String source(String name, String content, {bool executable = false}) {
    final file = File(p.join(root.path, 'sources', content, name))
      ..createSync(recursive: true)
      ..writeAsStringSync(content);
    if (executable && !Platform.isWindows) {
      Process.runSync('chmod', ['755', file.path]);
    }
    return file.path;
  }

  /// What an installer copies: the files of the set `current` names.
  Map<String, String> installed() {
    final set = publishedSet(dir)!;
    return {
      for (final file in Directory(set).listSync().whereType<File>())
        p.basename(file.path): file.readAsStringSync(),
    };
  }

  Map<String, String> set(String version) => {
    'FlClashCore': source('FlClashCore', 'core-$version', executable: true),
    'libconcord_tsnet.so': source('libconcord_tsnet.so', 'library-$version'),
  };

  test('installers read the set that current names', () async {
    final published = await publishSet(dir, set('a'));

    expect(publishedSet(dir), published);
    expect(installed(), {
      'FlClashCore': 'core-a',
      'libconcord_tsnet.so': 'library-a',
    });
    if (!Platform.isWindows) {
      final mode = File(p.join(published, 'FlClashCore')).statSync().mode;
      expect(mode & 0x49, 0x49);
    }
  });

  test(
    'a publish that fails after one file keeps the last whole set',
    () async {
      await publishSet(dir, set('a'));

      // The second name's directory does not exist in a new set, so its copy
      // fails after the Core's.
      await expectLater(
        publishSet(dir, {
          'FlClashCore': source('FlClashCore', 'core-b'),
          'missing/libconcord_tsnet.so': source('lib', 'library-b'),
        }),
        throwsA(isA<FileSystemException>()),
      );

      expect(installed(), {
        'FlClashCore': 'core-a',
        'libconcord_tsnet.so': 'library-a',
      });
    },
  );

  test('a new set replaces the old one and what lay there before', () async {
    final old = await publishSet(dir, set('a'));
    File(p.join(dir, 'FlClashCore')).writeAsStringSync('flat layout');

    final published = await publishSet(dir, set('b'));

    expect(published, isNot(old));
    expect(installed(), {
      'FlClashCore': 'core-b',
      'libconcord_tsnet.so': 'library-b',
    });
    expect(
      Directory(dir).listSync().map((entity) => p.basename(entity.path)),
      unorderedEquals([currentName, p.basename(published)]),
    );
  });

  test('an unchanged set writes nothing', () async {
    final published = await publishSet(dir, set('a'));
    final old = DateTime(2000);
    final current = File(p.join(dir, currentName))..setLastModifiedSync(old);
    final core = File(p.join(published, 'FlClashCore'))
      ..setLastModifiedSync(old);

    expect(await publishSet(dir, set('a')), published);
    expect(current.lastModifiedSync(), old);
    expect(core.lastModifiedSync(), old);
  });

  test('a target leaves the other targets\' sets alone', () async {
    final arm = p.join(root.path, 'libclash', 'linux-arm64');
    final x64 = await publishSet(dir, set('a'));

    await publishSet(arm, set('b'));

    expect(publishedSet(dir), x64);
    expect(installed()['FlClashCore'], 'core-a');
  });
}
