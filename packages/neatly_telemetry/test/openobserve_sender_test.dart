import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neatly_telemetry/neatly_telemetry.dart';

TelemetryRecord record(TelemetryRecordType type) => TelemetryRecord(
    id: 'stable-id',
    type: type,
    loggedAt: DateTime.utc(2020),
    createdLocalAt: DateTime.utc(2020),
    eventName: 'TEST',
    level: 'error',
    message: 'safe',
    userInfo: {'user_id': 'A'});
OpenObserveConfig config({Duration timeout = const Duration(seconds: 10)}) =>
    OpenObserveConfig(
        endpoint: Uri.parse('https://oos.zotpaper.cn/'),
        organizationId: 'test-org',
        appId: 'moxu',
        environment: 'test',
        timeout: timeout);
void main() {
  test('routes signals and preserves original snapshot and occurrence time',
      () async {
    for (final type in TelemetryRecordType.values) {
      final stream = type == TelemetryRecordType.event ? 'events' : 'logs';
      final sender = OpenObserveTelemetrySender(
          config: config(),
          headersProvider: () async => {'Authorization': 'Bearer test-only'},
          client: MockClient((request) async {
            expect(request.url.toString(),
                'https://oos.zotpaper.cn/api/test-org/$stream/_json');
            final body = jsonDecode(request.body) as List;
            expect(body.length, 1);
            final payload = body.single as Map;
            expect(payload['record_id'], 'stable-id');
            expect(payload['logged_at'], DateTime.utc(2020).toIso8601String());
            expect(payload['user_info'], {'user_id': 'A'});
            expect(payload.containsKey('_timestamp'), false);
            expect(payload.toString(), isNot(contains('test-only')));
            return http.Response(
                jsonEncode({
                  'code': 200,
                  'status': [
                    {'name': stream, 'successful': 1, 'failed': 0}
                  ]
                }),
                200);
          }));
      expect((await sender.send(record(type))).success, true);
      sender.close();
    }
  });
  test('2xx without explicit accepted count never acknowledges records',
      () async {
    for (final body in [
      '{}',
      'not-json',
      '{"code":200,"status":[{"name":"events","successful":0,"failed":1}]}'
    ]) {
      final sender = OpenObserveTelemetrySender(
          config: config(),
          headersProvider: () async => {'Authorization': 'test'},
          client: MockClient((_) async => http.Response(body, 200)));
      final result = await sender.send(record(TelemetryRecordType.event));
      expect(result.success, false);
      expect(result.retryable, true);
    }
  });
  test(
      'classifies permanent and transient HTTP failures without response secrets',
      () async {
    for (final status in [400, 401, 403, 413, 408, 429, 500]) {
      final sender = OpenObserveTelemetrySender(
          config: config(),
          headersProvider: () async => {'Authorization': 'test'},
          client: MockClient(
              (_) async => http.Response('secret-response', status)));
      final result = await sender.send(record(TelemetryRecordType.event));
      expect(result.success, false);
      expect(result.retryable, [408, 429, 500].contains(status));
      expect(result.message, isNot(contains('secret')));
    }
  });
  test('bounds credential lookup and isolates transport exceptions', () async {
    final hanging = OpenObserveTelemetrySender(
        config: config(timeout: const Duration(milliseconds: 5)),
        headersProvider: () => Completer<Map<String, String>>().future);
    expect((await hanging.send(record(TelemetryRecordType.event))).message,
        'timeout');
    hanging.close();
    final throwing = OpenObserveTelemetrySender(
        config: config(),
        headersProvider: () async => {'Authorization': 'test'},
        client: MockClient((_) async => throw StateError('secret')));
    expect((await throwing.send(record(TelemetryRecordType.event))).message,
        'transport_exception');
  });
  test('rejects missing auth and insecure endpoints', () async {
    expect(
        () => OpenObserveConfig(
            endpoint: Uri.parse('http://oos.example'),
            organizationId: 'org',
            appId: 'app',
            environment: 'test'),
        throwsArgumentError);
    var requests = 0;
    final sender = OpenObserveTelemetrySender(
        config: config(),
        headersProvider: () async => {},
        client: MockClient((_) async {
          requests++;
          return http.Response('', 200);
        }));
    expect((await sender.send(record(TelemetryRecordType.event))).retryable,
        false);
    expect(requests, 0);
  });
}
