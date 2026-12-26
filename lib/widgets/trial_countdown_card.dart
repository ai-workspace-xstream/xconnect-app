import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../l10n/app_localizations.dart';
import '../services/account_usage_service.dart';
import '../utils/app_theme.dart';

/// Displays live countdown for ALL quota cards (paid subscriptions with
/// periodEnd, one-time trials, and Apple Sandbox trials: 3 days OR decimal
/// 5.00 GB / 5,000,000,000 bytes), paid subscription period remaining, or
/// legacy usage summary without interrupting self-hosted config usage.
class TrialCountdownCard extends StatefulWidget {
  const TrialCountdownCard({
    super.key,
    required this.summary,
    required this.usedBytes,
    this.isLoading = false,
    this.hasError = false,
    this.onManageOrSubscribe,
    this.onImportSelfHosted,
    this.showExternalAction = false,
    this.nowOverride,
    this.collapsible = false,
  });

  final AccountUsageSummary? summary;
  final int usedBytes;
  final bool isLoading;
  final bool hasError;
  final VoidCallback? onManageOrSubscribe;
  final VoidCallback? onImportSelfHosted;
  final bool showExternalAction;
  final DateTime? nowOverride;
  final bool collapsible;

  @override
  State<TrialCountdownCard> createState() => _TrialCountdownCardState();
}

class _TrialCountdownCardState extends State<TrialCountdownCard> {
  Timer? _tickTimer;

  @override
  void initState() {
    super.initState();
    _syncTimer();
  }

  @override
  void didUpdateWidget(covariant TrialCountdownCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTimer();
  }

  @override
  void dispose() {
    _tickTimer?.cancel();
    super.dispose();
  }

