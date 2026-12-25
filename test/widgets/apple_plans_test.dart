import 'dart:convert';
import 'package:cupertino_ui/cupertino_ui.dart'
    show GlobalCupertinoLocalizations;
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart'
    show GlobalWidgetsLocalizations;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xconnect/l10n/app_localizations.dart';
import 'package:xconnect/services/apple_store.dart';
import 'package:xconnect/services/session/session_manager.dart';
import 'package:xconnect/utils/app_theme.dart';
import 'package:xconnect/widgets/apple_plans.dart';

const _testAccountToken = '01234567-1234-1234-1234-123456789abc';
const _plusProductId = 'plus.svc.xconnect.plus.monthly';

MockClient _mockAppleBackend(List<String> httpCalls) {
  return MockClient((req) async {
    httpCalls.add('${req.method} ${req.url.path}');
    if (req.method == 'GET' && req.url.path == '/api/account/apple/catalog') {
      return http.Response(
        jsonEncode({
          'appAccountToken': _testAccountToken,
          'products': [
            {
              'productId': 'plus.svc.xconnect.plusgo.monthly',
              'planId': 'PLUS',
            },
            {
              'productId': _plusProductId,
              'planId': 'PLUS-MONTHLY-2026',
            },
            {
              'productId': 'plus.svc.xconnect.pro.monthly',
              'planId': 'PRO-MONTHLY-V2',
            },
          ],
        }),
        200,
      );
    }
    if (req.method == 'POST' && req.url.path == '/api/account/apple/sync') {
      return http.Response('{"ok":true}', 200);
    }
    return http.Response('not found', 404);
  });
}

