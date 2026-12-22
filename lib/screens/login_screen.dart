import '../widgets/glass_surface.dart';
import 'dart:async';
import 'dart:io';
import '../widgets/apple_plans.dart';
import '../widgets/mobile_login.dart';

import 'package:material_ui/material_ui.dart';

import '../services/account_usage_service.dart';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

import '../services/session/mobile_oauth.dart';
import '../services/session/session_manager.dart';
import '../services/session/network_access_policy.dart';
import '../services/notifications/quota_notifications.dart';
import '../services/subscription_guidance.dart';
import '../services/sync/desktop_sync_service.dart';
import '../services/sync/sync_state.dart';
import '../l10n/app_localizations.dart';
import '../utils/app_theme.dart';
import '../utils/global_config.dart';

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key, this.onGoHome, this.onImport});

  final VoidCallback? onGoHome, onImport;

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  static final _serverGuide = Uri.https(
    'github.com',
    '/ai-workspace-xstream/xconnect-edge-agent',
  );
  static final _registration = Uri.https('xconnect.svc.plus', '/register', {
    'returnTo': '/register/complete',
  });

  final _formKey = GlobalKey<FormState>();
  final _usageService = AccountUsageService();
  Future<(AccountUsageSummary, int)>? _usage;
  Timer? _usageTimer;
  bool _reauthenticating = false;
  bool _submitting = false;
  bool _emailMode = false;
  bool _advanced = false;
  bool get _mobile => Platform.isIOS || Platform.isAndroid;
  bool _registerMode = false;
  String? _submissionErrorKey;

  final SessionManager _sessionManager = SessionManager.instance;
  final DesktopSyncService _syncService = DesktopSyncService.instance;
  final TextEditingController _baseUrlController = TextEditingController();
  final TextEditingController _usernameController = TextEditingController();
  final TextEditingController _passwordController = TextEditingController();
  final TextEditingController _mfaCodeController = TextEditingController();
  final http.Client _desktopOAuthClient = http.Client();
  final TextEditingController _desktopOtpController = TextEditingController();
  MobileOAuth? _desktopPendingOAuth;
  bool _desktopOtpSent = false;
  bool _desktopOAuthBusy = false;
  bool _desktopAdvancedOAuthExpanded = false;

  String _initialBaseUrl() {
    final saved = _sessionManager.baseUrl.value.trim();
    return saved.isNotEmpty ? saved : SessionManager.defaultWorkspaceEndpoint;
  }

  @override
  void initState() {
    super.initState();
    _baseUrlController.text = _initialBaseUrl();
    _usernameController.text = _sessionManager.currentUser.value ?? '';
    _sessionManager.status.addListener(_refreshUsage);
    _syncService.syncing.addListener(_onSyncChanged);
    GlobalState.usageSummaryEnabled.addListener(_refreshUsage);
    _refreshUsage();
    _usageTimer = Timer.periodic(
      const Duration(minutes: 1),
      (_) => _refreshUsage(),
    );
  }

  @override
  void dispose() {
    _usageTimer?.cancel();
    _sessionManager.status.removeListener(_refreshUsage);
    _syncService.syncing.removeListener(_onSyncChanged);
    GlobalState.usageSummaryEnabled.removeListener(_refreshUsage);
    _baseUrlController.dispose();
    _usernameController.dispose();
    _passwordController.dispose();
    _mfaCodeController.dispose();
    _desktopOAuthClient.close();
    _desktopOtpController.dispose();
    super.dispose();
  }

  void _onSyncChanged() {
    if (!_syncService.syncing.value) _refreshUsage();
  }

  Future<(AccountUsageSummary, int)> _loadUsage() async {
    final result = await _usageService.fetchUsageOverview(
      baseUrl: _sessionManager.baseUrl.value,
      sessionToken: _sessionManager.sessionToken ?? '',
      cookie: _sessionManager.cookie,
    );
    final summary = result.$1;
    final used = result.$2;
    final quota = summary.includedQuotaBytes;
    if (quota != null && quota > 0) {
      if (!summary.unlimited &&
          used >= quota &&
          QuotaNotifications.instance.notice == null) {
        unawaited(QuotaNotifications.instance.update('quotaEmpty'));
      } else if ((summary.unlimited || used < quota) &&
          summary.networkAccessState != 'paused') {
        if (QuotaNotifications.instance.notice == 'quotaEmpty' ||
            QuotaNotifications.instance.notice == 'quotaPaused') {
          unawaited(QuotaNotifications.instance.update(null));
        }
        if (SyncStateStore.instance.summary.value.lastError != null &&
            !_syncService.syncing.value) {
          unawaited(_syncService.syncNow());
        }
      }
    }
    return result;
  }

  void _refreshUsage() {
    if (!mounted) return;
    final shouldLoad =
        _sessionManager.isLoggedIn && GlobalState.usageSummaryEnabled.value;
    setState(() {
      _usage = shouldLoad ? _loadUsage() : null;
    });
  }

  String _formatBytes(int value) {
    var amount = value.toDouble();
    const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB'];
    var unit = 0;
    while (amount >= 1024 && unit < units.length - 1) {
      amount /= 1024;
      unit++;
    }
    return '${amount.toStringAsFixed(unit == 0 ? 0 : 2)} ${units[unit]}';
  }

  Widget _buildUsageCard(BuildContext context) {
    final xc = context.xColors;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: xc.cardBackground,
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: xc.cardBorder),
      ),
      child: FutureBuilder<(AccountUsageSummary, int)>(
        future: _usage,
        builder: (context, snapshot) {
          final usage = snapshot.data;
          final String value;
          var quotaExhausted = false;
          if (snapshot.connectionState != ConnectionState.done) {
            value = context.l10n.get('usageLoading');
          } else if (snapshot.hasError || usage == null) {
            value = context.l10n.get('usageUnavailable');
          } else {
            final used = usage.$2;
            final quota = usage.$1.includedQuotaBytes;
            quotaExhausted = quota != null &&
                quota > 0 &&
                used >= quota &&
                !usage.$1.unlimited;
            value = '${_formatBytes(used)} / '
                '${quota == null ? '—' : _formatBytes(quota)}';
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                context.l10n.get('usageMonthly'),
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: 8),
              Text(value, style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 4),
              Text(
                context.l10n.get('usageServerSource'),
                style: Theme.of(context).textTheme.bodySmall,
              ),
              if (quotaExhausted) ...[
                const SizedBox(height: 12),
                _buildSubscriptionGuidanceBanner(context),
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _buildSubscriptionGuidanceBanner(
    BuildContext context, {
    bool expired = false,
    bool syncUnavailable = false,
  }) {
    final xc = context.xColors;
    final l10n = context.l10n;
    final canOpenExternal = SubscriptionGuidance.allowsExternalPanelLink;
    return Container(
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
          Row(
            children: [
              Icon(Icons.warning_amber_rounded, size: 18, color: xc.warning),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  l10n.get(
                    syncUnavailable
                        ? DesktopSyncService.syncUnavailableMessage
                        : expired
                            ? 'subscriptionExpired'
                            : 'accountUnavailableTitle',
                  ),
                  style: Theme.of(context)
                      .textTheme
                      .titleSmall
                      ?.copyWith(color: xc.warningBannerText),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            l10n.get(
              syncUnavailable
                  ? (canOpenExternal
                      ? 'syncUnavailablePlanHint'
                      : 'syncUnavailableBrowserHint')
                  : expired
                      ? (canOpenExternal ? 'renewHelp' : 'renewBrowser')
                      : canOpenExternal
                          ? 'accountUnavailablePanelDesc'
                          : 'accountUnavailableInfoDesc',
            ),
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: xc.warningBannerText),
          ),
          if (canOpenExternal) ...[
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: () =>
                  _openConnectorLink(SubscriptionGuidance.panelUri),
              icon: const Icon(Icons.open_in_new, size: 16),
              label: Text(
                l10n.get(
                  expired ? 'renewPlan' : 'accountOpenSubscriptionPanel',
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _handleLogin() async {
    if (_submitting ||
        _desktopOAuthBusy ||
        !(_formKey.currentState?.validate() ?? false)) {
      return;
    }
    setState(() {
      _submitting = true;
      _submissionErrorKey = null;
    });

    try {
      final LoginResult result;
      if (_sessionManager.isMfaRequired) {
        result = await _sessionManager.verifyMfaCode(_mfaCodeController.text);
      } else {
        final endpoint = _baseUrlController.text;
        final identifier = _usernameController.text.trim();
        final password = _passwordController.text;
        await _sessionManager.setBaseUrl(endpoint);
        result = await _sessionManager.login(
          identifier: identifier,
          password: password,
        );
      }
      if (!mounted) return;
      if (result.success) {
        _finishReauthentication(result);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.l10n.get(result.message))),
        );
      } else if (!result.mfaRequired) {
        setState(() => _submissionErrorKey = result.message);
      }
    } catch (_) {
      if (mounted) {
        setState(() => _submissionErrorKey = 'connectorLoginFailed');
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  void _clearSubmissionError(String _) {
    if (_submissionErrorKey != null) {
      setState(() => _submissionErrorKey = null);
    }
  }

  Future<void> _openConnectorLink(Uri uri) async {
    try {
      if (await launchUrl(uri, mode: LaunchMode.externalApplication)) return;
    } catch (_) {
      // Report a localized failure below, regardless of platform.
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(context.l10n.get('connectorLinkUnavailable'))),
    );
  }

  Widget _buildSelfHostingGuide(BuildContext context) {
    final textStyle = Theme.of(context)
        .textTheme
        .bodySmall
        ?.copyWith(color: context.xColors.mutedText);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Tooltip(
          message: context.l10n.get('connectorSelfHostTooltip'),
          child: OutlinedButton.icon(
            onPressed: () => _openConnectorLink(_serverGuide),
            icon: const Icon(Icons.open_in_new, size: 18),
            label: Text(context.l10n.get('connectorSelfHostAction')),
          ),
        ),
        Text(
          context.l10n.get('connectorSelfHostHelp'),
          textAlign: TextAlign.center,
          style: textStyle,
        ),
      ],
    );
  }

  void _clearDesktopOAuthState() {
    _desktopPendingOAuth = null;
    _desktopOtpSent = false;
    _desktopOtpController.clear();
  }

  Future<void> _runDesktopOAuth(Future<void> Function() action) async {
    if (_desktopOAuthBusy || _submitting || _sessionManager.loading.value) {
      return;
    }
    setState(() {
      _desktopOAuthBusy = true;
      _submissionErrorKey = null;
    });
    try {
      await action();
    } on AuthFailure catch (e) {
      if (mounted) setState(() => _submissionErrorKey = e.key);
    } catch (_) {
      if (mounted) {
        setState(() => _submissionErrorKey = 'connectorLoginFailed');
      }
    } finally {
      if (mounted) setState(() => _desktopOAuthBusy = false);
    }
  }

  Future<void> _handleDesktopOAuth(String provider) async {
    final oauth = MobileOAuth(_desktopOAuthClient);
    final data = await oauth.desktop(
      provider,
      (uri) => launchUrl(uri, mode: LaunchMode.externalApplication),
    );
    if (!mounted || data == null) return;
    if (oauth.email != null) {
      _desktopPendingOAuth = oauth;
      _desktopOtpController.clear();
      _desktopOtpSent = false;
      await _sendDesktopOtp();
    } else {
      await _completeDesktopOAuth(data, provider);
    }
  }

  Future<void> _sendDesktopOtp() async {
    final pending = _desktopPendingOAuth;
    if (pending == null) return;
    await pending.send();
    if (mounted) setState(() => _desktopOtpSent = true);
  }

  Future<void> _verifyDesktopOtp() async {
    final pending = _desktopPendingOAuth;
    if (pending == null) return;
    final email = pending.email ?? '';
    final data = await pending.confirm(_desktopOtpController.text.trim());
    await _completeDesktopOAuth(data, email);
  }

  Future<void> _completeDesktopOAuth(
    Map<String, dynamic> data,
    String email,
  ) async {
    if (!mounted) return;
    final result = await _sessionManager.completeMobileLogin(data, email);
    if (!mounted) return;
    if (result.success) {
      _clearDesktopOAuthState();
      _finishReauthentication(result);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.l10n.get(result.message))),
      );
    } else {
      setState(() => _submissionErrorKey = result.message);
    }
  }

  Widget _buildDesktopOAuthButtons(BuildContext context, bool busy) {
    final cs = Theme.of(context).colorScheme;
    final xc = context.xColors;
    final t = context.l10n.get;

    Widget oauthButton(String labelKey, VoidCallback onPressed, Widget icon) {
      return OutlinedButton(
        onPressed: busy ? null : onPressed,
        style: OutlinedButton.styleFrom(
          minimumSize: const Size.fromHeight(48),
          padding: const EdgeInsets.symmetric(horizontal: 20),
          foregroundColor: cs.onSurface,
        ),
        child: LayoutBuilder(
          builder: (context, box) => Center(
            child: SizedBox(
              width: box.maxWidth < 236 ? box.maxWidth : 236,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.start,
                children: [
                  SizedBox(width: 22, child: Center(child: icon)),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      t(labelKey),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.start,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 20),
        Row(
          children: [
            const Expanded(child: Divider()),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Text(
                t('authOr'),
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: xc.mutedText),
              ),
            ),
            const Expanded(child: Divider()),
          ],
        ),
        const SizedBox(height: 16),
        oauthButton(
          'authApple',
          () => _runDesktopOAuth(() => _handleDesktopOAuth('apple')),
          const Icon(Icons.apple, size: 22),
        ),
        const SizedBox(height: 12),
        oauthButton(
          'authGoogleApp',
          () => _runDesktopOAuth(() => _handleDesktopOAuth('google')),
          Image.asset(
            'assets/auth/google.png',
            width: 20,
            height: 20,
            excludeFromSemantics: true,
          ),
        ),
        const SizedBox(height: 12),
        oauthButton(
          'authGithubApp',
          () => _runDesktopOAuth(() => _handleDesktopOAuth('github')),
          Image.asset(
            'assets/auth/github.png',
            width: 20,
            height: 20,
            excludeFromSemantics: true,
            color: cs.onSurface,
          ),
        ),
        if (_desktopOAuthBusy)
          const Padding(
            padding: EdgeInsets.only(top: 12),
            child: Center(child: CircularProgressIndicator.adaptive()),
          ),
      ],
    );
  }

  Widget _buildDesktopOtpView(BuildContext context, MobileOAuth pending) {
    final cs = Theme.of(context).colorScheme;
    final t = context.l10n.get;
    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 32,
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          SizedBox(
                            width: 40,
                            height: 40,
                            child: IconButton(
                              padding: EdgeInsets.zero,
                              tooltip: t('authBack'),
                              onPressed: _desktopOAuthBusy
                                  ? null
                                  : () => setState(() {
                                        _clearDesktopOAuthState();
                                        _submissionErrorKey = null;
                                      }),
                              icon: const Icon(Icons.arrow_back),
                            ),
                          ),
                          Expanded(
                            child: Text(
                              t('authVerify'),
                              textAlign: TextAlign.center,
                              style: Theme.of(context)
                                  .textTheme
                                  .headlineSmall
                                  ?.copyWith(
                                      fontSize: 24,
                                      fontWeight: FontWeight.w600),
                            ),
                          ),
                          const SizedBox(width: 40),
                        ],
                      ),
                      const SizedBox(height: 16),
                      Text(pending.email ?? '', textAlign: TextAlign.center),
                      const SizedBox(height: 16),
                      TextField(
                        controller: _desktopOtpController,
                        enabled: !_desktopOAuthBusy,
                        keyboardType: TextInputType.number,
                        autofillHints: const [AutofillHints.oneTimeCode],
                        inputFormatters: [
                          FilteringTextInputFormatter.digitsOnly,
                          LengthLimitingTextInputFormatter(6),
                        ],
                        decoration: InputDecoration(
                          labelText: t('authCode'),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(AppRadius.card),
                          ),
                        ),
                        onSubmitted: (_) => _runDesktopOAuth(_verifyDesktopOtp),
                      ),
                      const SizedBox(height: 16),
                      ElevatedButton(
                        onPressed: _desktopOAuthBusy
                            ? null
                            : () => _runDesktopOAuth(_verifyDesktopOtp),
                        style: ElevatedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 16),
                        ),
                        child: Text(t('authVerify')),
                      ),
                      TextButton(
                        onPressed: _desktopOAuthBusy
                            ? null
                            : () => _runDesktopOAuth(_sendDesktopOtp),
                        child: Text(
                          t(_desktopOtpSent ? 'authResend' : 'authSend'),
                        ),
                      ),
                      if (_desktopOAuthBusy)
                        const Padding(
                          padding: EdgeInsets.all(12),
                          child: Center(
                            child: CircularProgressIndicator.adaptive(),
                          ),
                        ),
                      if (_submissionErrorKey case final errorKey?)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Semantics(
                            liveRegion: true,
                            child: Text(
                              t(errorKey),
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.copyWith(color: cs.error),
                              textAlign: TextAlign.center,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  void _finishReauthentication(LoginResult result) {
    if (!result.success) return;
    _emailMode = false;
    _passwordController.clear();
    _mfaCodeController.clear();
    if (_reauthenticating) setState(() => _reauthenticating = false);
  }

  void _reauthenticate() {
    _baseUrlController.text = _initialBaseUrl();
    _usernameController.text = _sessionManager.currentUser.value ?? '';
    _passwordController.clear();
    _clearDesktopOAuthState();
    setState(() {
      _reauthenticating = true;
      _submissionErrorKey = null;
    });
  }

  Future<void> _handleLogout() async {
    _clearDesktopOAuthState();
    await _sessionManager.logout();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.l10n.get('logoutSuccess'))),
      );
    }
  }

  Future<void> _handleSyncNow() async {
    final result = await _syncService.syncNow(manual: true);
    if (!mounted ||
        result.message == DesktopSyncService.sessionExpiredMessage) {
      return;
    }
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(context.l10n.get(result.message))));
  }

  String _formatDateTime(DateTime dt) {
    final local = dt.toLocal();
    return '${local.year}-${_pad(local.month)}-${_pad(local.day)} '
        '${_pad(local.hour)}:${_pad(local.minute)}:${_pad(local.second)}';
  }

  String _pad(int n) => n.toString().padLeft(2, '0');

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<SessionStatus>(
      valueListenable: _sessionManager.status,
      builder: (context, status, _) {
        final isLoggedIn = status == SessionStatus.loggedIn;
        final isMfaRequired = status == SessionStatus.mfaRequired;

        if (isLoggedIn && !_reauthenticating) {
          return _buildLoggedInView(context);
        }
        if (_mobile && !_emailMode && !isMfaRequired) {
          return MobileLogin(
            onLogin: _finishReauthentication,
            onEmail: () => setState(() {
              _emailMode = true;
              _registerMode = false;
              _submissionErrorKey = null;
            }),
            onRegister: () => _openConnectorLink(_registration),
            onImport: widget.onImport ?? widget.onGoHome,
            onWeb: (provider) => _openConnectorLink(Uri.https(
                'xconnect.svc.plus',
                '/api/auth/token/exchange',
                {'provider': provider, 'return_to': '/register/complete'})),
          );
        }
        return _buildLoginForm(context, isMfaRequired);
      },
    );
  }

  Widget _buildLoggedInView(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final xc = context.xColors;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              if (_mobile && widget.onImport != null)
                TextButton.icon(
                  onPressed: widget.onImport,
                  icon: const Icon(Icons.add_link_rounded),
                  label: Text(context.l10n.get('onboardingImportConfig')),
                ),
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                decoration: GlassSurface.panel(context),
                child: Row(
                  children: [
                    CircleAvatar(
                      radius: 22,
                      backgroundColor: xc.brandMuted,
                      child:
                          Icon(Icons.person_outline, size: 24, color: xc.brand),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _sessionManager.currentUser.value ?? '',
                            style: Theme.of(context)
                                .textTheme
                                .titleMedium
                                ?.copyWith(
                                  color: cs.onSurface,
                                  fontWeight: FontWeight.w600,
                                ),
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _sessionManager.baseUrl.value,
                            style:
                                Theme.of(context).textTheme.bodySmall?.copyWith(
                                      color: xc.mutedText,
                                    ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),

              if (Platform.isIOS &&
                  SessionManager.isDefaultWorkspaceEndpoint(
                    _sessionManager.baseUrl.value,
                  )) ...[
                ApplePlans(
                  key: ValueKey(
                    '${_sessionManager.currentUser.value}:${_sessionManager.sessionToken?.hashCode ?? 0}',
                  ),
                  onSynced: () {
                    _refreshUsage();
                    unawaited(_syncService.syncNow(forceRefresh: true));
                  },
                  onReauthenticate: _reauthenticate,
                ),
                const SizedBox(height: 16),
              ],
              // Sync status card
              _buildSyncStatusCard(context),
              ValueListenableBuilder<bool>(
                valueListenable: GlobalState.usageSummaryEnabled,
                builder: (context, showUsageSummary, _) {
                  if (!showUsageSummary) return const SizedBox.shrink();
                  return Column(
                    children: [
                      const SizedBox(height: 16),
                      _buildUsageCard(context),
                    ],
                  );
                },
              ),

              const SizedBox(height: 24),

              // Action buttons
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  ValueListenableBuilder<bool>(
                    valueListenable: _syncService.syncing,
                    builder: (context, syncing, _) {
                      return ElevatedButton.icon(
                        onPressed: syncing ? null : _handleSyncNow,
                        icon: syncing
                            ? SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: xc.onInk,
                                ),
                              )
                            : const Icon(Icons.sync),
                        label: Text(
                          syncing
                              ? context.l10n.get('syncInProgress')
                              : context.l10n.get('syncNow'),
                        ),
                        style: ElevatedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 24,
                            vertical: 12,
                          ),
                        ),
                      );
                    },
                  ),
                  const SizedBox(width: 16),
                  OutlinedButton.icon(
                    onPressed: _handleLogout,
                    icon: const Icon(Icons.logout),
                    label: Text(context.l10n.get('logout')),
                    style: OutlinedButton.styleFrom(
                      backgroundColor: Colors.transparent,
                      foregroundColor: xc.error,
                      side: BorderSide.none,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 24,
                        vertical: 12,
                      ),
                    ),
                  ),
                ],
              ),
              if (widget.onGoHome != null) ...[
                const SizedBox(height: 12),
                ValueListenableBuilder<SyncSummary>(
                  valueListenable: SyncStateStore.instance.summary,
                  builder: (context, summary, _) {
                    return ValueListenableBuilder<String>(
                      valueListenable: GlobalState.activeNodeName,
                      builder: (context, activeNode, _) {
                        if (summary.nodeCount <= 0 ||
                            activeNode.trim().isNotEmpty) {
                          return const SizedBox.shrink();
                        }
                        return TextButton.icon(
                          onPressed: widget.onGoHome,
                          icon: const Icon(Icons.home_outlined, size: 18),
                          label: Text(
                            context.l10n.get('connectorGoHomeToConnect'),
                          ),
                        );
                      },
                    );
                  },
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSyncStatusCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final xc = context.xColors;

    return ValueListenableBuilder<SyncSummary>(
      valueListenable: SyncStateStore.instance.summary,
      builder: (context, summary, _) {
        final lastSync = summary.lastSuccessAt != null
            ? _formatDateTime(summary.lastSuccessAt!)
            : context.l10n.get('never');
        final nodeIds = summary.nodeIds;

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
                  Icon(Icons.sync, size: 18, color: xc.brand),
                  const SizedBox(width: 8),
                  Text(
                    context.l10n.get('desktopSync'),
                    style: Theme.of(context)
                        .textTheme
                        .titleSmall
                        ?.copyWith(color: cs.onSurface),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (NetworkAccessPolicy.instance.dedicated) ...[
                _infoRow(
                  context,
                  context.l10n.get('teamDedicated'),
                  NetworkAccessPolicy.instance.teamName,
                ),
              ],
              _infoRow(context, context.l10n.get('lastSyncTime'), lastSync),
              const SizedBox(height: 4),
              _infoRow(
                context,
                context.l10n.get('syncedNodes'),
                '${summary.nodeCount}',
              ),
              if (nodeIds != null && nodeIds.isNotEmpty) ...[
                const SizedBox(height: 4),
                _infoRow(context, context.l10n.get('nodeIds'), nodeIds),
              ],
              if (summary.lastError != null) ...[
                const SizedBox(height: 8),
                if (summary.lastError != 'subscriptionExpired' &&
                    summary.lastError !=
                        DesktopSyncService.syncUnavailableMessage)
                  Text(
                    context.l10n.get(summary.lastError!),
                    style: Theme.of(context)
                        .textTheme
                        .labelMedium
                        ?.copyWith(color: cs.error),
                  ),
                if (summary.lastError ==
                    DesktopSyncService.sessionExpiredMessage)
                  TextButton(
                    onPressed: _reauthenticate,
                    child: Text(context.l10n.get('connectorSignInAgain')),
                  )
                else if (const [
                  'subscriptionExpired',
                  DesktopSyncService.syncUnavailableMessage,
                  'quotaPaused',
                  'traffic_stopped',
                ].contains(summary.lastError)) ...[
                  const SizedBox(height: 8),
                  _buildSubscriptionGuidanceBanner(
                    context,
                    expired: summary.lastError == 'subscriptionExpired',
                    syncUnavailable: summary.lastError ==
                        DesktopSyncService.syncUnavailableMessage,
                  ),
                ],
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _infoRow(BuildContext context, String label, String value) {
    final cs = Theme.of(context).colorScheme;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('$label: ', style: Theme.of(context).textTheme.bodySmall),
        Expanded(
          child: Text(
            value,
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: cs.onSurface),
          ),
        ),
      ],
    );
  }

  Widget _buildLoginForm(BuildContext context, bool isMfaRequired) {
    final cs = Theme.of(context).colorScheme;
    final xc = context.xColors;
    final canSwitchMode = !isMfaRequired && !_reauthenticating;
    final isRegistration = canSwitchMode && _registerMode;

    if (!_mobile && _desktopPendingOAuth != null) {
      return _buildDesktopOtpView(context, _desktopPendingOAuth!);
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 32,
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: Form(
                    key: _formKey,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_mobile) ...[
                          if (!isMfaRequired)
                            Row(
                              children: [
                                SizedBox(
                                  width: 40,
                                  height: 40,
                                  child: IconButton(
                                      padding: EdgeInsets.zero,
                                      onPressed: _submitting
                                          ? null
                                          : () => setState(() {
                                                _emailMode = false;
                                                _passwordController.clear();
                                              }),
                                      icon: const Icon(Icons.arrow_back),
                                      tooltip: context.l10n.get('authBack')),
                                ),
                                Expanded(
                                  child: Text(context.l10n.get('authSignIn'),
                                      textAlign: TextAlign.center,
                                      style: Theme.of(context)
                                          .textTheme
                                          .headlineSmall
                                          ?.copyWith(
                                              fontSize: 24,
                                              fontWeight: FontWeight.w600)),
                                ),
                                const SizedBox(width: 40),
                              ],
                            )
                          else
                            Text(context.l10n.get('authSignIn'),
                                textAlign: TextAlign.center,
                                style:
                                    Theme.of(context).textTheme.headlineSmall),
                        ] else ...[
                          Icon(Icons.link_outlined, size: 64, color: xc.brand),
                          const SizedBox(height: 16),
                          Text(
                            context.l10n.get('selfHostedConnector'),
                            style: Theme.of(context)
                                .textTheme
                                .displaySmall
                                ?.copyWith(color: cs.onSurface),
                            textAlign: TextAlign.center,
                          ),
                          const SizedBox(height: 8),
                          Text(
                            context.l10n.get('connectorIntro'),
                            style: Theme.of(context)
                                .textTheme
                                .bodyMedium
                                ?.copyWith(color: xc.mutedText),
                            textAlign: TextAlign.center,
                          ),
                          if (canSwitchMode) ...[
                            const SizedBox(height: 20),
                            _buildSelfHostingGuide(context),
                          ],
                        ],
                        if (!isRegistration) ...[
                          const SizedBox(height: 24),
                          if (_mobile && !isMfaRequired)
                            TextButton(
                                onPressed: () =>
                                    setState(() => _advanced = !_advanced),
                                child: Text(context.l10n.get('authAdvanced'))),
                          if (!_mobile ||
                              _advanced ||
                              _baseUrlController.text !=
                                  SessionManager.defaultWorkspaceEndpoint) ...[
                            TextFormField(
                              controller: _baseUrlController,
                              autovalidateMode:
                                  AutovalidateMode.onUserInteraction,
                              enabled: !isMfaRequired && !_submitting,
                              keyboardType: TextInputType.url,
                              textInputAction: TextInputAction.next,
                              autocorrect: false,
                              onChanged: _clearSubmissionError,
                              validator: (value) {
                                if (isMfaRequired) return null;
                                final endpoint = value?.trim() ?? '';
                                if (endpoint.isEmpty) {
                                  return context.l10n.get(
                                    'workspaceEndpointRequired',
                                  );
                                }
                                if (SessionManager.normalizeWorkspaceEndpoint(
                                      endpoint,
                                    ) ==
                                    null) {
                                  return context.l10n.get(
                                    'workspaceEndpointInvalid',
                                  );
                                }
                                return null;
                              },
                              decoration: InputDecoration(
                                labelText: context.l10n.get('serverAddress'),
                                hintText: context.l10n.get('serverAddressHint'),
                                prefixIcon: const Icon(Icons.dns_outlined),
                                helperText: context.l10n.get(
                                  'workspaceEndpointHelp',
                                ),
                                helperMaxLines: 2,
                                errorMaxLines: 2,
                                suffixIcon: Tooltip(
                                  message: context.l10n.get(
                                    'workspaceEndpointTooltip',
                                  ),
                                  child:
                                      const Icon(Icons.info_outline, size: 19),
                                ),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(
                                    AppRadius.card,
                                  ),
                                ),
                              ),
                            ),
                          ],
                          const SizedBox(height: 16),
                          TextFormField(
                            controller: _usernameController,
                            autovalidateMode:
                                AutovalidateMode.onUserInteraction,
                            enabled: !isMfaRequired && !_submitting,
                            textInputAction: TextInputAction.next,
                            onChanged: _clearSubmissionError,
                            validator: (value) => !isMfaRequired &&
                                    (value?.trim().isEmpty ?? true)
                                ? context.l10n.get('connectorAccountRequired')
                                : null,
                            keyboardType: TextInputType.emailAddress,
                            autofillHints: const [
                              AutofillHints.username,
                              AutofillHints.email,
                            ],
                            decoration: InputDecoration(
                              labelText: context.l10n.get('accountOrEmail'),
                              prefixIcon: const Icon(Icons.person_outline),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(
                                  AppRadius.card,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 16),
                          TextFormField(
                            controller: _passwordController,
                            autovalidateMode:
                                AutovalidateMode.onUserInteraction,
                            obscureText: true,
                            enabled: !isMfaRequired && !_submitting,
                            textInputAction: TextInputAction.done,
                            onChanged: _clearSubmissionError,
                            validator: (value) => !isMfaRequired &&
                                    (value?.isEmpty ?? true)
                                ? context.l10n.get('connectorPasswordRequired')
                                : null,
                            autofillHints: const [AutofillHints.password],
                            decoration: InputDecoration(
                              labelText: context.l10n.get('password'),
                              prefixIcon: const Icon(Icons.lock_outline),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(
                                  AppRadius.card,
                                ),
                              ),
                            ),
                            onFieldSubmitted: (_) => _handleLogin(),
                          ),
                        ],

                        // MFA code field
                        if (isMfaRequired) ...[
                          const SizedBox(height: 16),
                          TextFormField(
                            controller: _mfaCodeController,
                            autovalidateMode:
                                AutovalidateMode.onUserInteraction,
                            enabled: !_submitting,
                            textInputAction: TextInputAction.done,
                            onChanged: _clearSubmissionError,
                            validator: (value) => (value?.length ?? 0) != 6
                                ? context.l10n.get('mfaRequiredHint')
                                : null,
                            keyboardType: TextInputType.number,
                            inputFormatters: [
                              FilteringTextInputFormatter.digitsOnly,
                              LengthLimitingTextInputFormatter(6),
                            ],
                            decoration: InputDecoration(
                              labelText: context.l10n.get('mfaCode'),
                              helperText: context.l10n.get('mfaRequiredHint'),
                              prefixIcon: const Icon(
                                Icons.verified_user_outlined,
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(
                                  AppRadius.card,
                                ),
                              ),
                            ),
                            onFieldSubmitted: (_) => _handleLogin(),
                          ),
                        ],

                        const SizedBox(height: 24),
                        if (isRegistration) ...[
                          Text(
                            context.l10n.get('connectorRegisterHelp'),
                            textAlign: TextAlign.center,
                            style: Theme.of(context)
                                .textTheme
                                .bodySmall
                                ?.copyWith(color: xc.mutedText),
                          ),
                          const SizedBox(height: 12),
                        ],
                        ValueListenableBuilder<bool>(
                          valueListenable: _sessionManager.loading,
                          builder: (context, loading, _) {
                            final busy =
                                loading || _submitting || _desktopOAuthBusy;
                            final action = ElevatedButton(
                              onPressed: busy
                                  ? null
                                  : isRegistration
                                      ? () => _openConnectorLink(_registration)
                                      : _handleLogin,
                              style: ElevatedButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 16,
                                ),
                              ),
                              child: busy
                                  ? SizedBox(
                                      width: 20,
                                      height: 20,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: cs.onPrimary,
                                      ),
                                    )
                                  : Text(
                                      context.l10n.get(
                                        isMfaRequired
                                            ? 'verifyMfa'
                                            : isRegistration
                                                ? 'connectorRegisterAction'
                                                : 'login',
                                      ),
                                    ),
                            );
                            if (!canSwitchMode) return action;
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                if (isRegistration)
                                  Tooltip(
                                    message: context.l10n.get(
                                      'connectorRegisterTooltip',
                                    ),
                                    child: action,
                                  )
                                else
                                  action,
                                TextButton(
                                  onPressed: busy
                                      ? null
                                      : () {
                                          if (_mobile) {
                                            unawaited(_openConnectorLink(
                                                _registration));
                                            return;
                                          }
                                          FocusScope.of(context).unfocus();
                                          _passwordController.clear();
                                          setState(() {
                                            _registerMode = !isRegistration;
                                            _submissionErrorKey = null;
                                          });
                                        },
                                  child: Text(
                                    context.l10n.get(
                                      isRegistration
                                          ? 'connectorSwitchToLogin'
                                          : 'connectorSwitchToRegister',
                                    ),
                                  ),
                                ),
                              ],
                            );
                          },
                        ),

                        if (_reauthenticating && _sessionManager.isLoggedIn)
                          ValueListenableBuilder<bool>(
                            valueListenable: _sessionManager.loading,
                            builder: (context, loading, _) => TextButton(
                              onPressed: loading || _submitting
                                  ? null
                                  : () {
                                      _passwordController.clear();
                                      setState(() {
                                        _reauthenticating = false;
                                        _submissionErrorKey = null;
                                      });
                                    },
                              child: Text(context.l10n.get('cancel')),
                            ),
                          ),

                        if (!_mobile && !isMfaRequired && !isRegistration)
                          ValueListenableBuilder<bool>(
                            valueListenable:
                                GlobalState.experimentalOAuthEnabled,
                            builder: (context, experimentalOAuth, _) {
                              if (!experimentalOAuth) {
                                return const SizedBox.shrink();
                              }
                              return ValueListenableBuilder<TextEditingValue>(
                                valueListenable: _baseUrlController,
                                builder: (context, endpoint, _) {
                                  if (SessionManager.normalizeWorkspaceEndpoint(
                                        endpoint.text,
                                      ) !=
                                      SessionManager.defaultWorkspaceEndpoint) {
                                    return const SizedBox.shrink();
                                  }
                                  return ValueListenableBuilder<bool>(
                                    valueListenable: _sessionManager.loading,
                                    builder: (context, loading, _) {
                                      final busy = loading ||
                                          _submitting ||
                                          _desktopOAuthBusy;
                                      return Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [
                                          const SizedBox(height: 12),
                                          Center(
                                            child: Semantics(
                                              button: true,
                                              expanded:
                                                  _desktopAdvancedOAuthExpanded,
                                              label: context.l10n
                                                  .get('authAdvancedOptions'),
                                              child: TextButton.icon(
                                                onPressed: busy
                                                    ? null
                                                    : () => setState(() =>
                                                        _desktopAdvancedOAuthExpanded =
                                                            !_desktopAdvancedOAuthExpanded),
                                                iconAlignment:
                                                    IconAlignment.end,
                                                icon: Icon(
                                                  _desktopAdvancedOAuthExpanded
                                                      ? Icons.expand_less
                                                      : Icons.expand_more,
                                                  size: 18,
                                                ),
                                                label: Text(
                                                  context.l10n.get(
                                                      'authAdvancedOptions'),
                                                ),
                                              ),
                                            ),
                                          ),
                                          AnimatedSize(
                                            duration: const Duration(
                                                milliseconds: 200),
                                            curve: Curves.easeInOut,
                                            alignment: Alignment.topCenter,
                                            child: _desktopAdvancedOAuthExpanded
                                                ? _buildDesktopOAuthButtons(
                                                    context,
                                                    busy,
                                                  )
                                                : const SizedBox(
                                                    width: double.infinity),
                                          ),
                                        ],
                                      );
                                    },
                                  );
                                },
                              );
                            },
                          ),

                        if (_submissionErrorKey case final errorKey?)
                          Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: Semantics(
                              liveRegion: true,
                              child: Text(
                                context.l10n.get(errorKey),
                                style: Theme.of(context)
                                    .textTheme
                                    .bodySmall
                                    ?.copyWith(color: cs.error),
                                textAlign: TextAlign.center,
                              ),
                            ),
                          ),

                        const SizedBox(height: 32),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
