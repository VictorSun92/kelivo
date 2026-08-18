import 'package:flutter_test/flutter_test.dart';

import 'package:Kelivo/core/database/business_preferences.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/fork_local/provider_allowlist.dart';

import '../support/business_test_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late BusinessTestHarness harness;

  setUp(() async => harness = await createBusinessTestHarness());

  Future<SettingsProvider> launch() async {
    final settings = SettingsProvider(BusinessPreferences(harness.repository));
    addTearDown(settings.dispose);
    await settings.loaded;
    return settings;
  }

  test('first launch lists only the allowlist and seeds no provider', () async {
    final settings = await launch();

    expect(
      settings.providersOrder,
      unorderedEquals(kForkBuiltInProviderAllowlist),
    );
    expect(settings.providerConfigs, isEmpty);
  });

  test('a deleted Sean AI stays deleted after a restart', () async {
    final settings = await launch();
    await settings.setProviderConfig(
      'Sean AI',
      ProviderConfig.defaultsFor('Sean AI'),
    );
    expect((await launch()).providerConfigs, contains('Sean AI'));

    await settings.removeProviderConfig('Sean AI');

    final restarted = await launch();
    expect(restarted.providerConfigs, isNot(contains('Sean AI')));
    expect(restarted.providersOrder, isNot(contains('Sean AI')));
  });
}