  void _syncTimer() {
    _tickTimer?.cancel();
    if (widget.nowOverride != null) return;
    final s = widget.summary;
    if (s != null && (s.isSandboxTrial || s.periodEnd != null)) {
      _tickTimer = Timer.periodic(const Duration(minutes: 1), (_) {
        if (mounted) setState(() {});
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final xc = context.xColors;
    final l10n = context.l10n;
    final zh = l10n.locale.languageCode.toLowerCase().startsWith('zh');
    final s = widget.summary;

    if (widget.isLoading) {
      return _shell(
        context,
        title: l10n.get('usageMonthly'),
        body: Text(
          l10n.get('usageLoading'),
          style: Theme.of(context).textTheme.titleMedium,
        ),
        footnote: l10n.get('usageServerSource'),
      );
    }

    if (widget.hasError || s == null) {
      return _shell(
        context,
        title: l10n.get('usageMonthly'),
        body: Text(
          l10n.get('usageUnavailable'),
          style: Theme.of(context).textTheme.titleMedium,
        ),
        footnote: l10n.get('usageServerSource'),
      );
    }

    final now = s.effectiveNow(widget.nowOverride);
    final trial = s.sandboxTrial;

    // 1. Account-level Apple Sandbox trial (3 days OR decimal 5.00 GB)
    if (s.isSandboxTrial && trial != null) {
      final expired = trial.isExpiredAt(now);
      final reason = trial.effectiveEndReason(now);
      final cap = trial.quotaBytes > 0
          ? trial.quotaBytes
          : SandboxTrialInfo.defaultQuotaBytes;
      final used = trial.usedBytes > widget.usedBytes
          ? trial.usedBytes
          : widget.usedBytes;
      final ratio = (used / cap).clamp(0.0, 1.0);
      final remaining = trial.remainingTime(now);
      final urgent = expired || ratio >= 0.7 || remaining.inHours < 24;

      final badgeText = expired
          ? l10n.get('trialBadgeExpired')
          : l10n.get('trialBadgeActive');
      final badgeColor =
          expired ? xc.warning : (urgent ? xc.warning : xc.brand);

      final subtitle = expired
          ? (reason == 'quota_exceeded'
              ? l10n.get('trialExpiredQuota')
              : l10n.get('trialExpiredTime'))
          : formatCountdownLabel(remaining, zh: zh);

      return _shell(
        context,
        title: l10n.get('trialCardTitle'),
        badge: _Badge(text: badgeText, color: badgeColor),
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${formatQuotaBytes(used, decimal: true)} / ${formatQuotaBytes(cap, decimal: true)}',
              style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
            ),
            const SizedBox(height: 6),
            Text(
              subtitle,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: urgent ? xc.warning : xc.mutedText,
                    fontWeight: urgent ? FontWeight.w600 : FontWeight.normal,
                  ),
            ),
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: ratio,
                minHeight: 6,
                backgroundColor: xc.cardBorder,
                color: expired ? xc.warning : (urgent ? xc.warning : xc.brand),
              ),
            ),
            if (expired) ...[
              const SizedBox(height: 10),
              Text(
                l10n.get('trialSelfHostedFreeNote'),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: xc.mutedText,
                    ),
              ),
              if (widget.onImportSelfHosted != null ||
                  (widget.showExternalAction &&
                      widget.onManageOrSubscribe != null)) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    if (widget.showExternalAction &&
                        widget.onManageOrSubscribe != null)
                      TextButton.icon(
                        onPressed: widget.onManageOrSubscribe,
                        icon: const Icon(Icons.open_in_new, size: 16),
                        label: Text(l10n.get('accountOpenSubscriptionPanel')),
                      ),
                    if (widget.onImportSelfHosted != null)
                      TextButton.icon(
                        onPressed: widget.onImportSelfHosted,
                        icon: const Icon(Icons.add_link_rounded, size: 16),
                        label: Text(l10n.get('onboardingImportConfig')),
                      ),
                  ],
                ),
              ],
            ],
          ],
        ),
        footnote: expired
            ? l10n.get('usageServerSource')
            : l10n.get('trialOrRuleHint'),
      );
    }

    // 2. Formal paid subscription or legacy one-time quota
    final quota = s.includedQuotaBytes;
    final used = widget.usedBytes;
    final exhausted =
        quota != null && quota > 0 && used >= quota && !s.unlimited;
    final decimal = s.usesDecimalGB;
    final valueText = '${formatQuotaBytes(used, decimal: decimal)} / '
        '${quota == null ? '—' : formatQuotaBytes(quota, decimal: decimal)}';

    String? periodLabel;
    var periodExpired = false;
    var periodUrgent = false;
    if (s.periodEnd != null) {
      final remaining = s.periodEnd!.difference(now);
      final dateStr =
          '${s.periodEnd!.year.toString().padLeft(4, '0')}-${s.periodEnd!.month.toString().padLeft(2, '0')}-${s.periodEnd!.day.toString().padLeft(2, '0')}';
      if (remaining <= Duration.zero) {
        periodExpired = true;
        periodUrgent = true;
        periodLabel = s.isOneTimeTrial
            ? l10n.get('trialExpiredTime')
            : (zh
                ? '${l10n.get('subscriptionPeriodExpired')}（$dateStr）'
                : '${l10n.get('subscriptionPeriodExpired')} ($dateStr)');
      } else {
        periodUrgent = remaining.inHours < 24;
        final countdown = formatCountdownLabel(remaining, zh: zh);
        periodLabel = s.isOneTimeTrial
            ? countdown
            : (zh
                ? '本周期$countdown（至 $dateStr）'
                : '$countdown (until $dateStr)');
      }
    }
    final trialOrExhausted = exhausted || (s.isOneTimeTrial && periodExpired);

    return _shell(
      context,
      title: s.isOneTimeTrial
          ? l10n.get('oneTimeTrialCardTitle')
          : l10n.get('usageMonthly'),
      badge: s.isOneTimeTrial
          ? _Badge(
              text: trialOrExhausted
                  ? l10n.get('trialBadgeExpired')
                  : l10n.get('trialBadgeActive'),
              color: trialOrExhausted ? xc.warning : xc.brand,
            )
          : null,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(valueText, style: Theme.of(context).textTheme.titleMedium),
          if (periodLabel != null) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                Icon(
                  Icons.schedule_rounded,
                  size: 14,
                  color: periodUrgent ? xc.warning : xc.mutedText,
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    periodLabel,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: periodUrgent ? xc.warning : xc.mutedText,
                          fontWeight: periodUrgent
                              ? FontWeight.w600
                              : FontWeight.normal,
                        ),
                  ),
                ),
              ],
            ),
          ],
          if (quota != null && quota > 0) ...[
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: (used / quota).clamp(0.0, 1.0),
                minHeight: 6,
                backgroundColor: xc.cardBorder,
                color:
                    trialOrExhausted || periodExpired ? xc.warning : xc.brand,
              ),
            ),
          ],
          if (s.isOneTimeTrial && trialOrExhausted) ...[
            if (exhausted && !periodExpired) ...[
              const SizedBox(height: 6),
              Text(
                l10n.get('trialExpiredQuota'),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: xc.warning,
                      fontWeight: FontWeight.w600,
                    ),
              ),
            ],
            const SizedBox(height: 10),
            Text(
              l10n.get('trialSelfHostedFreeNote'),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: xc.mutedText,
                  ),
            ),
            if (widget.onImportSelfHosted != null ||
                (widget.showExternalAction &&
                    widget.onManageOrSubscribe != null)) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (widget.showExternalAction &&
                      widget.onManageOrSubscribe != null)
                    TextButton.icon(
                      onPressed: widget.onManageOrSubscribe,
                      icon: const Icon(Icons.open_in_new, size: 16),
                      label: Text(l10n.get('accountOpenSubscriptionPanel')),
                    ),
                  if (widget.onImportSelfHosted != null)
                    TextButton.icon(
                      onPressed: widget.onImportSelfHosted,
                      icon: const Icon(Icons.add_link_rounded, size: 16),
                      label: Text(l10n.get('onboardingImportConfig')),
                    ),
                ],
              ),
            ],
          ] else if ((trialOrExhausted || periodExpired) &&
              widget.showExternalAction &&
              widget.onManageOrSubscribe != null) ...[
            const SizedBox(height: 8),
            TextButton.icon(
              onPressed: widget.onManageOrSubscribe,
              icon: const Icon(Icons.open_in_new, size: 16),
              label: Text(l10n.get('accountOpenSubscriptionPanel')),
            ),
          ],
        ],
      ),
      footnote: s.isOneTimeTrial && !trialOrExhausted
          ? l10n.get('trialOrRuleHint')
          : l10n.get('usageServerSource'),
    );
  }

  Widget _shell(
    BuildContext context, {
    required String title,
    Widget? badge,
    required Widget body,
    required String footnote,
  }) {
    final xc = context.xColors;
    final titleText =
        Text(title, style: Theme.of(context).textTheme.titleSmall);
    final detail = Text(
      footnote,
      style:
          Theme.of(context).textTheme.bodySmall?.copyWith(color: xc.mutedText),
    );
    final content = [body, const SizedBox(height: 6), detail];
    if (widget.collapsible) {
      return Material(
        color: xc.cardBackground,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.card),
          side: BorderSide(color: xc.cardBorder),
        ),
        clipBehavior: Clip.antiAlias,
        child: ExpansionTile(
          initiallyExpanded: true,
          shape: const Border(),
          collapsedShape: const Border(),
          leading: Icon(Icons.data_usage_outlined, color: xc.brand),
          title: titleText,
          subtitle: badge == null
              ? null
              : Align(
                  alignment: AlignmentDirectional.centerStart, child: badge),
          childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          expandedCrossAxisAlignment: CrossAxisAlignment.start,
          children: content,
        ),
      );
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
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
              Expanded(child: titleText),
              if (badge != null) badge,
            ],
          ),
          const SizedBox(height: 8),
          ...content,
        ],
      ),
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge({required this.text, required this.color});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Text(
        text,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: color,
              fontWeight: FontWeight.w600,
            ),
      ),
    );
  }
}
