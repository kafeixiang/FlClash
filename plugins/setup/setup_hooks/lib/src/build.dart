import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import 'build_cache.dart';
import 'concord_builder.dart';
import 'fingerprint.dart';
import 'options.dart';
import 'rust_builder.dart';
import 'target.dart';
import 'tsnet_builder.dart';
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
    required this.outputs,
    required this.rebuilt,
  });

  final List<String> inputs;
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

typedef TsnetBuildStep =
    Future<BuildExecution> Function(BuildEnv env, Target target);

typedef PinnedBuildStep =
    Future<BuildExecution> Function(BuildEnv env, Target target, String pin);

Future<BuildExecution> _buildTsnet(BuildEnv env, Target target) => TsnetBuilder(
  rootDir: env.rootDir,
  config: env.config,
  cache: env.cache,
  notice: env.notice,
  harnessInputs: env.harnessInputs,
).build(target);

Future<BuildExecution> _buildCore(
  BuildEnv env,
  Target target,
  String tsnetSha256,
) => ConcordBuilder(
  rootDir: env.rootDir,
  config: env.config,
  cache: env.cache,
  notice: env.notice,
  harnessInputs: env.harnessInputs,
).build(target, tsnetSha256: tsnetSha256);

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

/// The Core pins the library's final bytes as the Helper pins the Core's.
Future<BuildReport> buildPlatform(
  BuildRequest request, {
  TsnetBuildStep buildTsnet = _buildTsnet,
  PinnedBuildStep buildCore = _buildCore,
  PinnedBuildStep buildHelper = _buildHelper,
}) async {
  final stopwatch = Stopwatch()..start();
  final target = request.target;
  final rootDir = request.rootDir;
  final config = BuildConfig.load(rootDir: rootDir);
  final env = (
    rootDir: rootDir,
    config: config,
    cache: BuildCache(rootDir: rootDir),
    notice: BuildNotice(),
    harnessInputs: switch (request.harnessDir) {
      null => const <String>[],
      final dir => collectPackageInputs(dir),
    },
  );

  final tsnet = await buildTsnet(env, target);
  final core = await buildCore(
    env,
    target,
    await calcSha256(tsnet.primaryOutput),
  );
  if (!target.hasHelper) {
    _log.info('Done in ${stopwatch.elapsed}: ${core.primaryOutput}');
    return _report([tsnet, core]);
  }

  final coreSha256 = await calcSha256(core.primaryOutput);
  final helper = await buildHelper(env, target, coreSha256);
  final manifestPath = p.join(
    rootDir,
    config.outputDir,
    target.platformDir,
    coreManifestName,
  );
  writeCoreManifest(path: manifestPath, coreSha256: coreSha256);

  _log.info(
    'Done in ${stopwatch.elapsed}: ${core.primaryOutput}, '
    '${helper.primaryOutput}',
  );
  return _report([tsnet, core, helper], extraOutputs: [manifestPath]);
}

BuildReport _report(
  List<BuildExecution> results, {
  List<String> extraOutputs = const [],
}) {
  final inputs = <String>{};
  final outputs = <String>{};
  for (final result in results) {
    inputs.addAll(result.inputs);
    outputs.addAll(result.outputs);
  }
  outputs.addAll(extraOutputs);
  return BuildReport(
    inputs: inputs.toList()..sort(),
    outputs: outputs.toList()..sort(),
    rebuilt: results.any((result) => result.rebuilt),
  );
}
