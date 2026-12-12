import 'dart:io';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xconnect/l10n/app_localizations.dart';
import 'package:xconnect/screens/subscription_screen.dart';
import 'package:xconnect/services/session/network_access_policy.dart';
import 'package:xconnect/services/vpn_config_service.dart';
import 'package:xconnect/services/sync/xray_config_writer.dart';
import 'package:xconnect/utils/global_config.dart';

const link = 'vless://11111111-1111-4111-8111-111111111111@edge.example:443'
    '?type=xhttp&security=tls&path=%2Fsecure#custom-connection';
const testEncryption = 'mlkem768x25519.native.0rtt.test-key-material';

Map<String, dynamic> _normalizeProxy(Map<String, dynamic> config) {
  final proxy = (config['outbounds'] as List)
      .cast<Map<String, dynamic>>()
      .firstWhere((outbound) => outbound['tag'] == 'proxy');
  return VpnConfig.normalizeProxyOutboundFlow(proxy);
}

Map _proxyUser(Map<String, dynamic> proxy) =>
    proxy['settings']['vnext'][0]['users'][0] as Map;

Future<void> submitImport(WidgetTester tester) async {
  final button = find.byType(FilledButton);
  await tester.runAsync(() => tester.tap(button));
  await tester.pump();
  final deadline = DateTime.now().add(const Duration(seconds: 30));
  while (button.evaluate().isNotEmpty &&
      tester.widget<FilledButton>(button).onPressed == null &&
      DateTime.now().isBefore(deadline)) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final policy = NetworkAccessPolicy.instance;
  late Directory support;

  setUpAll(() async {
    support = await Directory.systemTemp.createTemp('xconnect-import-test-');
    GlobalApplicationConfig.localConfigPathOverride =
        '${support.path}/vpn_nodes.json';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => support.path,
    );
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler('flutter/assets', (message) async {
      final key = utf8.decode(message!.buffer.asUint8List());
      if (key == 'macos/Runner/Configs/AppInfo.xcconfig') {
        return ByteData.sublistView(Uint8List.fromList(
          utf8.encode('PRODUCT_BUNDLE_IDENTIFIER=plus.svc.xconnect'),
        ));
      }
      return null;
    });
    await DnsConfig.init();
    await XhttpAdvancedConfig.init();
  });

  setUp(() async {
    policy.dedicated = false;
    policy.invalidate(signedIn: true);
    await VpnConfig.importFromJson('[]');
  });

  tearDownAll(() async {
    GlobalApplicationConfig.localConfigPathOverride = null;
    await support.delete(recursive: true);
  });

  test('personal import persists and remains usable during account sync',
      () async {
    final saved = await VpnConfig.generateFromVlessUri(
      vlessUri: link,
      password: '',
      bundleId: 'plus.svc.xconnect',
      setMessage: (_) {},
      logMessage: (_) {},
    );
    expect(saved, isTrue);
    await VpnConfig.load();
    final node = VpnConfig.nodes.single;
    expect(node.name, 'custom-connection');
    expect(await File(node.configPath).readAsString(), contains('/secure'));
    expect(policy.canUse(serviceName: 'xconnect.sync.managed'), isFalse);
    policy.dedicated = true;
    expect(VpnConfig.nodes.single.name, 'custom-connection');
  });

  test('saves REALITY fields and Vision through tunnel normalization',
      () async {
    const publicKey = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
    const realityLink = 'vless://11111111-1111-4111-8111-111111111111'
        '@edge.example:443?type=tcp&security=reality&sni=front.example'
        '&fp=firefox&pbk=$publicKey&sid=0123456789abcdef&spx=%2Fexample'
        '&pqv=verification-key&flow=xtls-rprx-vision#reality';
    expect(
      await VpnConfig.generateFromVlessUri(
        vlessUri: realityLink,
        password: '',
        bundleId: 'plus.svc.xconnect',
        setMessage: (_) {},
        logMessage: (_) {},
      ),
      isTrue,
    );
    await VpnConfig.load();
    final config = jsonDecode(
      await File(VpnConfig.nodes.single.configPath).readAsString(),
    ) as Map<String, dynamic>;
    final proxy = _normalizeProxy(config);
    final stream = proxy['streamSettings'] as Map;
    expect(stream['security'], 'reality');
    expect(stream['tlsSettings'], isNull);
    expect(stream['realitySettings'], {
      'serverName': 'front.example',
      'fingerprint': 'firefox',
      'password': publicKey,
      'shortId': '0123456789abcdef',
      'spiderX': '/example',
      'mldsa65Verify': 'verification-key',
    });
    expect(_proxyUser(proxy)['encryption'], 'none');
    expect(_proxyUser(proxy)['flow'], DnsConfig.normalizeVisionFlow(null));
    expect(VpnConfig.supportsTrafficRouting(config), isTrue);
  });

  test('keeps encrypted XHTTP parameters when applying runtime settings',
      () async {
    const encryptedLink =
        'vless://11111111-1111-4111-8111-111111111111@edge.example:443'
        '?type=xhttp&security=tls&host=alt.example&sni=alt.example'
        '&encryption=$testEncryption&flow=xtls-rprx-vision'
        '&path=%2Fsplit&mode=auto&alpn=h2#encrypted';
    expect(
      await VpnConfig.generateFromVlessUri(
        vlessUri: encryptedLink,
        password: '',
        bundleId: 'plus.svc.xconnect',
        setMessage: (_) {},
        logMessage: (_) {},
      ),
      isTrue,
    );
    final config = jsonDecode(
      await File(VpnConfig.nodes.single.configPath).readAsString(),
    ) as Map<String, dynamic>;
    VpnConfig.applyXhttpAdvancedSettings(config);
    final proxy = _normalizeProxy(config);
    final stream = proxy['streamSettings'] as Map;
    expect(stream['tlsSettings']['serverName'], 'alt.example');
    expect(stream['tlsSettings']['alpn'], ['h2']);
    expect(stream['xhttpSettings']['host'], 'alt.example');
    expect(stream['xhttpSettings']['path'], '/split');
    expect(stream['xhttpSettings']['mode'], 'auto');
    expect(_proxyUser(proxy)['encryption'], testEncryption);
    expect(_proxyUser(proxy)['flow'], DnsConfig.normalizeVisionFlow(null));
  });

  test('rejects REALITY links missing the public key', () {
    expect(
      () => VpnConfig.parseVlessUri(
        'vless://11111111-1111-4111-8111-111111111111@edge.example:443'
        '?type=raw&security=reality&sni=front.example#invalid',
      ),
      throwsFormatException,
    );
  });

  test('same-prefix and same-name imports own independent durable files',
      () async {
    for (final uri in [
      link,
      link.replaceAll('custom-connection', 'custom-second'),
      link
    ]) {
      expect(
          await VpnConfig.generateFromVlessUri(
            vlessUri: uri,
            password: '',
            bundleId: 'plus.svc.xconnect',
            setMessage: (_) {},
            logMessage: (_) {},
          ),
          isTrue);
    }
    final original = VpnConfig.allNodes.toList();
    expect(original.map((n) => n.configPath).toSet(), hasLength(3));
    expect(original.map((n) => n.serviceName).toSet(), hasLength(3));
    expect(original.map((n) => n.name).toSet(), hasLength(3));
    final contents = {
      for (final n in original)
        n.configPath: await File(n.configPath).readAsString()
    };
    final managedPath = await XrayConfigWriter.writeConfigForNode(
        json: contents.values.first,
        nodeName: original.first.name,
        nodeId: 'node-a');
    await XrayConfigWriter.registerNode(
        configPath: managedPath,
        nodeName: original.first.name,
        nodeId: 'node-a');
    expect(VpnConfig.allNodes, hasLength(4));
    await XrayConfigWriter.pruneSyncedNodes({});
    policy.invalidate(signedIn: false);
    await VpnConfig.load();
    expect(VpnConfig.allNodes, hasLength(3));
    for (final n in original) {
      expect(await File(n.configPath).readAsString(), contents[n.configPath]);
      expect(VpnConfig.getNodeByName(n.name)?.isManaged, isFalse);
    }
  });

  testWidgets('successful save returns home and publishes the imported node',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: const [AppLocalizations.delegate],
      home: Builder(builder: (context) {
        return Scaffold(
          body: TextButton(
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => const SubscriptionScreen(initialVlessUri: link),
            )),
            child: const Text('Import'),
          ),
        );
      }),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Import'));
    await tester.pumpAndSettle();
    final revision = GlobalState.nodeListRevision.value;
    await submitImport(tester);
    expect(find.byType(SubscriptionScreen), findsNothing);
    expect(find.text('Connection saved'), findsOneWidget);
    expect(GlobalState.nodeListRevision.value, revision + 1);
    expect(GlobalState.lastImportedNodeName.value, 'custom-connection');
    expect(VpnConfig.nodes.single.name, 'custom-connection');
  });

  testWidgets('manual entry is a single VLESS link paste field',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(
      localizationsDelegates: [AppLocalizations.delegate],
      home: SubscriptionScreen(simplifiedPasteOnly: true),
    ));
    await tester.pumpAndSettle();

    expect(find.byType(TextField), findsOneWidget);
    expect(find.byKey(const Key('vless-link-input')), findsOneWidget);
    expect(find.text('Paste Link'), findsNWidgets(2));
    expect(find.text('Import Link'), findsOneWidget);
    expect(find.text('Only VLESS links beginning with vless:// are supported.'),
        findsOneWidget);
  });

  testWidgets('manual entry rejects non-VLESS links', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      localizationsDelegates: [AppLocalizations.delegate],
      home: SubscriptionScreen(
        initialVlessUri: 'vmess://unsupported',
        simplifiedPasteOnly: true,
      ),
    ));
    await tester.pumpAndSettle();
    await submitImport(tester);

    expect(find.text('Invalid connection link'), findsOneWidget);
    expect(VpnConfig.allNodes, isEmpty);
  });

  testWidgets('simplified entry saves valid VLESS links', (tester) async {
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: const [AppLocalizations.delegate],
      home: Builder(builder: (context) {
        return Scaffold(
          body: TextButton(
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => const SubscriptionScreen(
                initialVlessUri: link,
                simplifiedPasteOnly: true,
              ),
            )),
            child: const Text('Import'),
          ),
        );
      }),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Import'));
    await tester.pumpAndSettle();
    final revision = GlobalState.nodeListRevision.value;
    await submitImport(tester);
    expect(find.byType(SubscriptionScreen), findsNothing);
    expect(find.text('Connection saved'), findsOneWidget);
    expect(GlobalState.nodeListRevision.value, revision + 1);
    expect(GlobalState.lastImportedNodeName.value, 'custom-connection');
  });

  testWidgets('desktop manual entry preserves multi-field connection form',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(
      localizationsDelegates: [AppLocalizations.delegate],
      home: SubscriptionScreen(simplifiedPasteOnly: false),
    ));
    await tester.pumpAndSettle();

    expect(find.text('Add Connection'), findsOneWidget);
    expect(find.byType(TextField), findsNWidgets(5));
    expect(find.text('Connection Link (Optional)'), findsOneWidget);
    expect(find.text('Connection Name (e.g., Work)'), findsOneWidget);
    expect(find.text('Endpoint'), findsOneWidget);
    expect(find.text('Port'), findsOneWidget);
    expect(find.text('UUID'), findsOneWidget);
    expect(find.text('Only VLESS links beginning with vless:// are supported.'),
        findsNothing);
    expect(find.textContaining('accounts.example.com'), findsNothing);
    expect(find.textContaining('账单'), findsNothing);
    expect(find.textContaining('余额'), findsNothing);
  });

  testWidgets('default SubscriptionScreen uses multi-field form on desktop',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(
      localizationsDelegates: [AppLocalizations.delegate],
      home: SubscriptionScreen(),
    ));
    await tester.pumpAndSettle();

    expect(find.text('Add Connection'), findsOneWidget);
    expect(find.byType(TextField), findsNWidgets(5));
  });

  testWidgets('failed save stays retryable and does not publish a node',
      (tester) async {
    // A directory at the destination causes an actual filesystem write error.
    final configPath = await tester.runAsync(() async {
      final path = await GlobalApplicationConfig.getLocalConfigPath();
      final blocked = Directory(path);
      if (await File(blocked.path).exists()) {
        await File(blocked.path).delete();
      }
      await blocked.create(recursive: true);
      return blocked;
    });
    await tester.pumpWidget(const MaterialApp(
      localizationsDelegates: [AppLocalizations.delegate],
      home: SubscriptionScreen(initialVlessUri: link),
    ));
    await tester.pumpAndSettle();
    final revision = GlobalState.nodeListRevision.value;
    await submitImport(tester);
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNotNull);
    expect(find.byType(SubscriptionScreen), findsOneWidget);
    expect(GlobalState.nodeListRevision.value, revision);
    expect(VpnConfig.allNodes, isEmpty);
    await tester.runAsync(() => configPath!.delete());
  });
}