Widget _wrap(
  Widget child, {
  Locale locale = const Locale('zh'),
  ThemeData? theme,
}) {
  return MaterialApp(
    locale: locale,
    supportedLocales: const [Locale('en'), Locale('zh')],
    localizationsDelegates: const [
      AppLocalizations.delegate,
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    theme: theme ?? AppTheme.lightTheme,
    home: Scaffold(body: SingleChildScrollView(child: child)),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('ApplePlans is expanded by default and collapses on header tap',
      (tester) async {
    await tester.pumpWidget(_wrap(ApplePlans(onSynced: () {})));
    await tester.pumpAndSettle();

    expect(find.text('订阅'), findsOneWidget);
    expect(find.text('会员订阅'), findsNothing);
    expect(find.byIcon(Icons.expand_less), findsOneWidget);
    expect(find.textContaining('账号会话已失效'), findsOneWidget);

    await tester.tap(find.text('订阅'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.expand_more), findsOneWidget);
    expect(find.textContaining('账号会话已失效'), findsNothing);

    await tester.tap(find.text('订阅'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.expand_less), findsOneWidget);
    expect(find.textContaining('账号会话已失效'), findsOneWidget);
  });

  test('auto-renew notice covers Guideline 3.1.2(c) in both locales', () {
    final zh = AppLocalizations(const Locale('zh'));
    final en = AppLocalizations(const Locale('en'));
    expect(zh.get('applePlansTitle'), '订阅');
    expect(en.get('applePlansTitle'), 'Subscription');
    expect(zh.get('appleAutoRenewNotice'), contains('24 小时'));
    expect(zh.get('appleAutoRenewNotice'), contains('Apple 账户扣费'));
    expect(en.get('appleAutoRenewNotice'), contains('24 hours'));
    expect(en.get('appleAutoRenewNotice'), contains('Apple Account'));
  });

  testWidgets(
      'China storefront blocks new purchase but syncs unfinished transactions and allows restore',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      'session.baseUrl': SessionManager.defaultWorkspaceEndpoint,
      'session.token': 'test-token',
      'session.username': 'tester@example.com',
    });
    await SessionManager.instance.init();
    final calls = <String>[];
    final httpCalls = <String>[];
    var syncedCount = 0;
    var pendingUnfinished = true;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(AppleStore.channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'storefront':
          return 'CHN';
        case 'unfinished':
          if (!pendingUnfinished) return <Map<String, String>>[];
          pendingUnfinished = false;
          return [
            {'id': 'tx-pending-1', 'jws': 'pending.payload.sig'}
          ];
        case 'restore':
          return [
            {'id': 'tx-existing-1', 'jws': 'existing.payload.sig'}
          ];
        case 'finish':
          return true;
        case 'purchase':
          fail('China storefront must never initiate a new purchase');
        case 'products':
          fail('China storefront must not load purchasable product cards');
        default:
          return null;
      }
    });
    addTearDown(() async {
      ApplePlans.resetReconciledCacheForTesting();
      messenger.setMockMethodCallHandler(AppleStore.channel, null);
      SharedPreferences.setMockInitialValues({});
      await SessionManager.instance.init();
    });

    await tester.pumpWidget(
      _wrap(
        ApplePlans(
          client: _mockAppleBackend(httpCalls),
          onSynced: () => syncedCount++,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 1. Startup flushed pending unfinished transaction while blocking purchase.
    expect(calls, containsAllInOrder(['storefront', 'unfinished', 'finish']));
    expect(
      httpCalls,
      containsAllInOrder([
        'GET /api/account/apple/catalog',
        'POST /api/account/apple/sync',
      ]),
    );
    expect(syncedCount, 1);
    expect(find.textContaining('中国大陆地区 Apple 账户'), findsOneWidget);
    expect(find.text('重新检测 Apple 账户地区'), findsOneWidget);
    expect(find.text('恢复购买'), findsOneWidget);
    expect(find.text('管理订阅'), findsOneWidget);
    expect(find.textContaining('立即订阅'), findsNothing);
    expect(calls, isNot(contains('purchase')));

    // 2. StoreKit Transaction.updates still flushes pending unfinished tx on CHN.
    pendingUnfinished = true;
    await messenger.handlePlatformMessage(
      AppleStore.channel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('updated'),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(calls.where((m) => m == 'unfinished').length, 2);
    expect(syncedCount, 2);
    expect(calls, isNot(contains('purchase')));

    // 3. Manual Restore purchases recovers existing entitlement on CHN.
    await tester.tap(find.text('恢复购买'));
    await tester.pumpAndSettle();
    expect(calls, contains('restore'));
    expect(syncedCount, 3);
    expect(find.textContaining('购买已同步'), findsOneWidget);
    expect(find.textContaining('中国大陆地区 Apple 账户'), findsOneWidget);
    expect(calls, isNot(contains('purchase')));
    expect(find.textContaining('立即订阅'), findsNothing);
  });

  testWidgets(
      'Allowed storefront (USA) loads products and enables purchase alongside unfinished sync',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      'session.baseUrl': SessionManager.defaultWorkspaceEndpoint,
      'session.token': 'test-token',
      'session.username': 'tester@example.com',
    });
    await SessionManager.instance.init();
    final calls = <String>[];
    final httpCalls = <String>[];
    var syncedCount = 0;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(AppleStore.channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'storefront':
          return 'USA';
        case 'unfinished':
          return [
            {'id': 'tx-pending-usa', 'jws': 'pending.usa.sig'}
          ];
        case 'finish':
          return true;
        case 'products':
          return [
            {
              'id': _plusProductId,
              'name': 'XConnect Plus',
              'price': '\$5.99',
              'description': '60 GB monthly',
              'active': 'false',
              'foreignBound': 'false',
            }
          ];
        default:
          return null;
      }
    });
    addTearDown(() async {
      ApplePlans.resetReconciledCacheForTesting();
      messenger.setMockMethodCallHandler(AppleStore.channel, null);
      SharedPreferences.setMockInitialValues({});
      await SessionManager.instance.init();
    });

    await tester.pumpWidget(
      _wrap(
        ApplePlans(
          client: _mockAppleBackend(httpCalls),
          onSynced: () => syncedCount++,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      calls,
      containsAllInOrder(['storefront', 'unfinished', 'finish', 'products']),
    );
    expect(syncedCount, 1);
    expect(find.textContaining('中国大陆地区 Apple 账户'), findsNothing);
    expect(find.text('XConnect Plus'), findsOneWidget);
    expect(find.textContaining('立即订阅'), findsOneWidget);
  });

  testWidgets(
      'Already-finished active entitlement syncs silently and resume rechecks storefront from CHN to USA',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      'session.baseUrl': SessionManager.defaultWorkspaceEndpoint,
      'session.token': 'test-token',
      'session.username': 'tester@example.com',
    });
    await SessionManager.instance.init();
    var storefront = 'CHN';
    final calls = <String>[];
    final httpCalls = <String>[];
    var syncedCount = 0;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(AppleStore.channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'storefront':
          return storefront;
        case 'unfinished':
          return [
            {
              'id': 'tx-active-1',
              'jws': 'active.payload.sig',
              'alreadyFinished': 'true',
            }
          ];
        case 'finish':
          fail('alreadyFinished entitlement must not invoke finish');
        case 'products':
          return [
            {
              'id': _plusProductId,
              'name': 'XConnect Plus',
              'price': '\$5.99',
              'description': '60 GB monthly',
              'active': 'true',
              'foreignBound': 'false',
            }
          ];
        default:
          return null;
      }
    });
    addTearDown(() async {
      ApplePlans.resetReconciledCacheForTesting();
      messenger.setMockMethodCallHandler(AppleStore.channel, null);
      SharedPreferences.setMockInitialValues({});
      await SessionManager.instance.init();
    });

    await tester.pumpWidget(
      _wrap(
        ApplePlans(
          client: _mockAppleBackend(httpCalls),
          onSynced: () => syncedCount++,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
        httpCalls.where((c) => c == 'POST /api/account/apple/sync').length, 1);
    expect(syncedCount, 1);
    expect(find.textContaining('购买已同步'), findsNothing);
    expect(find.textContaining('中国大陆地区 Apple 账户'), findsOneWidget);

    // Simulate user switching App Store to Global (USA) in Settings and returning.
    storefront = 'USA';
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();

    expect(find.textContaining('中国大陆地区 Apple 账户'), findsNothing);
    expect(find.text('XConnect Plus'), findsOneWidget);
    // Already-finished tx was already reconciled, so no duplicate sync POST.
    expect(
        httpCalls.where((c) => c == 'POST /api/account/apple/sync').length, 1);
  });

  testWidgets('dark mode Recommended badge pairs xc.onInk on xc.ink',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      'session.baseUrl': SessionManager.defaultWorkspaceEndpoint,
      'session.token': 'test-token',
      'session.username': 'tester@example.com',
    });
    await SessionManager.instance.init();
    final httpCalls = <String>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(AppleStore.channel, (call) async {
      switch (call.method) {
        case 'storefront':
          return 'USA';
        case 'unfinished':
          return [];
        case 'entitlements':
          return [];
        case 'products':
          return [
            {
              'id': 'plus.svc.xconnect.pro.monthly',
              'name': 'XConnect Pro',
              'price': '\$9.99',
              'description': '200 GB monthly',
              'active': 'false',
              'foreignBound': 'false',
            }
          ];
        default:
          return null;
      }
    });
    addTearDown(() async {
      ApplePlans.resetReconciledCacheForTesting();
      messenger.setMockMethodCallHandler(AppleStore.channel, null);
      SharedPreferences.setMockInitialValues({});
      await SessionManager.instance.init();
    });

    await tester.pumpWidget(
      _wrap(
        ApplePlans(client: _mockAppleBackend(httpCalls), onSynced: () {}),
        theme: AppTheme.darkTheme,
      ),
    );
    await tester.pumpAndSettle();

    final badgeText = tester.widget<Text>(find.text('推荐'));
    expect(badgeText.style?.color, XConnectColors.dark.onInk);

    final badgeContainer = tester.widget<Container>(
      find.ancestor(
        of: find.text('推荐'),
        matching: find.byType(Container),
      ).first,
    );
    final decoration = badgeContainer.decoration as BoxDecoration;
    expect(decoration.color, XConnectColors.dark.ink);
    expect(decoration.color, const Color(0xFF3E658E));
  });
}
