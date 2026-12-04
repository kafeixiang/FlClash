import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import 'build_cache.dart';
import 'concord_builder.dart';
import 'error.dart';
import 'fingerprint.dart';
import 'options.dart';
import 'target.dart';
import 'util.dart';

final _log = Logger('tsnet_builder');

class TsnetBuilder {
  TsnetBuilder({
    required this.rootDir,
    required this.config,
    required this.cache,
    required this.notice,
    this.harnessInputs = const [],
    this.run = runCommandStream,
    this.runSync = runCommand,
  });

  final String rootDir;
  final BuildConfig config;
  final BuildCache cache;
  final BuildNotice notice;
  final List<String> harnessInputs;
  final StreamedCommand run;
  final SyncCommand runSync;

  String get _sources =>
      p.join(rootDir, config.concordDir, 'crates', 'tsnet', 'go');

  Future<BuildExecution> build(Target target) async {
    if (!Directory(_sources).existsSync()) {
      throw BuildException(
        '$_sources is missing: the concord checkout predates the Tailscale '
        'library the Core is built with',
      );
    }
    final destDir = p.join(rootDir, config.outputDir, target.platformDir);
    ensureDir(destDir);
    final env = {
      ...tsnetEnvironment(target),
      if (target.goos == 'darwin') 'SDKROOT': macosSdkRoot(runSync, _sources),
    };
    return cache.run(
      key: '${target.platformDir}-${target.goarch}-tsnet',
      fingerprint: () => _calculateFingerprint(target, env),
      primaryOutput: p.join(destDir, tsnetLibraryName(target)),
      notice: notice,
      build: () async {
        _log.info('Building the Tailscale library: $target');
        await run(
          'sh',
          [p.join(_sources, 'build.sh'), target.goos, target.goarch, destDir],
          workingDirectory: _sources,
          environment: env,
        );
        final library = p.join(destDir, tsnetLibraryName(target));
        // The Core pins these bytes, so Xcode copies them without re-signing.
        if (target.goos == 'darwin') {
          await run('codesign', ['--force', '--sign', '-', library]);
        }
        return [library];
      },
    );
  }

  Future<Fingerprint> _calculateFingerprint(
    Target target,
    Map<String, String> env,
  ) async {
    final builder = FingerprintBuilder(rootDir: rootDir)
      ..addValue('cache_schema', BuildCache.schemaVersion)
      ..addValue('kind', 'tsnet')
      ..addValue('target', {'goos': target.goos, 'goarch': target.goarch})
      ..addValue('environment', env);
    final go = runSync(
      'go',
      ['env', 'GOVERSION'],
      workingDirectory: _sources,
      environment: {'GOTOOLCHAIN': 'local'},
    );
    builder.addValue('go_version', (go.stdout as String).trim());
    builder.addFiles([...collectFiles(_sources), ...harnessInputs]);
    return builder.finishWithInputs();
  }
}

const _macosMin = '-mmacosx-version-min=$macosDeploymentTarget';

String tsnetLibraryName(Target target) => switch (target.goos) {
  'windows' => 'concord_tsnet.dll',
  'darwin' => 'libconcord_tsnet.dylib',
  _ => 'libconcord_tsnet.so',
};

/// Go and the C compiler come from PATH alone: Flutter's hooks runner passes a
/// build hook no variable that could name either.
Map<String, String> tsnetEnvironment(Target target) => {
  'CC': switch ((target.goos, target.goarch)) {
    ('darwin', 'arm64') => 'clang -arch arm64 $_macosMin',
    ('darwin', _) => 'clang -arch x86_64 $_macosMin',
    ('windows', 'arm64') => 'aarch64-w64-mingw32-clang',
    ('windows', _) => 'gcc',
    _ => 'cc',
  },
  if (target.goos == 'darwin') 'CGO_LDFLAGS': _macosMin,
};
