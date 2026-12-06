import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

class RoadRouteResult {
  final List<LatLng> points;
  final double distanceMeters;
  final double durationSeconds;
  final bool isRoadRoute;

  const RoadRouteResult({
    required this.points,
    required this.distanceMeters,
    required this.durationSeconds,
    required this.isRoadRoute,
  });

  factory RoadRouteResult.straightLine(LatLng origin, LatLng destination) {
    final dist = const Distance().as(LengthUnit.Meter, origin, destination);
    return RoadRouteResult(
      points: [origin, destination],
      distanceMeters: dist,
      durationSeconds: 0,
      isRoadRoute: false,
    );
  }

  static String formatDistance(double meters) {
    if (meters >= 1000) {
      return '${(meters / 1000.0).toStringAsFixed(2)} km';
    }
    return '${meters.round()} m';
  }

  static String formatDuration(double seconds) {
    if (seconds <= 0) return '';
    final totalMinutes = (seconds / 60.0).round();
    if (totalMinutes < 1) return '< 1 phút';
    final hours = totalMinutes ~/ 60;
    final mins = totalMinutes % 60;
    if (hours == 0) return '$mins phút';
    if (mins == 0) return '$hours giờ';
    return '$hours giờ $mins phút';
  }
}

class RoadRoutingService {
  static const String _osrmBaseUrl = 'https://router.project-osrm.org/route/v1/driving';
  static const Distance _distCalc = Distance();

  /// Tìm tuyến đường bộ từ [origin] đến [destination] qua OSRM (OpenStreetMap).
  /// Nếu mất mạng hoặc máy chủ không phản hồi, tự động fallback về đường chim bay.
  static Future<RoadRouteResult> fetchRoute(
    LatLng origin,
    LatLng destination, {
    http.Client? client,
  }) async {
    final ownClient = client == null;
    final httpClient = client ?? http.Client();
    try {
      final url =
          '$_osrmBaseUrl/${origin.longitude},${origin.latitude};'
          '${destination.longitude},${destination.latitude}'
          '?overview=full&geometries=geojson';
      final response = await httpClient
          .get(
            Uri.parse(url),
            headers: const {'User-Agent': 'DNKC_GIS/1.0 (Android)'},
          )
          .timeout(const Duration(seconds: 8));

      if (response.statusCode == 200 && response.bodyBytes.isNotEmpty) {
        final data = jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
        if (data['code'] == 'Ok') {
          final routes = data['routes'] as List<dynamic>?;
          if (routes != null && routes.isNotEmpty) {
            final route = routes.first as Map<String, dynamic>;
            final geometry = route['geometry'] as Map<String, dynamic>?;
            final coords = geometry?['coordinates'] as List<dynamic>?;

            if (coords != null && coords.length >= 2) {
              final points = <LatLng>[];
              for (final item in coords) {
                if (item is List && item.length >= 2) {
                  final lon = (item[0] as num).toDouble();
                  final lat = (item[1] as num).toDouble();
                  points.add(LatLng(lat, lon));
                }
              }

              if (points.length >= 2) {
                double totalDist = (route['distance'] as num?)?.toDouble() ?? 0.0;
                final duration = (route['duration'] as num?)?.toDouble() ?? 0.0;

                // Nối thêm đoạn ngắn từ vị trí GPS hiện tại vào đầu đường (nếu lệch > 10m)
                final startGap = _distCalc.as(LengthUnit.Meter, origin, points.first);
                if (startGap > 10.0) {
                  points.insert(0, origin);
                  totalDist += startGap;
                }

                // Nối thêm đoạn cuối từ đường vào đúng tâm lô/mục tiêu (nếu lô nằm sâu trong rừng > 10m)
                final endGap = _distCalc.as(LengthUnit.Meter, points.last, destination);
                if (endGap > 10.0) {
                  points.add(destination);
                  totalDist += endGap;
                }

                return RoadRouteResult(
                  points: points,
                  distanceMeters: totalDist,
                  durationSeconds: duration,
                  isRoadRoute: true,
                );
              }
            }
          }
        }
      }
    } catch (e) {
      debugPrint('RoadRoutingService fallback (chim bay): $e');
    } finally {
      if (ownClient) {
        httpClient.close();
      }
    }

    return RoadRouteResult.straightLine(origin, destination);
  }

  /// Tính khoảng cách ngắn nhất (mét) từ điểm [point] tới chuỗi đoạn thẳng [route].
  static double minDistanceToRouteMeters(LatLng point, List<LatLng> route) {
    if (route.isEmpty) return double.infinity;
    if (route.length == 1) {
      return _distCalc.as(LengthUnit.Meter, point, route.first);
    }

    double minMeters = double.infinity;
    for (int i = 0; i < route.length - 1; i++) {
      final d = _pointToSegmentMeters(point, route[i], route[i + 1]);
      if (d < minMeters) minMeters = d;
    }
    return minMeters;
  }

  /// Tính quãng đường còn lại dọc theo [route] tính từ điểm gần [current] nhất.
  static double remainingDistanceAlongRouteMeters(LatLng current, List<LatLng> route) {
    if (route.length < 2) {
      return route.isEmpty ? 0.0 : _distCalc.as(LengthUnit.Meter, current, route.first);
    }

    int bestSegIndex = 0;
    double bestDist = double.infinity;
    for (int i = 0; i < route.length - 1; i++) {
      final d = _pointToSegmentMeters(current, route[i], route[i + 1]);
      if (d < bestDist) {
        bestDist = d;
        bestSegIndex = i;
      }
    }

    double remaining = _distCalc.as(LengthUnit.Meter, current, route[bestSegIndex + 1]);
    for (int i = bestSegIndex + 1; i < route.length - 1; i++) {
      remaining += _distCalc.as(LengthUnit.Meter, route[i], route[i + 1]);
    }
    return remaining;
  }

  static double _pointToSegmentMeters(LatLng p, LatLng a, LatLng b) {
    final cosLat = math.cos(p.latitude * math.pi / 180.0);
    const metersPerDegLat = 111320.0;
    final metersPerDegLon = 111320.0 * cosLat;

    final ax = (a.longitude - p.longitude) * metersPerDegLon;
    final ay = (a.latitude - p.latitude) * metersPerDegLat;
    final bx = (b.longitude - p.longitude) * metersPerDegLon;
    final by = (b.latitude - p.latitude) * metersPerDegLat;

    final dx = bx - ax;
    final dy = by - ay;
    final lenSq = dx * dx + dy * dy;
    if (lenSq <= 1e-9) {
      return math.sqrt(ax * ax + ay * ay);
    }
    final t = (-(ax * dx + ay * dy) / lenSq).clamp(0.0, 1.0);
    final projX = ax + t * dx;
    final projY = ay + t * dy;
    return math.sqrt(projX * projX + projY * projY);
  }
}
