import 'package:material_ui/material_ui.dart';

import '../l10n/app_localizations.dart';
import '../services/permission_guide_service.dart';
import '../utils/app_theme.dart';
import '../utils/global_config.dart' show GlobalState;

Future<void> showPermissionGuideDialog(
  BuildContext context, {
  String? failureMessage,
}) async {
  final report = await PermissionGuideService.inspectSystemPermissions();
  if (!context.mounted) return;

  final normalizedFailure = failureMessage?.trim();
  final showFailureContext =
      normalizedFailure != null && normalizedFailure.isNotEmpty;

  if (!showFailureContext &&
      GlobalState.permissionGuideDone.value &&
      report.allPassed) {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(context.l10n.get('permissionGuide')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(context.l10n.get('permissionFinished')),
            const SizedBox(height: 8),
            Text(context.l10n.get('permissionGuideAllPassed')),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(context.l10n.get('close')),
          ),
        ],
      ),
    );
    return;
  }

  if (!report.allPassed && GlobalState.permissionGuideDone.value) {
    GlobalState.permissionGuideDone.value = false;
  }

  await showDialog<void>(
    context: context,
    builder: (dialogContext) => _PermissionGuideDialog(
      initialReport: report,
      failureMessage: normalizedFailure,
    ),
  );
}

class _PermissionGuideDialog extends StatefulWidget {
  final PermissionGuideReport initialReport;
  final String? failureMessage;

  const _PermissionGuideDialog({
    required this.initialReport,
    this.failureMessage,
  });

  @override
  State<_PermissionGuideDialog> createState() => _PermissionGuideDialogState();
}

class _PermissionGuideDialogState extends State<_PermissionGuideDialog> {
  late PermissionGuideReport _report = widget.initialReport;
  bool _authorizing = false;
  bool _checking = false;
  String? _authFeedback;
  bool _authFeedbackIsError = false;

  bool get _packetTunnelPassed {
    for (final item in _report.items) {
      if (item.id == 'packet_tunnel') {
        return item.passed;
      }
    }
    return true;
  }

  bool get _showFailureContext =>
      widget.failureMessage != null && widget.failureMessage!.isNotEmpty;

  String _titleForCheck(BuildContext context, String id) {
    switch (id) {
      case 'app_support_rw':
        return context.l10n.get('permissionCheckAppSupport');
      case 'packet_tunnel':
        return context.l10n.get('permissionCheckPacketTunnel');
      case 'launch_agent':
        return context.l10n.get('permissionCheckLaunchAgent');
      case 'network_query':
        return context.l10n.get('permissionCheckNetworkQuery');
      default:
        return id;
    }
  }

  Future<void> _recheckPermissions() async {
    if (_checking || _authorizing) return;
    setState(() {
      _checking = true;
    });
    try {
      final nextReport =
          await PermissionGuideService.inspectSystemPermissions();
      if (!mounted) return;
      setState(() {
        _report = nextReport;
        GlobalState.permissionGuideDone.value = nextReport.allPassed;
      });
    } finally {
      if (mounted) {
        setState(() {
          _checking = false;
        });
      }
    }
  }

