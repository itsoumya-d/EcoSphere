import 'package:flutter_test/flutter_test.dart';
import 'package:ecosphare/core/services/health_sync_coordinator.dart';

void main() {
  late HealthSyncCoordinator coordinator;

  setUp(() {
    coordinator = HealthSyncCoordinator();
  });

  group('HealthSyncCoordinator', () {
    test('test_normal_batch_synchronization: valid records are queued and successfully synced', () async {
      final record1 = HealthMetricRecord(
        id: 'metric-1',
        metricType: 'daily_active_calories',
        value: 450.5,
        unit: 'kcal',
        timestamp: 1700000000000,
      );
      final record2 = HealthMetricRecord(
        id: 'metric-2',
        metricType: 'walking_step_count',
        value: 8200.0,
        unit: 'steps',
        timestamp: 1700000010000,
      );

      expect(coordinator.enqueueRecord(record1), isTrue);
      expect(coordinator.enqueueRecord(record2), isTrue);
      expect(coordinator.pendingCount, equals(2));

      final result = await coordinator.processBatch(
        dispatcher: (batch) async {
          expect(batch.length, equals(2));
          return true;
        },
      );

      expect(result.isSuccessful, isTrue);
      expect(result.totalCount, equals(2));
      expect(result.syncedCount, equals(2));
      expect(result.failedCount, equals(0));
      expect(coordinator.pendingCount, equals(0));
    });

    test('test_empty_queue_processing: processing an empty queue returns zero counts without error', () async {
      final result = await coordinator.processBatch(
        dispatcher: (batch) async => true,
      );

      expect(result.totalCount, equals(0));
      expect(result.syncedCount, equals(0));
      expect(result.failedCount, equals(0));
      expect(result.isSuccessful, isFalse);
    });

    test('test_invalid_record_rejected: throws ArgumentError on empty id or negative values', () {
      expect(
        () => HealthMetricRecord(
          id: '',
          metricType: 'heart_rate',
          value: 72.0,
          unit: 'bpm',
          timestamp: 1700000000000,
        ),
        throwsArgumentError,
      );

      expect(
        () => HealthMetricRecord(
          id: 'valid-id',
          metricType: 'heart_rate',
          value: -15.0,
          unit: 'bpm',
          timestamp: 1700000000000,
        ),
        throwsArgumentError,
      );

      expect(
        () => HealthMetricRecord(
          id: 'valid-id',
          metricType: '',
          value: 70.0,
          unit: 'bpm',
          timestamp: 1700000000000,
        ),
        throwsArgumentError,
      );

      expect(
        () => HealthMetricRecord(
          id: 'valid-id',
          metricType: 'heart_rate',
          value: 70.0,
          unit: 'bpm',
          timestamp: 0,
        ),
        throwsArgumentError,
      );
    });

    test('test_boundary_deduplication_window: deduplicates identical metric within window and accepts outside', () {
      const windowMs = 2000;
      const policy = HealthSyncPolicy(deduplicationWindowMs: windowMs);

      final rec1 = HealthMetricRecord(
        id: 'rec-1',
        metricType: 'water_intake',
        value: 250.0,
        unit: 'ml',
        timestamp: 10000,
      );

      final duplicateWithinWindow = HealthMetricRecord(
        id: 'rec-2',
        metricType: 'water_intake',
        value: 250.0,
        unit: 'ml',
        timestamp: 11000,
      );

      final outsideWindow = HealthMetricRecord(
        id: 'rec-3',
        metricType: 'water_intake',
        value: 250.0,
        unit: 'ml',
        timestamp: 12500,
      );

      expect(coordinator.enqueueRecord(rec1, policy: policy), isTrue);
      expect(coordinator.enqueueRecord(duplicateWithinWindow, policy: policy), isFalse);
      expect(coordinator.enqueueRecord(outsideWindow, policy: policy), isTrue);
      expect(coordinator.queuedRecords.length, equals(2));
    });

    test('test_timeout_or_network_failure_handling: failed dispatcher increments retry count without data loss', () async {
      final record = HealthMetricRecord(
        id: 'metric-failing',
        metricType: 'resting_hr',
        value: 65.0,
        unit: 'bpm',
        timestamp: 1700000000000,
      );
      coordinator.enqueueRecord(record);

      final result = await coordinator.processBatch(
        dispatcher: (batch) async {
          throw Exception('Simulated gateway timeout error');
        },
      );

      expect(result.isSuccessful, isFalse);
      expect(result.failedCount, equals(1));
      expect(result.failedIds, contains('metric-failing'));

      final current = coordinator.queuedRecords.first;
      expect(current.retryCount, equals(1));
      expect(current.status, equals(HealthSyncStatus.pending));
    });

    test('test_retry_limit_exceeded_marks_record_failed: exceeding max retries permanently marks failed', () async {
      const policy = HealthSyncPolicy(maxRetries: 2);
      final record = HealthMetricRecord(
        id: 'metric-retry-exhaust',
        metricType: 'sleep_hours',
        value: 7.5,
        unit: 'hours',
        timestamp: 1700000000000,
      );
      coordinator.enqueueRecord(record, policy: policy);

      await coordinator.processBatch(dispatcher: (b) async => false, policy: policy);
      expect(coordinator.queuedRecords.first.retryCount, equals(1));
      expect(coordinator.queuedRecords.first.status, equals(HealthSyncStatus.pending));

      await coordinator.processBatch(dispatcher: (b) async => false, policy: policy);
      expect(coordinator.queuedRecords.first.retryCount, equals(2));
      expect(coordinator.queuedRecords.first.status, equals(HealthSyncStatus.failed));
      expect(coordinator.pendingCount, equals(0));
    });

    test('test_purge_synced_property_invariant: preserves pending while removing synced items', () async {
      final recSynced = HealthMetricRecord(
        id: 'sync-1',
        metricType: 'blood_oxygen',
        value: 99.0,
        unit: 'percent',
        timestamp: 1700000000000,
      );
      final recPending = HealthMetricRecord(
        id: 'sync-2',
        metricType: 'body_temperature',
        value: 36.6,
        unit: 'celsius',
        timestamp: 1700000005000,
      );

      coordinator.enqueueRecord(recSynced);
      await coordinator.processBatch(dispatcher: (b) async => true);

      coordinator.enqueueRecord(recPending);
      expect(coordinator.queuedRecords.length, equals(2));

      final purged = coordinator.purgeSynced();
      expect(purged, equals(1));
      expect(coordinator.queuedRecords.length, equals(1));
      expect(coordinator.queuedRecords.first.id, equals('sync-2'));
      expect(coordinator.queuedRecords.first.status, equals(HealthSyncStatus.pending));
    });
  });
}
