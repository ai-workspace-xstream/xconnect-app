import 'dart:convert';

import 'package:http/http.dart' as http;

/// Account-level Apple IAP Sandbox trial snapshot (3 days OR 5,000,000,000 bytes).
class SandboxTrialInfo {
  const SandboxTrialInfo({
    required this.status,
    required this.startedAt,
    required this.expiresAt,
    required this.quotaBytes,
    required this.usedBytes,
    this.endReason = '',
    this.endedAt,
  });

  static const int defaultQuotaBytes = 5000000000;

  final String status;
  final DateTime startedAt;
  final DateTime expiresAt;
  final int quotaBytes;
  final int usedBytes;
  final String endReason;
  final DateTime? endedAt;

  bool get isActive => status == 'active';

  bool isExpiredAt(DateTime now) {
    if (!isActive) return true;
    final utcNow = now.toUtc();
    if (!utcNow.isBefore(expiresAt.toUtc())) return true;
    return usedBytes >= (quotaBytes > 0 ? quotaBytes : defaultQuotaBytes);
  }

  String effectiveEndReason(DateTime now) {
    if (endReason.isNotEmpty) return endReason;
    final utcNow = now.toUtc();
    if (!utcNow.isBefore(expiresAt.toUtc())) return 'time_limit';
    if (usedBytes >= (quotaBytes > 0 ? quotaBytes : defaultQuotaBytes)) {
      return 'quota_exceeded';
    }
    return '';
  }

  Duration remainingTime(DateTime now) {
    final diff = expiresAt.toUtc().difference(now.toUtc());
    return diff.isNegative ? Duration.zero : diff;
  }

  double usageRatio() {
    final cap = quotaBytes > 0 ? quotaBytes : defaultQuotaBytes;
    final ratio = usedBytes / cap;
    if (ratio < 0) return 0;
    if (ratio > 1) return 1;
    return ratio;
  }

  static SandboxTrialInfo? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final started = DateTime.tryParse(raw['startedAt'] as String? ?? '');
    final expires = DateTime.tryParse(raw['expiresAt'] as String? ?? '');
    if (started == null || expires == null) return null;
    return SandboxTrialInfo(
      status: (raw['status'] as String? ?? 'active').toLowerCase(),
      startedAt: started.toUtc(),
      expiresAt: expires.toUtc(),
      quotaBytes: (raw['quotaBytes'] as num?)?.toInt() ?? defaultQuotaBytes,
      usedBytes: (raw['usedBytes'] as num?)?.toInt() ?? 0,
      endReason: raw['endReason'] as String? ?? '',
      endedAt: DateTime.tryParse(raw['endedAt'] as String? ?? '')?.toUtc(),
    );
  }
}

class AccountUsageSummary {
  const AccountUsageSummary({
    required this.accountUuid,
    required this.totalBytes,
    required this.currentBalance,
    required this.syncDelaySeconds,
    this.usedBytes,
    this.includedQuotaBytes,
    this.unlimited = false,
    this.networkAccessState,
    this.periodStart,
    this.periodEnd,
    this.isOneTimeTrial = false,
    this.pricingRuleVersion,
    this.sandboxTrial,
    this.serverTimeOffset = Duration.zero,
  });

  final String accountUuid;
  final int totalBytes;
  final double currentBalance;
  final int syncDelaySeconds;
  final int? usedBytes;
  final int? includedQuotaBytes;
  final bool unlimited;
  final String? networkAccessState;
  final DateTime? periodStart;
  final DateTime? periodEnd;
  final bool isOneTimeTrial;
  final String? pricingRuleVersion;
  final SandboxTrialInfo? sandboxTrial;
  final Duration serverTimeOffset;

  bool get isSandboxTrial {
    final rule = (pricingRuleVersion ?? '').trim().toLowerCase();
    return rule.startsWith('sandbox_trial:') || sandboxTrial != null;
  }

  bool get usesDecimalGB =>
      (pricingRuleVersion ?? '').trim().toLowerCase().startsWith('sandbox_trial:') ||
      (sandboxTrial != null && sandboxTrial!.isActive);

  DateTime effectiveNow([DateTime? localNow]) =>
      (localNow ?? DateTime.now()).toUtc().add(serverTimeOffset);

  factory AccountUsageSummary.fromJson(
    Map<String, dynamic> json, {
    Duration serverTimeOffset = Duration.zero,
  }) {
    final currentPlan = json['currentPlan'];
    final profile = json['billingProfile'];
    final pricingRule = profile is Map
        ? profile['pricingRuleVersion'] as String?
        : null;
    return AccountUsageSummary(
      accountUuid: json['accountUuid'] as String? ?? '',
      totalBytes: (json['totalBytes'] as num?)?.toInt() ?? 0,
      currentBalance: (json['currentBalance'] as num?)?.toDouble() ?? 0,
      syncDelaySeconds: (json['syncDelaySeconds'] as num?)?.toInt() ?? 0,
      usedBytes: (json['usedBytes'] as num?)?.toInt(),
      includedQuotaBytes: (json['includedQuotaBytes'] as num?)?.toInt() ??
          ((profile is Map ? profile['includedQuotaBytes'] : null) as num?)
              ?.toInt(),
      unlimited: json['temporaryUnlimited'] == true ||
          (currentPlan is Map && currentPlan['unlimited'] == true),
      networkAccessState: json['networkAccessState'] as String?,
      periodStart: DateTime.tryParse(json['periodStart'] as String? ?? '')?.toUtc(),
      periodEnd: DateTime.tryParse(json['periodEnd'] as String? ?? '')?.toUtc(),
      isOneTimeTrial: json['isOneTimeTrial'] == true,
      pricingRuleVersion: pricingRule,
      sandboxTrial: SandboxTrialInfo.fromJson(json['sandboxTrial']),
      serverTimeOffset: serverTimeOffset,
    );
  }
}