  Future<void> _requestVpnAuthorization() async {
    if (_authorizing || _checking) return;
    setState(() {
      _authorizing = true;
      _authFeedback = null;
      _authFeedbackIsError = false;
    });
    try {
      final result =
          await PermissionGuideService.requestPacketTunnelAuthorization();
      final nextReport =
          await PermissionGuideService.inspectSystemPermissions();
      if (!mounted) return;
      final packetTunnelOk = nextReport.items
          .where((item) => item.id == 'packet_tunnel')
          .every((item) => item.passed);
      setState(() {
        _report = nextReport;
        GlobalState.permissionGuideDone.value = nextReport.allPassed;
        if (result.ok && packetTunnelOk) {
          _authFeedback = context.l10n.get('permissionAuthorizeVpnSuccess');
          _authFeedbackIsError = false;
        } else if (!result.ok) {
          _authFeedback =
              '${context.l10n.get('permissionAuthorizeVpnFailed')}: ${result.message}';
          _authFeedbackIsError = true;
        } else {
          _authFeedback = null;
          _authFeedbackIsError = false;
        }
      });
    } finally {
      if (mounted) {
        setState(() {
          _authorizing = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final xc = context.xColors;
    final steps = context.l10n.get('permissionGuideSteps');
    final showAuthorizeButton = !_packetTunnelPassed &&
        PermissionGuideService.canRequestPacketTunnelAuthorizationInDialog();
    final showOpenVpnSettings = !_packetTunnelPassed &&
        PermissionGuideService.canOpenVpnSettingsInDialog();

    return AlertDialog(
      title: Text(
        _showFailureContext
            ? context.l10n.get('permissionGuideFailureTitle')
            : context.l10n.get('permissionGuide'),
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: SizedBox(
          width: 520,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (_showFailureContext) ...[
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: xc.warningBannerBackground,
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            border: Border.all(color: xc.warningBannerBorder),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                context.l10n.get('permissionGuideFailureIntro'),
                                style: Theme.of(context)
                                    .textTheme
                                    .bodySmall
                                    ?.copyWith(color: xc.warningBannerText),
                              ),
                              const SizedBox(height: 8),
                              Text(
                                context.l10n.get('permissionGuideLastError'),
                                style: Theme.of(context)
                                    .textTheme
                                    .labelSmall
                                    ?.copyWith(color: xc.warningBannerText),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                widget.failureMessage!,
                                style: Theme.of(context)
                                    .textTheme
                                    .labelMedium
                                    ?.copyWith(color: xc.warningBannerText),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],
                      Text(
                        context.l10n.get('permissionGuideIntro'),
                        style: TextStyle(color: cs.onSurface),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        steps,
                        style: TextStyle(color: cs.onSurface),
                      ),
                      const SizedBox(height: 12),
                      ..._report.items.map((item) {
                        final statusText = item.passed
                            ? context.l10n.get('permissionStatusPass')
                            : context.l10n.get('permissionStatusFail');
                        final statusColor = item.passed ? xc.success : cs.error;
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${_titleForCheck(context, item.id)}: $statusText',
                                style: Theme.of(context)
                                    .textTheme
                                    .labelLarge
                                    ?.copyWith(color: statusColor),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                item.detail,
                                style: Theme.of(context)
                                    .textTheme
                                    .labelMedium
                                    ?.copyWith(color: cs.onSurface),
                              ),
                              if (!item.passed && item.suggestion.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Text(
                                  item.suggestion,
                                  style: Theme.of(context)
                                      .textTheme
                                      .labelMedium
                                      ?.copyWith(color: xc.warning),
                                ),
                              ],
                            ],
                          ),
                        );
                      }),
                      if (!_report.allPassed) ...[
                        Text(
                          context.l10n.get('permissionBootstrapHint'),
                          style: Theme.of(context)
                              .textTheme
                              .labelMedium
                              ?.copyWith(color: xc.warning),
                        ),
                        const SizedBox(height: 4),
                      ],
                      if (_showFailureContext &&
                          PermissionGuideService
                              .looksLikePacketTunnelPermissionDenied(
                            widget.failureMessage,
                          )) ...[
                        Text(
                          context.l10n.get('permissionGuideTunnelDeniedHint'),
                          style: Theme.of(context)
                              .textTheme
                              .labelMedium
                              ?.copyWith(color: xc.warning),
                        ),
                        const SizedBox(height: 4),
                      ],
                      if (_authFeedback != null) ...[
                        const SizedBox(height: 4),
                        Text(
                          _authFeedback!,
                          style: Theme.of(context)
                              .textTheme
                              .labelMedium
                              ?.copyWith(
                                color: _authFeedbackIsError
                                    ? cs.error
                                    : xc.success,
                              ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (showAuthorizeButton)
                    ElevatedButton(
                      onPressed:
                          (_authorizing || _checking) ? null : _requestVpnAuthorization,
                      child: Text(
                        _authorizing
                            ? context.l10n.get('permissionAuthorizingVpn')
                            : context.l10n.get('permissionAuthorizeVpn'),
                      ),
                    ),
                  if (showOpenVpnSettings)
                    OutlinedButton(
                      onPressed: PermissionGuideService.openVpnSettings,
                      child: Text(context.l10n.get('openVpnSettings')),
                    ),
                  OutlinedButton(
                    onPressed: PermissionGuideService.openSecuritySettings,
                    child: Text(context.l10n.get('openPrivacy')),
                  ),
                  OutlinedButton(
                    onPressed:
                        (_authorizing || _checking) ? null : _recheckPermissions,
                    child: Text(context.l10n.get('permissionRecheck')),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            GlobalState.permissionGuideDone.value = _report.allPassed;
            if (!_report.allPassed) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(context.l10n.get('permissionGuideNeedsFix')),
                ),
              );
            }
            Navigator.pop(context);
          },
          child: Text(context.l10n.get('confirm')),
        ),
      ],
    );
  }
}
