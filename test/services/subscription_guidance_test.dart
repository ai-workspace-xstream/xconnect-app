import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xconnect/l10n/app_localizations.dart';
import 'package:xconnect/services/subscription_guidance.dart';

void main() {
  test('SubscriptionGuidance exposes canonical panel URI', () {
    expect(
      SubscriptionGuidance.panelUri.toString(),
      'https://xconnect.svc.plus/panel/subscription',
    );
    expect(
      SubscriptionGuidance.panelUrl,
      'https://xconnect.svc.plus/panel/subscription',
    );
  });

  test('SubscriptionGuidance disables external link on iOS', () {
    if (Platform.isIOS) {
      expect(SubscriptionGuidance.allowsExternalPanelLink, isFalse);
    } else {
      expect(
        SubscriptionGuidance.allowsExternalPanelLink,
        !const bool.fromEnvironment('XCONNECT_APPLE_IAP_ENABLED'),
      );
    }
  });

  test('non-external-link l10n fallbacks omit web subscription URL', () {
    const keys = [
      'accountUnavailableInfoDesc',
      'syncUnavailableBrowserHint',
      'renewBrowser',
    ];
    for (final locale in const [Locale('en'), Locale('zh')]) {
      final l10n = AppLocalizations(locale);
      for (final key in keys) {
        final value = l10n.get(key);
        expect(value, isNotEmpty, reason: '${locale.languageCode}.$key');
        expect(
          value,
          isNot(contains('xconnect.svc.plus/panel/subscription')),
          reason: '${locale.languageCode}.$key must not contain web panel URL',
        );
        expect(
          value,
          isNot(contains('Apple')),
          reason:
              '${locale.languageCode}.$key must not assume subscription came from Apple',
        );
      }
      final deletionNotice = l10n.get('accountDeletionAppleSubscriptionNotice');
      expect(
        deletionNotice,
        isNotEmpty,
        reason: '${locale.languageCode}.accountDeletionAppleSubscriptionNotice',
      );
      expect(
        deletionNotice,
        isNot('accountDeletionAppleSubscriptionNotice'),
        reason: '${locale.languageCode} must define deletion notice',
      );
    }
  });
}
