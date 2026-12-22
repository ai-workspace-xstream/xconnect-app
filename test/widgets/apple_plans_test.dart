import 'package:cupertino_ui/cupertino_ui.dart'
    show GlobalCupertinoLocalizations;
import 'package:flutter_localizations/flutter_localizations.dart'
    show GlobalWidgetsLocalizations;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xconnect/l10n/app_localizations.dart';
import 'package:xconnect/services/apple_store.dart';
import 'package:xconnect/services/session/session_manager.dart';
import 'package:xconnect/utils/app_theme.dart';
import 'package:xconnect/widgets/apple_plans.dart';

Widget _wrap(Widget child, {Locale locale = const Locale('zh')}) {
  return MaterialApp(
    locale: locale,
    supportedLocales: const [Locale('en'), Locale('zh')],
    localizationsDelegates: const [
      AppLocalizations.delegate,
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    theme: AppTheme.lightTheme,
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

  testWidgets('ApplePlans blocks China storefront and shows recheck guidance',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      'session.baseUrl': SessionManager.defaultWorkspaceEndpoint,
      'session.token': 'test-token',
      'session.username': 'tester@example.com',
    });
    await SessionManager.instance.init();
    final calls = <String>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(AppleStore.channel, (call) async {
      calls.add(call.method);
      if (call.method == 'storefront') return 'CHN';
      return null;
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(AppleStore.channel, null);
      SharedPreferences.setMockInitialValues({});
      await SessionManager.instance.init();
    });

    await tester.pumpWidget(_wrap(ApplePlans(onSynced: () {})));
    await tester.pumpAndSettle();

    expect(find.textContaining('中国大陆地区 Apple 账户'), findsOneWidget);
    expect(find.text('重新检测 Apple 账户地区'), findsOneWidget);
    expect(calls, contains('storefront'));
    expect(calls, isNot(contains('purchase')));
    expect(calls, isNot(contains('restore')));

    await tester.tap(find.text('重新检测 Apple 账户地区'));
    await tester.pumpAndSettle();
    expect(
        calls.where((m) => m == 'storefront').length, greaterThanOrEqualTo(2));
    expect(calls, isNot(contains('purchase')));
  });
}
