import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xconnect/utils/app_theme.dart';

double _relativeLuminance(Color color) {
  double linearize(double channel) {
    return channel <= 0.03928
        ? channel / 12.92
        : math.pow((channel + 0.055) / 1.055, 2.4).toDouble();
  }

  return 0.2126 * linearize(color.r) +
      0.7152 * linearize(color.g) +
      0.0722 * linearize(color.b);
}

double _contrastRatio(Color fg, Color bg) {
  final l1 = _relativeLuminance(fg);
  final l2 = _relativeLuminance(bg);
  final lighter = math.max(l1, l2);
  final darker = math.min(l1, l2);
  return (lighter + 0.05) / (darker + 0.05);
}

void main() {
  group('xworktech.com palette alignment', () {
    test('light theme exposes exact unified palette tokens', () {
      final theme = AppTheme.lightTheme;
      final cs = theme.colorScheme;
      final xc = theme.extension<XConnectColors>()!;

      expect(AppColors.brand, const Color(0xFF0058BD));
      expect(AppColors.brandHover, const Color(0xFF004A9E));
      expect(AppColors.brandMuted, const Color(0xFFE8F0FB));
      expect(AppColors.brandBorder, const Color(0xFFD7E4F7));
      expect(AppColors.brandVivid, const Color(0xFF5B8DEF));
      expect(AppColors.download, AppColors.brand);

      expect(cs.primary, const Color(0xFF0058BD));
      expect(cs.onPrimary, const Color(0xFFFFFFFF));
      expect(cs.primaryContainer, const Color(0xFFE8F0FB));
      expect(cs.surface, const Color(0xFFF8F9FA));
      expect(cs.onSurface, const Color(0xFF141920));
      expect(cs.onSurfaceVariant, const Color(0xFF525C6E));
      expect(cs.outlineVariant, const Color(0xFFE3E7EE));
      expect(theme.scaffoldBackgroundColor, const Color(0xFFF8F9FA));

      expect(xc.brand, const Color(0xFF0058BD));
      expect(xc.brandMuted, const Color(0xFFE8F0FB));
      expect(xc.brandBorder, const Color(0xFFD7E4F7));
      expect(xc.ink, const Color(0xFF0058BD));
      expect(xc.inkPressed, const Color(0xFF004A9E));
      expect(xc.onInk, const Color(0xFFFFFFFF));
      expect(xc.cardBackground, const Color(0xFFFFFFFF));
      expect(xc.cardBorder, const Color(0xFFE3E7EE));
      expect(xc.surfaceSunken, const Color(0xFFF2F5F8));
      expect(xc.mutedText, const Color(0xFF525C6E));
      expect(xc.subtleText, const Color(0xFF616C80));
      expect(xc.consoleBackground, const Color(0xFF1B202A));
    });

    test('dark theme separates action fill (#3E658E) from accent (#A1C0E8)',
        () {
      final theme = AppTheme.darkTheme;
      final cs = theme.colorScheme;
      final xc = theme.extension<XConnectColors>()!;

      expect(AppColors.brandDark, const Color(0xFFA1C0E8));
      expect(AppColors.brandDarkMuted, const Color(0xFF2A3C53));
      expect(AppColors.inkDark, const Color(0xFF3E658E));
      expect(AppColors.inkPressedDark, const Color(0xFF496F98));
      expect(AppColors.onInkDark, const Color(0xFFFFFFFF));
      expect(AppColors.downloadDark, AppColors.brandDark);

      expect(cs.primary, const Color(0xFFA1C0E8));
      expect(cs.onPrimary, const Color(0xFF1B202A));
      expect(cs.primaryContainer, const Color(0xFF2A3C53));
      expect(cs.surface, const Color(0xFF1B202A));
      expect(cs.onSurface, const Color(0xFFE1E6EF));
      expect(cs.onSurfaceVariant, const Color(0xFFBAC4D3));
      expect(cs.outline, const Color(0xFF75859C));
      expect(cs.outlineVariant, const Color(0xFF414E62));
      expect(theme.scaffoldBackgroundColor, const Color(0xFF1B202A));

      expect(xc.brand, const Color(0xFFA1C0E8));
      expect(xc.brandMuted, const Color(0xFF2A3C53));
      expect(xc.brandBorder, const Color(0xFF4A6381));
      expect(xc.ink, const Color(0xFF3E658E));
      expect(xc.inkPressed, const Color(0xFF496F98));
      expect(xc.onInk, const Color(0xFFFFFFFF));
      expect(xc.cardBackground, const Color(0xFF232A36));
      expect(xc.cardBorder, const Color(0xFF414E62));
      expect(xc.surfaceSunken, const Color(0xFF2C3544));
      expect(xc.mutedText, const Color(0xFFBAC4D3));
      expect(xc.subtleText, const Color(0xFFB1BCCB));
    });

    test('filled buttons and FAB use ink tokens instead of light brandDark',
        () {
      for (final theme in [AppTheme.lightTheme, AppTheme.darkTheme]) {
        final xc = theme.extension<XConnectColors>()!;
        final elevated = theme.elevatedButtonTheme.style!;
        final filled = theme.filledButtonTheme.style!;
        final fab = theme.floatingActionButtonTheme;

        expect(elevated.backgroundColor!.resolve({}), xc.ink);
        expect(
          elevated.backgroundColor!.resolve({WidgetState.pressed}),
          xc.inkPressed,
        );
        expect(elevated.foregroundColor!.resolve({}), xc.onInk);

        expect(filled.backgroundColor!.resolve({}), xc.ink);
        expect(
          filled.backgroundColor!.resolve({WidgetState.pressed}),
          xc.inkPressed,
        );
        expect(filled.foregroundColor!.resolve({}), xc.onInk);

        expect(fab.backgroundColor, xc.ink);
        expect(fab.foregroundColor, xc.onInk);
      }
    });

    test('text buttons and nav accents use colorScheme.primary', () {
      for (final theme in [AppTheme.lightTheme, AppTheme.darkTheme]) {
        final cs = theme.colorScheme;
        expect(
          theme.textButtonTheme.style!.foregroundColor!.resolve({}),
          cs.primary,
        );
        expect(theme.navigationRailTheme.selectedIconTheme!.color, cs.primary);
        expect(
          theme.navigationBarTheme.iconTheme!
              .resolve({WidgetState.selected})!.color,
          cs.primary,
        );
      }
    });
  });

  group('WCAG AA contrast (>= 4.5:1)', () {
    void expectAA(String label, Color fg, Color bg) {
      final ratio = _contrastRatio(fg, bg);
      expect(
        ratio,
        greaterThanOrEqualTo(4.5),
        reason: '$label contrast is ${ratio.toStringAsFixed(2)}:1 (< 4.5:1)',
      );
    }

    test('light theme pairs meet WCAG AA', () {
      final cs = AppTheme.lightTheme.colorScheme;
      final xc = AppTheme.lightTheme.extension<XConnectColors>()!;

      for (final surface in [
        ('card', xc.cardBackground),
        ('scaffold', cs.surface),
        ('sunken', xc.surfaceSunken),
        ('brandMuted', xc.brandMuted),
      ]) {
        expectAA('onSurface on ${surface.$1}', cs.onSurface, surface.$2);
        expectAA('mutedText on ${surface.$1}', xc.mutedText, surface.$2);
        expectAA('subtleText on ${surface.$1}', xc.subtleText, surface.$2);
        expectAA('brand on ${surface.$1}', xc.brand, surface.$2);
      }

      expectAA('onInk on ink', xc.onInk, xc.ink);
      expectAA('onInk on inkPressed', xc.onInk, xc.inkPressed);
      expectAA('onPrimary on primary', cs.onPrimary, cs.primary);
      expectAA('onSecondary on secondary', cs.onSecondary, cs.secondary);
      expectAA('success on card', xc.success, xc.cardBackground);
      expectAA('success on sunken', xc.success, xc.surfaceSunken);
      expectAA(
        'successForeground on successMuted',
        xc.successForeground,
        xc.successMuted,
      );
      expectAA('warning on card', xc.warning, xc.cardBackground);
      expectAA('warning on sunken', xc.warning, xc.surfaceSunken);
      expectAA('error on card', xc.error, xc.cardBackground);
      expectAA('error on sunken', xc.error, xc.surfaceSunken);
      expectAA('upload on card', xc.upload, xc.cardBackground);
      expectAA('upload on sunken', xc.upload, xc.surfaceSunken);
      expectAA(
        'warningBannerText on warningBannerBackground',
        xc.warningBannerText,
        xc.warningBannerBackground,
      );
      expectAA('consoleText on consoleBackground', xc.consoleText,
          xc.consoleBackground);
    });

    test('dark theme pairs meet WCAG AA', () {
      final cs = AppTheme.darkTheme.colorScheme;
      final xc = AppTheme.darkTheme.extension<XConnectColors>()!;

      for (final surface in [
        ('scaffold', cs.surface),
        ('card', xc.cardBackground),
        ('sunken', xc.surfaceSunken),
        ('brandMuted', xc.brandMuted),
      ]) {
        expectAA('onSurface on ${surface.$1}', cs.onSurface, surface.$2);
        expectAA('mutedText on ${surface.$1}', xc.mutedText, surface.$2);
        expectAA('subtleText on ${surface.$1}', xc.subtleText, surface.$2);
        expectAA('brand on ${surface.$1}', xc.brand, surface.$2);
      }

      final hovered = Color.lerp(xc.ink, xc.inkPressed, 0.5)!;
      expectAA('onInk on ink', xc.onInk, xc.ink);
      expectAA('onInk on hovered ink', xc.onInk, hovered);
      expectAA('onInk on inkPressed', xc.onInk, xc.inkPressed);
      expectAA('onPrimary on primary', cs.onPrimary, cs.primary);
      expectAA('onSecondary on secondary', cs.onSecondary, cs.secondary);
      expectAA('success on card', xc.success, xc.cardBackground);
      expectAA('success on sunken', xc.success, xc.surfaceSunken);
      expectAA(
        'successForeground on successMuted',
        xc.successForeground,
        xc.successMuted,
      );
      expectAA('warning on card', xc.warning, xc.cardBackground);
      expectAA('warning on sunken', xc.warning, xc.surfaceSunken);
      expectAA('error on card', xc.error, xc.cardBackground);
      expectAA('error on sunken', xc.error, xc.surfaceSunken);
      expectAA('cs.error on sunken', cs.error, xc.surfaceSunken);
      expectAA('cs.onError on cs.error', cs.onError, cs.error);
      expectAA('upload on card', xc.upload, xc.cardBackground);
      expectAA('upload on sunken', xc.upload, xc.surfaceSunken);
      expectAA(
        'warningBannerText on warningBannerBackground',
        xc.warningBannerText,
        xc.warningBannerBackground,
      );
      expectAA('consoleText on consoleBackground', xc.consoleText,
          xc.consoleBackground);
    });
  });
}
