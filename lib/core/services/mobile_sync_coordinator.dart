/// Sync state for a mobile telemetry or activity metric entry.
enum MobileSyncStatus {
  pending,
  synced,
  failed,
}

/// Represents a validated mobile measurement or activity record.
class MobileMetricRecord {
  final String id;
  final String metricType;
  final double value;
  final String unit;
  final int timestamp;
  final MobileSyncStatus status;
  final int retryCount;

  MobileMetricRecord({
    required this.id,
    required this.metricType,
    required this.value,
    required this.unit,
    required this.timestamp,
    this.status = MobileSyncStatus.pending,
    this.retryCount = 0,
  }) {
    if (id.trim().isEmpty) {
      throw ArgumentError('Metric id cannot be empty');
    }
    if (metricType.trim().isEmpty) {
      throw ArgumentError('Metric type cannot be empty');
    }
    if (unit.trim().isEmpty) {
      throw ArgumentError('Unit cannot be empty');
    }
    if (value < 0.0) {
      throw ArgumentError('Metric value cannot be negative, got: $value');
    }
    if (timestamp <= 0) {
      throw ArgumentError('Timestamp must be a positive integer, got: $timestamp');
    }
    if (retryCount < 0) {
      throw ArgumentError('Retry count cannot be negative, got: $retryCount');
    }
  }

  MobileMetricRecord copyWith({
    MobileSyncStatus? status,
    int? retryCount,
  }) {
    return MobileMetricRecord(
      id: id,
      metricType: metricType,
      value: value,
      unit: unit,
      timestamp: timestamp,
      status: status ?? this.status,
      retryCount: retryCount ?? this.retryCount,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'metric_type': metricType,
    'value': value,
    'unit': unit,
    'timestamp': timestamp,
    'status': status.name,
    'retry_count': retryCount,
  };

  factory MobileMetricRecord.fromJson(Map<String, dynamic> json) {
    return MobileMetricRecord(
      id: json['id'] as String,
      metricType: json['metric_type'] as String,
      value: (json['value'] as num).toDouble(),
      unit: json['unit'] as String,
      timestamp: json['timestamp'] as int,
      status: MobileSyncStatus.values.firstWhere(
        (s) => s.name == (json['status'] as String? ?? 'pending'),
        orElse: () => MobileSyncStatus.pending,
      ),
      retryCount: json['retry_count'] as int? ?? 0,
    );
  }
}

/// Operational policy for mobile clean architecture batch synchronization.
class MobileSyncPolicy {
  final int maxBatchSize;
  final int maxRetries;
  final int deduplicationWindowMs;

  const MobileSyncPolicy({
    this.maxBatchSize = 50,
    this.maxRetries = 3,
    this.deduplicationWindowMs = 2000,
  });
}

/// Result of a batch synchronization dispatch attempt.
class MobileSyncBatchResult {
  final int totalCount;
  final int syncedCount;
  final int failedCount;
  final List<String> failedIds;
  final int processedAt;

  const MobileSyncBatchResult({
    required this.totalCount,
    required this.syncedCount,
    required this.failedCount,
    required this.failedIds,
    required this.processedAt,
  });

  bool get isSuccessful => failedCount == 0 && totalCount > 0;
}

/// Coordinates mobile clean architecture sync queues with offline tolerance and retry management.
class MobileSyncCoordinator {
  final List<MobileMetricRecord> _queue = [];

  List<MobileMetricRecord> get queuedRecords => List.unmodifiable(_queue);

  int get pendingCount => _queue.where((r) => r.status == MobileSyncStatus.pending).length;

  /// Registers a new metric record into the local sync queue, deduplicating records of identical type within the deduplication window.
  bool enqueueRecord(MobileMetricRecord record, {MobileSyncPolicy policy = const MobileSyncPolicy()}) {
    final isDuplicate = _queue.any((existing) =>
      existing.id == record.id ||
      (existing.metricType == record.metricType &&
       (record.timestamp - existing.timestamp).abs() <= policy.deduplicationWindowMs &&
       (record.value - existing.value).abs() < 1e-6));

    if (isDuplicate) {
      return false;
    }

    _queue.add(record);
    return true;
  }

  /// Processes pending records up to policy.maxBatchSize through the provided async remote dispatcher.
  Future<MobileSyncBatchResult> processBatch({
    required Future<bool> Function(List<MobileMetricRecord> batch) dispatcher,
    MobileSyncPolicy policy = const MobileSyncPolicy(),
  }) async {
    final pending = _queue
        .where((r) => r.status == MobileSyncStatus.pending || (r.status == MobileSyncStatus.failed && r.retryCount < policy.maxRetries))
        .take(policy.maxBatchSize)
        .toList();

    if (pending.isEmpty) {
      return MobileSyncBatchResult(
        totalCount: 0,
        syncedCount: 0,
        failedCount: 0,
        failedIds: const [],
        processedAt: DateTime.now().millisecondsSinceEpoch,
      );
    }

    bool dispatchSuccess = false;
    try {
      dispatchSuccess = await dispatcher(pending);
    } catch (_) {
      dispatchSuccess = false;
    }

    final failedIds = <String>[];
    int syncedCount = 0;

    for (int i = 0; i < _queue.length; i++) {
      final item = _queue[i];
      if (pending.any((p) => p.id == item.id)) {
        if (dispatchSuccess) {
          _queue[i] = item.copyWith(status: MobileSyncStatus.synced);
          syncedCount++;
        } else {
          final nextRetry = item.retryCount + 1;
          final nextStatus = nextRetry >= policy.maxRetries
              ? MobileSyncStatus.failed
              : MobileSyncStatus.pending;
          _queue[i] = item.copyWith(
            status: nextStatus,
            retryCount: nextRetry,
          );
          failedIds.add(item.id);
        }
      }
    }

    return MobileSyncBatchResult(
      totalCount: pending.length,
      syncedCount: syncedCount,
      failedCount: failedIds.length,
      failedIds: failedIds,
      processedAt: DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// Clears completed/synced records from the local memory queue to conserve memory.
  int purgeSynced() {
    final before = _queue.length;
    _queue.removeWhere((r) => r.status == MobileSyncStatus.synced);
    return before - _queue.length;
  }

  /// Resets all queue state.
  void clear() {
    _queue.clear();
  }
}
