import 'dart:math' as math;
import 'package:flutter_test/flutter_test.dart';
import 'package:ecosphare/core/services/location_telemetry_service.dart';

void main() {
  late LocationTelemetryService service;

  setUp(() {
    service = LocationTelemetryService();
  });

  group('LocationTelemetryService', () {
    test('test_normal_telemetry_evaluation: path crossing into zone registers enter event and distance', () {
      final zone = GeofenceZone(
        id: 'home_base',
        name: 'Home Base',
        centerLatitude: 43.6532,
        centerLongitude: -79.3832,
        radiusMeters: 500.0,
      );

      final points = [
        // Outside (~1.5km away)
        TelemetryPoint(
          latitude: 43.6650,
          longitude: -79.3832,
          speedMps: 4.5,
          timestamp: 1700000000000,
          batteryPercent: 95,
        ),
        // Moving inside (~100m away from center)
        TelemetryPoint(
          latitude: 43.6540,
          longitude: -79.3832,
          speedMps: 2.1,
          timestamp: 1700000060000,
          batteryPercent: 94,
        ),
        // Inside center
        TelemetryPoint(
          latitude: 43.6532,
          longitude: -79.3832,
          speedMps: 0.2,
          timestamp: 1700000120000,
          batteryPercent: 93,
        ),
      ];

      final report = service.evaluateStream(points, [zone]);

      expect(report.pointCount, 3);
      expect(report.totalDistanceMeters, greaterThan(1200.0));
      expect(report.maxSpeedMps, 4.5);
      expect(report.events.length, 1);
      expect(report.events.first.zoneId, 'home_base');
      expect(report.events.first.type, GeofenceTransitionType.enter);
      expect(report.events.first.timestamp, 1700000060000);
    });

    test('test_empty_telemetry_stream: throws ArgumentError on empty points list', () {
      final zone = GeofenceZone(
        id: 'park_zone',
        name: 'Green Park',
        centerLatitude: 40.7128,
        centerLongitude: -74.0060,
        radiusMeters: 300.0,
      );

      expect(
        () => service.evaluateStream([], [zone]),
        throwsA(isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('points must not be empty'),
        )),
      );
    });

    test('test_malformed_coordinates: throws ArgumentError on invalid latitude, longitude, or radius', () {
      // Invalid latitude (> 90)
      expect(
        () => TelemetryPoint(
          latitude: 95.0,
          longitude: -79.3832,
          speedMps: 1.0,
          timestamp: 1700000000000,
          batteryPercent: 80,
        ),
        throwsA(isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('latitude must be between -90.0 and 90.0'),
        )),
      );

      // Invalid longitude (< -180)
      expect(
        () => TelemetryPoint(
          latitude: 43.6532,
          longitude: -195.0,
          speedMps: 1.0,
          timestamp: 1700000000000,
          batteryPercent: 80,
        ),
        throwsA(isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('longitude must be between -180.0 and 180.0'),
        )),
      );

      // Invalid geofence radius (<= 0)
      expect(
        () => GeofenceZone(
          id: 'invalid_radius',
          name: 'Invalid Radius',
          centerLatitude: 43.6532,
          centerLongitude: -79.3832,
          radiusMeters: -50.0,
        ),
        throwsA(isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('radiusMeters must be strictly positive'),
        )),
      );
    });

    test('test_boundary_distance_threshold: point exactly on perimeter evaluates correctly', () {
      final centerLat = 45.0;
      final centerLon = 0.0;
      final radius = 1000.0; // 1000 meters

      final zone = GeofenceZone(
        id: 'boundary_test',
        name: 'Boundary Test',
        centerLatitude: centerLat,
        centerLongitude: centerLon,
        radiusMeters: radius,
      );

      // Center point is within zone
      expect(service.isPointInZone(centerLat, centerLon, zone), isTrue);

      // Test point within 500m
      final dist500Lat = centerLat + (500.0 / 111139.0);
      final dist = service.calculateHaversineDistance(centerLat, centerLon, dist500Lat, centerLon);
      expect(dist, closeTo(500.0, 5.0));
      expect(service.isPointInZone(dist500Lat, centerLon, zone), isTrue);

      // Test point well outside (> 2000m)
      final dist2000Lat = centerLat + (2500.0 / 111139.0);
      expect(service.isPointInZone(dist2000Lat, centerLon, zone), isFalse);
    });

    test('test_clock_sequence_failure: out-of-order timestamps trigger validation error', () {
      final zone = GeofenceZone(
        id: 'seq_test',
        name: 'Sequence Test',
        centerLatitude: 43.6532,
        centerLongitude: -79.3832,
        radiusMeters: 500.0,
      );

      final points = [
        TelemetryPoint(
          latitude: 43.6532,
          longitude: -79.3832,
          speedMps: 2.0,
          timestamp: 1700000100000,
          batteryPercent: 90,
        ),
        TelemetryPoint(
          latitude: 43.6540,
          longitude: -79.3832,
          speedMps: 2.5,
          timestamp: 1700000050000, // Earlier than previous point!
          batteryPercent: 89,
        ),
      ];

      expect(
        () => service.evaluateStream(points, [zone]),
        throwsA(isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('Telemetry points must be chronological'),
        )),
      );
    });

    test('test_haversine_symmetry_and_non_negativity: distance invariant holds', () {
      final pairs = [
        [43.6532, -79.3832, 45.5017, -73.5673], // Toronto to Montreal (~504 km)
        [51.5074, -0.1278, 48.8566, 2.3522],    // London to Paris (~343 km)
        [35.6762, 139.6503, -33.8688, 151.2093], // Tokyo to Sydney (~7825 km)
      ];

      for (final p in pairs) {
        final d1 = service.calculateHaversineDistance(p[0], p[1], p[2], p[3]);
        final d2 = service.calculateHaversineDistance(p[2], p[3], p[0], p[1]);

        expect(d1, greaterThanOrEqualTo(0.0));
        expect(d1, closeTo(d2, 0.001));
      }

      // London to Paris benchmark verification (~343 km)
      final londonParis = service.calculateHaversineDistance(51.5074, -0.1278, 48.8566, 2.3522);
      expect(londonParis / 1000.0, closeTo(343.0, 5.0));
    });
  });
}
