import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import '../l10n/app_localizations.dart';
import '../services/session/mobile_oauth.dart';
import '../services/session/session_manager.dart';
import '../utils/global_config.dart';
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
  bool busy = false,
      _advancedExpanded = false,
      sent = false,
      appleSwitchSuggested = false;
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
    final Map<String, String>? credentials;
    try {
      credentials = await NativeBridge.appleSignIn();
    } on PlatformException {
      appleSwitchSuggested = true;
      throw const AuthFailure('authAppleNativeFailed');
    }
    if (!mounted || credentials == null) return;
    final oauth = MobileOAuth(client);
    final Map<String, dynamic> data;
    try {
      data = await oauth.apple(credentials);
    } on AuthFailure {
      appleSwitchSuggested = true;
      rethrow;
    } on PlatformException {
      appleSwitchSuggested = true;
      throw const AuthFailure('authAppleNativeFailed');
    }
    await accept(oauth, data, 'Apple');
  }

  Future<void> googleNativeOrBrowser() async {
    final oauth = MobileOAuth(client);
    final clientId = await oauth.googleNativeClientId();
    if (!mounted) return;
    if (clientId != null) {
      Map<String, String>? credentials;
      var nativeAvailable = true;
      try {
        credentials = await NativeBridge.googleSignIn(clientId);
      } on PlatformException catch (e) {
        if (e.code != 'native_unavailable' && e.code != 'unavailable') rethrow;
        nativeAvailable = false;
      } on MissingPluginException {
        nativeAvailable = false;
      }
      if (nativeAvailable) {
        if (!mounted || credentials == null) return;
        final data = await oauth.googleNative(credentials);
        await accept(oauth, data, 'Google');
        return;
      }
    }
    if (!mounted) return;
    await browser('google');
  }

  Future<void> browser(String provider) async {
    if (provider == 'apple') appleSwitchSuggested = false;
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
    final theme = Theme.of(context);
    final isIOS = theme.platform == TargetPlatform.iOS;
    final surface =
        theme.brightness == Brightness.light ? Colors.white : cs.surface;
    final isPrimary = pending == null;

    Widget pill(String key, VoidCallback action,
        {Widget? icon, bool alignStart = false}) {
      final useStart = alignStart && icon != null;
      return OutlinedButton(
        style: OutlinedButton.styleFrom(
          minimumSize: const Size.fromHeight(50),
          padding: useStart ? const EdgeInsets.symmetric(horizontal: 20) : null,
          foregroundColor: cs.onSurface,
          backgroundColor: surface,
          shape: const StadiumBorder(),
        ),
        onPressed: busy ? null : action,
        child: useStart
            ? LayoutBuilder(
                builder: (context, box) => Center(
                  child: SizedBox(
                    width: box.maxWidth < 236 ? box.maxWidth : 236,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.start,
                      children: [
                        SizedBox(width: 22, child: Center(child: icon)),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(t(key),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.start,
                              style: theme.textTheme.titleMedium?.copyWith(
                                  fontSize: 16, fontWeight: FontWeight.w600)),
                        ),
                      ],
                    ),
                  ),
                ),
              )
            : Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (icon != null) ...[icon, const SizedBox(width: 9)],
                  Flexible(
                    child: Text(t(key),
                        textAlign: TextAlign.center,
                        style: theme.textTheme.titleMedium?.copyWith(
                            fontSize: 16, fontWeight: FontWeight.w600)),
                  ),
                ],
              ),
      );
    }

    Widget providerButton(String provider, {bool alignStart = false}) {
      final google = provider == 'google';
      return pill(
        google ? 'authGoogleApp' : 'authGithubApp',
        () => run(() =>
            google && !isIOS ? googleNativeOrBrowser() : browser(provider)),
        icon: Image.asset('assets/auth/$provider.png',
            width: 20,
            height: 20,
            excludeFromSemantics: true,
            color: google ? null : cs.onSurface),
        alignStart: alignStart,
      );
    }

    return ColoredBox(
      color: surface,
      child: LayoutBuilder(builder: (context, box) {
        return SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
          child: ConstrainedBox(
            constraints: BoxConstraints(
                minHeight: (box.maxHeight - 48).clamp(0.0, double.infinity)),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (!isPrimary)
                      Row(
                        children: [
                          SizedBox(
                            width: 40,
                            height: 40,
                            child: IconButton(
                              padding: EdgeInsets.zero,
                              tooltip: t('authBack'),
                              onPressed: busy
                                  ? null
                                  : () => setState(() {
                                        enrollment = null;
                                        code.clear();
                                        sent = false;
                                        error = null;
                                        appleSwitchSuggested = false;
                                      }),
                              icon: const Icon(Icons.arrow_back),
                            ),
                          ),
                          Expanded(
                            child: Text(
                              t('authVerify'),
                              textAlign: TextAlign.center,
                              style: theme.textTheme.headlineSmall?.copyWith(
                                  fontSize: 24, fontWeight: FontWeight.w600),
                            ),
                          ),
                          const SizedBox(width: 40),
                        ],
                      )
                    else ...[
                      Center(
                          child: Image.asset('assets/logo.png',
                              width: 48,
                              height: 48,
                              excludeFromSemantics: true)),
                      const SizedBox(height: 12),
                      Text(
                        'XConnect',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.headlineSmall
                            ?.copyWith(fontSize: 26),
                      ),
                    ],
                    const SizedBox(height: 24),
                    if (pending != null) ...[
                      Text(pending.email!, textAlign: TextAlign.center),
                      const SizedBox(height: 16),
                      TextField(
                        controller: code,
                        enabled: !busy,
                        keyboardType: TextInputType.number,
                        autofillHints: const [AutofillHints.oneTimeCode],
                        inputFormatters: [
                          FilteringTextInputFormatter.digitsOnly,
                          LengthLimitingTextInputFormatter(6),
                        ],
                        decoration: InputDecoration(labelText: t('authCode')),
                        onSubmitted: (_) => run(verify),
                      ),
                      const SizedBox(height: 12),
                      pill('authVerify', () => run(verify)),
                      TextButton(
                          onPressed: busy ? null : () => run(send),
                          child: Text(t(sent ? 'authResend' : 'authSend'))),
                    ] else ...[
                      pill('authEmail', widget.onEmail,
                          icon: const Icon(Icons.mail_outline, size: 20),
                          alignStart: true),
                      const SizedBox(height: 12),
                      pill('authWeb', widget.onRegister,
                          icon: const Icon(Icons.person_add_alt_1_outlined,
                              size: 20),
                          alignStart: true),
                      if (widget.onImport != null) ...[
                        const SizedBox(height: 12),
                        pill('authGuest', widget.onImport!,
                            icon: const Icon(Icons.add_link_rounded, size: 20),
                            alignStart: true),
                      ],
                      ValueListenableBuilder<bool>(
                        valueListenable: GlobalState.experimentalOAuthEnabled,
                        builder: (context, experimentalOAuth, _) {
                          if (!experimentalOAuth) {
                            return const SizedBox.shrink();
                          }
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              const SizedBox(height: 12),
                              Center(
                                child: Semantics(
                                  button: true,
                                  expanded: _advancedExpanded,
                                  label: t('authAdvancedOptions'),
                                  child: TextButton.icon(
                                    onPressed: busy
                                        ? null
                                        : () => setState(() =>
                                            _advancedExpanded =
                                                !_advancedExpanded),
                                    iconAlignment: IconAlignment.end,
                                    icon: Icon(
                                      _advancedExpanded
                                          ? Icons.expand_less
                                          : Icons.expand_more,
                                      size: 18,
                                    ),
                                    label: Text(t('authAdvancedOptions')),
                                  ),
                                ),
                              ),
                              AnimatedSize(
                                duration: const Duration(milliseconds: 200),
                                curve: Curves.easeInOut,
                                alignment: Alignment.topCenter,
                                child: _advancedExpanded
                                    ? Padding(
                                        padding: const EdgeInsets.only(top: 8),
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.stretch,
                                          children: [
                                            providerButton('google',
                                                alignStart: true),
                                            const SizedBox(height: 12),
                                            providerButton('github',
                                                alignStart: true),
                                            const SizedBox(height: 12),
                                            pill(
                                              'authApple',
                                              () => run(isIOS
                                                  ? apple
                                                  : () => browser('apple')),
                                              icon: const Icon(Icons.apple,
                                                  size: 22),
                                              alignStart: true,
                                            ),
                                            if (isIOS &&
                                                appleSwitchSuggested) ...[
                                              const SizedBox(height: 12),
                                              pill(
                                                'authAppleSwitch',
                                                () =>
                                                    run(() => browser('apple')),
                                                icon: const Icon(
                                                    Icons
                                                        .switch_account_outlined,
                                                    size: 20),
                                                alignStart: true,
                                              ),
                                            ],
                                          ],
                                        ),
                                      )
                                    : const SizedBox(width: double.infinity),
                              ),
                            ],
                          );
                        },
                      ),
                    ],
                    if (busy)
                      const Padding(
                        padding: EdgeInsets.all(12),
                        child:
                            Center(child: CircularProgressIndicator.adaptive()),
                      ),
                    if (error != null)
                      Semantics(
                        liveRegion: true,
                        child: Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Text(t(error!),
                              textAlign: TextAlign.center,
                              style: TextStyle(color: cs.error)),
                        ),
                      ),
                    if (pending == null) ...[
                      const SizedBox(height: 18),
                      Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 300),
                          child: Text(
                            t('authConsent'),
                            textAlign: TextAlign.center,
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontSize: 12,
                              height: 1.5,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      }),
    );
  }
}
