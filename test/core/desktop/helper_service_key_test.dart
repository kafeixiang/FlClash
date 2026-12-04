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
    expect(_yaml('build_config.yaml')['helper_name'], appHelperService);
    for (final MapEntry(key: path, value: mentions) in const {
      'windows/CMakeLists.txt': 4,
      'linux/CMakeLists.txt': 1,
      'windows/packaging/exe/inno_setup.iss': 2,
    }.entries) {
      expect(
        appHelperService.allMatches(File(path).readAsStringSync()).length,
        mentions,
        reason: path,
      );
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
