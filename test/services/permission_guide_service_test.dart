import 'package:flutter_test/flutter_test.dart';
import 'package:xconnect/services/permission_guide_service.dart';

void main() {
  group('PermissionGuideService.looksLikePacketTunnelPermissionDenied', () {
    test('matches Android VPN permission lifecycle markers', () {
      expect(
        PermissionGuideService.looksLikePacketTunnelPermissionDenied(
          'vpn_permission_requested',
        ),
        isTrue,
      );
      expect(
        PermissionGuideService.looksLikePacketTunnelPermissionDenied(
          'vpn_permission_denied',
        ),
        isTrue,
      );
      expect(
        PermissionGuideService.looksLikePacketTunnelPermissionDenied(
          'vpn_permission_required',
        ),
        isTrue,
      );
    });

    test('matches Apple NEVPNErrorDomain read/write and cancel errors', () {
      expect(
        PermissionGuideService.looksLikePacketTunnelPermissionDenied(
          'Error Domain=NEVPNErrorDomain Code=5 "permission denied"',
        ),
        isTrue,
      );
      expect(
        PermissionGuideService.looksLikePacketTunnelPermissionDenied(
          'NEVPNErrorDomain code=5 configurationReadWriteFailed',
        ),
        isTrue,
      );
      expect(
        PermissionGuideService.looksLikePacketTunnelPermissionDenied(
          'User canceled authorization prompt',
        ),
        isTrue,
      );
    });

    test('ignores unrelated failures', () {
      expect(
        PermissionGuideService.looksLikePacketTunnelPermissionDenied(
          'xray_start_failed',
        ),
        isFalse,
      );
    });
  });
}
