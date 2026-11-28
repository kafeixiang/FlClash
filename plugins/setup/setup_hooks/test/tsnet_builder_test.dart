import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:setup_hooks/src/build_cache.dart';
import 'package:setup_hooks/src/error.dart';
import 'package:setup_hooks/src/options.dart';
import 'package:setup_hooks/src/target.dart';
import 'package:setup_hooks/src/tsnet_builder.dart';
import 'package:test/test.dart';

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
    File(
        p.join(
          root.path,
          config.concordDir,
          'crates',
          'tsnet',
          'go',
          'build.sh',
        ),
      )
      ..createSync(recursive: true)
      ..writeAsStringSync('');
    Future<List<String>> ran(Target target) async {
      final commands = <String>[];
      await TsnetBuilder(
        rootDir: root.path,
        config: config,
        cache: BuildCache(rootDir: root.path),
        notice: BuildNotice(),
        run: (executable, arguments, {workingDirectory, environment}) async {
          commands.add(executable);
          if (executable == 'sh') {
            File(
              p.join(arguments[3], tsnetLibraryName(target)),
            ).writeAsStringSync('library');
          }
        },
      ).build(target);
      return commands;
    }

    expect(await ran(Target.macosArm64), ['sh', 'codesign']);
    expect(await ran(Target.linuxAmd64), ['sh']);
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
