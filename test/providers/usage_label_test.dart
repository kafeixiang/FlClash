import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/plugins/app.dart';
import 'package:fl_clash/providers/usage.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Map<String, String?> labels;
  late List<String> asked;
  late ProviderContainer container;

  setUpAll(() => system.androidOverride = true);
  tearDownAll(() => system.androidOverride = null);

  setUp(() {
    labels = {};
    asked = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(App().methodChannel, (call) async {
          final name = (call.arguments as Map)['packageName'] as String;
          asked.add(name);
          return labels[name];
        });
    container = ProviderContainer();
  });

  tearDown(() {
    container.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(App().methodChannel, null);
  });

  Future<String?> label(String name) =>
      container.read(appLabelProvider(name).future);

  test('a label is shown trimmed', () async {
    labels['a'] = 'Mail';
    labels['b'] = '  Mail  ';

    expect(await label('a'), 'Mail');
    expect(await label('b'), 'Mail');
  });

  test('a label with nothing to show is no label, so the package name '
      'stands', () async {
    labels['empty'] = '';
    labels['blank'] = ' 　\n';

    expect(await label('empty'), isNull);
    expect(await label('blank'), isNull);
    expect(await label('removed'), isNull);
  });

  test('an empty app key is not asked about', () async {
    expect(await label(''), isNull);
    expect(asked, isEmpty);
  });
}
