import 'package:material_ui/material_ui.dart';

import '../l10n/app_localizations.dart';
import '../utils/settings_tab_navigation.dart';

class SettingsCategoryCard extends StatelessWidget {
  const SettingsCategoryCard({
    super.key,
    required this.id,
    required this.title,
    required this.onTap,
  });

  final SettingsTabId id;
  final String title;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final (icon, lightAccent, darkAccent, descriptionKey) = switch (id) {
      SettingsTabId.connection => (
          Icons.link_rounded,
          const Color(0xFF066BCC),
          const Color(0xFF83C4FF),
          'settingsCardConnection',
        ),
      SettingsTabId.dns => (
          Icons.dns_outlined,
          const Color(0xFF8251CC),
          const Color(0xFFC7A3FF),
          'settingsCardDns',
        ),
      SettingsTabId.routing => (
          Icons.alt_route_rounded,
          const Color(0xFF088355),
          const Color(0xFF6CDBA6),
          'settingsCardRouting',
        ),
      SettingsTabId.transport => (
          Icons.swap_vert_rounded,
          const Color(0xFFAC600C),
          const Color(0xFFFFBC72),
          'settingsCardTransport',
        ),
      SettingsTabId.system => (
          Icons.settings_outlined,
          const Color(0xFF3A6B9B),
          const Color(0xFFA4C9EE),
          'settingsCardSystem',
        ),
      SettingsTabId.notifications => (
          Icons.notifications_none_rounded,
          const Color(0xFFBB4C56),
          const Color(0xFFFFA2AB),
          'settingsCardNotifications',
        ),
      _ => throw ArgumentError.value(id),
    };
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final accent = dark ? darkAccent : lightAccent;
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(24),
      side: BorderSide(color: scheme.outlineVariant.withValues(alpha: .7)),
    );

    return Semantics(
      button: true,
      child: Material(
        elevation: 1,
        shadowColor: scheme.shadow.withValues(alpha: .18),
        color: dark ? scheme.surfaceContainerLow : Colors.white,
        shape: shape,
        clipBehavior: Clip.antiAlias,
        child: Ink(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.center,
              end: Alignment.bottomRight,
              colors: [Colors.transparent, accent.withValues(alpha: .10)],
            ),
          ),
          child: InkWell(
            key: ValueKey(id),
            customBorder: shape,
            onTap: onTap,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 136),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(icon, color: accent, size: 30),
                    const SizedBox(height: 12),
                    Text(
                      title,
                      style: theme.textTheme.titleMedium?.copyWith(
                        color: scheme.onSurface,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      context.l10n.get(descriptionKey),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
