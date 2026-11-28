import 'dart:math' as math;

/// Immutable device telemetry reading containing coordinates, velocity, timestamp, and battery percentage.
class TelemetryPoint {
  final double latitude;
  final double longitude;
  final double speedMps;
  final int timestamp;
  final int batteryPercent;

  TelemetryPoint({
    required this.latitude,
    required this.longitude,
    required this.speedMps,
    required this.timestamp,
    required this.batteryPercent,
  }) {
    if (latitude < -90.0 || latitude > 90.0) {
      throw ArgumentError('latitude must be between -90.0 and 90.0, got: $latitude');
    }
    if (longitude < -180.0 || longitude > 180.0) {
      throw ArgumentError('longitude must be between -180.0 and 180.0, got: $longitude');
    }
    if (speedMps < 0.0) {
      throw ArgumentError('speedMps cannot be negative, got: $speedMps');
    }
    if (batteryPercent < 0 || batteryPercent > 100) {
      throw ArgumentError('batteryPercent must be between 0 and 100, got: $batteryPercent');
    }
  }

  Map<String, dynamic> toJson() => {
    'latitude': latitude,
    'longitude': longitude,
    'speed_mps': speedMps,
    'timestamp': timestamp,
    'battery_percent': batteryPercent,
  };

  factory TelemetryPoint.fromJson(Map<String, dynamic> json) {
    return TelemetryPoint(
      latitude: (json['latitude'] as num).toDouble(),
      longitude: (json['longitude'] as num).toDouble(),
      speedMps: (json['speed_mps'] as num?)?.toDouble() ?? 0.0,
      timestamp: json['timestamp'] as int,
      batteryPercent: json['battery_percent'] as int? ?? 100,
    );
  }
}

/// Circular geofence boundary specification.
class GeofenceZone {
  final String id;
  final String name;
  final double centerLatitude;
  final double centerLongitude;
  final double radiusMeters;

  GeofenceZone({
    required this.id,
    required this.name,
    required this.centerLatitude,
    required this.centerLongitude,
    required this.radiusMeters,
  }) {
    if (id.isEmpty) throw ArgumentError('Geofence id cannot be empty');
    if (centerLatitude < -90.0 || centerLatitude > 90.0) {
      throw ArgumentError('centerLatitude must be between -90.0 and 90.0');
    }
    if (centerLongitude < -180.0 || centerLongitude > 180.0) {
      throw ArgumentError('centerLongitude must be between -180.0 and 180.0');
    }
    if (radiusMeters <= 0.0) {
      throw ArgumentError('radiusMeters must be strictly positive');
    }
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'center_latitude': centerLatitude,
    'center_longitude': centerLongitude,
    'radius_meters': radiusMeters,
  };
}

enum GeofenceTransitionType { enter, exit }

/// Event emitted when a telemetry path crosses a geofence boundary.
class GeofenceEvent {
  final String zoneId;
  final GeofenceTransitionType type;
  final int timestamp;
  final double distanceMeters;

  const GeofenceEvent({
    required this.zoneId,
    required this.type,
    required this.timestamp,
    required this.distanceMeters,
  });

  Map<String, dynamic> toJson() => {
    'zone_id': zoneId,
    'type': type.name,
    'timestamp': timestamp,
    'distance_meters': distanceMeters,
  };
}

/// Comprehensive report aggregating path distance, peak/mean speed, transit mode, and boundary events.
class TelemetryReport {
  final int pointCount;
  final double totalDistanceMeters;
  final double maxSpeedMps;
  final double averageSpeedMps;
  final bool inTransit;
  final List<GeofenceEvent> events;

  const TelemetryReport({
    required this.pointCount,
    required this.totalDistanceMeters,
    required this.maxSpeedMps,
    required this.averageSpeedMps,
    required this.inTransit,
    required this.events,
  });

  Map<String, dynamic> toJson() => {
    'point_count': pointCount,
    'total_distance_meters': totalDistanceMeters,
    'max_speed_mps': maxSpeedMps,
    'average_speed_mps': averageSpeedMps,
    'in_transit': inTransit,
    'events': events.map((e) => e.toJson()).toList(),
  };
}

/// Service providing telemetry aggregation, haversine geodesic mathematics, and geofence detection.
class LocationTelemetryService {
  static const double earthRadiusMeters = 6371000.0;
  static const double defaultTransitSpeedThresholdMps = 7.0; // ~25.2 km/h

