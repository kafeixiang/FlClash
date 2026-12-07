import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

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
    this.inputDirectories = const [],
    required this.outputs,
    required this.rebuilt,
  });

  final List<String> inputs;

  /// Directories whose listing the build read, so a file added there reruns
  /// the hook.
  final List<String> inputDirectories;
  final List<String> outputs;
  final bool rebuilt;

  /// A directory dependency hashes child names, not content, so a deleted
  /// artifact still reruns the hook without rereading the Core.
  List<String> get outputDirectories =>
      {for (final output in outputs) p.dirname(output)}.toList()..sort();
}

typedef BuildEnv = ({
  String rootDir,
  BuildConfig config,
  BuildCache cache,
  BuildNotice notice,
  List<String> harnessInputs,
});

typedef DistStep = Future<Placed> Function(BuildEnv env, Target target);

typedef HelperStep =
    Future<BuildExecution> Function(
      BuildEnv env,
      Target target,
      String coreSha256,
    );

Future<Placed> _dist(BuildEnv env, Target target) =>
    Dist(rootDir: env.rootDir, config: env.config).build(target);

Future<BuildExecution> _buildHelper(
  BuildEnv env,
  Target target,
  String coreSha256,
) => RustBuilder(
  rootDir: env.rootDir,
  config: env.config,
  cache: env.cache,
  notice: env.notice,
  harnessInputs: env.harnessInputs,
).build(target, coreSha256);

Future<BuildReport> buildPlatform(
  BuildRequest request, {
  DistStep dist = _dist,
  HelperStep buildHelper = _buildHelper,
}) async {
  final stopwatch = Stopwatch()..start();
  final target = request.target;
  final rootDir = request.rootDir;
  final config = BuildConfig.load(rootDir: rootDir);
  final cache = BuildCache(rootDir: rootDir);
  final env = (
    rootDir: rootDir,
    config: config,
    cache: cache,
    notice: BuildNotice(),
    harnessInputs: switch (request.harnessDir) {
      null => const <String>[],
      final dir => collectPackageInputs(dir),
    },
  );

  return cache.locked(target.key, () async {
    final placed = await dist(env, target);
    final configFile = p.join(rootDir, 'build_config.yaml');
    final inputs = {
      ...placed.files,
      ...env.harnessInputs,
      if (File(configFile).existsSync()) configFile,
    };
    final outputs = {placed.core, placed.library};
    var rebuilt = placed.changed;

    if (target.hasHelper) {
      final coreSha256 = await calcSha256(placed.core);
      final helper = await buildHelper(env, target, coreSha256);
      final manifestPath = p.join(
        rootDir,
        config.outputDir,
        target.key,
        coreManifestName,
      );
      writeCoreManifest(path: manifestPath, coreSha256: coreSha256);
      inputs.addAll(helper.inputs);
      outputs.addAll([...helper.outputs, manifestPath]);
      rebuilt |= helper.rebuilt;
    }

    _log.info('Done in ${stopwatch.elapsed}: ${outputs.join(', ')}');
    return BuildReport(
      inputs: inputs.toList()..sort(),
      inputDirectories: placed.directories.toList()..sort(),
      outputs: outputs.toList()..sort(),
      rebuilt: rebuilt,
    );
  });
}
