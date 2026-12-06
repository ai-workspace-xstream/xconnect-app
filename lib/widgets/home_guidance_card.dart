import 'package:material_ui/material_ui.dart';

import '../l10n/app_localizations.dart';
import '../services/home_onboarding_state.dart';
import '../utils/app_theme.dart';

/// Empty-state onboarding card shown to first-time users when no nodes are
/// configured and no system tunnel is active.
class HomeEmptyOnboardingCard extends StatelessWidget {
  const HomeEmptyOnboardingCard({
    super.key,
    required this.state,
    this.syncErrorMessage,
    this.onOpenConnectors,
    this.onOpenImportConfig,
    this.onSyncNow,
    this.onOpenHelp,
    this.onDismissGuide,
  });

  final HomeGuidanceState state;
  final String? syncErrorMessage;
  final VoidCallback? onOpenConnectors;
  final VoidCallback? onOpenImportConfig;
  final VoidCallback? onSyncNow;
  final VoidCallback? onOpenHelp;
  final VoidCallback? onDismissGuide;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final xc = context.xColors;
    final l10n = context.l10n;

    final (headlineKey, subtitleKey) = switch (state.stage) {
      HomeGuidanceStage.syncingInitialNodes => (
          'onboardingSyncingTitle',
          'onboardingSyncingSubtitle',
        ),
      HomeGuidanceStage.syncError => (
          'onboardingSyncErrorTitle',
          'onboardingSyncErrorSubtitle',
        ),
      HomeGuidanceStage.emptyAuthenticated => state.isQuotaPaused
          ? ('onboardingQuotaPausedTitle', 'onboardingQuotaPausedSubtitle')
          : ('onboardingNoSyncedNodesTitle', 'onboardingNoSyncedNodesSubtitle'),
      _ => ('onboardingEmptyTitle', 'onboardingEmptySubtitle'),
    };

