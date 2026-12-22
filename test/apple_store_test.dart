import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:xconnect/services/apple_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const token = '01234567-1234-1234-1234-123456789abc';
  const id = 'plus.svc.xconnect.plusgo.monthly';
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final events = <String>[];
  late AppleStore store;
  var code = 200;
  var responseBody = '';
  var finished = true;
  Object reply = [];
  setUp(() {
    events.clear();
    finished = true;
    code = 200;
    responseBody = '';
    reply = [
      {'jws': 'signed.payload.signature'}
    ];
    store = AppleStore(MockClient((req) async {
      expect(req.headers['Authorization'], 'Bearer session');
      expect(req.headers['Cookie'], 'sid=test');
      events.add(req.url.path);
      if (req.method == 'GET') {
        if (code == 401) return http.Response(responseBody, code);
        return http.Response(
            jsonEncode({
              'appAccountToken': token,
              'products': [
                {'productId': id, 'planId': 'PLUS'},
                {
                  'productId': 'plus.svc.xconnect.plus.monthly',
                  'planId': 'PLUS-MONTHLY-2026'
                },
                {
                  'productId': 'plus.svc.xconnect.pro.monthly',
                  'planId': 'PRO-MONTHLY-V2'
                },
                {'productId': 'unknown', 'planId': 'PLUS'}
              ]
            }),
            200);
      }
      expect(req.method, 'POST');
      expect(jsonDecode(req.body),
          {'signedTransactionInfo': 'signed.payload.signature'});
      return http.Response(responseBody, code);
    }), Uri.https('example.org', '/api/account/apple/'),
        {'Authorization': 'Bearer session', 'Cookie': 'sid=test'});
    messenger.setMockMethodCallHandler(AppleStore.channel, (call) async {
      events.add(call.method);
      if (call.method == 'finish') return finished;
      if (call.method == 'manageSubscriptions') return true;
      if (call.method == 'storefront') return 'USA';
      expect(call.arguments['token'], token);
      if (call.method == 'purchase') expect(call.arguments['ids'], [id]);
      return reply;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(AppleStore.channel, null));
  for (final action in ['purchase', 'restore', 'unfinished']) {
    test('$action syncs before finish', () async {
      final args = await store.catalog();
      expect(args['ids'], AppleStore.plans.keys.toList());
      expect(
          await store.transact(action, args,
              id: action == 'purchase' ? id : null),
          'appleDone');
      expect(events, [
        '/api/account/apple/catalog',
        action,
        '/api/account/apple/sync',
        'finish'
      ]);
    });
  }
  test('failed native finish reports retry after sync', () async {
    finished = false;
    expect(await store.transact('unfinished', await store.catalog()),
        'appleRetry');
    expect(events.last, 'finish');
  });
  test('non-200 leaves unfinished for retry', () async {
    code = 201;
    expect(
        await store.transact('restore', await store.catalog()), 'appleRetry');
    expect(events, isNot(contains('finish')));
  });
  test('401 catalog throws appleSessionExpired', () async {
    code = 401;
    expect(
      () => store.catalog(),
      throwsA(
        isA<AppleStoreException>()
            .having((e) => e.code, 'code', 'appleSessionExpired'),
      ),
    );
  });
  test('403 invalid_claim returns appleAccountMismatch without finish',
      () async {
    final args = await store.catalog();
    code = 403;
    responseBody = jsonEncode({'error': 'invalid_claim'});
    expect(await store.transact('restore', args), 'appleAccountMismatch');
    expect(events, isNot(contains('finish')));
  });
  test('403 read_only_account returns appleReadOnly without finish', () async {
    final args = await store.catalog();
    code = 403;
    responseBody = jsonEncode({'error': 'read_only_account'});
    expect(await store.transact('purchase', args, id: id), 'appleReadOnly');
    expect(events, isNot(contains('finish')));
  });
  test('native accountMismatch returns appleAccountMismatch', () async {
    final args = await store.catalog();
    reply = 'accountMismatch';
    expect(await store.transact('restore', args), 'appleAccountMismatch');
    expect(events, isNot(contains('finish')));
  });
  test('storefront detection identifies mainland China and passes Global',
      () async {
    expect(AppleStore.isMainlandChinaStorefront('CHN'), isTrue);
    expect(AppleStore.isMainlandChinaStorefront('chn'), isTrue);
    expect(AppleStore.isMainlandChinaStorefront('CN'), isTrue);
    expect(AppleStore.isMainlandChinaStorefront('USA'), isFalse);
    expect(AppleStore.isMainlandChinaStorefront(''), isFalse);
    expect(AppleStore.isMainlandChinaStorefront(null), isFalse);
    expect(await AppleStore.currentStorefront(), 'USA');
  });
  test('native chinaStorefront returns appleChinaStorefront without finish',
      () async {
    final args = await store.catalog();
    reply = 'chinaStorefront';
    expect(
        await store.transact('purchase', args, id: id), 'appleChinaStorefront');
    expect(events, isNot(contains('finish')));
  });
  test('manageSubscriptions invokes native StoreKit sheet', () async {
    expect(await AppleStore.manageSubscriptions(), isTrue);
    expect(events, ['manageSubscriptions']);
  });
  test('cancel, pending and empty never sync', () async {
    final args = await store.catalog();
    reply = 'cancelled';
    expect(await store.transact('purchase', args, id: id), 'appleCancelled');
    reply = 'pending';
    expect(await store.transact('purchase', args, id: id), 'applePending');
    reply = [];
    expect(await store.transact('restore', args), 'appleEmpty');
    expect(events,
        ['/api/account/apple/catalog', 'purchase', 'purchase', 'restore']);
  });

  test(
      'alreadyFinished entitlement syncs silently without finish and deduplicates',
      () async {
    final syncedKeys = <String>{};
    final args = await store.catalog();
    reply = [
      {
        'id': 'tx-finished-1',
        'jws': 'signed.payload.signature',
        'alreadyFinished': 'true',
      }
    ];
    expect(
      await store.transact('unfinished', args, syncedKeys: syncedKeys),
      'appleSilentDone',
    );
    expect(events, isNot(contains('finish')));
    expect(events.where((e) => e == '/api/account/apple/sync').length, 1);

    // Second pass with the same syncedKeys skips duplicate sync POST.
    expect(
      await store.transact('unfinished', args, syncedKeys: syncedKeys),
      'appleEmpty',
    );
    expect(events.where((e) => e == '/api/account/apple/sync').length, 1);
  });

  test('sendRequest callback is invoked for both catalog and sync', () async {
    final intercepted = <String>[];
    final customStore = AppleStore(
      MockClient((_) async => throw StateError('should use sendRequest')),
      Uri.https('example.org', '/api/account/apple/'),
      {'Authorization': 'Bearer session'},
      sendRequest: (buildRequest, headers) async {
        final req = buildRequest(headers);
        intercepted.add('${req.method} ${req.url.path}');
        if (req.method == 'GET') {
          return http.Response(
            jsonEncode({
              'appAccountToken': token,
              'products': [
                {'productId': id, 'planId': 'PLUS'},
              ],
            }),
            200,
          );
        }
        return http.Response('{"ok":true}', 200);
      },
    );
    final args = await customStore.catalog();
    expect(await customStore.transact('restore', args), 'appleDone');
    expect(intercepted, [
      'GET /api/account/apple/catalog',
      'POST /api/account/apple/sync',
    ]);
  });
}