/// Formats bytes using decimal GB (10^9) for Sandbox trials and binary GiB
/// (1024^3) for standard subscriptions to stay strictly aligned with backend quotas.
String formatQuotaBytes(int bytes, {required bool decimal}) {
  final safe = bytes < 0 ? 0 : bytes;
  if (decimal) {
    const gb = 1000 * 1000 * 1000;
    const mb = 1000 * 1000;
    if (safe >= gb) return '${(safe / gb).toStringAsFixed(2)} GB';
    if (safe >= mb) return '${(safe / mb).toStringAsFixed(1)} MB';
    return '$safe B';
  }
  const gib = 1024 * 1024 * 1024;
  const mib = 1024 * 1024;
  if (safe >= gib) return '${(safe / gib).toStringAsFixed(2)} GiB';
  if (safe >= mib) return '${(safe / mib).toStringAsFixed(1)} MiB';
  return '$safe B';
}

/// Formats remaining time: "Xd Xh" when >= 24h, "HH:MM" inside the last 24h.
String formatCountdownLabel(Duration remaining, {required bool zh}) {
  if (remaining <= Duration.zero) {
    return zh ? '已到期' : 'Expired';
  }
  if (remaining.inHours >= 24) {
    final days = remaining.inDays;
    final hours = remaining.inHours % 24;
    return zh ? '剩余 $days 天 $hours 小时' : '${days}d ${hours}h left';
  }
  final hours = remaining.inHours.toString().padLeft(2, '0');
  final mins = (remaining.inMinutes % 60).toString().padLeft(2, '0');
  return zh ? '剩余 $hours:$mins' : '$hours:$mins left';
}

class AccountUsageService {
  AccountUsageService({http.Client? httpClient})
      : _httpClient = httpClient ?? http.Client();

  final http.Client _httpClient;

  Future<AccountUsageSummary> fetchUsageSummary({
    required String baseUrl,
    required String sessionToken,
    String? cookie,
  }) async {
    final response = await _httpClient.get(
      Uri.parse(
        '${baseUrl.replaceAll(RegExp(r'/$'), '')}/api/account/usage/summary',
      ),
      headers: {
        'Accept': 'application/json',
        if (sessionToken.isNotEmpty) 'Authorization': 'Bearer $sessionToken',
        if (cookie != null && cookie.isNotEmpty) 'Cookie': cookie,
      },
    ).timeout(const Duration(seconds: 20));

    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    if (response.statusCode != 200) {
      throw StateError(
        payload['message'] as String? ??
            payload['error'] as String? ??
            'usage summary request failed',
      );
    }

    var offset = Duration.zero;
    final dateHeader = response.headers['date'];
    if (dateHeader != null && dateHeader.isNotEmpty) {
      final serverDate = _parseHttpDate(dateHeader);
      if (serverDate != null) {
        offset = serverDate.toUtc().difference(DateTime.now().toUtc());
      }
    }

    return AccountUsageSummary.fromJson(payload, serverTimeOffset: offset);
  }

  DateTime? _parseHttpDate(String value) {
    try {
      return httpDateParse(value);
    } catch (_) {
      return null;
    }
  }

  /// Parses RFC 7231 IMF-fixdate header values without importing dart:io.
  static DateTime? httpDateParse(String value) {
    final trimmed = value.trim();
    const months = {
      'Jan': 1, 'Feb': 2, 'Mar': 3, 'Apr': 4, 'May': 5, 'Jun': 6,
      'Jul': 7, 'Aug': 8, 'Sep': 9, 'Oct': 10, 'Nov': 11, 'Dec': 12,
    };
    final parts = trimmed.split(RegExp(r'[\s:,]+'));
    if (parts.length < 7) return null;
    final day = int.tryParse(parts[1]);
    final month = months[parts[2]];
    final year = int.tryParse(parts[3]);
    final hour = int.tryParse(parts[4]);
    final minute = int.tryParse(parts[5]);
    final second = int.tryParse(parts[6]);
    if (day == null ||
        month == null ||
        year == null ||
        hour == null ||
        minute == null ||
        second == null) {
      return null;
    }
    return DateTime.utc(year, month, day, hour, minute, second);
  }

  /// Loads account usage summary and resolves monthly used bytes directly from
  /// `/api/account/usage/summary`.
  Future<(AccountUsageSummary, int)> fetchUsageOverview({
    required String baseUrl,
    required String sessionToken,
    String? cookie,
  }) async {
    final summary = await fetchUsageSummary(
      baseUrl: baseUrl,
      sessionToken: sessionToken,
      cookie: cookie,
    );
    return (summary, summary.usedBytes ?? summary.totalBytes);
  }
}
