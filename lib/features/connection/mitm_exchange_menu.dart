import 'dart:convert';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/mitm_body.dart';
import 'package:fl_clash/common/mitm_export.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/providers/mitm.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Copies or exports a request. A list knows only a summary of each request,
/// so [load] reads the rest when an item is picked.
List<PopupMenuItem> mitmExchangeMenuItems(
  BuildContext context,
  WidgetRef ref, {
  required String url,
  required bool pending,
  required int status,
  required int responseSize,
  required Future<MitmExchange?> Function() load,
}) {
  final appLocalizations = context.appLocalizations;
  Future<void> withExchange(
    Future<void> Function(MitmExchange exchange) action,
  ) async {
    final exchange = await globalState.safeRun(load);
    if (exchange == null) {
      dialogs.showBanner(currentAppLocalizations.httpRequestCleared);
      return;
    }
    await action(exchange);
  }

  return [
    PopupMenuItem(
      glyph: AppGlyphs.link,
      label: appLocalizations.copyLink,
      onPressed: () => dialogs.copy(url),
    ),
    PopupMenuItem(
      glyph: AppGlyphs.code,
      label: appLocalizations.copyAsCurl,
      onPressed: () => withExchange((exchange) => _copyCurl(ref, exchange)),
    ),
    PopupMenuItem(
      glyph: AppGlyphs.copy,
      label: appLocalizations.copyRequest,
      onPressed: () => withExchange(
        (exchange) => _copyRaw(
          ref,
          exchange,
          appLocalizations.copyRequest,
          response: false,
          format: mitmRawRequest,
        ),
      ),
    ),
    if (status != 0)
      PopupMenuItem(
        glyph: AppGlyphs.copy,
        label: appLocalizations.copyResponse,
        onPressed: () => withExchange(
          (exchange) => _copyRaw(
            ref,
            exchange,
            appLocalizations.copyResponse,
            response: true,
            format: mitmRawResponse,
          ),
        ),
      ),
    if (!pending && responseSize > 0)
      PopupMenuItem(
        glyph: AppGlyphs.copy,
        label: appLocalizations.copyResponseBody,
        onPressed: () =>
            withExchange((exchange) => _copyResponseBody(ref, exchange)),
      ),
    PopupMenuItem(
      glyph: AppGlyphs.export,
      label: appLocalizations.exportHar,
      onPressed: () => withExchange((exchange) => _exportHar(ref, exchange)),
    ),
  ];
}

Future<bool> _warned(WidgetRef ref, String action) async {
  if (ref.read(mitmExportWarnedProvider)) {
    return true;
  }
  final appLocalizations = currentAppLocalizations;
  final accepted = await dialogs.showMessage(
    title: appLocalizations.httpExportPrivateTitle,
    message: TextSpan(text: appLocalizations.httpExportPrivate),
    confirmText: action,
  );
  if (accepted != true) {
    return false;
  }
  ref.read(mitmExportWarnedProvider.notifier).accept();
  return true;
}

Future<MitmBody?> _body(WidgetRef ref, MitmExchange exchange, bool response) {
  final size = response ? exchange.responseSize : exchange.requestSize;
  if (size == 0 || exchange.pending) {
    return Future.value();
  }
  return ref
      .read(coreHandlerProvider)
      .getMitmBody(exchange.id, response: response);
}

Future<void> _copyCurl(WidgetRef ref, MitmExchange exchange) async {
  if (!await _warned(ref, currentAppLocalizations.copyAsCurl)) {
    return;
  }
  await globalState.safeRun(() async {
    final body = await _body(ref, exchange, false);
    await dialogs.copy(await compute(_curl, (exchange, body)));
  }, title: currentAppLocalizations.copyAsCurl);
}

String _curl((MitmExchange, MitmBody?) input) => mitmCurl(input.$1, input.$2);

Future<void> _copyRaw(
  WidgetRef ref,
  MitmExchange exchange,
  String title, {
  required bool response,
  required String Function((MitmExchange, MitmBody?)) format,
}) async {
  if (!await _warned(ref, title)) {
    return;
  }
  await globalState.safeRun(() async {
    final body = await _body(ref, exchange, response);
    await dialogs.copy(await compute(format, (exchange, body)));
  }, title: title);
}

Future<void> _copyResponseBody(WidgetRef ref, MitmExchange exchange) async {
  final title = currentAppLocalizations.copyResponseBody;
  if (!await _warned(ref, title)) {
    return;
  }
  await globalState.safeRun(() async {
    final body = await _body(ref, exchange, true);
    if (body == null) {
      return;
    }
    await dialogs.copy(await compute(mitmBodyCopyText, body));
  }, title: title);
}

Future<void> _exportHar(WidgetRef ref, MitmExchange exchange) async {
  final appLocalizations = currentAppLocalizations;
  if (!await _warned(ref, appLocalizations.exportHar)) {
    return;
  }
  await globalState.safeRun(() async {
    final (request, response) = await (
      _body(ref, exchange, false),
      _body(ref, exchange, true),
    ).wait;
    final har = await compute(mitmHar, (
      exchange,
      request,
      response,
      globalState.packageInfo.version,
    ));
    final host = Uri.tryParse(exchange.url)?.host ?? '';
    final saved = await picker.saveFile(
      '${host.isEmpty ? appName : host}-${exchange.id}.har',
      utf8.encode(har),
    );
    if (saved != null) {
      dialogs.showBanner(appLocalizations.exportSuccess);
    }
  }, title: appLocalizations.exportHar);
}
