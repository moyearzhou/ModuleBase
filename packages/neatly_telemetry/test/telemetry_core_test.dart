import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:neatly_telemetry/neatly_telemetry.dart';

class ThrowingSender implements TelemetrySender {
  @override
  String get name => 'throwing';
  @override
  Future<TelemetrySendResult> send(TelemetryRecord record) async =>
      throw StateError('private');
}

void main() {
  test(
      'privacy blocks context, and a revoked in-flight collection is discarded',
      () async {
    final telemetry = Telemetry();
    final queue = MemoryTelemetryQueue();
    var calls = 0;
    final network = Completer<Map<String, dynamic>?>();
    await telemetry.configure(
        queue: queue,
        config: const TelemetryConfig(remoteEnabled: false),
        contextSnapshotProvider: () {
          calls++;
          return const TelemetryReportContext.empty();
        },
        networkInfoProvider: () => network.future);
    await telemetry.track(eventName: 'blocked');
    expect(calls, 0);
    telemetry.setPrivacyConsent(true);
    final pending = telemetry.track(eventName: 'revoked');
    telemetry.setPrivacyConsent(false);
    telemetry.setPrivacyConsent(true);
    network.complete(null);
    await pending;
    expect(await queue.length, 0);
    await telemetry.dispose();
  });

  test(
      'captures deep identity before awaiting network and sanitizes before persistence',
      () async {
    final telemetry = Telemetry();
    final queue = MemoryTelemetryQueue();
    final identity = <String, dynamic>{
      'user_id': 'account-A',
      'nested': {'role': 'old'}
    };
    final network = Completer<Map<String, dynamic>?>();
    await telemetry.configure(
        queue: queue,
        privacyConsentGranted: true,
        config: const TelemetryConfig(remoteEnabled: false),
        contextSnapshotProvider: () =>
            TelemetryReportContext(userInfo: identity),
        networkInfoProvider: () => network.future);
    final pending = telemetry
        .log(message: 'token=private', params: {'password': 'private'});
    identity['user_id'] = 'account-B';
    (identity['nested'] as Map)['role'] = 'new';
    network.complete(null);
    await pending;
    final record = (await queue.peek(1)).single;
    expect(record.userInfo!['user_id'], 'account-A');
    expect((record.userInfo!['nested'] as Map)['role'], 'old');
    expect(record.message, isNot(contains('private')));
    expect(record.additionalData!['password'], '[REDACTED]');
    await telemetry.dispose();
  });

  test(
      'throwing sender is isolated and records remain eligible for bounded retry',
      () async {
    final telemetry = Telemetry();
    final queue = MemoryTelemetryQueue();
    await telemetry.configure(
        sender: ThrowingSender(),
        queue: queue,
        privacyConsentGranted: true,
        config: const TelemetryConfig(flushInterval: Duration(days: 1)));
    await telemetry.track(eventName: 'retry');
    await telemetry.flush();
    expect(telemetry.diagnostics.failedRecords, 1);
    expect((await queue.peek(1)).single.attemptCount, 1);
    await telemetry.dispose();
  });

  test(
      'memory upgrade and Hive reopen preserve record identity, time and account',
      () async {
    final directory = await Directory.systemTemp.createTemp('telemetry-test-');
    final telemetry = Telemetry();
    await telemetry.configure(
        privacyConsentGranted: true,
        config: const TelemetryConfig(remoteEnabled: false),
        contextSnapshotProvider: () =>
            const TelemetryReportContext(userInfo: {'user_id': 'A'}));
    await telemetry.track(eventName: 'durable');
    await telemetry.initializeHiveQueue(queuePath: directory.path);
    await telemetry.dispose();
    final queue = await HiveTelemetryQueue.open(queuePath: directory.path);
    final record = (await queue.peek(1)).single;
    final restored = TelemetryRecord.fromQueueJson(record.toQueueJson());
    expect(restored.id, record.id);
    expect(restored.loggedAt, record.loggedAt);
    expect(restored.userInfo!['user_id'], 'A');
    await queue.close();
    await directory.delete(recursive: true);
  });
}
