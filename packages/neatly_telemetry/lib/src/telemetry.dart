import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import 'telemetry_clock.dart';
import 'telemetry_config.dart';
import 'telemetry_diagnostics.dart';
import 'telemetry_queue.dart';
import 'telemetry_record.dart';
import 'telemetry_sanitizer.dart';
import 'telemetry_sender.dart';

typedef TelemetryNetworkInfoProvider = Future<Map<String, dynamic>?> Function();
typedef TelemetryReportContextProvider = Future<TelemetryReportContext>
    Function();

class TelemetryReportContext {
  final Map<String, dynamic>? deviceInfo;
  final Map<String, dynamic>? appInfo;
  final Map<String, dynamic>? userInfo;
  final Map<String, dynamic>? eventProperties;
  final String? platform;
  final String? appVersion;

  const TelemetryReportContext({
    this.deviceInfo,
    this.appInfo,
    this.userInfo,
    this.eventProperties,
    this.platform,
    this.appVersion,
  });

  const TelemetryReportContext.empty()
      : deviceInfo = null,
        appInfo = null,
        userInfo = null,
        eventProperties = null,
        platform = null,
        appVersion = null;
}

typedef TelemetryContextSnapshotProvider = TelemetryReportContext Function();

class Telemetry {
  Telemetry({
    TelemetrySender? defaultSender,
    TelemetryNetworkInfoProvider? defaultNetworkInfoProvider,
    TelemetryReportContextProvider? defaultReportContextProvider,
  })  : _sender = defaultSender,
        _defaultSender = defaultSender,
        _networkInfoProvider = defaultNetworkInfoProvider ?? (() async => null),
        _reportContextProvider = defaultReportContextProvider ??
            (() async => const TelemetryReportContext.empty());
  final TelemetrySender? _defaultSender;
  TelemetryContextSnapshotProvider? _contextSnapshotProvider;
  int _consentRevision = 0;

  /// Process-wide telemetry facade. Legacy APIs such as DotTracker/logEvent
  /// should enter this facade so privacy, sanitizing, retry and logged_at stay
  /// consistent for events, logs and crashes.
  static final Telemetry instance = Telemetry();

  TelemetryConfig _config = const TelemetryConfig();
  TelemetrySender? _sender;
  TelemetryQueue _queue = MemoryTelemetryQueue();
  TelemetryClock _clock = const SystemTelemetryClock();
  TelemetrySanitizer _sanitizer = const TelemetrySanitizer();
  TelemetryNetworkInfoProvider _networkInfoProvider;
  TelemetryReportContextProvider _reportContextProvider;
  final TelemetryDiagnostics diagnostics = TelemetryDiagnostics();
  final Random _random = Random();
  final Uuid _uuid = const Uuid();
  final Map<String, List<DateTime>> _rateWindows = {};
  Timer? _flushTimer;
  bool _privacyConsentGranted = false;
  bool _isFlushing = false;

  TelemetryConfig get config => _config;

  TelemetrySender? get sender => _sender;

  Future<void> configure({
    TelemetryConfig? config,
    TelemetrySender? sender,
    TelemetryQueue? queue,
    TelemetryClock? clock,
    TelemetrySanitizer? sanitizer,
    TelemetryNetworkInfoProvider? networkInfoProvider,
    TelemetryReportContextProvider? reportContextProvider,
    TelemetryContextSnapshotProvider? contextSnapshotProvider,
    bool? privacyConsentGranted,
  }) async {
    // Keep every dependency injectable. Tests use fake sender/clock/queue, and
    // production can switch the sender later without touching business callers.
    _config = config ?? _config;
    _sender = sender ?? _sender ?? _defaultSender;
    _queue = queue ?? _queue;
    _clock = clock ?? _clock;
    _sanitizer = sanitizer ?? _sanitizer;
    _networkInfoProvider = networkInfoProvider ?? _networkInfoProvider;
    _reportContextProvider = reportContextProvider ?? _reportContextProvider;
    _contextSnapshotProvider =
        contextSnapshotProvider ?? _contextSnapshotProvider;
    if (privacyConsentGranted != null) {
      _privacyConsentGranted = privacyConsentGranted;
    }
    _resetFlushTimer();
  }

  Future<void> initializeHiveQueue({
    String boxName = HiveTelemetryQueue.defaultBoxName,
    String? queuePath,
  }) async {
    // Hive is opt-in so legacy callers can keep working before the host app has
    // finished storage initialization. Once opened, queued records survive app
    // restarts and keep their original logged_at.
    final nextQueue = await HiveTelemetryQueue.open(
      boxName: boxName,
      queuePath: queuePath,
    );
    // Migrate temporary memory records before switching to durable storage.
    if (_queue is MemoryTelemetryQueue) {
      for (final record in await _queue.peek(await _queue.length)) {
        await nextQueue.enqueue(record);
      }
    }
    _queue = nextQueue;
    _resetFlushTimer();
  }