    return Semantics(
      container: true,
      child: AnimatedContainer(
        duration: AppMotion.of(context, AppMotion.standard),
        padding: const EdgeInsets.all(22),
        decoration: BoxDecoration(
          color: xc.cardBackground,
          borderRadius: BorderRadius.circular(AppRadius.card),
          border: Border.all(color: xc.cardBorder),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: xc.brandMuted,
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                    border: Border.all(color: xc.brandBorder),
                  ),
                  child: Text(
                    l10n.get('onboardingBadge'),
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                          color: xc.brand,
                          fontWeight: FontWeight.w600,
                        ),
                  ),
                ),
                const Spacer(),
                if (onDismissGuide != null)
                  Tooltip(
                    message: l10n.get('onboardingDismissTooltip'),
                    child: TextButton(
                      onPressed: onDismissGuide,
                      child: Text(l10n.get('onboardingDismiss')),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 14),
            Text(
              l10n.get(headlineKey),
              style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                    color: cs.onSurface,
                  ),
            ),
            const SizedBox(height: 6),
            Text(
              l10n.get(subtitleKey),
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: xc.mutedText,
                  ),
            ),
            if (state.stage == HomeGuidanceStage.syncError &&
                syncErrorMessage != null &&
                syncErrorMessage!.trim().isNotEmpty) ...[
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: xc.warningBannerBackground,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(color: xc.warningBannerBorder),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.error_outline_rounded,
                      size: 18,
                      color: xc.error,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        syncErrorMessage!,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: xc.warningBannerText,
                            ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 18),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: xc.surfaceSunken,
                borderRadius: BorderRadius.circular(AppRadius.card),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          l10n.get('onboardingChecklistTitle'),
                          style:
                              Theme.of(context).textTheme.titleSmall?.copyWith(
                                    color: cs.onSurface,
                                  ),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: xc.cardBackground,
                          borderRadius: BorderRadius.circular(AppRadius.pill),
                          border: Border.all(color: xc.cardBorder),
                        ),
                        child: Text(
                          '${state.completedSteps} / 3',
                          style:
                              Theme.of(context).textTheme.labelSmall?.copyWith(
                                    color: cs.onSurface,
                                    fontWeight: FontWeight.w600,
                                  ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  _ChecklistRow(
                    stepNumber: 1,
                    title: l10n.get('onboardingStep1Title'),
                    description: l10n.get('onboardingStep1Desc'),
                    done: state.stepAccountOrConfigDone,
                  ),
                  const SizedBox(height: 12),
                  _ChecklistRow(
                    stepNumber: 2,
                    title: l10n.get('onboardingStep2Title'),
                    description: l10n.get('onboardingStep2Desc'),
                    done: state.stepPermissionDone,
                  ),
                  const SizedBox(height: 12),
                  _ChecklistRow(
                    stepNumber: 3,
                    title: l10n.get('onboardingStep3Title'),
                    description: l10n.get('onboardingStep3Desc'),
                    done: state.stepConnectedDone,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 18),
            _buildStageActions(context),
            if (onOpenHelp != null) ...[
              const SizedBox(height: 18),
              Divider(height: 1, thickness: 1, color: xc.cardBorder),
              const SizedBox(height: 10),
              Semantics(
                button: true,
                child: InkWell(
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  onTap: onOpenHelp,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 8,
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.help_outline,
                          size: 20,
                          color: xc.brand,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                l10n.get('onboardingHelpTitle'),
                                style: Theme.of(context)
                                    .textTheme
                                    .titleSmall
                                    ?.copyWith(color: cs.onSurface),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                l10n.get('onboardingHelpDesc'),
                                style: Theme.of(context)
                                    .textTheme
                                    .bodySmall
                                    ?.copyWith(color: xc.mutedText),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Icon(
                          Icons.chevron_right_rounded,
                          color: xc.subtleText,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildStageActions(BuildContext context) {
    final l10n = context.l10n;
    final xc = context.xColors;

    switch (state.stage) {
      case HomeGuidanceStage.syncingInitialNodes:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: xc.brandMuted,
                borderRadius: BorderRadius.circular(AppRadius.card),
                border: Border.all(color: xc.brandBorder),
              ),
              child: Row(
                children: [
                  SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: xc.brand,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      l10n.get('onboardingSyncingBody'),
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                            color: xc.brand,
                            fontWeight: FontWeight.w500,
                          ),
                    ),
                  ),
                ],
              ),
            ),
            if (onOpenImportConfig != null) ...[
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: onOpenImportConfig,
                icon: const Icon(Icons.add_link_rounded, size: 18),
                label: Text(l10n.get('onboardingImportConfig')),
              ),
            ],
          ],
        );

      case HomeGuidanceStage.syncError:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (state.isSessionExpired && onOpenConnectors != null)
              ElevatedButton.icon(
                onPressed: onOpenConnectors,
                icon: const Icon(Icons.login_rounded, size: 18),
                label: Text(l10n.get('connectorSignInAgain')),
              )
            else if (onSyncNow != null)
              ElevatedButton.icon(
                onPressed: onSyncNow,
                icon: const Icon(Icons.sync_rounded, size: 18),
                label: Text(l10n.get('onboardingRetrySync')),
              ),
            if (onOpenImportConfig != null) ...[
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: onOpenImportConfig,
                icon: const Icon(Icons.add_link_rounded, size: 18),
                label: Text(l10n.get('onboardingImportCustom')),
              ),
            ],
          ],
        );

      case HomeGuidanceStage.emptyAuthenticated:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (onSyncNow != null)
              ElevatedButton.icon(
                onPressed: onSyncNow,
                icon: const Icon(Icons.sync_rounded, size: 18),
                label: Text(l10n.get('onboardingRetrySync')),
              ),
            if (onOpenImportConfig != null) ...[
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: onOpenImportConfig,
                icon: const Icon(Icons.add_link_rounded, size: 18),
                label: Text(l10n.get('onboardingImportCustom')),
              ),
            ],
            if (onOpenConnectors != null) ...[
              const SizedBox(height: 6),
              TextButton(
                onPressed: onOpenConnectors,
                child: Text(l10n.get('onboardingOpenConnectors')),
              ),
            ],
          ],
        );

      default:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (onOpenConnectors != null)
              ElevatedButton.icon(
                onPressed: onOpenConnectors,
                icon: const Icon(Icons.login_rounded, size: 18),
                label: Text(l10n.get('onboardingConnectAccount')),
              ),
            if (onOpenImportConfig != null) ...[
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: onOpenImportConfig,
                icon: const Icon(Icons.add_link_rounded, size: 18),
                label: Text(l10n.get('onboardingImportConfig')),
              ),
            ],
          ],
        );
    }
  }
}

