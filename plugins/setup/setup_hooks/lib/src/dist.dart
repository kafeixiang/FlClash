import 'dart:convert';
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import 'error.dart';
import 'options.dart';
import 'target.dart';
import 'util.dart';

final _log = Logger('dist');

/// The deployment target of macos/Runner.xcodeproj, for everything the Core loads.
const macosDeploymentTarget = '12.0';

class Placed {
  const Placed({
    required this.core,
    required this.library,
    required this.files,
    required this.directories,
    required this.changed,
  });

  final String core;
  final String library;

  /// What the build read, by the names it used.
  final List<String> files;
  final List<String> directories;

  final bool changed;
}

/// Builds the Core and the Tailscale library it pins with Concord's
/// `xtask dist`, and puts both in the target's output directory.
class Dist {
  Dist({
    required this.rootDir,
    required this.config,
    this.run = runCommandStream,
    this.sdkRoot = macosSdkRoot,
  });

  final String rootDir;
  final BuildConfig config;
  final StreamedCommand run;
  final String Function() sdkRoot;

  String get _cacheDir => p.join(rootDir, '.dart_tool', 'setup_build_cache');

  /// Cargo decides what is stale, so this runs on every call; an unchanged
  /// build leaves both files and their times alone.
  Future<Placed> build(Target target) async {
    final out = p.join(_cacheDir, 'dist', target.key);
    final plist = target.os == OS.macOS ? _infoPlist() : null;
    _log.info('Building the Core: $target');
    await run(
      'cargo',
      [
        'run',
        '--locked',
        '-p',
        'xtask',
        '--',
        'dist',
        '--target',
        target.triple,
        '--out',
        out,
        '--remap',
        '$rootDir=.',
        if (plist != null) ...['--macos-info-plist', plist],
      ],
      workingDirectory: p.join(rootDir, config.concordDir),
      environment: {
        'CONCORD_PRODUCT_NAME': config.productName,
        if (target.os == OS.macOS) ...{
          'SDKROOT': sdkRoot(),
          'MACOSX_DEPLOYMENT_TARGET': macosDeploymentTarget,
        },
      },
    );

    final manifest = DistManifest.read(p.join(out, 'dist.json'));
    final destDir = p.join(rootDir, config.outputDir, target.key);
    final core = p.join(
      destDir,
      '${config.coreName}${target.executableExtension}',
    );
    final library = p.join(destDir, manifest.library.file);
    final changed = [
      await place(p.join(out, manifest.core.file), core, manifest.core.sha256),
      await place(
        p.join(out, manifest.library.file),
        library,
        manifest.library.sha256,
      ),
    ].contains(true);
    return Placed(
      core: core,
      library: library,
      files: manifest.files,
      directories: manifest.directories,
      changed: changed,
    );
  }

  /// Rewritten only when the bundle id changes, as the Core relinks on its time.
  String _infoPlist() {
    final file = File(p.join(_cacheDir, 'core-info.plist'));
    final content = coreInfoPlist(config.coreBundleId);
    if (!file.existsSync() || file.readAsStringSync() != content) {
      ensureDir(file.parent.path);
      file.writeAsStringSync(content, flush: true);
    }
    return file.path;
  }
}

Future<bool> place(String from, String to, String sha256) async {
  if (File(to).existsSync() && await calcSha256(to) == sha256) return false;
  copyFile(from, to);
  _log.info('Placed: $to');
  return true;
}

typedef DistFile = ({String file, String sha256});

class DistManifest {
  const DistManifest({
    required this.core,
    required this.library,
    required this.files,
    required this.directories,
  });

  final DistFile core;
  final DistFile library;
  final List<String> files;
  final List<String> directories;

  static DistManifest read(String path) {
    final Object? json;
    try {
      json = jsonDecode(File(path).readAsStringSync());
    } on FormatException catch (error) {
      throw BuildException('$path is not JSON: ${error.message}');
    }
    if (json case {
      'schema': 1,
      'core': {'file': final String coreFile, 'sha256': final String coreSha},
      'tsnet': {
        'file': final String libraryFile,
        'sha256': final String librarySha,
      },
      'inputs': {
        'files': final List<Object?> files,
        'directories': final List<Object?> directories,
      },
    } when [...files, ...directories].every((name) => name is String)) {
      return DistManifest(
        core: (file: coreFile, sha256: coreSha),
        library: (file: libraryFile, sha256: librarySha),
        files: files.cast<String>(),
        directories: directories.cast<String>(),
      );
    }
    throw BuildException('$path is not a schema 1 dist manifest');
  }
}

/// A non-root Core sees other sockets on macOS 27 only under a dotted id.
String coreInfoPlist(String bundleId) {
  if (!RegExp(r'^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$').hasMatch(bundleId)) {
    throw BuildException(
      'core_bundle_id must be a reverse-DNS name with a dot: $bundleId',
    );
  }
  return '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
\t<key>CFBundleIdentifier</key>
\t<string>$bundleId</string>
</dict>
</plist>
''';
}
