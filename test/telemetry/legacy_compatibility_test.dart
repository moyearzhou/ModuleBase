import 'package:flutter_test/flutter_test.dart';
import 'package:module_base/utils/telemetry/telemetry.dart' as legacy;
import 'package:module_base/utils/telemetry/telemetry_sender.dart'
    as old_sender;
import 'package:module_base/utils/telemetry/telemetry_record.dart'
    as old_record;
import 'package:module_base/utils/telemetry/telemetry_supabase_sender.dart';
import 'package:module_base/utils/log/app_log_event.dart';
import 'package:module_base/utils/tracking/dot_tracker.dart';
import 'package:neatly_telemetry/neatly_telemetry.dart' as core;

void main() {
  test('legacy imports preserve shared types and the Supabase default',
      () async {
    final facade = legacy.Telemetry.instance;
    expect(facade.sender, isA<SupabaseTelemetrySender>());
    final old_sender.TelemetrySender sender = core.FakeTelemetrySender();
    expect(sender, isA<core.TelemetrySender>());
    const old_record.TelemetryRecordType type = core.TelemetryRecordType.event;
    expect(type, old_record.TelemetryRecordType.event);
    final fake = core.FakeTelemetrySender();
    await facade.resetForTest(
        sender: fake,
        privacyConsentGranted: true,
        config: const core.TelemetryConfig(remoteEnabled: false));
    await DotTracker.addDot('LEGACY_EVENT').report();
    await logEvent(message: 'legacy log');
    await facade.configure(config: const core.TelemetryConfig());
    await facade.flush();
    expect(fake.sentRecords.map((e) => e.type),
        [core.TelemetryRecordType.event, core.TelemetryRecordType.log]);
    await facade.dispose();
  });
}
