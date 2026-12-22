import '../widgets/glass_surface.dart';
import 'dart:async';
import 'package:material_ui/material_ui.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';
import '../services/apple_store.dart';
import '../services/session/session_manager.dart';
import '../l10n/app_localizations.dart';
import '../utils/app_theme.dart';

class ApplePlans extends StatefulWidget {
  const ApplePlans({
    super.key,
    required this.onSynced,
    this.onReauthenticate,
    this.client,
  });

  final VoidCallback onSynced;
  final VoidCallback? onReauthenticate;
  final http.Client? client;

  @visibleForTesting
  static void resetReconciledCacheForTesting() {
    _ApplePlansState._reconciledEntitlementKeys.clear();
  }

  @override
  State<ApplePlans> createState() => _ApplePlansState();
}

class _ApplePlansState extends State<ApplePlans> with WidgetsBindingObserver {
  static final Set<String> _reconciledEntitlementKeys = <String>{};
  late final http.Client client;
  late final bool _ownsClient;
  bool busy = false, queued = false, _expanded = true, _chinaStorefront = false;
  String? message, token, selectedId;
  List<Map<String, String>> items = [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _ownsClient = widget.client == null;
    client = widget.client ?? http.Client();
    AppleStore.channel.setMethodCallHandler((call) async {
      if (call.method == 'updated') {
        await run('unfinished');
      } else if (call.method == 'storefrontChanged') {
        await run('products');
      }
    });
    unawaited(run('products'));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    AppleStore.channel.setMethodCallHandler(null);
    if (_ownsClient) client.close();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      unawaited(run('products'));
    }
  }

  String _specForItem(String Function(String) t, Map<String, String> item) {
    switch (item['id']) {
      case 'plus.svc.xconnect.plusgo.monthly':
        return t('applePlanSpecPlusGo');
      case 'plus.svc.xconnect.plus.monthly':
        return t('applePlanSpecPlus');
      case 'plus.svc.xconnect.pro.monthly':
        return t('applePlanSpecPro');
      default:
        return item['description'] ?? '';
    }
  }

  String? _defaultSelection(List<Map<String, String>> products) {
    if (products.isEmpty) return null;
    for (final p in products) {
      if (p['active'] == 'true') return p['id'];
    }
    for (final p in products) {
      if (p['id'] == 'plus.svc.xconnect.plus.monthly') return p['id'];
    }
    return products.first['id'];
  }

  Future<void> run(String action, [String? id]) async {
    if (busy) {
      queued = true;
      return;
    }
    setState(() {
      busy = true;
      if (action != 'unfinished') message = null;
    });
    try {
      final session = SessionManager.instance;
      final bearer = session.sessionToken ?? '';
      final cookie = session.cookie ?? '';
      if (!SessionManager.isDefaultWorkspaceEndpoint(session.baseUrl.value) ||
          !session.isLoggedIn ||
          (bearer.isEmpty && cookie.isEmpty)) {
        throw const AppleStoreException('appleSessionExpired', statusCode: 401);
      }
      final storefront = await AppleStore.currentStorefront();
      if (!mounted) return;
      final isChina = AppleStore.isMainlandChinaStorefront(storefront);
      _chinaStorefront = isChina;
      if (isChina && action == 'purchase') {
        items = [];
        selectedId = null;
        message = 'appleChinaStorefront';
        return;
      }
      final store = AppleStore(
        client,
        session.buildEndpoint('/api/account/apple/'),
        {
          if (bearer.isNotEmpty) 'Authorization': 'Bearer $bearer',
          if (cookie.isNotEmpty) 'Cookie': cookie,
        },
        sendRequest: (buildRequest, headers) =>
            session.sendWithSessionRecovery(client, buildRequest, headers),
      );
      final args = await store.catalog();
      if (!mounted) return;
      if (id != null && token != args['token']) throw const FormatException();
      final loading = action == 'products';
      final status = await store.transact(
        loading ? 'unfinished' : action,
        args,
        id: id,
        syncedKeys: loading || action == 'unfinished'
            ? _reconciledEntitlementKeys
            : null,
      );
      if (!mounted) return;
      if (status == 'appleDone' || status == 'appleSilentDone') {
        widget.onSynced();
        if (!loading && !isChina) {
          final refreshed = await store.products(args);
          if (!mounted) return;
          items = refreshed;
          selectedId = _defaultSelection(refreshed);
        }
      }
      if (status == 'appleChinaStorefront') {
        _chinaStorefront = true;
        items = [];
        selectedId = null;
        message = 'appleChinaStorefront';
        return;
      }
      if ((status != 'appleEmpty' && status != 'appleSilentDone') ||
          action == 'restore') {
        message = status;
      }
      if (loading) {
        token = args['token'] as String;
        if (isChina) {
          items = [];
          selectedId = null;
          if (status == 'appleEmpty' || status == 'appleSilentDone') {
            message = 'appleChinaStorefront';
          }
        } else {
          items = await store.products(args);
          if (items.isEmpty) {
            message ??= 'appleError';
          } else {
            selectedId = (selectedId != null &&
                    items.any((item) => item['id'] == selectedId))
                ? selectedId
                : _defaultSelection(items);
            if (items.any((item) => item['foreignBound'] == 'true') &&
                !items.any((item) => item['active'] == 'true') &&
                message == null) {
              message = 'appleAccountMismatch';
            }
          }
        }
      }
    } on AppleStoreException catch (e) {
      message = e.code;
    } catch (_) {
      message = 'appleError';
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
        });
        if (queued) {
          queued = false;
          unawaited(run('unfinished'));
        }
      }
    }
  }

  Future<void> _manageSubscriptions() async {
    try {
      if (await AppleStore.manageSubscriptions()) return;
    } catch (_) {}
    await open('https://apps.apple.com/account/subscriptions');
  }

  Future<void> open(String url) async {
    try {
      if (await launchUrl(
        Uri.parse(url),
        mode: LaunchMode.externalApplication,
      )) {
        return;
      }
    } catch (_) {}
    if (mounted) setState(() => message = 'appleLinkError');
  }

  Widget _buildStatusBanner(BuildContext context, String msgKey) {
    final xc = context.xColors;
    final cs = Theme.of(context).colorScheme;
    final isSuccess = msgKey == 'appleDone';
    final isError = const {
      'appleError',
      'appleLinkError',
      'appleRetry',
      'appleReadOnly',
    }.contains(msgKey);
    final Color bg;
    final Color fg;
    final IconData icon;
    if (isSuccess) {
      bg = xc.successMuted;
      fg = xc.successForeground;
      icon = Icons.check_circle_outline;
    } else if (isError) {
      bg = cs.errorContainer.withValues(alpha: 0.45);
      fg = xc.error;
      icon = Icons.error_outline;
    } else {
      bg = xc.brandMuted;
      fg = xc.brand;
      icon = Icons.info_outline;
    }
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(AppRadius.sm),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: fg),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              context.l10n.get(msgKey),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: fg),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPlanTile(BuildContext context, Map<String, String> item) {
    final t = context.l10n.get;
    final cs = Theme.of(context).colorScheme;
    final xc = context.xColors;
    final id = item['id'] ?? '';
    final isSelected = id == selectedId;
    final isActive = item['active'] == 'true';
    final isPro = id == 'plus.svc.xconnect.pro.monthly';

    return Material(
      color: isSelected ? xc.brandMuted : xc.surfaceSunken,
      borderRadius: BorderRadius.circular(AppRadius.sm + 4),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.sm + 4),
        onTap: busy ? null : () => setState(() => selectedId = id),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppRadius.sm + 4),
            border: Border.all(
              color: isSelected ? xc.brand : xc.cardBorder,
              width: isSelected ? 1.5 : 1,
            ),
          ),
          child: Row(
            children: [
              Icon(
                isSelected
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
                size: 20,
                color: isSelected ? xc.brand : xc.mutedText,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            item['name'] ?? '',
                            style: Theme.of(context)
                                .textTheme
                                .titleSmall
                                ?.copyWith(
                                  color: cs.onSurface,
                                  fontWeight: FontWeight.w600,
                                ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (isActive || isPro) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: isActive ? xc.successMuted : xc.brand,
                              borderRadius:
                                  BorderRadius.circular(AppRadius.pill),
                            ),
                            child: Text(
                              isActive
                                  ? t('appleActivePlan')
                                  : t('appleRecommended'),
                              style: Theme.of(context)
                                  .textTheme
                                  .labelSmall
                                  ?.copyWith(
                                    color: isActive
                                        ? xc.successForeground
                                        : xc.onInk,
                                    fontSize: 10,
                                    fontWeight: FontWeight.w600,
                                  ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: AlignmentDirectional.centerStart,
                      child: Text(
                        _specForItem(t, item),
                        maxLines: 1,
                        softWrap: false,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: xc.mutedText,
                              fontSize: 12,
                            ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    item['price'] ?? '',
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          color: cs.onSurface,
                          fontWeight: FontWeight.w700,
                        ),
                  ),
                  Text(
                    t('appleMonth'),
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: xc.mutedText,
                          fontSize: 10,
                        ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = context.l10n.get;
    final cs = Theme.of(context).colorScheme;
    final xc = context.xColors;
    final isSessionExpired = message == 'appleSessionExpired';
    final hasActiveEntitlement = items.any((item) => item['active'] == 'true');
    Map<String, String>? selectedItem;
    for (final item in items) {
      if (item['id'] == selectedId) {
        selectedItem = item;
        break;
      }
    }
    final isSelectedActive = selectedItem?['active'] == 'true';
    String? activeName;
    for (final item in items) {
      if (item['active'] == 'true') {
        activeName = item['name'];
        break;
      }
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: GlassSurface.panel(context),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Semantics(
            button: true,
            expanded: _expanded,
            label: t('applePlansTitle'),
            child: InkWell(
              borderRadius: BorderRadius.circular(AppRadius.sm),
              onTap: () => setState(() => _expanded = !_expanded),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    Icon(Icons.workspace_premium_outlined,
                        size: 18, color: xc.brand),
                    const SizedBox(width: 8),
                    Text(
                      t('applePlansTitle'),
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                            color: cs.onSurface,
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                    Expanded(
                      child: Align(
                        alignment: AlignmentDirectional.centerEnd,
                        child: hasActiveEntitlement
                            ? Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 8, vertical: 3),
                                decoration: BoxDecoration(
                                  color: xc.successMuted,
                                  borderRadius:
                                      BorderRadius.circular(AppRadius.pill),
                                ),
                                child: Text(
                                  _expanded
                                      ? t('appleBoundAccount')
                                      : (activeName ?? t('appleActivePlan')),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context)
                                      .textTheme
                                      .labelSmall
                                      ?.copyWith(
                                        color: xc.successForeground,
                                        fontWeight: FontWeight.w600,
                                      ),
                                ),
                              )
                            : const SizedBox.shrink(),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Icon(
                      _expanded ? Icons.expand_less : Icons.expand_more,
                      size: 20,
                      color: xc.mutedText,
                    ),
                  ],
                ),
              ),
            ),
          ),
          AnimatedSize(
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeInOut,
            alignment: Alignment.topCenter,
            child: _expanded
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SizedBox(height: 12),
                      if (isSessionExpired) ...[
                        _buildStatusBanner(context, 'appleSessionExpired'),
                        if (widget.onReauthenticate != null) ...[
                          const SizedBox(height: 12),
                          SizedBox(
                            width: double.infinity,
                            child: ElevatedButton.icon(
                              onPressed: widget.onReauthenticate,
                              icon: const Icon(Icons.login, size: 18),
                              label: Text(t('connectorSignInAgain')),
                            ),
                          ),
                        ],
                      ] else if (_chinaStorefront) ...[
                        _buildStatusBanner(context, 'appleChinaStorefront'),
                        if (message != null &&
                            message != 'appleChinaStorefront') ...[
                          const SizedBox(height: 10),
                          _buildStatusBanner(context, message!),
                        ],
                        const SizedBox(height: 12),
                        SizedBox(
                          width: double.infinity,
                          child: OutlinedButton.icon(
                            onPressed: busy ? null : () => run('products'),
                            icon: const Icon(Icons.refresh, size: 18),
                            label: Text(t('appleRecheckStorefront')),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            TextButton(
                              onPressed: busy ? null : () => run('restore'),
                              child: Text(t('appleRestore')),
                            ),
                            Text('·', style: TextStyle(color: xc.mutedText)),
                            TextButton(
                              onPressed: _manageSubscriptions,
                              child: Text(t('appleManage')),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          t('appleAutoRenewNotice'),
                          textAlign: TextAlign.center,
                          style:
                              Theme.of(context).textTheme.bodySmall?.copyWith(
                                    color: xc.mutedText,
                                    fontSize: 11,
                                  ),
                        ),
                        const SizedBox(height: 2),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            TextButton(
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                foregroundColor: xc.mutedText,
                              ),
                              onPressed: () => open(
                                'https://www.apple.com/legal/internet-services/itunes/dev/stdeula/',
                              ),
                              child: Text(
                                t('appleTerms'),
                                style: const TextStyle(fontSize: 11),
                              ),
                            ),
                            Text('·',
                                style: TextStyle(
                                    color: xc.mutedText, fontSize: 11)),
                            TextButton(
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                foregroundColor: xc.mutedText,
                              ),
                              onPressed: () =>
                                  open('https://xworktech.com/privacy/'),
                              child: Text(
                                t('applePrivacy'),
                                style: const TextStyle(fontSize: 11),
                              ),
                            ),
                          ],
                        ),
                      ] else ...[
                        if (items.isNotEmpty) ...[
                          for (var i = 0; i < items.length; i++) ...[
                            _buildPlanTile(context, items[i]),
                            if (i != items.length - 1)
                              const SizedBox(height: 8),
                          ],
                          const SizedBox(height: 14),
                          if (selectedItem != null)
                            SizedBox(
                              width: double.infinity,
                              child: ElevatedButton(
                                onPressed: busy || isSelectedActive
                                    ? null
                                    : () =>
                                        run('purchase', selectedItem!['id']),
                                style: ElevatedButton.styleFrom(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 13),
                                ),
                                child: busy
                                    ? SizedBox(
                                        width: 18,
                                        height: 18,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                          color: xc.onInk,
                                        ),
                                      )
                                    : Text(
                                        isSelectedActive
                                            ? t('appleActivePlan')
                                            : '${hasActiveEntitlement ? t('appleSwitchPlanCta') : t('appleSubscribeCta')} · ${selectedItem['price']}${t('appleMonth')}',
                                      ),
                              ),
                            ),
                        ] else if (busy) ...[
                          const Padding(
                            padding: EdgeInsets.symmetric(vertical: 16),
                            child: LinearProgressIndicator(),
                          ),
                        ],
                        if (message != null) ...[
                          const SizedBox(height: 10),
                          _buildStatusBanner(context, message!),
                        ],
                        const SizedBox(height: 8),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            if (items.isEmpty) ...[
                              TextButton(
                                onPressed: busy ? null : () => run('products'),
                                child: Text(t('appleReload')),
                              ),
                            ],
                            TextButton(
                              onPressed: busy ? null : () => run('restore'),
                              child: Text(t('appleRestore')),
                            ),
                            Text('·', style: TextStyle(color: xc.mutedText)),
                            TextButton(
                              onPressed: _manageSubscriptions,
                              child: Text(t('appleManage')),
                            ),
                          ],
                        ),
                        Text(
                          t('appleAutoRenewNotice'),
                          textAlign: TextAlign.center,
                          style:
                              Theme.of(context).textTheme.bodySmall?.copyWith(
                                    color: xc.mutedText,
                                    fontSize: 11,
                                  ),
                        ),
                        const SizedBox(height: 2),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            TextButton(
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                foregroundColor: xc.mutedText,
                              ),
                              onPressed: () => open(
                                'https://www.apple.com/legal/internet-services/itunes/dev/stdeula/',
                              ),
                              child: Text(
                                t('appleTerms'),
                                style: const TextStyle(fontSize: 11),
                              ),
                            ),
                            Text('·',
                                style: TextStyle(
                                    color: xc.mutedText, fontSize: 11)),
                            TextButton(
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                foregroundColor: xc.mutedText,
                              ),
                              onPressed: () =>
                                  open('https://xworktech.com/privacy/'),
                              child: Text(
                                t('applePrivacy'),
                                style: const TextStyle(fontSize: 11),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  )
                : const SizedBox(width: double.infinity),
          ),
        ],
      ),
    );
  }
}
