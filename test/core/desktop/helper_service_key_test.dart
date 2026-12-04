import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';

YamlMap _yaml(String path) =>
    loadYaml(File(path).readAsStringSync()) as YamlMap;

void main() {
  test('the app looks for the names the Helper is built with', () {
    final names = {
      for (final line in File('services/helper/names.txt').readAsLinesSync())
        line.split('=').first: line.substring(line.indexOf('=') + 1),
    };

    expect(names, {
      'HELPER_SERVICE_NAME': appHelperService,
      'HELPER_PORT_KEY': helperPortKey,
      'HELPER_PORT_VALUE': helperPortValue,
      'HELPER_UNIT_PATH': helperUnitPath,
      'HELPER_SOCKET_PATH': helperSocketPath,
    });
    expect(
      helperServiceKey,
      'SYSTEM\\CurrentControlSet\\Services\\${names['HELPER_SERVICE_NAME']}',
    );
  });

  test('every delivery step names the Helper executable the app starts', () {
    const exe = '$appHelperService.exe';
    const artifacts = r'${CORE_ARTIFACTS_DIR}';
    expect(_yaml('build_config.yaml')['helper_name'], appHelperService);
    // Each fragment ends where the name does, so a longer file name fails too.
    for (final MapEntry(key: path, value: arguments) in const {
      'windows/CMakeLists.txt': [
        'set(helper_src \\"$artifacts/$exe\\")',
        'set(helper_dst \\"\${INSTALL_BUNDLE_LIB_DIR}/$exe\\")',
        'Get-Process -Name $appHelperService -ErrorAction',
        '"$artifacts/$exe"',
      ],
      'linux/CMakeLists.txt': ['"$artifacts/$appHelperService"'],
      'windows/packaging/exe/inno_setup.iss': [
        '-Name FlClash,FlClashCore,$appHelperService -ErrorAction',
        "ExpandConstant('{app}\\\\$exe')",
      ],
    }.entries) {
      final script = File(path).readAsStringSync();
      for (final argument in arguments) {
        expect(script, contains(argument), reason: path);
      }
    }
  });

  test('uninstalling a Linux package removes the unit the app installs', () {
    for (final format in ['deb', 'rpm']) {
      final scripts =
          (_yaml(
                    'linux/packaging/$format/make_config.yaml',
                  )['postuninstall_scripts']
                  as YamlList)
              .join('\n');
      expect(
        scripts,
        contains('systemctl disable --now $helperUnitName '),
        reason: format,
      );
      expect(scripts, contains('rm -f $helperUnitPath\n'), reason: format);
    }
  });
}
