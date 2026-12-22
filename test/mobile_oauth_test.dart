import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xconnect/services/session/mobile_oauth.dart';
import 'package:xconnect/widgets/mobile_login.dart';
import 'package:xconnect/l10n/app_localizations.dart';

void main() {
  test('wrong callback state cannot exchange a browser code', () async {
    final auth = MobileOAuth(MockClient((req) async {
      expect(req.method, 'GET');
      return http.Response('{"mobileOAuth":"S256"}', 200);
    }));
    await expectLater(
        auth.browser(
            'github',
            (uri) async =>
                'plus.svc.xconnect.auth://oauth/callback?state=wrong&exchange_code=web_${'a' * 64}'),
        throwsA(isA<AuthFailure>()));
  });
  test('mobile OAuth requires capability and redeems with a separate verifier',
      () async {
    late Uri start;
    final auth = MobileOAuth(MockClient((req) async {
      if (req.method == 'GET') {
        return http.Response('{"mobileOAuth":"S256"}', 200);
      }
      final verifier = req.headers['X-OAuth-Browser-Key']!;
      expect(verifier.length, 64);
      expect(start.toString(), isNot(contains(verifier)));
      expect(start.queryParameters['code_challenge']!.length, 43);
      return http.Response('{"token":"session"}', 200);
    }));
    final data = await auth.browser('google', (uri) async {
      start = uri;
      return 'plus.svc.xconnect.auth://oauth/callback?state=${uri.queryParameters['state']}&exchange_code=web_${'a' * 64}';
    });
    expect(data?['token'], 'session');
  });

  test(
      'native enrollment binds email, retries invalid OTP and consumes pending token',
      () async {
    final requests = <String>[];
    final auth = MobileOAuth(MockClient((req) async {
      expect(req.url.host, 'accounts.svc.plus');
      expect(req.url.scheme, 'https');
      final data = jsonDecode(req.body);
      requests.add(req.url.path);
      if (req.url.path.endsWith('/native')) {
        expect(data['nonce'], 'nonce');
        return http.Response(
            '{"requiresEmailBinding":true,"enrollmentToken":"pending","email":"test@example.org"}',
            200);
      }
      expect(req.url.path, '/api/auth/token/exchange');
      expect(data['enrollment_token'], 'pending');
      if (data['action'] == 'send_email') {
        return http.Response('{"emailSent":true}', 200);
      }
      expect(data['action'], 'confirm_email');
      if (data['code'] != '191919') {
        return http.Response('{"error":"invalid_code"}', 400);
      }
      return http.Response('{"token":"session"}', 200);
    }));
    await auth.apple({'nonce': 'nonce', 'identityToken': 'id'});
    await auth.send();
    await expectLater(auth.confirm('111111'),
        throwsA(isA<AuthFailure>().having((e) => e.key, 'key', 'authBadCode')));
    expect((await auth.confirm('191919'))['token'], 'session');
    await expectLater(() => auth.send(), throwsA(isA<AuthFailure>()));
    expect(requests.length, 4);
  });
  testWidgets('guest import and email remain accessible without OAuth',
      (tester) async {
    var imported = false;
    var email = false;
    await tester.pumpWidget(MaterialApp(
        localizationsDelegates: const [AppLocalizations.delegate],
        home: Scaffold(
            body: MobileLogin(
                onEmail: () => email = true,
                onRegister: () {},
                onLogin: (_) => fail('unexpected session'),
                onWeb: (_) => fail('unexpected browser'),
                onImport: () => imported = true))));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Import configuration'));
    expect(imported, isTrue);
    await tester.tap(find.text('Other sign-in options'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Email or username'));
    expect(email, isTrue);
  });

  testWidgets('Android Other sign-in options shows Apple web-only login',
      (tester) async {
    String? webProvider;
    await tester.pumpWidget(MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        localizationsDelegates: const [AppLocalizations.delegate],
        home: Scaffold(
            body: MobileLogin(
                onEmail: () {},
                onRegister: () {},
                onLogin: (_) => fail('unexpected session'),
                onWeb: (provider) => webProvider = provider,
                onImport: () {}))));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Other sign-in options'));
    await tester.pumpAndSettle();
    final appleWeb = find.text('Apple (Global, web only)');
    expect(appleWeb, findsOneWidget);
    expect(find.text('For Apple Accounts outside mainland China only'),
        findsOneWidget);
    await tester.ensureVisible(appleWeb);
    await tester.tap(appleWeb);
    expect(webProvider, 'apple');
  });

  testWidgets('iOS Other sign-in options hides Apple web-only login',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        theme: ThemeData(platform: TargetPlatform.iOS),
        localizationsDelegates: const [AppLocalizations.delegate],
        home: Scaffold(
            body: MobileLogin(
                onEmail: () {},
                onRegister: () {},
                onLogin: (_) => fail('unexpected session'),
                onWeb: (_) => fail('unexpected browser'),
                onImport: () {}))));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Other sign-in options'));
    await tester.pumpAndSettle();
    expect(find.text('Apple (Global, web only)'), findsNothing);
  });
}
