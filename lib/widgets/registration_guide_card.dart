import 'package:material_ui/material_ui.dart';

import '../l10n/app_localizations.dart';
import '../utils/app_theme.dart';

/// Non-blocking registration banner shown above the sign-in form so users
/// understand self-hosted import stays free while workspace accounts unlock
/// node sync and trial/subscription quota tracking.
class RegistrationGuideCard extends StatelessWidget {
  const RegistrationGuideCard({
    super.key,
    required this.onStartRegister,
    this.onImportSelfHosted,
  });

  final VoidCallback onStartRegister;
  final VoidCallback? onImportSelfHosted;

  @override
  Widget build(BuildContext context) {
    final xc = context.xColors;
    final l10n = context.l10n;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: xc.cardBackground,
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: xc.cardBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.verified_user_outlined, size: 18, color: xc.brand),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  l10n.get('registerGuideTitle'),
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            l10n.get('registerGuideBody'),
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: xc.mutedText,
                ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              ElevatedButton(
                onPressed: onStartRegister,
                child: Text(l10n.get('registerGuideAction')),
              ),
              if (onImportSelfHosted != null)
                OutlinedButton.icon(
                  onPressed: onImportSelfHosted,
                  icon: const Icon(Icons.add_link_rounded, size: 16),
                  label: Text(l10n.get('onboardingImportConfig')),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
