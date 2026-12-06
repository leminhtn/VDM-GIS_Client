import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:forest_gis/services/map/road_routing_service.dart';

void main() {
  group('RoadRoutingService', () {
    test('fetchRoute phân tích đúng GeoJSON đường bộ từ OSRM', () async {
      final mockClient = MockClient((request) async {
        expect(request.url.host, 'router.project-osrm.org');
        return http.Response(
          jsonEncode({
            'code': 'Ok',
            'routes': [
              {
                'distance': 12500.0,
                'duration': 900.0,
                'geometry': {
                  'type': 'LineString',
                  'coordinates': [
                    [106.6601, 10.7626],
                    [106.6700, 10.7800],
                    [106.6900, 10.8000],
                  ],
                },
              },
            ],
          }),
          200,
        );
      });

      final result = await RoadRoutingService.fetchRoute(
        const LatLng(10.7626, 106.6601),
        const LatLng(10.8000, 106.6900),
        client: mockClient,
      );

      expect(result.isRoadRoute, isTrue);
      expect(result.points.length, 3);
      expect(result.distanceMeters, closeTo(12500.0, 1.0));
      expect(result.durationSeconds, closeTo(900.0, 0.1));
    });

    test('fetchRoute fallback về đường chim bay khi mất mạng / lỗi HTTP', () async {
      final mockClient = MockClient((_) async => http.Response('error', 503));

      final origin = const LatLng(10.7626, 106.6601);
      final dest = const LatLng(13.5250, 105.9660);
      final result = await RoadRoutingService.fetchRoute(
        origin,
        dest,
        client: mockClient,
      );

      expect(result.isRoadRoute, isFalse);
      expect(result.points, [origin, dest]);
      expect(result.distanceMeters, greaterThan(200000));
    });

    test('minDistanceToRouteMeters và remainingDistanceAlongRouteMeters tính đúng', () {
      final route = [
        const LatLng(10.000, 106.000),
        const LatLng(10.010, 106.000),
        const LatLng(10.020, 106.000),
      ];

      final onRoute = const LatLng(10.005, 106.000);
      expect(RoadRoutingService.minDistanceToRouteMeters(onRoute, route), lessThan(5.0));

      final remaining = RoadRoutingService.remainingDistanceAlongRouteMeters(onRoute, route);
      expect(remaining, greaterThan(1500));
      expect(remaining, lessThan(1800));
    });

    test('formatDistance và formatDuration định dạng chuẩn tiếng Việt', () {
      expect(RoadRouteResult.formatDistance(450), '450 m');
      expect(RoadRouteResult.formatDistance(15230), '15.23 km');
      expect(RoadRouteResult.formatDuration(45 * 60), '45 phút');
      expect(RoadRouteResult.formatDuration(2 * 3600 + 15 * 60), '2 giờ 15 phút');
    });
  });
}
