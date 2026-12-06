import 'package:cupertino_ui/cupertino_ui.dart'
    show GlobalCupertinoLocalizations;
import 'package:flutter_localizations/flutter_localizations.dart'
    show GlobalWidgetsLocalizations;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xconnect/l10n/app_localizations.dart';
import 'package:xconnect/services/permission_guide_service.dart';
import 'package:xconnect/utils/app_theme.dart';
import 'package:xconnect/utils/global_config.dart' show GlobalState;
import 'package:xconnect/widgets/permission_guide_dialog.dart';

Widget _buildHost(void Function(BuildContext) onReady) {
  return MaterialApp(
    theme: AppTheme.lightTheme,
    locale: const Locale('zh'),
    supportedLocales: const [Locale('en'), Locale('zh')],
    localizationsDelegates: const [
      AppLocalizations.delegate,
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    home: Scaffold(
      body: Builder(
        builder: (context) => ElevatedButton(
          onPressed: () => onReady(context),
          child: const Text('open'),
        ),
      ),
    ),
  );
}

PermissionGuideReport _reportWithPacketTunnel({required bool passed}) {
  return PermissionGuideReport([
    const PermissionCheckItem(
      id: 'app_support_rw',
      passed: true,
      detail: 'Application Support read/write is available.',
      suggestion: '',
    ),
    PermissionCheckItem(
      id: 'packet_tunnel',
      passed: passed,
      detail: passed
          ? 'Packet Tunnel status: disconnected (no active utun interface)'
          : 'Packet Tunnel manager is not configured.',
      suggestion: passed
          ? ''
          : 'Click "Authorize System VPN" below to trigger the macOS NetworkExtension authorization prompt, then choose Allow.',
    ),
    const PermissionCheckItem(
      id: 'launch_agent',
      passed: true,
      detail: 'LaunchAgent bootstrap context is available.',
      suggestion: '',
    ),
    const PermissionCheckItem(
      id: 'network_query',
      passed: true,
      detail: 'System network query commands are available.',
      suggestion: '',
    ),
  ]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    PermissionGuideService.inspectSystemPermissionsOverride = null;
    PermissionGuideService.requestPacketTunnelAuthorizationOverride = null;
    PermissionGuideService.openVpnSettingsOverride = null;
    PermissionGuideService.openSecuritySettingsOverride = null;
    GlobalState.permissionGuideDone.value = false;
  });

  testWidgets(
      'shows step 1, packet tunnel failure, and Authorize System VPN button when unconfigured',
      (tester) async {
    GlobalState.permissionGuideDone.value = false;
    PermissionGuideService.inspectSystemPermissionsOverride =
        () async => _reportWithPacketTunnel(passed: false);
    PermissionGuideService.requestPacketTunnelAuthorizationOverride =
        () async => (ok: true, message: 'ok');
    PermissionGuideService.openVpnSettingsOverride = () async {};

    await tester.pumpWidget(
      _buildHost((ctx) => showPermissionGuideDialog(ctx)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('请按以下步骤完成系统 VPN 与后台权限授权：'), findsOneWidget);
    expect(find.textContaining('1. 允许应用读写 Application Support 配置目录'), findsOneWidget);
    expect(find.text('系统 VPN Packet Tunnel 权限: 未通过'), findsOneWidget);
    expect(find.text('请求系统 VPN 授权'), findsOneWidget);
    expect(find.text('打开 VPN 设置'), findsOneWidget);
  });

  testWidgets(
      'tapping Authorize System VPN triggers authorization and updates status in-place',
      (tester) async {
    var authorized = false;
    GlobalState.permissionGuideDone.value = false;
    PermissionGuideService.inspectSystemPermissionsOverride =
        () async => _reportWithPacketTunnel(passed: authorized);
    PermissionGuideService.requestPacketTunnelAuthorizationOverride = () async {
      authorized = true;
      return (ok: true, message: 'System VPN 配置已注册到系统列表');
    };
    PermissionGuideService.openVpnSettingsOverride = () async {};

    await tester.pumpWidget(
      _buildHost((ctx) => showPermissionGuideDialog(ctx)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('系统 VPN Packet Tunnel 权限: 未通过'), findsOneWidget);

    await tester.tap(find.text('请求系统 VPN 授权'));
    await tester.pumpAndSettle();

    expect(find.text('系统 VPN Packet Tunnel 权限: 通过'), findsOneWidget);
    expect(find.text('请求系统 VPN 授权'), findsNothing);
    expect(GlobalState.permissionGuideDone.value, isTrue);

    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();

    expect(find.text('部分检查未通过，请完成系统权限后重试。'), findsNothing);
    expect(GlobalState.permissionGuideDone.value, isTrue);
  });

  testWidgets(
      'displays inline error when VPN authorization fails and refreshes on Recheck',
      (tester) async {
    var authorized = false;
    GlobalState.permissionGuideDone.value = false;
    PermissionGuideService.inspectSystemPermissionsOverride =
        () async => _reportWithPacketTunnel(passed: authorized);
    PermissionGuideService.requestPacketTunnelAuthorizationOverride = () async {
      return (ok: false, message: '注册失败: permission denied');
    };
    PermissionGuideService.openVpnSettingsOverride = () async {};

    await tester.pumpWidget(
      _buildHost((ctx) => showPermissionGuideDialog(ctx)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('请求系统 VPN 授权'));
    await tester.pumpAndSettle();

    expect(find.textContaining('系统 VPN 授权未完成'), findsOneWidget);
    expect(find.textContaining('permission denied'), findsOneWidget);
    expect(find.text('系统 VPN Packet Tunnel 权限: 未通过'), findsOneWidget);

    authorized = true;
    await tester.tap(find.text('重新检查'));
    await tester.pumpAndSettle();

    expect(find.text('系统 VPN Packet Tunnel 权限: 通过'), findsOneWidget);
    expect(GlobalState.permissionGuideDone.value, isTrue);
  });
}
