import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/business_preferences.dart';
import 'package:Kelivo/core/database/business_repository.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/fork_local/provider_allowlist.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase database;
  late BusinessRepository repository;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    database = AppDatabase(NativeDatabase.memory());
    repository = BusinessRepository(database);
  });

  tearDown(() => database.close());

  Future<SettingsProvider> launch() async {
    final settings = SettingsProvider(BusinessPreferences(repository));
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
