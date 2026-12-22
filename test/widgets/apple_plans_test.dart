import 'package:cupertino_ui/cupertino_ui.dart'
    show GlobalCupertinoLocalizations;
import 'package:flutter_localizations/flutter_localizations.dart'
    show GlobalWidgetsLocalizations;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xconnect/l10n/app_localizations.dart';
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
}
