import 'package:fl_clash/common/service_probe.dart' show routedOutbound;
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/ip_quality.dart';
import 'package:fl_clash/providers/outbound_ip.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/providers/routed_probe.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/views/dashboard/dashboard.dart';
import 'package:fl_clash/views/dashboard/layout.dart';
import 'package:fl_clash/views/dashboard/status_style.dart';
import 'package:fl_clash/views/dashboard/widgets/current_outbound.dart';
import 'package:fl_clash/views/dashboard/widgets/current_outbound_toggle.dart';
import 'package:fl_clash/views/dashboard/widgets/run_status.dart';
import 'package:fl_clash/views/dashboard/widgets/status_card.dart';
import 'package:fl_clash/views/profiles/profiles.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart';

import '../../helpers/glyph_finders.dart';
import '../../helpers/host_scaffold.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_profiles.dart';

const _profile = Profile(
  id: 1,
  label: 'Home',
  autoUpdateDuration: Duration.zero,
);
const _other = Profile(id: 2, label: 'Work', autoUpdateDuration: Duration.zero);

class _RecordingSetupAction extends SetupAction {
  final requests = <bool>[];

  @override
  Future<bool> setRunning(bool running, {bool initialize = false}) {
    requests.add(running);
    ref.read(runTimeProvider.notifier).value = running ? 1 : null;
    return Future.value(true);
  }
}

class _WatchedIps extends OutboundIpProbe {
  final watched = <String>[];

  @override
  RoutedProbeState<String, IpInfo> build() => const RoutedProbeState({});

  @override
  void watch(String target) => watched.add(target);

  @override
  void unwatch(String target) {}
}

Widget _card(DashboardDensity density) => HostScaffold(
  body: SizedBox(
    width: density.isDesktop ? 600 : 380,
    height: density.isDesktop ? 208 : null,
    child: DashboardDensityScope(
      density: density,
      scale: 1,
      child: const StatusCard(),
    ),
  ),
);

