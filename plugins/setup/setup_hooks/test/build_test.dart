import 'dart:convert';
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:setup_hooks/src/build.dart';
import 'package:setup_hooks/src/build_cache.dart';
import 'package:setup_hooks/src/dist.dart';
import 'package:setup_hooks/src/target.dart';
import 'package:setup_hooks/src/util.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('setup_build_');
    root = Directory(root.resolveSymbolicLinksSync());
    File(p.join(root.path, 'build_config.yaml')).writeAsStringSync('');
  });

  tearDown(() => root.deleteSync(recursive: true));

  Future<({BuildReport report, String? pinned})> buildFor(Target target) async {
    String? pinned;
    final report = await buildPlatform(
      BuildRequest(rootDir: root.path, target: target),
      dist: (env, target) async {
        final dir = p.join(root.path, env.config.outputDir, target.key);
        final core = p.join(dir, env.config.coreName);
        File(core)
          ..createSync(recursive: true)
          ..writeAsStringSync('core-${target.key}');
        final library = p.join(dir, 'libconcord_tsnet.so');
        File(library).writeAsStringSync('library');
        return Placed(
          core: core,
          library: library,
          files: const ['/w/concord/Cargo.toml'],
          directories: const ['/w/concord/xtask/src'],
          changed: false,
        );
      },
      buildHelper: (env, target, coreSha256) async {
        pinned = coreSha256;
        final helper = p.join(
          root.path,
          env.config.outputDir,
          target.key,
          env.config.helperName,
        );
        File(helper).writeAsStringSync('helper');
        return BuildExecution(
          primaryOutput: helper,
          rebuilt: true,
          inputs: const ['/w/services/helper/Cargo.toml'],
          outputs: [helper],
        );
      },
    );
    return (report: report, pinned: pinned);
  }

  test('a macOS build has no Helper and no Helper manifest', () async {
    final (:report, :pinned) = await buildFor(
      const Target(OS.macOS, Architecture.arm64),
    );

    expect(pinned, isNull);
    expect(report.outputs.any((f) => f.endsWith(coreManifestName)), isFalse);
    expect(report.rebuilt, isFalse);
  });

  test('the Helper pins the placed Core of its own target', () async {
    final (:report, :pinned) = await buildFor(
      const Target(OS.linux, Architecture.arm64),
    );

    final dir = p.join(root.path, 'libclash', 'linux-arm64');
    expect(pinned, sha256.convert(utf8.encode('core-linux-arm64')).toString());
    expect(jsonDecode(File(p.join(dir, coreManifestName)).readAsStringSync()), {
      'coreSha256': pinned,
    });
    expect(report.outputDirectories, [dir]);
    expect(report.rebuilt, isTrue);
  });

  test('reports what dist read, the Helper sources and the config', () async {
    final (:report, pinned: _) = await buildFor(
      const Target(OS.linux, Architecture.x64),
    );

    expect(
      report.inputs,
      [
        '/w/concord/Cargo.toml',
        '/w/services/helper/Cargo.toml',
        p.join(root.path, 'build_config.yaml'),
      ]..sort(),
    );
    expect(report.inputDirectories, ['/w/concord/xtask/src']);
  });
}
