import 'dart:math';
import 'package:cryptography/cryptography.dart';
import 'dart:convert';
import 'package:http/http.dart' as http;

class AuthFailure implements Exception {
  const AuthFailure(this.key);
  final String key;
}

/// Credentials and pending enrollment tokens stay in memory and are only sent
/// to the first-party authentication service, never a custom workspace.
class MobileOAuth {
  MobileOAuth(this.client);
  final http.Client client;
  String? _pending;
  String? email;

  Future<Map<String, dynamic>> apple(Map<String, String> credentials) async {
    final data = await _post('oauth/apple/native', credentials);
    return _accept(data);
  }

  Future<Map<String, dynamic>?> browser(
      String provider, Future<String?> Function(Uri) open) async {
    if (!{'google', 'github'}.contains(provider)) {
      throw const AuthFailure('authUnavailable');
    }
    final path = '/api/auth/oauth/mobile/$provider';
    final check = http.Request(
        'GET', Uri.https('accounts.svc.plus', path, {'availability': '1'}))
      ..followRedirects = false;
    final ready = await client
        .send(check)
        .then(http.Response.fromStream)
        .timeout(const Duration(seconds: 10));
    if (ready.statusCode != 200 ||
        jsonDecode(ready.body)['mobileOAuth'] != 'S256') {
      throw const AuthFailure('authUnavailable');
    }
    final random = Random.secure();
    String key() => List.generate(
            32, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'))
        .join();
    final verifier = key();
    final state = key();
    final digest = await Sha256().hash(utf8.encode(verifier));
    final callback = await open(Uri.https('accounts.svc.plus', path, {
      'state': state,
      'code_challenge_method': 'S256',
      'code_challenge': base64Url.encode(digest.bytes).replaceAll('=', '')
    }));
    if (callback == null) return null;
    final uri = Uri.parse(callback);
    if (uri.scheme != 'plus.svc.xconnect.auth' ||
        uri.authority != 'oauth' ||
        uri.path != '/callback' ||
        uri.hasFragment ||
        uri.queryParameters['state'] != state ||
        uri.queryParametersAll.values.any((v) => v.length != 1)) {
      throw const AuthFailure('authExpired');
    }
    if (uri.queryParameters['error'] == 'oauth_cancelled') return null;
    final code = uri.queryParameters['exchange_code'] ?? '';
    if (!RegExp(r'^(bind_)?web_[0-9a-f]{64}$').hasMatch(code)) {
      throw const AuthFailure('authExpired');
    }
    return _accept(await _post('token/exchange', {'exchange_code': code},
        verifier: verifier));
  }

  Map<String, dynamic> _accept(Map<String, dynamic> data) {
    if (data['requiresEmailBinding'] == true) {
      final token = data['enrollmentToken'];
      final address = data['email'];
      if (token is! String ||
          token.isEmpty ||
          address is! String ||
          address.isEmpty) {
        throw const AuthFailure('connectorLoginFailed');
      }
      _pending = token;
      email = address;
    }
    return data;
  }

  Future<void> send() async {
    final data = await _exchange('send_email');
    if (data['emailSent'] != true) throw const AuthFailure('authSendFailed');
  }

  Future<Map<String, dynamic>> confirm(String code) async {
    if (!RegExp(r'^\d{6}$').hasMatch(code)) {
      throw const AuthFailure('authBadCode');
    }
    final data = await _exchange('confirm_email', code);
    _pending = null;
    return data;
  }

  Future<Map<String, dynamic>> _exchange(String action, [String? code]) {
    if (_pending == null) throw const AuthFailure('authExpired');
    return _post('token/exchange', {
      'action': action,
      'enrollment_token': _pending,
      if (code != null) 'code': code
    });
  }

  Future<Map<String, dynamic>> _post(String endpoint, Map<String, dynamic> body,
      {String? verifier}) async {
    final request = http.Request(
        'POST', Uri.https('accounts.svc.plus', '/api/auth/$endpoint'))
      ..followRedirects = false
      ..headers['Content-Type'] = 'application/json'
      ..body = jsonEncode(body);
    if (verifier != null) request.headers['X-OAuth-Browser-Key'] = verifier;
    final response = await client
        .send(request)
        .then(http.Response.fromStream)
        .timeout(const Duration(seconds: 25));
    final data =
        jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
    if (response.statusCode != 200) {
      throw AuthFailure(switch (data['error']) {
        'invalid_code' || 'verification_required' => 'authBadCode',
        'oauth_enrollment_expired' ||
        'email_already_exists' ||
        'verification_locked' =>
          'authExpired',
        'verification_failed' => 'authSendFailed',
        'email_not_verified' => 'authUnverified',
        _ => response.statusCode == 429
            ? 'connectorLoginTryLater'
            : 'connectorLoginFailed',
      });
    }
    return data;
  }
}
