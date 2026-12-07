import 'location_telemetry_service.dart';

/// Freshness state of a vehicle or device's most recent reported position.
enum PositionFreshness { live, stale, offline }

/// Threshold policy for position freshness, battery alerts, and trip segmentation.
class TripStatusPolicy {
  final int staleAfterMs;
  final int offlineAfterMs;
  final int idleGapMs;
  final int minBatteryPercent;

  TripStatusPolicy({
    this.staleAfterMs = 60000,
    this.offlineAfterMs = 300000,
    this.idleGapMs = 600000,
    this.minBatteryPercent = 20,
  }) {
    if (staleAfterMs <= 0) {
      throw ArgumentError('staleAfterMs must be positive, got: $staleAfterMs');
    }
    if (offlineAfterMs < staleAfterMs) {
      throw ArgumentError(
        'offlineAfterMs ($offlineAfterMs) must be >= staleAfterMs ($staleAfterMs)',
      );
    }
    if (idleGapMs < 0) {
      throw ArgumentError('idleGapMs cannot be negative, got: $idleGapMs');
    }
    if (minBatteryPercent < 0 || minBatteryPercent > 100) {
      throw ArgumentError(
        'minBatteryPercent must be between 0 and 100, got: $minBatteryPercent',
      );
    }
  }
}

/// One contiguous trip segment bounded by idle gaps in telemetry timestamps.
class TripSegment {
  final int tripIndex;
  final int startTimestamp;
  final int endTimestamp;
  final int pointCount;
  final double distanceMeters;
  final double maxSpeedMps;
  final List<GeofenceEvent> events;

  const TripSegment({
    required this.tripIndex,
    required this.startTimestamp,
    required this.endTimestamp,
    required this.pointCount,
    required this.distanceMeters,
    required this.maxSpeedMps,
    required this.events,
  });

  int get durationMs => endTimestamp - startTimestamp;

  Map<String, dynamic> toJson() => {
        'trip_index': tripIndex,
        'start_timestamp': startTimestamp,
        'end_timestamp': endTimestamp,
        'duration_ms': durationMs,
        'point_count': pointCount,
        'distance_meters': distanceMeters,
        'max_speed_mps': maxSpeedMps,
        'events': events.map((e) => e.toJson()).toList(),
      };
}

/// Consolidated vehicle/device telemetry status, segmented trips, and stream readiness.
class VehicleStatusReport {
  final String vehicleId;
  final PositionFreshness freshness;
  final int ageMs;
  final bool lowBattery;
  final int latestBatteryPercent;
  final bool streamReady;
  final String? streamUrl;
  final String? streamError;
  final double totalDistanceMeters;
  final List<TripSegment> trips;
  final List<GeofenceEvent> allEvents;

  const VehicleStatusReport({
    required this.vehicleId,
    required this.freshness,
    required this.ageMs,
    required this.lowBattery,
    required this.latestBatteryPercent,
    required this.streamReady,
    required this.streamUrl,
    required this.streamError,
    required this.totalDistanceMeters,
    required this.trips,
    required this.allEvents,
  });

  Map<String, dynamic> toJson() => {
        'vehicle_id': vehicleId,
        'freshness': freshness.name,
        'age_ms': ageMs,
        'low_battery': lowBattery,
        'latest_battery_percent': latestBatteryPercent,
        'stream_ready': streamReady,
        'stream_url': streamUrl,
        'stream_error': streamError,
        'total_distance_meters': totalDistanceMeters,
        'trips': trips.map((t) => t.toJson()).toList(),
        'events': allEvents.map((e) => e.toJson()).toList(),
      };
}

typedef MediaStreamProbe = Future<String?> Function(String vehicleId);

/// Segments ordered telemetry into trips, flags stale/offline positions, and checks stream health.
class TripStatusCoordinator {
  final TripStatusPolicy policy;
  final LocationTelemetryService telemetryService;

  TripStatusCoordinator({
    TripStatusPolicy? policy,
    LocationTelemetryService? telemetryService,
  })  : policy = policy ?? TripStatusPolicy(),
        telemetryService = telemetryService ?? LocationTelemetryService();

  Future<VehicleStatusReport> evaluateVehicle({
    required String vehicleId,
    required List<TelemetryPoint> points,
    required List<GeofenceZone> zones,
    required int nowMs,
    MediaStreamProbe? streamProbe,
  }) async {
    final trimmedId = vehicleId.trim();
    if (trimmedId.isEmpty) {
      throw ArgumentError('vehicleId must not be empty');
    }
    if (points.isEmpty) {
      throw ArgumentError('points must not be empty');
    }
    final latest = points.last;
    if (nowMs < latest.timestamp) {
      throw ArgumentError(
        'nowMs ($nowMs) cannot precede latest telemetry timestamp (${latest.timestamp})',
      );
    }

    final chunks = _segmentByIdleGap(points, policy.idleGapMs);
    final trips = <TripSegment>[];
    final events = <GeofenceEvent>[];
    var totalDistance = 0.0;

    for (var i = 0; i < chunks.length; i++) {
      final chunk = chunks[i];
      final sub = telemetryService.evaluateStream(chunk, zones);
      totalDistance += sub.totalDistanceMeters;
      events.addAll(sub.events);
      trips.add(
        TripSegment(
          tripIndex: i + 1,
          startTimestamp: chunk.first.timestamp,
          endTimestamp: chunk.last.timestamp,
          pointCount: sub.pointCount,
          distanceMeters: sub.totalDistanceMeters,
          maxSpeedMps: sub.maxSpeedMps,
          events: sub.events,
        ),
      );
    }

    final ageMs = nowMs - latest.timestamp;
    final freshness = ageMs > policy.offlineAfterMs
        ? PositionFreshness.offline
        : (ageMs > policy.staleAfterMs
            ? PositionFreshness.stale
            : PositionFreshness.live);

    var streamReady = false;
    String? streamUrl;
    String? streamError;
    if (streamProbe != null) {
      try {
        final resolved = await streamProbe(trimmedId);
        if (resolved == null || resolved.trim().isEmpty) {
          streamError = 'Empty media stream endpoint for $trimmedId';
        } else {
          streamReady = true;
          streamUrl = resolved.trim();
        }
      } catch (err) {
        streamError = err.toString();
      }
    }

    return VehicleStatusReport(
      vehicleId: trimmedId,
      freshness: freshness,
      ageMs: ageMs,
      lowBattery: latest.batteryPercent <= policy.minBatteryPercent,
      latestBatteryPercent: latest.batteryPercent,
      streamReady: streamReady,
      streamUrl: streamUrl,
      streamError: streamError,
      totalDistanceMeters: totalDistance,
      trips: trips,
      allEvents: events,
    );
  }

  List<List<TelemetryPoint>> _segmentByIdleGap(
    List<TelemetryPoint> points,
    int idleGapMs,
  ) {
    final segments = <List<TelemetryPoint>>[];
    var current = <TelemetryPoint>[points.first];
    for (var i = 1; i < points.length; i++) {
      final prev = points[i - 1];
      final curr = points[i];
      if (curr.timestamp < prev.timestamp) {
        throw ArgumentError(
          'Telemetry points must be chronological: point[$i].timestamp (${curr.timestamp}) < point[${i - 1}].timestamp (${prev.timestamp})',
        );
      }
      if (curr.timestamp - prev.timestamp >= idleGapMs && idleGapMs > 0) {
        segments.add(current);
        current = <TelemetryPoint>[curr];
      } else {
        current.add(curr);
      }
    }
    segments.add(current);
    return segments;
  }
}
