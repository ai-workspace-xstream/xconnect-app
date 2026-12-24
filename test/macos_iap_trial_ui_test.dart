import 'package:cupertino_ui/cupertino_ui.dart' as cui;
import 'package:flutter_localizations/flutter_localizations.dart'
    show GlobalWidgetsLocalizations;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xconnect/l10n/app_localizations.dart';
import 'package:xconnect/services/account_usage_service.dart';
import 'package:xconnect/services/subscription_guidance.dart';
import 'package:xconnect/utils/global_config.dart';
import 'package:xconnect/widgets/registration_guide_card.dart';
import 'package:xconnect/widgets/trial_countdown_card.dart';

void main() {
  group('SubscriptionGuidance 5-platform matrix', () {
    test('resolves store channels accurately', () {
      expect(
        SubscriptionGuidance.resolveChannel(
          isIOS: true,
          isMacOS: false,
          isAndroid: false,
          isWindows: false,
        ),
        StoreChannel.appleAppStore,
      );
      expect(
        SubscriptionGuidance.resolveChannel(
          isIOS: false,
          isMacOS: true,
          isAndroid: false,
          isWindows: false,
          appleIapEnabled: true,
        ),
        StoreChannel.appleAppStore,
      );
      expect(
        SubscriptionGuidance.resolveChannel(
          isIOS: false,
          isMacOS: true,
          isAndroid: false,
          isWindows: false,
          appleIapEnabled: false,
        ),
        StoreChannel.directDownload,
      );
      expect(
        SubscriptionGuidance.resolveChannel(
          isIOS: false,
          isMacOS: false,
          isAndroid: true,
          isWindows: false,
          googlePlayBillingEnabled: true,
        ),
        StoreChannel.googlePlay,
      );
      expect(
        SubscriptionGuidance.resolveChannel(
          isIOS: false,
          isMacOS: false,
          isAndroid: false,
          isWindows: true,
          msStoreIapEnabled: true,
        ),
        StoreChannel.microsoftStore,
      );
    });

    test('blocks external billing links in all store builds', () {
      expect(
        SubscriptionGuidance.allowsExternalPanelLinkFor(
          isIOS: true,
          isMacOS: false,
          isAndroid: false,
          isWindows: false,
          externalBillingAllowed: true,
        ),
        isFalse,
      );
      expect(
        SubscriptionGuidance.allowsExternalPanelLinkFor(
          isIOS: false,
          isMacOS: true,
          isAndroid: false,
          isWindows: false,
          appleIapEnabled: true,
        ),
        isFalse,
      );
      expect(
        SubscriptionGuidance.allowsExternalPanelLinkFor(
          isIOS: false,
          isMacOS: true,
          isAndroid: false,
          isWindows: false,
          appleIapEnabled: false,
        ),
        isTrue,
      );
      expect(
        SubscriptionGuidance.allowsExternalPanelLinkFor(
          isIOS: false,
          isMacOS: false,
          isAndroid: true,
          isWindows: false,
          googlePlayBillingEnabled: true,
          externalBillingAllowed: true,
        ),
        isFalse,
      );
      expect(
        SubscriptionGuidance.allowsExternalPanelLinkFor(
          isIOS: false,
          isMacOS: false,
          isAndroid: true,
          isWindows: false,
          googlePlayBillingEnabled: false,
          externalBillingAllowed: false,
        ),
        isFalse,
      );
      expect(
        SubscriptionGuidance.allowsExternalPanelLinkFor(
          isIOS: false,
          isMacOS: false,
          isAndroid: false,
          isWindows: true,
          msStoreIapEnabled: true,
        ),
        isFalse,
      );
      expect(
        SubscriptionGuidance.allowsExternalPanelLinkFor(
          isIOS: false,
          isMacOS: false,
          isAndroid: false,
          isWindows: true,
          msStoreIapEnabled: false,
        ),
        isTrue,
      );
      // Linux direct download
      expect(
        SubscriptionGuidance.allowsExternalPanelLinkFor(
          isIOS: false,
          isMacOS: false,
          isAndroid: false,
          isWindows: false,
        ),
        isTrue,
      );
    });
  });

  group('Quota formatting and countdown', () {
    test('uses decimal GB for sandbox trial and binary GiB otherwise', () {
      expect(formatQuotaBytes(5000000000, decimal: true), '5.00 GB');
      expect(formatQuotaBytes(1870000000, decimal: true), '1.87 GB');
      expect(formatQuotaBytes(5368709120, decimal: false), '5.00 GiB');
    });

    test('formats countdown across >24h, <24h, and expired', () {
      expect(
        formatCountdownLabel(const Duration(days: 5, hours: 3), zh: true),
        '剩余 5 天 3 小时',
      );
      expect(
        formatCountdownLabel(const Duration(hours: 4, minutes: 15), zh: true),
        '剩余 04:15',
      );
      expect(
        formatCountdownLabel(Duration.zero, zh: true),
        '已到期',
      );
    });
  });

  Widget wrap(Widget child, {Locale locale = const Locale('zh')}) {
    return MaterialApp(
      locale: locale,
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        cui.GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: const [Locale('en'), Locale('zh')],
      home: Scaffold(body: Center(child: child)),
    );
  }

  testWidgets('TrialCountdownCard renders active sandbox trial in decimal GB',
      (tester) async {
    final start = DateTime.utc(2026, 12, 24, 0, 0);
    final summary = AccountUsageSummary.fromJson({
      'accountUuid': 'u-1',
      'usedBytes': 1870000000,
      'includedQuotaBytes': 5000000000,
      'billingProfile': {'pricingRuleVersion': 'sandbox_trial:PRO-MONTHLY-V2'},
      'sandboxTrial': {
        'status': 'active',
        'startedAt': start.toIso8601String(),
        'expiresAt': start.add(const Duration(days: 3)).toIso8601String(),
        'quotaBytes': 5000000000,
        'usedBytes': 1870000000,
        'endReason': '',
      },
    });
    await tester.pumpWidget(
      wrap(
        TrialCountdownCard(
          summary: summary,
          usedBytes: 1870000000,
          nowOverride: start.add(const Duration(days: 1, hours: 5)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('1.87 GB / 5.00 GB'), findsOneWidget);
    expect(find.text('剩余 1 天 19 小时'), findsOneWidget);
    expect(find.text('试用中'), findsOneWidget);
    expect(
      find.text(
        '3 天或 5.00 GB（十进制 5,000,000,000 bytes）任一达到即清零剩余流量并暂停托管配置，开通订阅后恢复（不影响自建配置）。',
      ),
      findsOneWidget,
    );
  });

  testWidgets('TrialCountdownCard renders expired quota_exceeded with free self-hosted note',
      (tester) async {
    final start = DateTime.utc(2026, 12, 24, 0, 0);
    final summary = AccountUsageSummary.fromJson({
      'accountUuid': 'u-2',
      'usedBytes': 5000000000,
      'includedQuotaBytes': 5000000000,
      'billingProfile': {'pricingRuleVersion': 'sandbox_trial:PRO-MONTHLY-V2'},
      'sandboxTrial': {
        'status': 'expired',
        'startedAt': start.toIso8601String(),
        'expiresAt': start.add(const Duration(days: 3)).toIso8601String(),
        'quotaBytes': 5000000000,
        'usedBytes': 5000000000,
        'endReason': 'quota_exceeded',
      },
    });
    await tester.pumpWidget(
      wrap(
        TrialCountdownCard(
          summary: summary,
          usedBytes: 5000000000,
          nowOverride: start.add(const Duration(days: 2)),
          onImportSelfHosted: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('已结束'), findsOneWidget);
    expect(find.text('试用已结束（已满 5.00 GB）：剩余流量已清零，托管配置已暂停。'), findsOneWidget);
    expect(find.text('开通订阅后恢复托管配置与流量额度；自建配置不受影响，仍可免费使用。'), findsOneWidget);
  });

  testWidgets('RegistrationGuideCard keeps self-hosted import clickable',
      (tester) async {
    var registered = false;
    var imported = false;
    await tester.pumpWidget(
      wrap(
        RegistrationGuideCard(
          onStartRegister: () => registered = true,
          onImportSelfHosted: () => imported = true,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('前往网页注册'));
    await tester.tap(find.byIcon(Icons.add_link_rounded));
    expect(registered, isTrue);
    expect(imported, isTrue);
    expect(find.textContaining('切勿绑定中国大陆区商店账号'), findsOneWidget);
    expect(find.textContaining('5.00 GB（十进制 5,000,000,000 bytes）'), findsOneWidget);
    expect(find.textContaining('清零剩余流量并暂停托管配置'), findsOneWidget);
    expect(find.textContaining('开通订阅后恢复（不影响自建配置）'), findsOneWidget);
    expect(find.textContaining('accounts.svc.plus'), findsOneWidget);
  });

  testWidgets('TrialCountdownCard renders live countdown for paid 60 GiB Pro plan',
      (tester) async {
    final now = DateTime.utc(2026, 12, 24, 9, 0);
    final summary = AccountUsageSummary.fromJson({
      'accountUuid': 'u-pro',
      'usedBytes': (42.53 * 1024 * 1024 * 1024).round(),
      'includedQuotaBytes': 60 * 1024 * 1024 * 1024,
      'periodEnd': now.add(const Duration(days: 12, hours: 6)).toIso8601String(),
      'billingProfile': {'pricingRuleVersion': 'plan:PRO-MONTHLY-V2'},
    });
    await tester.pumpWidget(
      wrap(
        TrialCountdownCard(
          summary: summary,
          usedBytes: summary.usedBytes!,
          nowOverride: now,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('42.53 GiB / 60.00 GiB'), findsOneWidget);
    expect(find.byIcon(Icons.schedule_rounded), findsOneWidget);
    expect(find.textContaining('本周期剩余 12 天 6 小时'), findsOneWidget);
  });

  testWidgets('TrialCountdownCard renders 3-day countdown for one-time trial',
      (tester) async {
    final start = DateTime.utc(2026, 12, 24, 0, 0);
    final summary = AccountUsageSummary.fromJson({
      'accountUuid': 'u-trial',
      'usedBytes': 1024 * 1024 * 1024,
      'includedQuotaBytes': 5 * 1024 * 1024 * 1024,
      'isOneTimeTrial': true,
      'periodStart': start.toIso8601String(),
      'periodEnd': start.add(const Duration(days: 3)).toIso8601String(),
    });
    await tester.pumpWidget(
      wrap(
        TrialCountdownCard(
          summary: summary,
          usedBytes: summary.usedBytes!,
          nowOverride: start.add(const Duration(days: 1)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('试用中'), findsOneWidget);
    expect(find.text('剩余 2 天 0 小时'), findsOneWidget);
    expect(find.textContaining('3 天'), findsOneWidget);
    expect(find.textContaining('5,000,000,000 bytes'), findsOneWidget);
  });

  testWidgets('TrialCountdownCard aligns expired one-time trial copy without external link on Store builds',
      (tester) async {
    final start = DateTime.utc(2026, 12, 24, 0, 0);
    final summary = AccountUsageSummary.fromJson({
      'accountUuid': 'u-trial-exp',
      'usedBytes': 5 * 1024 * 1024 * 1024,
      'includedQuotaBytes': 5 * 1024 * 1024 * 1024,
      'isOneTimeTrial': true,
      'periodStart': start.toIso8601String(),
      'periodEnd': start.add(const Duration(days: 3)).toIso8601String(),
    });
    await tester.pumpWidget(
      wrap(
        TrialCountdownCard(
          summary: summary,
          usedBytes: summary.usedBytes!,
          nowOverride: start.add(const Duration(days: 1)),
          showExternalAction: false,
          onManageOrSubscribe: () {},
          onImportSelfHosted: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('已结束'), findsOneWidget);
    expect(find.text('试用已结束（已满 5.00 GB）：剩余流量已清零，托管配置已暂停。'), findsOneWidget);
    expect(find.text('开通订阅后恢复托管配置与流量额度；自建配置不受影响，仍可免费使用。'), findsOneWidget);
    expect(find.byIcon(Icons.open_in_new), findsNothing);
    expect(find.byIcon(Icons.add_link_rounded), findsOneWidget);
  });

  testWidgets('EN locale aligns trial and registration copy with ToS',
      (tester) async {
    final start = DateTime.utc(2026, 12, 24, 0, 0);
    final activeSummary = AccountUsageSummary.fromJson({
      'accountUuid': 'u-en-1',
      'usedBytes': 1000000000,
      'includedQuotaBytes': 5000000000,
      'billingProfile': {'pricingRuleVersion': 'sandbox_trial:PRO-MONTHLY-V2'},
      'sandboxTrial': {
        'status': 'active',
        'startedAt': start.toIso8601String(),
        'expiresAt': start.add(const Duration(days: 3)).toIso8601String(),
        'quotaBytes': 5000000000,
        'usedBytes': 1000000000,
        'endReason': '',
      },
    });
    await tester.pumpWidget(
      wrap(
        locale: const Locale('en'),
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TrialCountdownCard(
              summary: activeSummary,
              usedBytes: 1000000000,
              nowOverride: start.add(const Duration(hours: 12)),
            ),
            RegistrationGuideCard(onStartRegister: () {}),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text(
        '3 days or 5.00 GB (5,000,000,000 bytes), whichever comes first — remaining traffic is cleared to zero and hosted configuration is paused; subscribing restores access; self-hosted configs are unaffected.',
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        'Trial accounts are limited to 3 days or 5.00 GB (5,000,000,000 bytes), whichever comes first',
      ),
      findsOneWidget,
    );

    final expiredSummary = AccountUsageSummary.fromJson({
      'accountUuid': 'u-en-2',
      'usedBytes': 1000000000,
      'includedQuotaBytes': 5000000000,
      'billingProfile': {'pricingRuleVersion': 'sandbox_trial:PRO-MONTHLY-V2'},
      'sandboxTrial': {
        'status': 'expired',
        'startedAt': start.toIso8601String(),
        'expiresAt': start.add(const Duration(days: 3)).toIso8601String(),
        'quotaBytes': 5000000000,
        'usedBytes': 1000000000,
        'endReason': 'time_expired',
      },
    });
    await tester.pumpWidget(
      wrap(
        locale: const Locale('en'),
        TrialCountdownCard(
          summary: expiredSummary,
          usedBytes: 1000000000,
          nowOverride: start.add(const Duration(days: 3)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text(
        'Trial ended (3 days reached) — remaining traffic cleared to zero and hosted configuration paused.',
      ),
      findsOneWidget,
    );
    expect(
      find.text(
        'Subscribing restores hosted access; self-hosted configs are unaffected and remain free.',
      ),
      findsOneWidget,
    );
  });

  test('third-party OAuth buttons default to disabled experimental flag', () {
    expect(GlobalState.experimentalOAuthEnabled.value, isFalse);
  });
}
