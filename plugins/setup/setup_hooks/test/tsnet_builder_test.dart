import 'dart:io';

import 'package:setup_hooks/src/build_cache.dart';
import 'package:setup_hooks/src/error.dart';
import 'package:setup_hooks/src/options.dart';
import 'package:setup_hooks/src/target.dart';
import 'package:setup_hooks/src/tsnet_builder.dart';
import 'package:test/test.dart';

import 'tsnet_fixture.dart';

void main() {
  test('a concord checkout without the library sources says so', () async {
    final root = Directory.systemTemp.createTempSync('setup_tsnet_');
    addTearDown(() => root.deleteSync(recursive: true));
    final builder = TsnetBuilder(
      rootDir: root.path,
      config: BuildConfig.load(rootDir: root.path),
      cache: BuildCache(rootDir: root.path),
      notice: BuildNotice(),
      run: (executable, arguments, {workingDirectory, environment}) async =>
          fail('ran $executable'),
      runSync: (executable, arguments, {workingDirectory, environment}) =>
          fail('ran $executable'),
    );

    await expectLater(
      builder.build(Target.linuxAmd64),
      throwsA(
        isA<BuildException>().having(
          (e) => e.message,
          'message',
          contains('predates the Tailscale library'),
        ),
      ),
    );
  });

  test('only a macOS library is signed, before the Core pins it', () async {
    final root = Directory.systemTemp.createTempSync('setup_tsnet_');
    addTearDown(() => root.deleteSync(recursive: true));
    final config = BuildConfig.load(rootDir: root.path);
    writeTsnetBuildScript(root.path, config);

    Future<(List<String>, String)> ran(Target target) async {
      final commands = <String>[];
      final execution = await TsnetBuilder(
        rootDir: root.path,
        config: config,
        cache: BuildCache(rootDir: root.path),
        notice: BuildNotice(),
        runSync: fakeToolQueries,
        run: fakeTsnetCommands(target, log: commands),
      ).build(target);
      return (commands, File(execution.primaryOutput).readAsStringSync());
    }

    final mac = await ran(Target.macosArm64);
    expect(mac.$1, ['sh', 'codesign']);
    expect(mac.$2, 'signed');
    final linux = await ran(Target.linuxAmd64);
    expect(linux.$1, ['sh']);
    expect(linux.$2, 'unsigned');
  });

  test('only a macOS library builds against the SDK from xcrun', () async {
    final root = Directory.systemTemp.createTempSync('setup_tsnet_');
    addTearDown(() => root.deleteSync(recursive: true));
    final config = BuildConfig.load(rootDir: root.path);
    writeTsnetBuildScript(root.path, config);

    Future<String?> sdkRootFor(Target target) async {
      String? sdkRoot;
      final commands = fakeTsnetCommands(target);
      await TsnetBuilder(
        rootDir: root.path,
        config: config,
        cache: BuildCache(rootDir: root.path),
        notice: BuildNotice(),
        runSync: fakeToolQueries,
        run: (executable, arguments, {workingDirectory, environment}) {
          if (executable == 'sh') sdkRoot = environment?['SDKROOT'];
          return commands(executable, arguments);
        },
      ).build(target);
      return sdkRoot;
    }

    expect(await sdkRootFor(Target.macosArm64), fakeSdkRoot);
    expect(await sdkRootFor(Target.linuxAmd64), isNull);
    expect(await sdkRootFor(Target.windowsAmd64), isNull);
  });

  test('each target builds the library its Core looks for', () {
    expect(tsnetLibraryName(Target.windowsArm64), 'concord_tsnet.dll');
    expect(tsnetLibraryName(Target.macosAmd64), 'libconcord_tsnet.dylib');
    expect(tsnetLibraryName(Target.linuxArm64), 'libconcord_tsnet.so');
  });

  test('cgo gets the target C compiler', () {
    expect(
      tsnetEnvironment(Target.macosAmd64)['CC'],
      startsWith('clang -arch x86_64'),
    );
    expect(tsnetEnvironment(Target.windowsAmd64)['CC'], 'gcc');
    expect(
      tsnetEnvironment(Target.windowsArm64)['CC'],
      'aarch64-w64-mingw32-clang',
    );
    expect(tsnetEnvironment(Target.linuxAmd64), {'CC': 'cc'});
  });
}
