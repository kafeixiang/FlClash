import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:setup_hooks/src/build.dart';
import 'package:setup_hooks/src/build_cache.dart';
import 'package:setup_hooks/src/options.dart';
import 'package:setup_hooks/src/target.dart';
import 'package:setup_hooks/src/tsnet_builder.dart';
import 'package:setup_hooks/src/util.dart';
import 'package:test/test.dart';

import 'tsnet_fixture.dart';

void main() {
  test(
    'buildPlatform pins the final library with or without a Helper',
    () async {
      final root = Directory.systemTemp.createTempSync('setup_build_pin_');
      addTearDown(() => root.deleteSync(recursive: true));
      final config = BuildConfig.load(rootDir: root.path);
      writeTsnetBuildScript(root.path, config);

      Future<({String pinned, bool helperBuilt, List<String> outputs})> runFor(
        Target target,
      ) async {
        String? pinned;
        var helperBuilt = false;
        final report = await buildPlatform(
          BuildRequest(rootDir: root.path, target: target),
          buildTsnet: (env, t) => TsnetBuilder(
            rootDir: env.rootDir,
            config: env.config,
            cache: env.cache,
            notice: env.notice,
            harnessInputs: env.harnessInputs,
            runSync: fakeToolQueries,
            run: fakeTsnetCommands(
              t,
              unsigned: 'unsigned-${t.goos}',
              signed: 'signed-${t.goos}',
            ),
          ).build(t),
          buildCore: (env, t, tsnetSha256) async {
            pinned = tsnetSha256;
            final out = p.join(
              env.rootDir,
              env.config.outputDir,
              t.platformDir,
              '${env.config.coreName}${t.executableExtension}',
            );
            File(out)
              ..createSync(recursive: true)
              ..writeAsStringSync('core-${t.goos}');
            return BuildExecution(
              inputs: const [],
              outputs: [out],
              primaryOutput: out,
              rebuilt: true,
            );
          },
          buildHelper: (env, t, coreSha256) async {
            helperBuilt = true;
            expect(
              coreSha256,
              sha256.convert(utf8.encode('core-${t.goos}')).toString(),
            );
            final out = p.join(
              env.rootDir,
              env.config.outputDir,
              t.platformDir,
              '${env.config.helperName}${t.executableExtension}',
            );
            File(out)
              ..createSync(recursive: true)
              ..writeAsStringSync('helper');
            return BuildExecution(
              inputs: const [],
              outputs: [out],
              primaryOutput: out,
              rebuilt: true,
            );
          },
        );
        return (
          pinned: pinned!,
          helperBuilt: helperBuilt,
          outputs: report.outputs,
        );
      }

      final mac = await runFor(Target.macosArm64);
      expect(Target.macosArm64.hasHelper, isFalse);
      expect(
        mac.pinned,
        sha256.convert(utf8.encode('signed-darwin')).toString(),
      );
      expect(mac.helperBuilt, isFalse);
      expect(mac.outputs.any((f) => f.endsWith(coreManifestName)), isFalse);

      final linux = await runFor(Target.linuxAmd64);
      expect(Target.linuxAmd64.hasHelper, isTrue);
      expect(
        linux.pinned,
        sha256.convert(utf8.encode('unsigned-linux')).toString(),
      );
      expect(linux.helperBuilt, isTrue);
      expect(linux.outputs.any((f) => f.endsWith(coreManifestName)), isTrue);
    },
  );
}