  /// Calculates geodesic distance between two points on the WGS-84 sphere using the Haversine formula.
  double calculateHaversineDistance(
    double lat1,
    double lon1,
    double lat2,
    double lon2,
  ) {
    if (lat1 < -90.0 || lat1 > 90.0 || lat2 < -90.0 || lat2 > 90.0) {
      throw ArgumentError('Latitude must be between -90 and 90');
    }
    if (lon1 < -180.0 || lon1 > 180.0 || lon2 < -180.0 || lon2 > 180.0) {
      throw ArgumentError('Longitude must be between -180 and 180');
    }

    final dLat = _degreesToRadians(lat2 - lat1);
    final dLon = _degreesToRadians(lon2 - lon1);

    final rLat1 = _degreesToRadians(lat1);
    final rLat2 = _degreesToRadians(lat2);

    final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(rLat1) * math.cos(rLat2) * math.sin(dLon / 2) * math.sin(dLon / 2);
    final clampedA = a.clamp(0.0, 1.0);
    final c = 2 * math.atan2(math.sqrt(clampedA), math.sqrt(1 - clampedA));

    return earthRadiusMeters * c;
  }

  /// Determines whether a given coordinate is located inside a geofence zone.
  bool isPointInZone(double lat, double lon, GeofenceZone zone) {
    final distance = calculateHaversineDistance(
      lat,
      lon,
      zone.centerLatitude,
      zone.centerLongitude,
    );
    return distance <= zone.radiusMeters;
  }

  /// Evaluates an ordered sequence of telemetry points against configured geofence zones.
  TelemetryReport evaluateStream(
    List<TelemetryPoint> points,
    List<GeofenceZone> zones, {
    double transitSpeedThreshold = defaultTransitSpeedThresholdMps,
  }) {
    if (points.isEmpty) {
      throw ArgumentError('points must not be empty');
    }

    // Verify chronological ordering
    for (int i = 0; i < points.length - 1; i++) {
      if (points[i + 1].timestamp < points[i].timestamp) {
        throw ArgumentError(
          'Telemetry points must be chronological: point[${i + 1}].timestamp (${points[i + 1].timestamp}) < point[$i].timestamp (${points[i].timestamp})',
        );
      }
    }

    double totalDistance = 0.0;
    double maxSpeed = 0.0;
    double totalSpeed = 0.0;
    final events = <GeofenceEvent>[];

    // Track zone membership state for each zone
    final insideState = <String, bool>{};
    for (final zone in zones) {
      insideState[zone.id] = false;
    }

    for (int i = 0; i < points.length; i++) {
      final p = points[i];
      if (p.speedMps > maxSpeed) maxSpeed = p.speedMps;
      totalSpeed += p.speedMps;

      if (i > 0) {
        final prev = points[i - 1];
        totalDistance += calculateHaversineDistance(
          prev.latitude,
          prev.longitude,
          p.latitude,
          p.longitude,
        );
      }

      // Evaluate geofences
      for (final zone in zones) {
        final dist = calculateHaversineDistance(
          p.latitude,
          p.longitude,
          zone.centerLatitude,
          zone.centerLongitude,
        );
        final isInside = dist <= zone.radiusMeters;
        final wasInside = insideState[zone.id] ?? false;

        if (!wasInside && isInside) {
          events.add(GeofenceEvent(
            zoneId: zone.id,
            type: GeofenceTransitionType.enter,
            timestamp: p.timestamp,
            distanceMeters: dist,
          ));
          insideState[zone.id] = true;
        } else if (wasInside && !isInside) {
          events.add(GeofenceEvent(
            zoneId: zone.id,
            type: GeofenceTransitionType.exit,
            timestamp: p.timestamp,
            distanceMeters: dist,
          ));
          insideState[zone.id] = false;
        }
      }
    }

    final avgSpeed = totalSpeed / points.length;
    final inTransit = maxSpeed >= transitSpeedThreshold || avgSpeed >= (transitSpeedThreshold / 2);

    return TelemetryReport(
      pointCount: points.length,
      totalDistanceMeters: totalDistance,
      maxSpeedMps: maxSpeed,
      averageSpeedMps: avgSpeed,
      inTransit: inTransit,
      events: events,
    );
  }

  static double _degreesToRadians(double degrees) {
    return degrees * math.pi / 180.0;
  }
}
