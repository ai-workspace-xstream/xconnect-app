import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xconnect/l10n/app_localizations.dart';
import 'package:xconnect/screens/login_screen.dart';
import 'package:xconnect/services/session/session_manager.dart';
import 'package:xconnect/services/sync/desktop_sync_service.dart';
import 'package:xconnect/services/sync/sync_state.dart';
import 'package:xconnect/utils/app_theme.dart';
import 'package:xconnect/utils/global_config.dart';
import 'package:xconnect/widgets/trial_countdown_card.dart';

void main() {
  testWidgets('account and sync cards expand and preserve their actions',
      (tester) async {
    final sync = DesktopSyncService.instance;
    final store = SyncStateStore.instance;
    final session = SessionManager.instance;
    final savedSummary = store.summary.value;
    final savedSync = sync.syncing.value;
    addTearDown(() async {
      sync.syncing.value = savedSync;
      store.summary.value = savedSummary;
      SharedPreferences.setMockInitialValues({});
      await session.init();
      await tester.binding.setSurfaceSize(null);
    });
    SharedPreferences.setMockInitialValues({
      'session.baseUrl': 'https://workspace.example',
      'session.username': 'member@example.com',
      'session.token': 'test-session',
    });
    await session.init();
    store.summary.value = const SyncSummary(
      nodeCount: 2,
      lastSuccessAt: null,
      lastError: null,
      nodeIds: 'first.example, second.example',
    );

    await tester.binding.setSurfaceSize(const Size(320, 550));
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.darkTheme.copyWith(platform: TargetPlatform.iOS),
        localizationsDelegates: const [AppLocalizations.delegate],
        home: const Scaffold(body: LoginScreen()),
      ),
    );
    await tester.pumpAndSettle();
    final l10n = tester.element(find.byType(LoginScreen)).l10n;
    final account = find.text('member@example.com');
    final endpoint = find.text('https://workspace.example');
    final workspace = find.text(l10n.get('desktopSync'));
    final nodes = find.text('first.example\nsecond.example');
    final syncAction = find.widgetWithText(ElevatedButton, l10n.get('syncNow'));

    expect(endpoint, findsNothing);
    expect(nodes, findsNothing);
    expect(syncAction, findsOneWidget);
    for (final (header, detail) in [(account, endpoint), (workspace, nodes)]) {
      await tester.tap(header);
      await tester.pumpAndSettle();
      expect(detail, findsOneWidget);
      await tester.tap(header);
      await tester.pumpAndSettle();
      expect(detail, findsNothing);
    }

    sync.syncing.value = true;
    await tester.pump();
    final busy =
        find.widgetWithText(ElevatedButton, l10n.get('syncInProgress'));
    expect(tester.widget<ElevatedButton>(busy).onPressed, isNull);
    sync.syncing.value = false;
    await tester.pumpAndSettle();
    expect(tester.widget<ElevatedButton>(syncAction).onPressed, isNotNull);

    store.recordTransientError(DesktopSyncService.sessionExpiredMessage);
    await tester.pumpAndSettle();
    expect(find.text(l10n.get('connectorSignInAgain')), findsOneWidget);
    expect(nodes, findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.iOS,
    TargetPlatform.linux,
    TargetPlatform.windows,
    TargetPlatform.android,
  ]) {
    testWidgets('connector actions share the same order on ${platform.name}',
        (tester) async {
      SharedPreferences.setMockInitialValues({
        'session.baseUrl': 'https://workspace.example',
        'session.username': 'member@example.com',
        'session.token': 'test-session',
      });
      final session = SessionManager.instance;
      final store = SyncStateStore.instance;
      final savedSummary = store.summary.value;
      final savedNode = GlobalState.activeNodeName.value;
      addTearDown(() async {
        store.summary.value = savedSummary;
        GlobalState.activeNodeName.value = savedNode;
        SharedPreferences.setMockInitialValues({});
        await session.init();
      });
      await session.init();
      GlobalState.activeNodeName.value = '';
      store.summary.value = const SyncSummary(
        nodeCount: 1,
        lastSuccessAt: null,
        lastError: null,
        nodeIds: 'first.example',
      );

      var importCalls = 0;
      var homeCalls = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.lightTheme.copyWith(platform: platform),
          localizationsDelegates: const [AppLocalizations.delegate],
          home: Scaffold(
            body: LoginScreen(
              onImport: () => importCalls++,
              onGoHome: () => homeCalls++,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final l10n = tester.element(find.byType(LoginScreen)).l10n;
      final import = find.text(l10n.get('onboardingImportConfig'));
      final home = find.text(l10n.get('connectorGoHomeToConnect'));
      final logout = find.text(l10n.get('logout'));
      expect(
          tester.getTopLeft(import).dy, lessThan(tester.getTopLeft(home).dy));
      expect(
          tester.getTopLeft(home).dy, lessThan(tester.getTopLeft(logout).dy));
      await tester.ensureVisible(import);
      await tester.tap(import);
      await tester.ensureVisible(home);
      await tester.tap(home);
      expect(importCalls, 1);
      expect(homeCalls, 1);

      GlobalState.activeNodeName.value = 'first';
      await tester.pumpAndSettle();
      expect(home, findsNothing);
      expect(import, findsOneWidget);
      expect(logout, findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('usage card starts expanded and can collapse without losing data',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        localizationsDelegates: const [AppLocalizations.delegate],
        home: const Scaffold(
          body: TrialCountdownCard(
            summary: null,
            usedBytes: 0,
            isLoading: true,
            collapsible: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final l10n = tester.element(find.byType(TrialCountdownCard)).l10n;
    final title = find.text(l10n.get('usageMonthly'));
    final body = find.text(l10n.get('usageLoading'));
    expect(body, findsOneWidget);
    await tester.tap(title);
    await tester.pumpAndSettle();
    expect(body, findsNothing);
    await tester.tap(title);
    await tester.pumpAndSettle();
    expect(body, findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