class _ChecklistRow extends StatelessWidget {
  const _ChecklistRow({
    required this.stepNumber,
    required this.title,
    required this.description,
    required this.done,
  });

  final int stepNumber;
  final String title;
  final String description;
  final bool done;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final xc = context.xColors;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 24,
          height: 24,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: done ? xc.successMuted : xc.cardBackground,
            shape: BoxShape.circle,
            border: Border.all(
              color: done ? xc.success : xc.cardBorder,
            ),
          ),
          child: done
              ? Icon(Icons.check_rounded, size: 15, color: xc.success)
              : Text(
                  '$stepNumber',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: xc.mutedText,
                        fontWeight: FontWeight.w700,
                      ),
                ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      color: done ? xc.successForeground : cs.onSurface,
                    ),
              ),
              const SizedBox(height: 2),
              Text(
                description,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: xc.mutedText,
                    ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

enum HomeContextBannerTone { info, warning }

/// Compact contextual banner displayed on Home when an actionable setup step
/// or runtime condition needs user attention.
class HomeContextBanner extends StatelessWidget {
  const HomeContextBanner({
    super.key,
    required this.tone,
    required this.icon,
    required this.title,
    required this.description,
    this.primaryActionLabel,
    this.onPrimaryAction,
    this.secondaryActionLabel,
    this.onSecondaryAction,
    this.onDismiss,
  });

  final HomeContextBannerTone tone;
  final IconData icon;
  final String title;
  final String description;
  final String? primaryActionLabel;
  final VoidCallback? onPrimaryAction;
  final String? secondaryActionLabel;
  final VoidCallback? onSecondaryAction;
  final VoidCallback? onDismiss;

  @override
  Widget build(BuildContext context) {
    final xc = context.xColors;
    final cs = Theme.of(context).colorScheme;
    final isWarning = tone == HomeContextBannerTone.warning;
    final bgColor = isWarning ? xc.warningBannerBackground : xc.brandMuted;
    final borderColor = isWarning ? xc.warningBannerBorder : xc.brandBorder;
    final accentColor = isWarning ? xc.warning : xc.brand;
    final bodyColor = isWarning ? xc.warningBannerText : cs.onSurface;

    return Semantics(
      container: true,
      child: AnimatedContainer(
        duration: AppMotion.of(context, AppMotion.standard),
        padding: const EdgeInsets.fromLTRB(16, 14, 12, 14),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(AppRadius.card),
          border: Border.all(color: borderColor),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Icon(icon, size: 20, color: accentColor),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          color: bodyColor,
                        ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    description,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: bodyColor,
                        ),
                  ),
                  if ((primaryActionLabel != null && onPrimaryAction != null) ||
                      (secondaryActionLabel != null &&
                          onSecondaryAction != null)) ...[
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        if (primaryActionLabel != null &&
                            onPrimaryAction != null)
                          OutlinedButton(
                            onPressed: onPrimaryAction,
                            child: Text(primaryActionLabel!),
                          ),
                        if (secondaryActionLabel != null &&
                            onSecondaryAction != null)
                          TextButton(
                            onPressed: onSecondaryAction,
                            child: Text(secondaryActionLabel!),
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
            if (onDismiss != null)
              IconButton(
                tooltip: context.l10n.get('close'),
                onPressed: onDismiss,
                icon: Icon(Icons.close_rounded, size: 18, color: bodyColor),
                visualDensity: VisualDensity.compact,
              ),
          ],
        ),
      ),
    );
  }
}
