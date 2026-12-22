import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xconnect/services/session/mobile_oauth.dart';
import 'package:xconnect/utils/global_config.dart';
import 'package:xconnect/widgets/mobile_login.dart';
import 'package:xconnect/l10n/app_localizations.dart';

class _LoopbackHttpOverrides extends HttpOverrides {}

Future<T> _withRealHttp<T>(Future<T> Function() action) =>
    HttpOverrides.runWithHttpOverrides(action, _LoopbackHttpOverrides());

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
  testWidgets('default connector login shows email, register and import only',
      (tester) async {
    GlobalState.experimentalOAuthEnabled.value = false;
    var imported = false;
    var email = false;
    var registered = false;
    await tester.pumpWidget(MaterialApp(
        localizationsDelegates: const [AppLocalizations.delegate],
        home: Scaffold(
            body: MobileLogin(
                onEmail: () => email = true,
                onRegister: () => registered = true,
                onLogin: (_) => fail('unexpected session'),
                onWeb: (_) => fail('unexpected browser'),
                onImport: () => imported = true))));
    await tester.pumpAndSettle();
    expect(find.text('Sign in with Email'), findsOneWidget);
    expect(find.text('Sign up with Email'), findsOneWidget);
    expect(find.text('Import self-hosted config'), findsOneWidget);
    expect(find.text('Advanced options'), findsNothing);
    expect(find.text('Sign in with Google'), findsNothing);
    expect(find.text('Sign in with GitHub'), findsNothing);
    expect(find.text('Sign in with Apple (Global)'), findsNothing);

    await tester.tap(find.text('Sign in with Email'));
    expect(email, isTrue);
    await tester.tap(find.text('Sign up with Email'));
    expect(registered, isTrue);
    await tester.tap(find.text('Import self-hosted config'));
    expect(imported, isTrue);
  });

  test('mobile OAuth supports apple custom scheme callback with S256 verifier',
      () async {
    late Uri start;
    final auth = MobileOAuth(MockClient((req) async {
      if (req.method == 'GET') {
        expect(req.url.path, '/api/auth/oauth/mobile/apple');
        return http.Response('{"mobileOAuth":"S256"}', 200);
      }
      final verifier = req.headers['X-OAuth-Browser-Key']!;
      expect(verifier.length, 64);
      expect(start.toString(), isNot(contains(verifier)));
      expect(start.queryParameters['code_challenge_method'], 'S256');
      expect(start.queryParameters['code_challenge']!.length, 43);
      expect(start.queryParameters.containsKey('redirect_port'), isFalse);
      return http.Response('{"token":"apple-session"}', 200);
    }));
    final data = await auth.browser('apple', (uri) async {
      start = uri;
      return 'plus.svc.xconnect.auth://oauth/callback?state=${uri.queryParameters['state']}&exchange_code=web_${'b' * 64}';
    });
    expect(data?['token'], 'apple-session');
  });

  for (final provider in ['google', 'apple']) {
    test('desktop loopback OAuth exchanges $provider code over local HTTP',
        () async {
      late Uri start;
      late String capturedVerifier;
      final auth = MobileOAuth(MockClient((req) async {
        if (req.method == 'GET') {
          expect(req.url.path, '/api/auth/oauth/mobile/$provider');
          expect(req.url.queryParameters['availability'], '1');
          return http.Response('{"mobileOAuth":"S256","loopback":true}', 200);
        }
        expect(req.url.path, '/api/auth/token/exchange');
        capturedVerifier = req.headers['X-OAuth-Browser-Key']!;
        expect(capturedVerifier.length, 64);
        expect(start.toString(), isNot(contains(capturedVerifier)));
        expect(start.queryParameters['code_challenge_method'], 'S256');
        expect(start.queryParameters['code_challenge']!.length, 43);
        return http.Response('{"token":"desktop-$provider"}', 200);
      }));

      final data =
          await _withRealHttp(() => auth.desktop(provider, (uri) async {
                start = uri;
                final port = int.parse(uri.queryParameters['redirect_port']!);
                final state = uri.queryParameters['state']!;
                final favicon = await http.get(
                  Uri(
                      scheme: 'http',
                      host: '127.0.0.1',
                      port: port,
                      path: '/favicon.ico'),
                );
                expect(favicon.statusCode, 404);
                final callbackResp = await http.get(Uri(
                  scheme: 'http',
                  host: '127.0.0.1',
                  port: port,
                  path: '/oauth/callback',
                  queryParameters: {
                    'state': state,
                    'exchange_code': 'web_${'c' * 64}',
                  },
                ));
                expect(callbackResp.statusCode, 200);
                expect(
                  callbackResp.headers['content-type'],
                  contains('text/html'),
                );
                expect(
                    callbackResp.headers['x-content-type-options'], 'nosniff');
                expect(callbackResp.headers['cache-control'], 'no-store');
                expect(callbackResp.body, contains('Sign-in complete'));
                return true;
              }));
      expect(data?['token'], 'desktop-$provider');
    });
  }

  test('desktop loopback OAuth requires loopback capability', () async {
    final auth = MobileOAuth(MockClient((req) async {
      return http.Response('{"mobileOAuth":"S256"}', 200);
    }));
    await expectLater(
      auth.desktop('google', (_) async => fail('must not launch browser')),
      throwsA(
        isA<AuthFailure>().having((e) => e.key, 'key', 'authUnavailable'),
      ),
    );
  });

  test('desktop loopback OAuth treats oauth_cancelled as null', () async {
    final auth = MobileOAuth(MockClient((req) async {
      if (req.method == 'GET') {
        return http.Response('{"mobileOAuth":"S256","loopback":true}', 200);
      }
      fail('cancelled flow must not exchange token');
    }));
    final data = await _withRealHttp(() => auth.desktop('github', (uri) async {
          final port = int.parse(uri.queryParameters['redirect_port']!);
          final state = uri.queryParameters['state']!;
          final resp = await http.get(Uri(
            scheme: 'http',
            host: '127.0.0.1',
            port: port,
            path: '/oauth/callback',
            queryParameters: {'state': state, 'error': 'oauth_cancelled'},
          ));
          expect(resp.statusCode, 200);
          return true;
        }));
    expect(data, isNull);
  });

  testWidgets(
      'Android shows OAuth providers inside Advanced options when experimental toggle is on',
      (tester) async {
    GlobalState.experimentalOAuthEnabled.value = true;
    addTearDown(() => GlobalState.experimentalOAuthEnabled.value = false);
    await tester.pumpWidget(MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        localizationsDelegates: const [AppLocalizations.delegate],
        home: Scaffold(
            body: MobileLogin(
                onEmail: () {},
                onRegister: () {},
                onLogin: (_) => fail('unexpected session'),
                onWeb: (_) => fail('Android must not fall back to web'),
                onImport: () {}))));
    await tester.pumpAndSettle();
    expect(find.text('Sign in with Email'), findsOneWidget);
    expect(find.text('Sign up with Email'), findsOneWidget);
    expect(find.text('Import self-hosted config'), findsOneWidget);
    expect(find.text('Advanced options'), findsOneWidget);
    expect(find.text('Sign in with Google'), findsNothing);
    expect(find.text('Sign in with GitHub'), findsNothing);
    expect(find.text('Sign in with Apple (Global)'), findsNothing);

    await tester.tap(find.text('Advanced options'));
    await tester.pumpAndSettle();
    expect(find.text('Sign in with Google'), findsOneWidget);
    expect(find.text('Sign in with GitHub'), findsOneWidget);
    expect(find.text('Sign in with Apple (Global)'), findsOneWidget);
    expect(find.textContaining('web only'), findsNothing);
  });

  testWidgets(
      'iOS keeps OAuth inside Advanced options when experimental toggle is on',
      (tester) async {
    GlobalState.experimentalOAuthEnabled.value = true;
    addTearDown(() => GlobalState.experimentalOAuthEnabled.value = false);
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
    expect(find.text('Advanced options'), findsOneWidget);
    expect(find.text('Sign in with Apple (Global)'), findsNothing);

    await tester.tap(find.text('Advanced options'));
    await tester.pumpAndSettle();
    expect(find.text('Sign in with Google'), findsOneWidget);
    expect(find.text('Sign in with GitHub'), findsOneWidget);
    expect(find.text('Sign in with Apple (Global)'), findsOneWidget);
    expect(find.textContaining('web only'), findsNothing);
  });

  testWidgets(
      'iOS shows fallback message and Global Apple switch when native Apple fails',
      (tester) async {
    GlobalState.experimentalOAuthEnabled.value = true;
    addTearDown(() => GlobalState.experimentalOAuthEnabled.value = false);
    const channel = MethodChannel('plus.svc.xconnect/native');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'appleSignIn') {
        throw PlatformException(
            code: 'apple_authorization_failed', message: '1000');
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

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
    await tester.tap(find.text('Advanced options'));
    await tester.pumpAndSettle();
    expect(find.text('Sign in with Apple (Global)'), findsOneWidget);

    await tester.tap(find.text('Sign in with Apple (Global)'));
    await tester.pumpAndSettle();

    expect(
        find.text(
            'This device’s Apple Account could not sign in. Tap below to sign in with Apple (Global).'),
        findsOneWidget);
    expect(find.text('Sign in with Apple (Global)'), findsNWidgets(2));
  });

  test('googleNativeClientId validates availability response', () async {
    const validId = '1234567890-abc.apps.googleusercontent.com';
    final ok = MobileOAuth(MockClient((req) async {
      expect(req.method, 'GET');
      expect(req.url.host, 'accounts.svc.plus');
      expect(req.url.path, '/api/auth/oauth/mobile/google');
      expect(req.url.queryParameters['availability'], '1');
      expect(req.followRedirects, isFalse);
      return http.Response('{"nativeClientId":"$validId"}', 200);
    }));
    expect(await ok.googleNativeClientId(), validId);

    final missing = MobileOAuth(MockClient((_) async {
      return http.Response('{"mobileOAuth":"S256"}', 200);
    }));
    expect(await missing.googleNativeClientId(), isNull);

    final invalidSuffix = MobileOAuth(MockClient((_) async {
      return http.Response('{"nativeClientId":"not-a-google-id"}', 200);
    }));
    expect(await invalidSuffix.googleNativeClientId(), isNull);

    final non200 = MobileOAuth(MockClient((_) async {
      return http.Response('{"nativeClientId":"$validId"}', 503);
    }));
    expect(await non200.googleNativeClientId(), isNull);

    final throwsErr = MobileOAuth(MockClient((_) async {
      throw const SocketException('offline');
    }));
    expect(await throwsErr.googleNativeClientId(), isNull);
  });

  test('googleNative signs in returning user directly', () async {
    final auth = MobileOAuth(MockClient((req) async {
      expect(req.method, 'POST');
      expect(req.url.host, 'accounts.svc.plus');
      expect(req.url.scheme, 'https');
      expect(req.url.path, '/api/auth/oauth/google/native');
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      expect(body['idToken'], 'google-id-token');
      expect(body['nonce'], 'raw-nonce');
      return http.Response('{"token":"google-session"}', 200);
    }));
    final data = await auth.googleNative({
      'idToken': 'google-id-token',
      'nonce': 'raw-nonce',
    });
    expect(data['token'], 'google-session');
    expect(auth.email, isNull);
  });

  test(
      'googleNative enrollment binds email, retries invalid OTP and consumes pending token',
      () async {
    final requests = <String>[];
    final auth = MobileOAuth(MockClient((req) async {
      expect(req.url.host, 'accounts.svc.plus');
      expect(req.url.scheme, 'https');
      final data = jsonDecode(req.body) as Map<String, dynamic>;
      requests.add(req.url.path);
      if (req.url.path == '/api/auth/oauth/google/native') {
        expect(data['idToken'], 'google-id-token');
        expect(data['nonce'], 'raw-nonce');
        return http.Response(
            '{"requiresEmailBinding":true,"enrollmentToken":"google-pending","email":"user@example.org"}',
            200);
      }
      expect(req.url.path, '/api/auth/token/exchange');
      expect(data['enrollment_token'], 'google-pending');
      if (data['action'] == 'send_email') {
        return http.Response('{"emailSent":true}', 200);
      }
      expect(data['action'], 'confirm_email');
      if (data['code'] != '246810') {
        return http.Response('{"error":"invalid_code"}', 400);
      }
      return http.Response('{"token":"google-bound-session"}', 200);
    }));
    final initial = await auth.googleNative({
      'idToken': 'google-id-token',
      'nonce': 'raw-nonce',
    });
    expect(initial['requiresEmailBinding'], isTrue);
    expect(auth.email, 'user@example.org');
    await auth.send();
    await expectLater(auth.confirm('000000'),
        throwsA(isA<AuthFailure>().having((e) => e.key, 'key', 'authBadCode')));
    expect((await auth.confirm('246810'))['token'], 'google-bound-session');
    await expectLater(() => auth.send(), throwsA(isA<AuthFailure>()));
    expect(requests.length, 4);
  });
}