  Future<void> dispose() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    setPrivacyConsent(false);
    if (_queue is HiveTelemetryQueue) {
      await (_queue as HiveTelemetryQueue).close();
    }
  }

  void setPrivacyConsent(bool granted) {
    // Consent controls both local collection and remote sending.
    if (_privacyConsentGranted != granted) _consentRevision++;
    _privacyConsentGranted = granted;
    _debug('Telemetry/Privacy allowed=$granted');
    if (granted) {
      unawaited(flush());
    }
  }

  Future<void> track({
    required String eventName,
    String eventDescription = '',
    Map<String, dynamic>? eventProperties,
    TelemetryPriority priority = TelemetryPriority.normal,
  }) async {
    if (!_canCollect()) {
      return;
    }
    final now = _clock.now().toUtc();
    final revision = _consentRevision;
    // Identity must be captured before network IO can allow account switching.
    final contextFuture = _captureReportContext();
    final networkInfo = await _captureNetworkInfo();
    final reportContext = await contextFuture;
    if (!_canCollect() || revision != _consentRevision) return;
    // loggedAt is the client occurrence time. Never recompute it during queue
    // persistence, retry, batch flush or Supabase insertion.
    final record = TelemetryRecord(
      id: _uuid.v4(),
      type: TelemetryRecordType.event,
      eventName: eventName,
      eventDescription: eventDescription,
      eventProperties: _mergeEventProperties(
        eventProperties,
        reportContext.eventProperties,
      ),
      networkInfo: networkInfo,
      deviceInfo: reportContext.deviceInfo,
      appInfo: reportContext.appInfo,
      userInfo: reportContext.userInfo,
      platform: reportContext.platform,
      appVersion: reportContext.appVersion,
      loggedAt: now,
      createdLocalAt: now,
      priority: priority,
    );
    await _submit(record);
  }

  Future<void> log({
    String level = 'info',
    String? stackTrace,
    Map<String, dynamic>? params,
    required String message,
    TelemetryPriority priority = TelemetryPriority.normal,
  }) async {
    if (!_canCollect()) {
      return;
    }
    final now = _clock.now().toUtc();
    final revision = _consentRevision;
    // Identity must be captured before network IO can allow account switching.
    final contextFuture = _captureReportContext();
    final networkInfo = await _captureNetworkInfo();
    final reportContext = await contextFuture;
    if (!_canCollect() || revision != _consentRevision) return;
    // Logs use the same timestamp rule as events: loggedAt records when the log
    // was produced on device, not when it was uploaded.
    final record = TelemetryRecord(
      id: _uuid.v4(),
      type: TelemetryRecordType.log,
      message: message,
      level: level,
      stackTrace: stackTrace,
      additionalData: params,
      networkInfo: networkInfo,
      deviceInfo: reportContext.deviceInfo,
      appInfo: reportContext.appInfo,
      userInfo: reportContext.userInfo,
      platform: reportContext.platform,
      appVersion: reportContext.appVersion,
      loggedAt: now,
      createdLocalAt: now,
      priority: priority,
    );
    await _submit(record);
  }

  Future<void> flush() async {
    if (_isFlushing || !_canSendRemote()) {
      return;
    }
    _isFlushing = true;
    try {
      final records = await _queue.peek(_config.batchSize);
      final sentIds = <String>[];
      for (final record in records) {
        if (!_canSendRemote()) break;
        // A retry delay is per-record, so one cooling-down record must not block
        // later records in the same batch.
        if (record.nextRetryAt != null &&
            record.nextRetryAt!.isAfter(_clock.now())) {
          continue;
        }
        final result = await _send(record);
        if (result.success) {
          sentIds.add(record.id);
        } else if (!result.retryable ||
            record.attemptCount + 1 >= _config.maxRetryCount) {
          // Drop after max retry to protect app storage from unbounded growth.
          // The diagnostics counter is the local evidence for this loss.
          sentIds.add(record.id);
          diagnostics.droppedRecords++;
          _debug(
            'Telemetry/Drop id=${record.id} reason=max_retry message=${result.message}',
          );
        } else {
          await _queue.replace(_nextRetry(record));
        }
      }
      if (sentIds.isNotEmpty) {
        await _queue.removeIds(sentIds);
      }
    } catch (_) {
      _debug('Telemetry/Queue operation failed');
    } finally {
      _isFlushing = false;
    }
  }

  Future<void> resetForTest({
    TelemetryConfig config = const TelemetryConfig(),
    TelemetrySender? sender,
    TelemetryQueue? queue,
    TelemetryClock clock = const SystemTelemetryClock(),
    TelemetryNetworkInfoProvider? networkInfoProvider,
    TelemetryReportContextProvider? reportContextProvider,
    TelemetryContextSnapshotProvider? contextSnapshotProvider,
    bool privacyConsentGranted = false,
  }) async {
    // Keep tests deterministic and isolated from global timers, random queues
    // and the default Supabase sender.
    _flushTimer?.cancel();
    _flushTimer = null;
    _config = config;
    _sender = sender;
    _queue = queue ?? MemoryTelemetryQueue();
    _clock = clock;
    _sanitizer = const TelemetrySanitizer();
    _networkInfoProvider = networkInfoProvider ?? (() async => null);
    _reportContextProvider = reportContextProvider ??
        (() async => const TelemetryReportContext.empty());
    _privacyConsentGranted = privacyConsentGranted;
    _contextSnapshotProvider = contextSnapshotProvider;
    _consentRevision++;
    _isFlushing = false;
    _rateWindows.clear();
    diagnostics.reset();
  }

  Future<void> _submit(TelemetryRecord record) async {
    diagnostics.createdRecords++;
    if (!_shouldAccept(record)) {
      diagnostics.droppedRecords++;
      return;
    }

    final sanitized = _sanitize(record);
    if (_config.immediateUpload && _canSendRemote()) {
      // Immediate upload is a mode of the same pipeline. It still runs through
      // sampling, rate limiting, privacy checks and sanitizing before sending.
      final result = await _send(sanitized);
      if (result.success) {
        return;
      }
    }

    await _enqueue(sanitized);
    _resetFlushTimer();
    final length = await _queue.length;
    if (length >= _config.batchSize) {
      await flush();
    }
  }

  Future<void> _enqueue(TelemetryRecord record) async {
    final length = await _queue.length;
    if (length >= _config.maxQueueSize) {
      // Current MVP drops the incoming record on overflow. If priority-based
      // eviction is added later, keep this branch observable through diagnostics.
      diagnostics.droppedRecords++;
      _debug('Telemetry/Drop id=${record.id} reason=queue_full');
      return;
    }
    await _queue.enqueue(record);
    diagnostics.queuedRecords++;
    _debug(
        'Telemetry/Queue type=${record.type.name} loggedAt=${record.loggedAt}');
  }

  Future<TelemetrySendResult> _send(TelemetryRecord record) async {
    final activeSender = _sender ?? _defaultSender;
    TelemetrySendResult result;
    try {
      result = activeSender == null
          ? const TelemetrySendResult.failure(message: 'sender_unconfigured')
          : await activeSender.send(record);
    } catch (_) {
      // Transport exceptions must not re-enter the host's global handler.
      result = const TelemetrySendResult.failure(message: 'sender_exception');
    }
    if (result.success) {
      diagnostics.sentRecords++;
      _debug(
        'Telemetry/Sender target=${activeSender?.name} type=${record.type.name} loggedAt=${record.loggedAt}',
      );
    } else {
      diagnostics.failedRecords++;
      _debug(
        'Telemetry/Sender failed target=${activeSender?.name} type=${record.type.name} message=${result.message}',
      );
    }
    return result;
  }

  bool _shouldAccept(TelemetryRecord record) {
    if (!_config.enabled) {
      _debug('Telemetry/Drop reason=disabled');
      return false;
    }
    if (_config.sampleRate <= 0 || _random.nextDouble() > _config.sampleRate) {
      _debug('Telemetry/Drop reason=sample');
      return false;
    }
    return _checkRateLimit(record);
  }

  bool _checkRateLimit(TelemetryRecord record) {
    if (record.priority == TelemetryPriority.critical) {
      return true;
    }

    // Rate limiting is intentionally local and coarse-grained. It prevents a
    // single noisy event/log from flooding Supabase while leaving unrelated
    // records in the same minute window untouched.
    final now = _clock.now().toUtc();
    _rateWindows.removeWhere((_, window) {
      window.removeWhere(
        (item) => now.difference(item) > _config.highFrequencyWindow,
      );
      return window.isEmpty;
    });

    final key = record.type == TelemetryRecordType.event
        ? 'event:${record.eventName ?? ''}'
        : 'log:${record.level ?? ''}';
    final window = _rateWindows.putIfAbsent(key, () => []);
    if (window.length >= _config.highFrequencyLimit) {
      _debug('Telemetry/Drop reason=rate_limit key=$key');
      return false;
    }
    window.add(now);
    return true;
  }

  bool _canSendRemote() {
    if (!_config.enabled || !_config.remoteEnabled) {
      return false;
    }
    if (_config.requirePrivacyConsent && !_privacyConsentGranted) {
      // Do not access the sender while privacy is denied. This protects hosts
      // that initialize Supabase only after the privacy dialog is accepted.
      _debug('Telemetry/Privacy allowed=false reason=privacy_not_granted');
      return false;
    }
    return true;
  }

  bool _canCollect() {
    return _config.enabled &&
        (!_config.requirePrivacyConsent || _privacyConsentGranted);
  }

  TelemetryRecord _sanitize(TelemetryRecord record) {
    // Sanitize before queueing so sensitive values are not persisted locally
    // and are not leaked by later retry or debug inspection.
    final eventDescription = _sanitizeString(record.eventDescription);
    final message = _sanitizeString(record.message);
    final stackTrace = _sanitizeString(record.stackTrace);
    final eventProperties = _sanitizeMap(record.eventProperties);
    final additionalData = _sanitizeMap(record.additionalData);
    final networkInfo = _sanitizeMap(record.networkInfo);
    final deviceInfo = _sanitizeMap(record.deviceInfo);
    final appInfo = _sanitizeMap(record.appInfo);
    final userInfo = _sanitizeMap(record.userInfo);
    return record.copyWith(
      eventDescription: eventDescription,
      eventProperties: eventProperties,
      message: message,
      additionalData: additionalData,
      networkInfo: networkInfo,
      deviceInfo: deviceInfo,
      appInfo: appInfo,
      userInfo: userInfo,
      stackTrace: stackTrace,
    );
  }

  Future<Map<String, dynamic>?> _captureNetworkInfo() async {
    try {
      // Capture network state at event/log production time. Sender retries may
      // happen minutes later, so reading network info in the sender would turn
      // an offline record into a later Wi-Fi record.
      return await _networkInfoProvider();
    } catch (e) {
      _debug('Telemetry/Network capture failed message=$e');
      return null;
    }
  }

  Future<TelemetryReportContext> _captureReportContext() async {
    try {
      // Public report context must be captured with loggedAt. If the app is
      // upgraded or the user switches accounts before offline records flush,
      // sender-time reads would describe the replay moment instead of the bug.
      final snapshot = _contextSnapshotProvider?.call();
      final context = snapshot ?? await _reportContextProvider();
      return TelemetryReportContext(
          userInfo: _copyMap(context.userInfo),
          appInfo: _copyMap(context.appInfo),
          deviceInfo: _copyMap(context.deviceInfo),
          eventProperties: _copyMap(context.eventProperties),
          platform: context.platform,
          appVersion: context.appVersion);
    } catch (e) {
      _debug('Telemetry/Context capture failed message=$e');
      return const TelemetryReportContext.empty();
    }
  }

  Map<String, dynamic>? _mergeEventProperties(
    Map<String, dynamic>? eventProperties,
    Map<String, dynamic>? commonEventProperties,
  ) {
    if (eventProperties == null && commonEventProperties == null) {
      return null;
    }
    final merged = <String, dynamic>{};
    if (eventProperties != null) {
      merged.addAll(eventProperties);
    }
    if (commonEventProperties != null) {
      // Preserve the previous sender behavior: common event properties are
      // appended after caller properties and can override duplicate keys.
      merged.addAll(commonEventProperties);
    }
    return merged;
  }

  String? _sanitizeString(String? value) {
    if (value == null) {
      return null;
    }
    final result = _sanitizer.sanitize(value);
    diagnostics.sanitizedHits += result.hitCount;
    return result.value?.toString();
  }

  Map<String, dynamic>? _sanitizeMap(Map<String, dynamic>? value) {
    if (value == null) {
      return null;
    }
    final result = _sanitizer.sanitize(value);
    diagnostics.sanitizedHits += result.hitCount;
    final sanitized = result.value;
    if (sanitized is Map<String, dynamic>) {
      return sanitized;
    }
    if (sanitized is Map) {
      return Map<String, dynamic>.from(sanitized);
    }
    return null;
  }

  TelemetryRecord _nextRetry(TelemetryRecord record) {
    final nextAttempt = record.attemptCount + 1;
    // Exponential backoff starts from baseRetryDelay and never changes loggedAt.
    final multiplier = pow(2, nextAttempt - 1).toInt();
    return record.copyWith(
      attemptCount: nextAttempt,
      nextRetryAt: _clock.now().add(_config.baseRetryDelay * multiplier),
    );
  }

  void _resetFlushTimer() {
    _flushTimer?.cancel();
    if (!_config.enabled || !_config.remoteEnabled) {
      return;
    }
    _flushTimer = Timer.periodic(_config.flushInterval, (_) {
      unawaited(flush());
    });
  }

  void _debug(String message) {
    if (_config.debugLogging) {
      debugPrint(message);
    }
  }
}

Map<String, dynamic>? _copyMap(Map<String, dynamic>? value) {
  if (value == null) return null;
  dynamic copy(dynamic item) {
    if (item is Map) {
      return item.map((key, value) => MapEntry(key.toString(), copy(value)));
    }
    if (item is List) return item.map(copy).toList();
    return item;
  }

  return copy(value) as Map<String, dynamic>;
}
