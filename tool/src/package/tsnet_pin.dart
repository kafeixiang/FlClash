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

/// Every desktop Core pins the library beside it. The macOS bundle is found
/// once flutter has built it.
String Function()? pinnedBundlePath(PackageContext context) =>
    switch (context.os) {
      ReleaseOs.linux => () => linuxBundlePath(context),
      ReleaseOs.windows => () => windowsBundlePath(context),
      ReleaseOs.macos => () => p.join(
        macosAppPath(context),
        'Contents',
        'MacOS',
      ),
      _ => null,
    };

Task verifyTsnetPin(
  String root,
  String Function() bundlePath, {
  required ReleaseOs os,
}) {
  final config = loadYaml(
    File(p.join(root, 'build_config.yaml')).readAsStringSync(),
  );
  final core =
      '${(config as YamlMap)['core_name'] ?? 'FlClashCore'}${os == ReleaseOs.windows ? '.exe' : ''}';
  final library = switch (os) {
    ReleaseOs.windows => 'concord_tsnet.dll',
    ReleaseOs.macos => 'libconcord_tsnet.dylib',
    _ => 'libconcord_tsnet.so',
  };
  return Task('check that $core pins the $library beside it', () async {
    final bundle = bundlePath();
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
