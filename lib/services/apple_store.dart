import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

class AppleStoreException implements Exception {
  const AppleStoreException(this.code, {this.statusCode});
  final String code;
  final int? statusCode;
}

typedef AppleStoreSender = Future<http.Response> Function(
  http.Request Function(Map<String, String> headers) buildRequest,
  Map<String, String> headers,
);

class AppleStore {
  AppleStore(this.client, this.root, this.headers, {this.sendRequest});
  final http.Client client;
  final Uri root;
  final Map<String, String> headers;
  final AppleStoreSender? sendRequest;
  static const channel = MethodChannel('plus.svc.xconnect/apple');
  static const _fatalSyncCodes = {
    'appleSessionExpired',
    'authUnverified',
    'appleReadOnly',
    'appleAccountMismatch',
    'appleChinaStorefront',
  };
  static const plans = {
    'plus.svc.xconnect.plusgo.monthly': 'PLUS',
    'plus.svc.xconnect.plus.monthly': 'PLUS-MONTHLY-2026',
    'plus.svc.xconnect.pro.monthly': 'PRO-MONTHLY-V2',
  };
  static final uuid =
      RegExp(r'^[a-fA-F0-9]{8}(-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}$');

  static Future<bool> manageSubscriptions() async {
    return await channel.invokeMethod<bool>('manageSubscriptions') == true;
  }

  static Future<String?> currentStorefront() async {
    try {
      final raw = await channel.invokeMethod<String>('storefront');
      final trimmed = raw?.trim().toUpperCase() ?? '';
      return trimmed.isEmpty ? null : trimmed;
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  static bool isMainlandChinaStorefront(String? countryCode) {
    final normalized = countryCode?.trim().toUpperCase() ?? '';
    return normalized == 'CHN' || normalized == 'CN';
  }

  Future<http.Response> _send(String action, [String? signed]) async {
    http.Request buildRequest(Map<String, String> reqHeaders) {
      final request =
          http.Request(signed == null ? 'GET' : 'POST', root.resolve(action))
            ..followRedirects = false;
      request.headers.addAll(reqHeaders);
      if (signed != null) {
        request.headers['Content-Type'] = 'application/json';
        request.body = jsonEncode({'signedTransactionInfo': signed});
      }
      return request;
    }

    final response = sendRequest != null
        ? await sendRequest!(buildRequest, headers)
        : await client
            .send(buildRequest(headers))
            .then(http.Response.fromStream)
            .timeout(const Duration(seconds: 20));
    if (response.statusCode == 401) {
      throw const AppleStoreException('appleSessionExpired', statusCode: 401);
    }
    if (response.statusCode == 403) {
      String? errorCode;
      try {
        final decoded = jsonDecode(response.body);
        if (decoded is Map) {
          errorCode = decoded['error'] as String?;
        }
      } catch (_) {}
      if (errorCode == 'email_not_verified') {
        throw const AppleStoreException('authUnverified', statusCode: 403);
      }
      if (errorCode == 'read_only_account') {
        throw const AppleStoreException('appleReadOnly', statusCode: 403);
      }
      if (errorCode == 'invalid_claim') {
        throw const AppleStoreException('appleAccountMismatch',
            statusCode: 403);
      }
      throw const AppleStoreException('appleError', statusCode: 403);
    }
    if (response.statusCode != 200) {
      throw AppleStoreException('appleError', statusCode: response.statusCode);
    }
    return response;
  }

  Future<Map<String, Object>> catalog() async {
    final body = jsonDecode((await _send('catalog')).body) as Map;
    final token = body['appAccountToken'] as String;
    final ids = <String>{};
    for (final p in body['products'] as List) {
      final id = p['productId'] as String;
      if (plans.containsKey(id) && plans[id] == p['planId']) ids.add(id);
    }
    if (!uuid.hasMatch(token) || ids.isEmpty) throw const FormatException();
    return {'token': token, 'ids': ids.toList()};
  }

  Future<List<Map<String, String>>> products(Map<String, Object> args) async {
    final rows = await channel.invokeListMethod<dynamic>('products', args);
    return [for (final row in rows!) Map<String, String>.from(row as Map)];
  }

  Future<String> transact(
    String action,
    Map<String, Object> args, {
    String? id,
    Set<String>? syncedKeys,
  }) async {
    if (id != null && !(args['ids'] as List).contains(id)) {
      throw const FormatException();
    }
    final result = await channel.invokeMethod<Object>(action, {
      ...args,
      if (id != null) 'ids': [id]
    });
    if (result == 'pending') return 'applePending';
    if (result == 'cancelled') return 'appleCancelled';
    if (result == 'accountMismatch') return 'appleAccountMismatch';
    if (result == 'chinaStorefront') return 'appleChinaStorefront';
    if ((result as List).isEmpty) return 'appleEmpty';
    var failed = false;
    var anySynced = false;
    var anyFresh = false;
    for (final row in result) {
      try {
        final signed = row['jws'] as String;
        if (signed.split('.').length != 3) throw const FormatException();
        final alreadyFinished = row['alreadyFinished'] == 'true';
        final txKey = '${args['token']}:${row['id'] ?? ''}:${signed.hashCode}';
        if (alreadyFinished &&
            syncedKeys != null &&
            syncedKeys.contains(txKey)) {
          continue;
        }
        await _send('sync', signed);
        if (alreadyFinished) {
          syncedKeys?.add(txKey);
          anySynced = true;
        } else {
          if (await channel.invokeMethod<bool>('finish', {'jws': signed}) !=
              true) {
            failed = true;
          } else {
            syncedKeys?.add(txKey);
            anySynced = true;
            anyFresh = true;
          }
        }
      } on AppleStoreException catch (e) {
        if (_fatalSyncCodes.contains(e.code)) return e.code;
        failed = true;
      } catch (_) {
        failed = true;
      }
    }
    if (failed) return 'appleRetry';
    if (!anySynced) return 'appleEmpty';
    if (!anyFresh && action == 'unfinished') return 'appleSilentDone';
    return 'appleDone';
  }
}
