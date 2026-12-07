import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:ecosphare/core/services/location_telemetry_service.dart';
import 'package:ecosphare/core/services/trip_status_coordinator.dart';

void main() {
  late TripStatusCoordinator coordinator;

  setUp(() {
    coordinator = TripStatusCoordinator();
  });

  TelemetryPoint pt(double lat, double lon, double speed, int ts, int batt) =>
      TelemetryPoint(
        latitude: lat,
        longitude: lon,
        speedMps: speed,
        timestamp: ts,
        batteryPercent: batt,
      );

  group('TripStatusCoordinator', () {
    test('test_normal_trip_segmentation_and_live_status', () async {
      final zone = GeofenceZone(
        id: 'depot',
        name: 'Depot',
        centerLatitude: -33.8688,
        centerLongitude: 151.2093,
        radiusMeters: 400.0,
      );
      final points = [
        pt(-33.8800, 151.2093, 9.0, 1000000, 90),
        pt(-33.8690, 151.2093, 6.0, 1060000, 89),
        // 15 minute idle gap -> starts trip 2
        pt(-33.8690, 151.2093, 0.0, 2000000, 88),
        pt(-33.8600, 151.2093, 11.0, 2060000, 87),
      ];

      final report = await coordinator.evaluateVehicle(
        vehicleId: 'veh-1',
        points: points,
        zones: [zone],
        nowMs: 2070000,
        streamProbe: (id) async => 'rtsp://stream.internal/$id',
      );

      expect(report.vehicleId, 'veh-1');
      expect(report.freshness, PositionFreshness.live);
      expect(report.lowBattery, isFalse);
      expect(report.streamReady, isTrue);
      expect(report.trips.length, 2);
      expect(report.totalDistanceMeters, greaterThan(1800.0));
      expect(report.allEvents.map((e) => e.zoneId), contains('depot'));
    });

    test('test_empty_vehicle_id_or_points_throws_argument_error', () async {
      await expectLater(
        () => coordinator.evaluateVehicle(vehicleId: ' ', points: [pt(0, 0, 1, 1000, 80)], zones: const [], nowMs: 2000),
        throwsArgumentError,
      );
      await expectLater(
        () => coordinator.evaluateVehicle(vehicleId: 'v1', points: const [], zones: const [], nowMs: 2000),
        throwsArgumentError,
      );
    });

    test('test_malformed_thresholds_or_future_clock_rejected', () async {
      expect(() => TripStatusPolicy(staleAfterMs: 0), throwsArgumentError);
      expect(() => TripStatusPolicy(staleAfterMs: 60000, offlineAfterMs: 30000), throwsArgumentError);
      expect(() => TripStatusPolicy(idleGapMs: -1), throwsArgumentError);
      await expectLater(
        () => coordinator.evaluateVehicle(vehicleId: 'v1', points: [pt(0, 0, 1, 5000, 80)], zones: const [], nowMs: 4000),
        throwsArgumentError,
      );
    });

    test('test_boundary_stale_offline_and_low_battery_flags', () async {
      final policy = TripStatusPolicy(staleAfterMs: 60000, offlineAfterMs: 300000, minBatteryPercent: 20);
      final c = TripStatusCoordinator(policy: policy);
      final p = [pt(10.0, 20.0, 0.0, 100000, 20)];

      final exactLive = await c.evaluateVehicle(vehicleId: 'v1', points: p, zones: const [], nowMs: 160000);
      expect(exactLive.freshness, PositionFreshness.live);
      expect(exactLive.lowBattery, isTrue);

      final justStale = await c.evaluateVehicle(vehicleId: 'v1', points: p, zones: const [], nowMs: 160001);
      expect(justStale.freshness, PositionFreshness.stale);

      final justOffline = await c.evaluateVehicle(vehicleId: 'v1', points: p, zones: const [], nowMs: 400001);
      expect(justOffline.freshness, PositionFreshness.offline);
    });

    test('test_dependency_stream_probe_timeout_isolated_clearly', () async {
      final report = await coordinator.evaluateVehicle(
        vehicleId: 'v-cam',
        points: [pt(12.0, 77.0, 4.0, 100000, 75)],
        zones: const [],
        nowMs: 110000,
        streamProbe: (_) async => throw TimeoutException('camera timeout'),
      );

      expect(report.freshness, PositionFreshness.live);
      expect(report.streamReady, isFalse);
      expect(report.streamError, contains('camera timeout'));
    });

    test('test_property_distance_conservation_and_frame_budget', () async {
      final sw = Stopwatch()..start();
      final points = List.generate(
        1000,
        (i) => pt(22.57 + i * 0.0001, 88.36, 8.0, 1000000 + i * 1000, 90),
      );
      final zones = [
        GeofenceZone(id: 'z1', name: 'Z1', centerLatitude: 22.575, centerLongitude: 88.36, radiusMeters: 250.0),
      ];
      final report = await coordinator.evaluateVehicle(
        vehicleId: 'v-perf',
        points: points,
        zones: zones,
        nowMs: 1000000 + 999 * 1000 + 1000,
      );
      sw.stop();

      final sumTripDistances = report.trips.fold<double>(0.0, (a, t) => a + t.distanceMeters);
      expect(report.totalDistanceMeters, closeTo(sumTripDistances, 1e-6));
      expect(sw.elapsedMilliseconds, lessThan(200));
    });
  });
}
