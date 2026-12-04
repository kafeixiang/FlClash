import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:setup_hooks/src/options.dart';
import 'package:setup_hooks/src/target.dart';
import 'package:setup_hooks/src/tsnet_builder.dart';
import 'package:setup_hooks/src/util.dart';
import 'package:test/test.dart';

void writeTsnetBuildScript(String rootDir, BuildConfig config) {
  File(p.join(rootDir, config.concordDir, 'crates', 'tsnet', 'go', 'build.sh'))
    ..createSync(recursive: true)
    ..writeAsStringSync('');
}

const fakeSdkRoot = '/sdk/MacOSX.sdk';

ProcessResult fakeToolQueries(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
}) {
  if (executable == 'xcrun') {
    expect(arguments, ['--sdk', 'macosx', '--show-sdk-path']);
    return ProcessResult(0, 0, '$fakeSdkRoot\n', '');
  }
  expect(executable, 'go');
  expect(arguments, ['env', 'GOVERSION']);
  expect(environment, {'GOTOOLCHAIN': 'local'});
  return ProcessResult(0, 0, 'go1.27.3\n', '');
}

StreamedCommand fakeTsnetCommands(
  Target target, {
  List<String>? log,
  String unsigned = 'unsigned',
  String signed = 'signed',
}) {
  return (executable, arguments, {workingDirectory, environment}) async {
    log?.add(executable);
    if (executable == 'sh') {
      File(
        p.join(arguments[3], tsnetLibraryName(target)),
      ).writeAsStringSync(unsigned);
    } else if (executable == 'codesign') {
      File(arguments.last).writeAsStringSync(signed);
    }
  };
}
