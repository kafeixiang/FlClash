import 'package:fl_clash/models/models.dart';

Map<String, String> mitmAttachments(MitmModule module) => {
  if (!module.isRemote)
    for (final MapEntry(:key, :value) in module.resources.entries)
      if (!isMitmResourceUrl(key) && !key.startsWith(mitmInlineResource))
        key: value,
};

/// The prefix of a resource key a module writes inline.
const mitmInlineResource = 'inline:';

bool isMitmResourceUrl(String text) =>
    RegExp(r'^https?://', caseSensitive: false).hasMatch(text);
