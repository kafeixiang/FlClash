import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:fl_clash/common/release_asset.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'context.dart';
import 'linux.dart';
import 'macos.dart';
import 'steps.dart';
import 'windows.dart';

Task? verifyTsnetPin(PackageContext context) {
  final (library, extension) = switch (context.os) {
    ReleaseOs.linux => ('libconcord_tsnet.so', ''),
    ReleaseOs.windows => ('concord_tsnet.dll', '.exe'),
    ReleaseOs.macos => ('libconcord_tsnet.dylib', ''),
    _ => (null, ''),
  };
  if (library == null) return null;
  final config = loadYaml(
    File(p.join(context.root, 'build_config.yaml')).readAsStringSync(),
  );
  final core = '${(config as YamlMap)['core_name'] ?? 'FlClashCore'}$extension';
  return Task('check that $core pins the $library beside it', () async {
    final bundle = switch (context.os) {
      ReleaseOs.windows => windowsBundlePath(context),
      ReleaseOs.macos => p.join(macosAppPath(context), 'Contents', 'MacOS'),
      _ => linuxBundlePath(context),
    };
    final hash = unpinnedHash(
      core: File(p.join(bundle, core)).readAsBytesSync(),
      library: File(p.join(bundle, library)).readAsBytesSync(),
    );
    if (hash != null) {
      throw PackageError(
        '$core in $bundle does not pin $library (sha256 $hash); the library '
        'was rebuilt or re-signed after the Core',
      );
    }
  });
}

/// The library's SHA-256 when [core] does not carry it, else null.
String? unpinnedHash({required List<int> core, required List<int> library}) {
  final hash = sha256.convert(library).toString();
  return latin1.decode(core).contains(hash) ? null : hash;
}
