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
  final spec = switch (context.os) {
    ReleaseOs.linux => (library: 'libconcord_tsnet.so', extension: ''),
    ReleaseOs.windows => (library: 'concord_tsnet.dll', extension: '.exe'),
    ReleaseOs.macos => (library: 'libconcord_tsnet.dylib', extension: ''),
    ReleaseOs.android => null,
  };
  if (spec == null) return null;
  final config = loadYaml(
    File(p.join(context.root, 'build_config.yaml')).readAsStringSync(),
  );
  final core =
      '${(config as YamlMap)['core_name'] ?? 'FlClashCore'}${spec.extension}';
  return Task('check that $core pins the ${spec.library} beside it', () async {
    final bundle = switch (context.os) {
      ReleaseOs.windows => windowsBundlePath(context),
      ReleaseOs.macos => p.join(macosAppPath(context), 'Contents', 'MacOS'),
      ReleaseOs.linux => linuxBundlePath(context),
      ReleaseOs.android => throw StateError(
        'Android packages do not pin tsnet',
      ),
    };
    final hash = unpinnedHash(
      core: File(p.join(bundle, core)).readAsBytesSync(),
      library: File(p.join(bundle, spec.library)).readAsBytesSync(),
    );
    if (hash != null) {
      throw PackageError(
        '$core in $bundle does not pin ${spec.library} (sha256 $hash); '
        'the library was rebuilt or re-signed after the Core',
      );
    }
  });
}

/// The library's SHA-256 when [core] does not carry it, else null.
String? unpinnedHash({required List<int> core, required List<int> library}) {
  final hash = sha256.convert(library).toString();
  return latin1.decode(core).contains(hash) ? null : hash;
}
