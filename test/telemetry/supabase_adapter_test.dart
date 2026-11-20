import 'package:flutter_test/flutter_test.dart';
import 'package:module_base/utils/telemetry/telemetry.dart' as legacy;
import 'package:module_base/utils/telemetry/telemetry_supabase_sender.dart';
import 'package:neatly_telemetry/neatly_telemetry.dart' as core;

core.TelemetryRecord record(core.TelemetryRecordType type,
        {bool complete = true}) =>
    core.TelemetryRecord(
      id: 'same-id',
      type: type,
      loggedAt: DateTime.utc(2020),
      createdLocalAt: DateTime.utc(2020),
      eventName: 'TEST',
      userInfo: complete ? {'unique_id': 'install-A', 'user_id': 'A'} : null,
      appInfo: complete ? {'version_name': '1.0'} : null,
      deviceInfo: complete ? {'os': 'old-os'} : null,
      networkInfo: complete ? {'type': 'none'} : null,
      platform: complete ? 'ohos' : null,
    );

void main() {
  test('legacy facade exports the compatible sender and new strategies', () {
    final legacy.SupabaseTelemetrySender sender = SupabaseTelemetrySender(
      insert: (_, __) async {},
    );
    expect(sender, isA<core.SupabaseTelemetrySender>());
    expect(legacy.SwitchableTelemetrySender(sender).current, same(sender));
  });

  test('complete snapshots never read the current product user on replay',
      () async {
    final rows = <Map<String, dynamic>>[];
    final sender = SupabaseTelemetrySender(
      insert: (_, row) async {
        rows.add(row);
      },
      legacyContextProvider: () async => throw StateError('must not read'),
      legacyUniqueIdProvider: () async => throw StateError('must not read'),
      legacyNetworkInfoProvider: () async => throw StateError('must not read'),
    );
    for (final type in core.TelemetryRecordType.values) {
      expect((await sender.send(record(type))).success, true);
      expect(rows.last['record_id'], 'same-id');
      expect(rows.last['logged_at'], DateTime.utc(2020).toIso8601String());
      expect(
          rows.last['user_info'], {'unique_id': 'install-A', 'user_id': 'A'});
      expect(rows.last['platform'], 'ohos');
    }
  });

  test(
      'old missing snapshots keep legacy fallback and preserve record identity',
      () async {
    final rows = <Map<String, dynamic>>[];
    final sender = SupabaseTelemetrySender(
      insert: (_, row) async {
        rows.add(row);
      },
      legacyContextProvider: () async => const core.TelemetryReportContext(
        appInfo: {'version_name': 'fallback'},
        userInfo: {'user_id': 'legacy'},
        deviceInfo: {'os': 'fallback'},
      ),
      legacyUniqueIdProvider: () async => 'legacy-install',
      legacyNetworkInfoProvider: () async => {'type': 'legacy-network'},
    );
    expect(
        (await sender
                .send(record(core.TelemetryRecordType.event, complete: false)))
            .success,
        true);
    expect(rows.single['record_id'], 'same-id');
    expect(rows.single['uuid'], 'legacy-install');
    expect(rows.single['app_version'], 'fallback');
    expect(rows.single['network_info'], {'type': 'legacy-network'});
  });
}
