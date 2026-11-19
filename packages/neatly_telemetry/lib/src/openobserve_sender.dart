import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'telemetry_record.dart';
import 'telemetry_sender.dart';

typedef OpenObserveHeadersProvider = Future<Map<String, String>> Function();

class OpenObserveConfig {
  final Uri endpoint;
  final String organizationId, appId, environment, eventStream, logStream;
  final Duration timeout;
  OpenObserveConfig(
      {required this.endpoint,
      required this.organizationId,
      required this.appId,
      required this.environment,
      this.eventStream = 'events',
      this.logStream = 'logs',
      this.timeout = const Duration(seconds: 10)}) {
    if (endpoint.scheme != 'https' ||
        endpoint.host.isEmpty ||
        endpoint.userInfo.isNotEmpty ||
        endpoint.hasQuery ||
        endpoint.hasFragment) {
      throw ArgumentError('An HTTPS base URL without credentials is required');
    }
    for (final value in [
      organizationId,
      appId,
      environment,
      eventStream,
      logStream
    ]) {
      if (value.trim().isEmpty || value.contains('/') || value.contains('\\')) {
        throw ArgumentError('Identifiers must be non-empty path segments');
      }
    }
    if (timeout <= Duration.zero) {
      throw ArgumentError('Timeout must be positive');
    }
  }
  Uri ingestionUri(TelemetryRecordType type) => endpoint.replace(pathSegments: [
        ...endpoint.pathSegments.where((part) => part.isNotEmpty),
        'api',
        organizationId,
        type == TelemetryRecordType.event ? eventStream : logStream,
        '_json'
      ]);
}

/// Uses the host's restricted ingestion headers, never stores credentials in records.
class OpenObserveTelemetrySender implements TelemetrySender {
  final OpenObserveConfig config;
  final OpenObserveHeadersProvider headersProvider;
  final http.Client _client;
  final bool _ownsClient;
  bool _closed = false;
  OpenObserveTelemetrySender(
      {required this.config,
      required this.headersProvider,
      http.Client? client})
      : _client = client ?? http.Client(),
        _ownsClient = client == null;
  @override
  String get name => 'openobserve';
  @override
  Future<TelemetrySendResult> send(TelemetryRecord record) async {
    if (_closed) {
      return const TelemetrySendResult.failure(
          retryable: false, message: 'sender_closed');
    }
    var active = true;
    try {
      // Bound credentials and HTTP together so credential lookup cannot hold flush forever.
      return await _send(record, () => active).timeout(config.timeout);
    } on TimeoutException {
      active = false;
      return const TelemetrySendResult.failure(message: 'timeout');
    } catch (_) {
      // Exceptions can include request headers: expose only a fixed diagnostic category.
      return const TelemetrySendResult.failure(message: 'transport_exception');
    }
  }

  Future<TelemetrySendResult> _send(
      TelemetryRecord record, bool Function() active) async {
    final headers = await headersProvider();
    // A credential Future may complete after timeout; never start that stale request.
    if (!active()) return const TelemetrySendResult.failure(message: 'timeout');
    if (_closed) {
      return const TelemetrySendResult.failure(
          retryable: false, message: 'sender_closed');
    }
    if (!headers.entries.any((e) =>
        e.key.toLowerCase() == 'authorization' && e.value.trim().isNotEmpty)) {
      return const TelemetrySendResult.failure(
          retryable: false, message: 'auth_unconfigured');
    }
    final response = await _client.post(config.ingestionUri(record.type),
        headers: {...headers, 'Content-Type': 'application/json'},
        body: jsonEncode([_payload(record)]));
    final status = response.statusCode;
    if (status == 408 || status == 429 || status >= 500) {
      return TelemetrySendResult.failure(message: 'http_$status');
    }
    if (status < 200 || status >= 300) {
      return TelemetrySendResult.failure(
          retryable: false, message: 'http_$status');
    }
    try {
      final body = jsonDecode(response.body);
      final stream = record.type == TelemetryRecordType.event
          ? config.eventStream
          : config.logStream;
      if (body is Map && body['code'] == 200 && body['status'] is List) {
        for (final entry in body['status'] as List) {
          if (entry is Map &&
              entry['name'] == stream &&
              entry['successful'] == 1 &&
              entry['failed'] == 0) {
            return const TelemetrySendResult.success();
          }
        }
      }
      return const TelemetrySendResult.failure(
          message: 'ingestion_unconfirmed');
    } on FormatException {
      return const TelemetrySendResult.failure(message: 'invalid_response');
    }
  }

  Map<String, dynamic> _payload(TelemetryRecord r) => {
        // Preserve occurrence time separately; OOS indexes receipt time to allow offline replay.
        'record_id': r.id, 'app_id': config.appId,
        'environment': config.environment,
        'record_type': r.type.name,
        'logged_at': r.loggedAt.toUtc().toIso8601String(),
        if (r.platform != null) 'platform': r.platform,
        if (r.appVersion != null) 'app_version': r.appVersion,
        if (r.appInfo != null) 'app_info': r.appInfo,
        if (r.userInfo != null) 'user_info': r.userInfo,
        if (r.deviceInfo != null) 'device_info': r.deviceInfo,
        if (r.networkInfo != null) 'network_info': r.networkInfo,
        if (r.type == TelemetryRecordType.event) ...{
          'event_name': r.eventName,
          'event_description': r.eventDescription,
          'event_properties': r.eventProperties,
        } else ...{
          'level': r.level,
          'message': r.message,
          'stack_trace': r.stackTrace,
          'additional_data': r.additionalData,
        },
      };
  void close() {
    _closed = true;
    if (_ownsClient) _client.close();
  }
}
