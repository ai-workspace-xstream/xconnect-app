import 'package:cupertino_ui/cupertino_ui.dart'
    show GlobalCupertinoLocalizations;
import 'package:flutter_localizations/flutter_localizations.dart'
    show GlobalWidgetsLocalizations;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xconnect/l10n/app_localizations.dart';
import 'package:xconnect/screens/settings_screen.dart';
import 'package:xconnect/utils/app_theme.dart';
import 'package:xconnect/utils/global_config.dart';
import 'package:xconnect/utils/native_bridge.dart';
import 'package:xconnect/utils/settings_tab_navigation.dart';
import 'package:xconnect/widgets/quota_notification_button.dart';
import 'package:xconnect/widgets/settings_category_card.dart';
import 'package:xconnect/widgets/settings_tab_bar.dart';

void main() {
  const back = ValueKey('settings-category-back');
  const categories = [
    (SettingsTabId.connection, 'settingsTabConnection', null),
    (SettingsTabId.dns, 'settingsTabDns', 'directDnsConfig'),
    (SettingsTabId.routing, 'settingsTabRouting', 'trafficModeTitle'),
    (SettingsTabId.transport, 'settingsTabTransport', 'xhttpAdvancedTitle'),
    (SettingsTabId.system, 'settingsTabSystem', 'importConfig'),
    (SettingsTabId.notifications, 'notifications', 'quotaReminders'),
  ];

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GlobalState.settingsTabRequest.value = null;
  });

  Future<void> openSettings(
    WidgetTester tester, {
    required Locale locale,
    required Size size,
    required ThemeData theme,
    double textScale = 1,
  }) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        locale: locale,
        supportedLocales: const [Locale('en'), Locale('zh')],
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
          ),
          child: child!,
        ),
        home: Scaffold(
          body: SettingsScreen(
            showCategoryCards: true,
            readTunnelStatus: () async => const PacketTunnelStatus(
              status: 'disconnected',
              utunInterfaces: [],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('six cards open their settings and return to the two-column grid',
      (tester) async {
    await openSettings(
      tester,
      locale: const Locale('zh'),
      size: const Size(390, 700),
      theme: AppTheme.lightTheme,
    );
    final l10n = tester.element(find.byType(SettingsScreen)).l10n;
    expect(find.byType(SettingsCategoryCard), findsNWidgets(6));
    expect(find.byType(SettingsTabBar), findsNothing);
    final connection = find.byKey(const ValueKey(SettingsTabId.connection));
    final dns = find.byKey(const ValueKey(SettingsTabId.dns));
    expect(tester.getTopLeft(connection).dy, tester.getTopLeft(dns).dy);
    expect(
        tester.getTopLeft(connection).dx, lessThan(tester.getTopLeft(dns).dx));

    for (final (id, title, setting) in categories) {
      final card = find.byKey(ValueKey(id));
      await tester.ensureVisible(card);
      await tester.tap(card);
      await tester.pumpAndSettle();
      expect(find.text(l10n.get(title)), findsWidgets);
      expect(find.byType(SettingsCategoryCard), findsNothing);
      if (setting != null) expect(find.text(l10n.get(setting)), findsOneWidget);
      if (id == SettingsTabId.connection) {
        expect(find.byIcon(Icons.vpn_key), findsOneWidget);
      }
      await tester.tap(find.byKey(back));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsCategoryCard), findsNWidgets(6));
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'mobile deep link opens the existing panel and keeps saved settings',
      (tester) async {
    GlobalState.settingsTabRequest.value =
        const SettingsTabRequest(id: SettingsTabId.notifications);
    await openSettings(
      tester,
      locale: const Locale('en'),
      size: const Size(320, 480),
      theme: AppTheme.darkTheme,
      textScale: 1.5,
    );
    expect(GlobalState.settingsTabRequest.value, isNull);
    expect(find.byType(QuotaNotificationPanel), findsOneWidget);
    final toggle = find.byType(SwitchListTile);
    final initial = tester.widget<SwitchListTile>(toggle).value;
    final prefs = await SharedPreferences.getInstance();
    final switchControl = find.descendant(
      of: toggle,
      matching: find.byType(Switch),
    );
    await tester.ensureVisible(switchControl);
    await tester.pumpAndSettle();
    await tester.tap(switchControl);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggle).value, !initial);
    expect(prefs.getBool('notifications.quota.enabled'), !initial);

    await tester.ensureVisible(find.byKey(back));
    await tester.tap(find.byKey(back));
    await tester.pumpAndSettle();
    final notifications =
        find.byKey(const ValueKey(SettingsTabId.notifications));
    await tester.scrollUntilVisible(notifications, 140);
    expect(find.text('System Settings'), findsOneWidget);
    await tester.ensureVisible(notifications);
    await tester.pumpAndSettle();
    await tester.tap(notifications.hitTestable());
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggle).value, !initial);
    await tester.ensureVisible(switchControl);
    await tester.pumpAndSettle();
    await tester.tap(switchControl);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