void main() {
  late ProviderContainer container;
  _WatchedIps? ips;
  late _RecordingSetupAction action;

  // Everything is seeded through overrides: reading an auto-dispose notifier
  // from a test leaves its dispose timer pending.
  ProviderContainer containerWith({
    List<Profile> profiles = const [_profile, _other],
    bool suspended = false,
    int? runTime,
    bool connected = false,
    StatusCardStyle style = StatusCardStyle.runTime,
  }) => ProviderContainer(
    overrides: [
      initProvider.overrideWithBuild((_, _) => true),
      if (connected)
        coreStatusProvider.overrideWithBuild((_, _) => CoreStatus.connected),
      runTimeProvider.overrideWithBuild((_, _) => runTime),
      profilesProvider.overrideWith(() => TestProfiles(profiles)),
      currentProfileIdProvider.overrideWithBuild(
        (_, _) => profiles.firstOrNull?.id,
      ),
      appSettingProvider.overrideWithBuild(
        (_, _) =>
            AppSettingProps(statusCardStyle: style, trafficStatistics: false),
      ),
      outboundIpProbeProvider.overrideWith(() => ips = _WatchedIps()),
      ipQualityProvider.overrideWith((_, _) async => throw StateError('')),
      setupActionProvider.overrideWith(() => action = _RecordingSetupAction()),
      suspendProvider.overrideWithValue(suspended),
    ],
  );

  setUp(() => ips = null);

  tearDown(() => container.dispose());

  Future<void> pumpCard(
    WidgetTester tester, {
    DashboardDensity density = DashboardDensity.mobile,
    bool reduceMotion = false,
  }) async {
    globalState.container = container;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MediaQuery(
          data: MediaQueryData.fromView(
            tester.view,
          ).copyWith(disableAnimations: reduceMotion),
          child: TestApp(locale: const Locale('en'), child: _card(density)),
        ),
      ),
    );
    await tester.pump();
  }

  Finder startButton() => find.descendant(
    of: find.byType(BloomStartToggle),
    matching: find.byType(PressRegion),
  );

  dynamic bloom(WidgetTester tester) => tester
      .widget<CustomPaint>(
        find
            .descendant(
              of: find.byType(BloomStartToggle),
              matching: find.byType(CustomPaint),
            )
            .first,
      )
      .painter;

  Color glyphColor(WidgetTester tester, Glyph glyph) =>
      tester.widget<GlyphIcon>(find.byGlyph(glyph)).color!;

  group('the run time card', () {
    testWidgets('names the profile and the mode and probes nothing', (
      tester,
    ) async {
      container = containerWith();
      await pumpCard(tester);

      expect(find.byType(RunStatusCard), findsOneWidget);
      expect(find.byType(CurrentOutboundCard), findsNothing);
      expect(find.text('Home'), findsOneWidget);
      expect(find.text('Rule'), findsOneWidget);
      expect(find.text('Not running'), findsOneWidget);
      expect(find.text('00:00:00'), findsOneWidget);
      expect(ips, isNull);
    });

    for (final density in DashboardDensity.values) {
      testWidgets('fits the ${density.name} dashboard', (tester) async {
        container = containerWith(runTime: 8076000);
        await pumpCard(tester, density: density);
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('02:14:36'), findsOneWidget);
        final card = tester.getRect(find.byType(RunStatusCard));
        final button = tester.getRect(find.byType(BloomStartToggle));
        expect(
          card.contains(button.inflate(button.width * 0.09).topRight),
          isTrue,
        );
      });
    }

    testWidgets('counts the run time in the tone of a running tunnel', (
      tester,
    ) async {
      container = containerWith();
      await pumpCard(tester);
      final context = tester.element(find.byType(RunStatusCard));
      Color? figureColor(String text) =>
          tester.widget<Text>(find.text(text)).style!.color;
      expect(figureColor('00:00:00'), context.colorScheme.onSurfaceVariant);

      container.read(runTimeProvider.notifier).value = 61000;
      await tester.pumpAndSettle();
      expect(figureColor('00:01:01'), context.colorScheme.onSurface);
      expect(find.text('Running'), findsOneWidget);
    });

    testWidgets('switches the outbound mode from its menu', (tester) async {
      container = containerWith();
      await pumpCard(tester);

      await tester.tap(find.text('Rule'));
      await tester.pumpAndSettle();
      expect(find.text('Global'), findsOneWidget);
      await tester.tap(find.text('Direct'));
      await tester.pumpAndSettle();

      expect(container.read(patchClashConfigProvider).mode, Mode.direct);
      expect(find.text('Direct'), findsOneWidget);
      expect(find.text('Rule'), findsNothing);
    });

    testWidgets('opens the profiles to switch from its profile', (
      tester,
    ) async {
      container = containerWith();
      await pumpCard(tester);
      expect(find.byGlyph(AppGlyphs.picker), findsNWidgets(2));

      await tester.tap(find.text('Home'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(find.byType(ProfilesView), findsOneWidget);
    });

    testWidgets('without a profile offers to add one and no mode', (
      tester,
    ) async {
      container = containerWith(profiles: const []);
      await pumpCard(tester);

      expect(find.text('Add profile'), findsOneWidget);
      expect(find.text('Rule'), findsNothing);
      expect(find.byGlyph(AppGlyphs.picker), findsNothing);
      expect(tester.widget<PressRegion>(startButton()).onTap, isNotNull);
    });
  });

  group('the blooming start button', () {
    testWidgets('is a bare circle until the tunnel starts, then blooms', (
      tester,
    ) async {
      container = containerWith(connected: true);
      await pumpCard(tester);
      final context = tester.element(find.byType(RunStatusCard));
      final colorScheme = context.colorScheme;

      expect(find.byTooltip('Start'), findsOneWidget);
      expect(
        (bloom(tester).cookie, bloom(tester).outer, bloom(tester).disc),
        (0.0, 0.0, 0.0),
      );
      expect(bloom(tester).color, colorScheme.primary);
      expect(glyphColor(tester, AppGlyphs.power), colorScheme.onPrimary);

      await tester.tap(startButton());
      expect(action.requests, [true]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      expect(bloom(tester).cookie, greaterThan(bloom(tester).inner));
      expect(bloom(tester).inner, greaterThan(bloom(tester).outer));
      expect(bloom(tester).outer, 0);

      await tester.pumpAndSettle();
      expect(find.byTooltip('Stop'), findsOneWidget);
      expect(
        (bloom(tester).cookie, bloom(tester).outer, bloom(tester).disc),
        (1.0, 1.0, 1.0),
      );
      expect(glyphColor(tester, AppGlyphs.power), colorScheme.primary);

      await tester.tap(startButton());
      expect(action.requests, [true, false]);
      await tester.pumpAndSettle();
      expect(bloom(tester).disc, 0);
    });

    testWidgets('opens at once with motion reduced', (tester) async {
      container = containerWith();
      await pumpCard(tester, reduceMotion: true);

      container.read(runTimeProvider.notifier).value = 1;
      await tester.pump();
      await tester.pump();

      expect(bloom(tester).outer, 1);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('a suspended tunnel shows the Wi-Fi off glyph on its disc', (
      tester,
    ) async {
      container = containerWith(suspended: true, runTime: 1);
      await pumpCard(tester);
      await tester.pumpAndSettle();

      final suspended = tester
          .element(find.byType(RunStatusCard))
          .appLocalizations
          .suspended;
      expect(find.byTooltip(suspended), findsOneWidget);
      expect(find.text(suspended), findsOneWidget);
      expect(find.byGlyph(AppGlyphs.wifiOff), findsOneWidget);
      expect(find.byGlyph(AppGlyphs.power), findsNothing);
    });
  });

  group('the status style', () {
    testWidgets('defaults to the exit address, which watches its probe', (
      tester,
    ) async {
      container = containerWith(style: StatusCardStyle.exitAddress);
      await pumpCard(tester);

      expect(find.byType(CurrentOutboundCard), findsOneWidget);
      expect(find.byType(RunStatusCard), findsNothing);
      expect(ips!.watched, [routedOutbound]);
      expect(
        const AppSettingProps().statusCardStyle,
        StatusCardStyle.exitAddress,
      );
    });

    Future<void> pumpDashboard(WidgetTester tester, Size size) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      container.read(viewSizeProvider.notifier).value = size;
      globalState.container = container;
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: TestApp(
            locale: const Locale('en'),
            child: DashboardView(
              platform: size.width > 1000
                  ? SupportPlatform.MacOS
                  : SupportPlatform.Android,
            ),
          ),
        ),
      );
      await tester.pump();
    }

    // The cards sway for as long as they are edited, so nothing settles.
    Future<void> settle(WidgetTester tester) async {
      for (var frame = 0; frame < 20; frame++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    for (final (layout, size) in const [
      ('the phone', Size(412, 1400)),
      ('the wide grid', Size(1220, 900)),
    ]) {
      testWidgets('turns over from its badge while $layout is edited', (
        tester,
      ) async {
        container = containerWith(style: StatusCardStyle.exitAddress);
        await pumpDashboard(tester, size);
        expect(find.byType(StatusStyleBadge), findsNothing);

        await tester.tap(find.byTooltip('Edit dashboard'));
        await settle(tester);
        await tester.tap(find.byTooltip('Replace Status'));
        await settle(tester);

        expect(
          container.read(appSettingProvider).statusCardStyle,
          StatusCardStyle.runTime,
        );
        expect(find.byType(RunStatusCard), findsOneWidget);
        expect(find.byType(CurrentOutboundCard), findsNothing);

        await tester.tap(find.byTooltip('Replace Status'));
        await settle(tester);
        expect(find.byType(CurrentOutboundCard), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
      });
    }
  });
}
