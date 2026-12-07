import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import 'util.dart';

final _log = Logger('artifact_set');

const artifactsDir = 'libclash';

const coreName = 'FlClashCore';
const helperName = 'FlClashHelperService';

const currentName = 'current';

/// On Windows the rename over [currentName] fails while an installer holds it
/// open (`MoveFileExW`, `MOVEFILE_REPLACE_EXISTING`), and the build is rerun.
Future<String> publishSet(String dir, Map<String, String> files) async {
  final names = files.keys.toList()..sort();
  final lines = <String>[];
  for (final name in names) {
    final source = files[name]!;
    final executable = File(source).statSync().mode & 0x49 != 0;
    lines.add('$name ${await calcSha256(source)} ${executable ? 'x' : '-'}');
  }
  final id = sha256
      .convert(utf8.encode(lines.join('\n')))
      .toString()
      .substring(0, 16);
  final set = Directory(p.join(dir, id));
  final current = File(p.join(dir, currentName));
  if (_published(current) == id &&
      names.every((name) => File(p.join(set.path, name)).existsSync())) {
    return set.path;
  }

  if (set.existsSync()) set.deleteSync(recursive: true);
  set.createSync(recursive: true);
  for (final name in names) {
    File(files[name]!).copySync(p.join(set.path, name));
  }
  final next = File(p.join(dir, '$currentName.$pid.tmp'))
    ..writeAsStringSync('$id\n', flush: true);
  next.renameSync(current.path);
  _log.info('Published: ${set.path}');

  for (final entity in Directory(dir).listSync()) {
    if (p.equals(entity.path, set.path) ||
        p.equals(entity.path, current.path)) {
      continue;
    }
    try {
      entity.deleteSync(recursive: true);
    } on FileSystemException catch (error) {
      _log.info('Left for the next publish: ${entity.path}: ${error.message}');
    }
  }
  return set.path;
}

String? publishedSet(String dir) {
  final id = _published(File(p.join(dir, currentName)));
  return id == null ? null : p.join(dir, id);
}

String? _published(File current) {
  try {
    final id = current.readAsStringSync().trim();
    return id.isEmpty ? null : id;
  } on FileSystemException {
    return null;
  }
}
