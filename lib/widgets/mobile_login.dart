import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import '../l10n/app_localizations.dart';
import '../services/session/mobile_oauth.dart';
import '../services/session/session_manager.dart';
import '../utils/native_bridge.dart';

class MobileLogin extends StatefulWidget {
  const MobileLogin(
      {super.key,
      required this.onEmail,
      required this.onRegister,
      required this.onImport,
      required this.onLogin,
      required this.onWeb});
  final VoidCallback onEmail, onRegister;
  final VoidCallback? onImport;
  final ValueChanged<LoginResult> onLogin;
  final ValueChanged<String> onWeb;
  @override
  State<MobileLogin> createState() => _MobileLoginState();
}

class _MobileLoginState extends State<MobileLogin> {
  final client = http.Client();
  final code = TextEditingController();
  MobileOAuth? enrollment;
  bool busy = false, more = false, sent = false;
  String? error;
  @override
  void dispose() {
    client.close();
    code.dispose();
    super.dispose();
  }

  Future<void> run(Future<void> Function() action) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await action();
    } on AuthFailure catch (e) {
      error = e.key;
    } catch (_) {
      error = 'connectorLoginFailed';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> apple() async {
    final credentials = await NativeBridge.appleSignIn();
    if (!mounted || credentials == null) return;
    final oauth = MobileOAuth(client);
    final data = await oauth.apple(credentials);
    await accept(oauth, data, 'Apple');
  }

  Future<void> browser(String provider) async {
    final oauth = MobileOAuth(client);
    final data = await oauth.browser(provider,
        (url) async => mounted ? await NativeBridge.browserSignIn(url) : null);
    if (data != null) await accept(oauth, data, provider);
  }

  Future<void> accept(
      MobileOAuth oauth, Map<String, dynamic> data, String provider) async {
    if (!mounted) return;
    if (oauth.email != null) {
      enrollment = oauth;
      await send();
    } else {
      await finish(data, provider);
    }
  }

  Future<void> send() async {
    await enrollment!.send();
    sent = true;
  }

  Future<void> finish(Map<String, dynamic> data, String email) async {
    if (!mounted) return;
    final result =
        await SessionManager.instance.completeMobileLogin(data, email);
    if (!mounted) return;
    if (result.success) {
      widget.onLogin(result);
    } else {
      error = result.message;
    }
  }

  Future<void> verify() async {
    final session = enrollment!;
    await finish(await session.confirm(code.text.trim()), session.email!);
  }

  @override
  Widget build(BuildContext context) {
    final t = context.l10n.get;
    final cs = Theme.of(context).colorScheme;
    final pending = enrollment;
    Widget pill(String key, VoidCallback action, [IconData? icon]) =>
        OutlinedButton(
            style: OutlinedButton.styleFrom(
                minimumSize: const Size.fromHeight(54),
                backgroundColor: cs.surface.withValues(alpha: .78),
                foregroundColor: cs.onSurface,
                shape: const StadiumBorder(),
                side: BorderSide(color: cs.outlineVariant)),
            onPressed: busy ? null : action,
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              if (icon != null) ...[
                Icon(icon, size: 22),
                const SizedBox(width: 8)
              ],
              Flexible(
                  child: Text(t(key),
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                          fontSize: 16, fontWeight: FontWeight.w600)))
            ]));
    Widget web(String provider) => Platform.isIOS
        ? pill(provider == 'google' ? 'authGoogleApp' : 'authGithubApp',
            () => run(() => browser(provider)))
        : pill(provider == 'google' ? 'authGoogle' : 'authGithub',
            () => widget.onWeb(provider), Icons.open_in_new);
    return ColoredBox(
        color: Colors.transparent,
        child: LayoutBuilder(
            builder: (context, box) => SingleChildScrollView(
                child: ConstrainedBox(
                    constraints: BoxConstraints(minHeight: box.maxHeight),
                    child: Center(
                        child: Container(
                            constraints: BoxConstraints(
                                maxWidth: 468, minHeight: box.maxHeight),
                            padding: const EdgeInsets.all(24),
                            child: IntrinsicHeight(
                                child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                  if (more || pending != null)
                                    Align(
                                        alignment: Alignment.centerLeft,
                                        child: IconButton(
                                            tooltip: t('authBack'),
                                            onPressed: busy
                                                ? null
                                                : () => setState(() {
                                                      more = false;
                                                      enrollment = null;
                                                      code.clear();
                                                      sent = false;
                                                      error = null;
                                                    }),
                                            icon:
                                                const Icon(Icons.arrow_back))),
                                  const Spacer(),
                                  Center(
                                      child: ClipRRect(
                                          borderRadius:
                                              BorderRadius.circular(17),
                                          child: Image.asset('assets/logo.png',
                                              width: 68, height: 68))),
                                  const SizedBox(height: 14),
                                  Text(
                                      pending != null
                                          ? t('authVerify')
                                          : more
                                              ? t('authSignIn')
                                              : 'XConnect',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                          fontSize: 30,
                                          fontWeight: FontWeight.w700,
                                          color: cs.onSurface,
                                          letterSpacing: -0.8)),
                                  const SizedBox(height: 22),
                                  const Spacer(),
                                  if (pending != null) ...[
                                    Text(pending.email!,
                                        textAlign: TextAlign.center),
                                    const SizedBox(height: 16),
                                    TextField(
                                        controller: code,
                                        enabled: !busy,
                                        keyboardType: TextInputType.number,
                                        autofillHints: const [
                                          AutofillHints.oneTimeCode
                                        ],
                                        inputFormatters: [
                                          FilteringTextInputFormatter
                                              .digitsOnly,
                                          LengthLimitingTextInputFormatter(6)
                                        ],
                                        decoration: InputDecoration(
                                            labelText: t('authCode')),
                                        onSubmitted: (_) => run(verify)),
                                    const SizedBox(height: 12),
                                    pill('authVerify', () => run(verify)),
                                    TextButton(
                                        onPressed:
                                            busy ? null : () => run(send),
                                        child: Text(t(
                                            sent ? 'authResend' : 'authSend')))
                                  ] else if (more) ...[
                                    web('google'),
                                    const SizedBox(height: 12),
                                    web('github'),
                                    const SizedBox(height: 12),
                                    pill('authEmail', widget.onEmail,
                                        Icons.mail_outline),
                                  ] else ...[
                                    if (Platform.isIOS) ...[
                                      pill('authApple', () => run(apple),
                                          Icons.apple),
                                      const SizedBox(height: 8),
                                      Text(t('authNotice'),
                                          textAlign: TextAlign.center,
                                          style: TextStyle(
                                              fontSize: 13,
                                              color: cs.onSurfaceVariant)),
                                    ] else
                                      web('google'),
                                    Padding(
                                        padding: const EdgeInsets.symmetric(
                                            vertical: 14),
                                        child: Row(children: [
                                          const Expanded(child: Divider()),
                                          Padding(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                      horizontal: 14),
                                              child: Text(t('authOr'))),
                                          const Expanded(child: Divider())
                                        ])),
                                    pill('authMore',
                                        () => setState(() => more = true)),
                                  ],
                                  if (busy)
                                    const Center(
                                        child: Padding(
                                            padding: EdgeInsets.all(8),
                                            child: CircularProgressIndicator
                                                .adaptive())),
                                  if (error != null)
                                    Text(t(error!),
                                        textAlign: TextAlign.center,
                                        style: TextStyle(color: cs.error)),
                                  if (pending == null) ...[
                                    const SizedBox(height: 8),
                                    Wrap(
                                        alignment: WrapAlignment.center,
                                        children: [
                                          TextButton.icon(
                                              onPressed: busy
                                                  ? null
                                                  : widget.onRegister,
                                              icon: const Icon(
                                                  Icons.open_in_new,
                                                  size: 15),
                                              label: Text(t('authWeb'))),
                                          TextButton(
                                              onPressed:
                                                  busy ? null : widget.onImport,
                                              child: Text(t('authGuest'))),
                                        ]),
                                    Text(t('authConsent'),
                                        textAlign: TextAlign.center,
                                        style: TextStyle(
                                            fontSize: 12,
                                            color: cs.onSurfaceVariant))
                                  ]
                                ]))))))));
  }
}
