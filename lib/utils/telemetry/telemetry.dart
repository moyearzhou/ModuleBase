import 'dart:io';
import 'package:neatly_telemetry/neatly_telemetry.dart' as core;
import 'package:module_base/global/global_params.dart';
import 'package:module_base/files/platform_storage_provider.dart';
import 'telemetry_supabase_sender.dart';
export 'package:neatly_telemetry/neatly_telemetry.dart'
    hide Telemetry, SupabaseTelemetrySender;
export 'telemetry_supabase_sender.dart';

/// Preserve the legacy singleton and defaults while using the shared core.
class Telemetry extends core.Telemetry {
  Telemetry._()
      : super(
            defaultSender: SupabaseTelemetrySender(),
            defaultNetworkInfoProvider: GlobalReportParams.getNetWorkInfoMap,
            defaultReportContextProvider: _defaultContext);
  static final Telemetry instance = Telemetry._();
  @override
  Future<void> initializeHiveQueue(
      {String boxName = core.HiveTelemetryQueue.defaultBoxName,
      String? queuePath}) async {
    String? path = queuePath;
    if (path == null) {
      try {
        path = (await PlatformStorageProvider.getStorageDir())?.path;
      } catch (_) {/* Preserve Hive's previous default-path fallback. */}
    }
    await super.initializeHiveQueue(boxName: boxName, queuePath: path);
  }
}

Future<core.TelemetryReportContext> _defaultContext() async {
  final appInfo = await GlobalReportParams.getAppInfoMap();
  return core.TelemetryReportContext(
      deviceInfo: await GlobalReportParams.getDeviceInfoMap(),
      appInfo: appInfo,
      userInfo: await GlobalReportParams.getUserInfoMap(),
      eventProperties: Map<String, dynamic>.from(
          GlobalReportParams.getCommonParams()['event_properties'] as Map? ??
              {}),
      platform: Platform.operatingSystem,
      appVersion: appInfo['version_name']?.toString());
}
