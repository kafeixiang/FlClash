import 'package:fl_clash/bootstrap.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/pages/home.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/dashboard/dashboard.dart';
import 'package:fl_clash/views/navigation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/core_mocks.dart';
import 'helpers/test_app.dart';
import 'helpers/test_profiles.dart';

void main() {
  testWidgets(
    'resolveInitialViewSize reads platform view first and falls back to window props',
    (tester) async {
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      tester.view.physicalSize = const Size(2400, 1600);
      tester.view.devicePixelRatio = 2;
      expect(
        resolveInitialViewSize(const WindowProps(width: 900, height: 700)),
        const Size(1200, 800),
      );

      tester.view.physicalSize = Size.zero;
      expect(
        resolveInitialViewSize(const WindowProps(width: 900, height: 700)),
        const Size(900, 700),
      );

      expect(resolveInitialViewSize(const WindowProps()), Size.zero);
    },
  );

  testWidgets(
    'HomePage mounts DashboardView on frame 1 when seeded with resolved view size',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 880);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      navigationPort = navigation;
      addTearDown(() => navigationPort = null);

      final resolved = resolveInitialViewSize(const WindowProps());
      expect(resolved, const Size(1280, 880));

      final container = ProviderContainer(
        overrides: [
          coreHandlerProvider.overrideWithValue(coreMocks().controller),
          profilesProvider.overrideWith(TestProfiles.new),
        ],
      );
      addTearDown(container.dispose);
      globalState.container = container;
      container.read(viewSizeProvider.notifier).value = resolved;

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const TestApp(child: HomePage()),
        ),
      );

      expect(find.byType(DashboardView), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
    },
  );
}
