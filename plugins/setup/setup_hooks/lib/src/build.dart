import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import 'artifact_set.dart';
import 'build_cache.dart';
import 'dist.dart';
import 'fingerprint.dart';
import 'options.dart';
import 'rust_builder.dart';
import 'target.dart';
import 'util.dart';

final _log = Logger('setup_hooks');

class BuildRequest {
  const BuildRequest({
    required this.rootDir,
    required this.target,
    this.harnessDir,
  });

  final String rootDir;
  final Target target;

  final String? harnessDir;
}

class BuildReport {
  const BuildReport({
    required this.inputs,
    required this.inputDirectories,
    required this.outputDirectory,
  });

  final List<String> inputs;

  /// Directories whose listing the build read, so a file added there reruns
  /// the hook.
  final List<String> inputDirectories;

  /// Holds the published set; a directory dependency hashes child names, so
  /// a deleted set reruns the hook without rereading the Core.
  final String outputDirectory;
}

Future<BuildReport> buildPlatform(BuildRequest request) async {
  final stopwatch = Stopwatch()..start();
  final target = request.target;
  final rootDir = request.rootDir;
  final config = BuildConfig.load(rootDir: rootDir);
  final cache = BuildCache(rootDir: rootDir);
  final harnessInputs = switch (request.harnessDir) {
    null => const <String>[],
    final dir => collectPackageInputs(dir),
  };

  return cache.locked(target.key, () async {
    final dist = await runDist(
      rootDir: rootDir,
      config: config,
      target: target,
    );
    final configFile = p.join(rootDir, 'build_config.yaml');
    final inputs = {
      ...dist.manifest.files,
      ...harnessInputs,
      if (File(configFile).existsSync()) configFile,
    };
    final ext = target.executableExtension;
    final files = {
      '$coreName$ext': dist.core,
      dist.manifest.library.file: dist.library,
    };

    if (target.hasHelper) {
      final coreSha256 = dist.manifest.core.sha256;
      final helper = await RustBuilder(
        rootDir: rootDir,
        config: config,
        cache: cache,
        notice: BuildNotice(),
        harnessInputs: harnessInputs,
      ).build(target, coreSha256);
      final manifest = p.join(cache.cacheDir, target.key, coreManifestName);
      writeCoreManifest(path: manifest, coreSha256: coreSha256);
      files['$helperName$ext'] = helper.path;
      files[coreManifestName] = manifest;
      inputs.addAll(helper.inputs);
    }

    final outputDirectory = p.join(rootDir, artifactsDir, target.key);
    final set = await publishSet(outputDirectory, files);
    _log.info('Done in ${stopwatch.elapsed}: $set');
    return BuildReport(
      inputs: inputs.toList()..sort(),
      inputDirectories: dist.manifest.directories.toList()..sort(),
      outputDirectory: outputDirectory,
    );
  });
}
