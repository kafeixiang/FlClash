import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/config/tailscale.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart';

import '../helpers/test_app.dart';

const _self = MeshPeer(
  id: 'self',
  name: 'mi-11',
  dnsName: 'mi-11-1.tail1234.ts.net',
  addrs: ['100.64.0.1'],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<ProviderContainer> pumpView(
    WidgetTester tester, {
    MeshStatus? status,
  }) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final container = ProviderContainer(
      overrides: [
        tailnetDefaultHostnameProvider.overrideWith((_) async => 'mi-11'),
        tailnetStatusProvider.overrideWith((_) => Stream.value(status)),
      ],
    );
    addTearDown(container.dispose);
    globalState.container = container;
    container
        .read(viewSizeProvider.notifier)
        .update((_) => const Size(800, 1600));

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const TestApp(
          locale: Locale('en'),
          child: TailscaleView(isAndroid: true),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return container;
  }

  String? hintOfDialog(WidgetTester tester) =>
      tester.widget<InputDialog>(find.byType(InputDialog)).hintText;

  testWidgets('an empty field says what leaving it empty means', (
    tester,
  ) async {
    final container = await pumpView(tester);
    const controlServer = 'Default: official Tailscale';
    const authKey = 'Optional, empty signs in by browser';

    for (final (title, text, hint) in [
      ('Device name', 'Default: mi-11', 'Default: mi-11'),
      ('Control server', controlServer, controlServer),
      ('Auth key', authKey, 'Optional'),
    ]) {
      expect(find.text(text), findsOneWidget);
      await tester.tap(find.text(title));
      await tester.pumpAndSettle();
      expect(hintOfDialog(tester), hint);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    }

    container
        .read(tailscaleSettingProvider.notifier)
        .update(
          (state) => state.copyWith(
            hostname: 'laptop',
            controlUrl: 'https://hs.example.com',
            authKey: 'secret',
          ),
        );
    await tester.pumpAndSettle();

    expect(find.text('laptop'), findsOneWidget);
    expect(find.text('https://hs.example.com'), findsOneWidget);
    expect(find.text('••••••••'), findsOneWidget);
    expect(find.textContaining('Default:'), findsNothing);
    expect(find.text(authKey), findsNothing);
  });

  testWidgets('a joined device shows the name the tailnet gave it, but not '
      'as the default of a name the user set', (tester) async {
    final container = await pumpView(
      tester,
      status: const MeshStatus(state: MeshState.running, own: _self),
    );
    expect(find.text('Default: mi-11-1'), findsOneWidget);

    container
        .read(tailscaleSettingProvider.notifier)
        .update((state) => state.copyWith(hostname: 'laptop'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Device name'));
    await tester.pumpAndSettle();

    expect(hintOfDialog(tester), 'Default: mi-11');
  });
}
