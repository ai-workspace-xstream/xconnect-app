import 'dart:async';
import 'package:material_ui/material_ui.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';
import '../services/apple_store.dart';
import '../services/session/session_manager.dart';
import '../l10n/app_localizations.dart';

class ApplePlans extends StatefulWidget {
  const ApplePlans({super.key, required this.onSynced});
  final VoidCallback onSynced;
  @override
  State<ApplePlans> createState() => _ApplePlansState();
}

class _ApplePlansState extends State<ApplePlans> {
  final client = http.Client();
  bool busy = false, queued = false;
  String? message, token;
  List<Map<String, String>> items = [];
  @override
  void initState() {
    super.initState();
    AppleStore.channel.setMethodCallHandler((call) async {
      if (call.method == 'updated') await run('unfinished');
    });
    unawaited(run('products'));
  }

  @override
  void dispose() {
    AppleStore.channel.setMethodCallHandler(null);
    client.close();
    super.dispose();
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
      if (session.baseUrl.value != SessionManager.defaultWorkspaceEndpoint ||
          !session.isLoggedIn ||
          bearer.isEmpty && cookie.isEmpty) {
        throw const FormatException();
      }
      final store =
          AppleStore(client, session.buildEndpoint('/api/account/apple/'), {
        if (bearer.isNotEmpty) 'Authorization': 'Bearer $bearer',
        if (cookie.isNotEmpty) 'Cookie': cookie,
      });
      final args = await store.catalog();
      if (!mounted) return;
      if (id != null && token != args['token']) throw const FormatException();
      final loading = action == 'products';
      final status =
          await store.transact(loading ? 'unfinished' : action, args, id: id);
      if (!mounted) return;
      if (status == 'appleDone') widget.onSynced();
      if (status != 'appleEmpty' || action == 'restore') message = status;
      if (loading) {
        token = args['token'] as String;
        items = await store.products(args);
        if (items.isEmpty) message ??= 'appleError';
      }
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

  Future<void> open(String url) async {
    try {
      if (await launchUrl(Uri.parse(url))) return;
    } catch (_) {}
    if (mounted) setState(() => message = 'appleLinkError');
  }

  @override
  Widget build(BuildContext context) {
    final t = context.l10n.get;
    return Column(children: [
      Text(t('applePlans')),
      for (final item in items)
        OutlinedButton(
            onPressed: busy ? null : () => run('purchase', item['id']),
            child:
                Text("${item['name']} · ${item['price']}${t('appleMonth')}")),
      if (busy) const LinearProgressIndicator(),
      if (message != null) Text(t(message!)),
      Wrap(alignment: WrapAlignment.center, children: [
        if (items.isEmpty)
          TextButton(
              onPressed: busy ? null : () => run('products'),
              child: Text(t('appleReload'))),
        TextButton(
            onPressed: busy ? null : () => run('restore'),
            child: Text(t('appleRestore'))),
        TextButton(
            onPressed: () =>
                open('https://apps.apple.com/account/subscriptions'),
            child: Text(t('appleManage'))),
        TextButton(
            onPressed: () => open(
                'https://www.apple.com/legal/internet-services/itunes/dev/stdeula/'),
            child: Text(t('appleTerms'))),
        TextButton(
            onPressed: () => open('https://xworktech.com/privacy/'),
            child: Text(t('applePrivacy'))),
      ]),
    ]);
  }
}
