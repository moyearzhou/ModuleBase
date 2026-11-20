import 'dart:io';

import 'package:module_base/global/global_params.dart';
import 'package:module_base/utils/user/app_user_helper.dart';
import 'package:neatly_telemetry/neatly_telemetry.dart' as core;
import 'package:supabase_flutter/supabase_flutter.dart';

/// Preserve the no-argument legacy constructor while sharing vendor mapping.
/// New hosts use the standalone adapter with explicitly injected dependencies.
class SupabaseTelemetrySender extends core.SupabaseTelemetrySender {
  SupabaseTelemetrySender({
    core.SupabaseTelemetryInsert? insert,
    core.TelemetryReportContextProvider? legacyContextProvider,
    Future<String> Function()? legacyUniqueIdProvider,
    core.TelemetryNetworkInfoProvider? legacyNetworkInfoProvider,
  })  : _legacyContextProvider = legacyContextProvider ?? _legacyContext,
        _legacyUniqueIdProvider =
            legacyUniqueIdProvider ?? AppUserHelper.getUUID,
        _legacyNetworkInfoProvider =
            legacyNetworkInfoProvider ?? GlobalReportParams.getNetWorkInfoMap,
        super(insert: insert ?? _insert);

  final core.TelemetryReportContextProvider _legacyContextProvider;
  final Future<String> Function() _legacyUniqueIdProvider;
  final core.TelemetryNetworkInfoProvider _legacyNetworkInfoProvider;

  static Future<void> _insert(String table, Map<String, dynamic> row) async {
    await Supabase.instance.client.from(table).insert(row);
  }

  @override
  Future<core.TelemetrySendResult> send(core.TelemetryRecord record) async {
    try {
      // Old persisted rows may predate snapshots. Only fill absent fields;
      // complete records must never read the current account at replay time.
      final needsContext = record.appInfo == null ||
          record.userInfo == null ||
          record.deviceInfo == null;
      final context = needsContext
          ? await _legacyContextProvider()
          : const core.TelemetryReportContext.empty();
      var user = record.userInfo ?? context.userInfo;
      if (record.type == core.TelemetryRecordType.event &&
          user?['unique_id'] == null) {
        user = {...?user, 'unique_id': await _legacyUniqueIdProvider()};
      }
      return await super.send(record.copyWith(
        appInfo: record.appInfo ?? context.appInfo,
        userInfo: user,
        deviceInfo: record.deviceInfo ?? context.deviceInfo,
        networkInfo: record.networkInfo ?? await _legacyNetworkInfoProvider(),
        platform: record.platform ?? Platform.operatingSystem,
      ));
    } catch (_) {
      return const core.TelemetrySendResult.failure(
        message: 'legacy_context_unavailable',
      );
    }
  }
}

Future<core.TelemetryReportContext> _legacyContext() async =>
    core.TelemetryReportContext(
      appInfo: await GlobalReportParams.getAppInfoMap(),
      userInfo: await GlobalReportParams.getUserInfoMap(),
      deviceInfo: await GlobalReportParams.getDeviceInfoMap(),
    );
