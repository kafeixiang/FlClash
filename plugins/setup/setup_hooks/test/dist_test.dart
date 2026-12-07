import 'dart:convert';
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:setup_hooks/src/dist.dart';
import 'package:setup_hooks/src/error.dart';
import 'package:setup_hooks/src/options.dart';
import 'package:setup_hooks/src/target.dart';
import 'package:setup_hooks/src/util.dart';
import 'package:test/test.dart';

typedef Call = ({
  String executable,
  List<String> arguments,
  String? workingDirectory,
  Map<String, String>? environment,
});

void main() {
  late Directory root;
  late BuildConfig config;
  late List<Call> calls;
  var core = 'core-a';
  var library = 'library-a';

  setUp(() {
    root = Directory.systemTemp.createTempSync('setup_dist_');
    root = Directory(root.resolveSymbolicLinksSync());
    config = BuildConfig.load(rootDir: root.path);
    calls = [];
    core = 'core-a';
    library = 'library-a';
  });

  tearDown(() => root.deleteSync(recursive: true));

  String digest(String text) => sha256.convert(utf8.encode(text)).toString();

  /// Writes what `xtask dist` publishes into its `--out`, or fails as it does
  /// before renaming a manifest into place.
  StreamedCommand dist({bool fail = false}) =>
      (executable, arguments, {workingDirectory, environment}) async {
        calls.add((
          executable: executable,
          arguments: arguments,
          workingDirectory: workingDirectory,
          environment: environment,
        ));
        final out = arguments[arguments.indexOf('--out') + 1];
        if (fail) {
          throw CommandFailedException(
            executable: executable,
            arguments: arguments,
            exitCode: 1,
            stdout: '',
            stderr: '',
          );
        }
        Directory(out).createSync(recursive: true);
        File(p.join(out, 'concord')).writeAsStringSync(core);
        File(p.join(out, 'libconcord_tsnet.so')).writeAsStringSync(library);
        File(p.join(out, 'dist.json')).writeAsStringSync(
          jsonEncode({
            'schema': 1,
            'target': 'x',
            'version': '0.1.0',
            'core': {'file': 'concord', 'sha256': digest(core)},
            'tsnet': {
              'file': 'libconcord_tsnet.so',
              'sha256': digest(library),
              'pinned': true,
            },
            'inputs': {
              'files': ['/w/concord/Cargo.toml'],
              'directories': ['/w/concord/vendor/tailscale/tsnet'],
            },
          }),
        );
      };

  Dist builder(StreamedCommand run) =>
      Dist(rootDir: root.path, config: config, run: run, sdkRoot: () => '/sdk');

  const linux = Target(OS.linux, Architecture.x64);
  const mac = Target(OS.macOS, Architecture.arm64);

  String placed(String name, [Target target = linux]) =>
      p.join(root.path, config.outputDir, target.key, name);

  test('runs xtask dist for the target in the Concord workspace', () async {
    await builder(dist()).build(linux);

    final call = calls.single;
    expect(call.executable, 'cargo');
    expect(call.workingDirectory, p.join(root.path, config.concordDir));
    expect(call.arguments, [
      'run',
      '--locked',
      '-p',
      'xtask',
      '--',
      'dist',
      '--target',
      'x86_64-unknown-linux-gnu',
      '--out',
      p.join(root.path, '.dart_tool', 'setup_build_cache', 'dist', 'linux-x64'),
      '--remap',
      '${root.path}=.',
    ]);
    expect(call.environment, {'CONCORD_PRODUCT_NAME': config.productName});
  });

  test('gives a macOS Core its SDK, deployment target and bundle id', () async {
    await builder(dist()).build(mac);

    final call = calls.single;
    final plist = p.join(
      root.path,
      '.dart_tool',
      'setup_build_cache',
      'core-info.plist',
    );
    expect(call.arguments.sublist(call.arguments.length - 2), [
      '--macos-info-plist',
      plist,
    ]);
    expect(call.environment, {
      'CONCORD_PRODUCT_NAME': config.productName,
      'SDKROOT': '/sdk',
      'MACOSX_DEPLOYMENT_TARGET': macosDeploymentTarget,
    });
    expect(
      File(plist).readAsStringSync(),
      contains('<string>${config.coreBundleId}</string>'),
    );
  });

  test('rewrites the plist only when the bundle id changes', () async {
    await builder(dist()).build(mac);
    final plist = File(
      p.join(root.path, '.dart_tool', 'setup_build_cache', 'core-info.plist'),
    );
    final old = DateTime(2000);
    plist.setLastModifiedSync(old);

    await builder(dist()).build(mac);
    expect(plist.lastModifiedSync(), old);

    File(
      p.join(root.path, 'build_config.yaml'),
    ).writeAsStringSync('core_bundle_id: com.example.core\n');
    config = BuildConfig.load(rootDir: root.path);
    await builder(dist()).build(mac);
    expect(plist.lastModifiedSync(), isNot(old));
    expect(plist.readAsStringSync(), contains('com.example.core'));
  });

  test('places the Core under its product name beside the library', () async {
    final result = await builder(dist()).build(linux);

    expect(result.core, placed(config.coreName));
    expect(result.library, placed('libconcord_tsnet.so'));
    expect(File(result.core).readAsStringSync(), 'core-a');
    expect(File(result.library).readAsStringSync(), 'library-a');
    expect(result.files, ['/w/concord/Cargo.toml']);
    expect(result.directories, ['/w/concord/vendor/tailscale/tsnet']);
    expect(result.changed, isTrue);
  });

  test('leaves placed files with the same content untouched', () async {
    await builder(dist()).build(linux);
    final old = DateTime(2000);
    File(placed(config.coreName)).setLastModifiedSync(old);
    File(placed('libconcord_tsnet.so')).setLastModifiedSync(old);

    library = 'library-b';
    final result = await builder(dist()).build(linux);

    expect(result.changed, isTrue);
    expect(File(placed(config.coreName)).lastModifiedSync(), old);
    expect(File(placed('libconcord_tsnet.so')).readAsStringSync(), 'library-b');

    expect((await builder(dist()).build(linux)).changed, isFalse);
  });

  test('a failed dist places nothing and keeps what was there', () async {
    await builder(dist()).build(linux);

    core = 'core-b';
    await expectLater(
      builder(dist(fail: true)).build(linux),
      throwsA(isA<CommandFailedException>()),
    );
    expect(File(placed(config.coreName)).readAsStringSync(), 'core-a');
  });

  test('a target leaves the other targets\' directories alone', () async {
    const arm = Target(OS.linux, Architecture.arm64);
    await builder(dist()).build(linux);
    final before = File(placed(config.coreName)).lastModifiedSync();

    core = 'core-arm';
    await builder(dist()).build(arm);

    expect(File(placed(config.coreName, arm)).readAsStringSync(), 'core-arm');
    expect(File(placed(config.coreName)).readAsStringSync(), 'core-a');
    expect(File(placed(config.coreName)).lastModifiedSync(), before);
    expect(
      calls.map((call) => call.arguments[call.arguments.indexOf('--out') + 1]),
      [endsWith('linux-x64'), endsWith('linux-arm64')],
    );
  });

  group('DistManifest', () {
    String write(Object json) {
      final file = File(p.join(root.path, 'dist.json'))
        ..writeAsStringSync(jsonEncode(json));
      return file.path;
    }

    test('refuses another schema or a malformed input list', () {
      final good = {
        'schema': 1,
        'core': {'file': 'c', 'sha256': 's'},
        'tsnet': {'file': 'l', 'sha256': 's'},
        'inputs': {'files': <String>[], 'directories': <String>[]},
      };
      expect(DistManifest.read(write(good)).core.file, 'c');
      expect(
        () => DistManifest.read(write({...good, 'schema': 2})),
        throwsA(isA<BuildException>()),
      );
      expect(
        () => DistManifest.read(
          write({
            ...good,
            'inputs': {
              'files': [1],
              'directories': <String>[],
            },
          }),
        ),
        throwsA(isA<BuildException>()),
      );
    });
  });
}
