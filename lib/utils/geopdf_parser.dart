import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:latlong2/latlong.dart';

/// Thông tin hệ quy chiếu trích xuất từ WKT trong file GeoPDF
class GeoPdfCrsInfo {
  final String name;
  final double centralMeridian;
  final double scaleFactor;
  final double falseEasting;
  final double falseNorthing;

  const GeoPdfCrsInfo({
    required this.name,
    required this.centralMeridian,
    required this.scaleFactor,
    this.falseEasting = 500000.0,
    this.falseNorthing = 0.0,
  });

  bool get is3DegreeZone => scaleFactor >= 0.99985;
}

/// Vùng cắt chuẩn hóa (0.0 -> 1.0) trên trang PDF tính từ góc trên-trái của ảnh render
class NormalizedCropRect {
  final double left;
  final double top;
  final double right;
  final double bottom;

  const NormalizedCropRect({
    required this.left,
    required this.top,
    required this.right,
    required this.bottom,
  });

  bool get isFullPage =>
      left <= 0.005 && top <= 0.005 && right >= 0.995 && bottom >= 0.995;

  Map<String, double> toMap() => {
        'left': left,
        'top': top,
        'right': right,
        'bottom': bottom,
      };
}

/// Kết quả phân tích siêu dữ liệu không gian từ file GeoPDF
class GeoPdfMetadata {
  final bool isGeoPdf;
  final int pageIndex;
  final double south;
  final double north;
  final double west;
  final double east;
  final NormalizedCropRect cropRect;
  final GeoPdfCrsInfo? crsInfo;
  final String description;

  const GeoPdfMetadata({
    required this.isGeoPdf,
    this.pageIndex = 0,
    this.south = 0.0,
    this.north = 0.0,
    this.west = 0.0,
    this.east = 0.0,
    this.cropRect = const NormalizedCropRect(left: 0, top: 0, right: 1, bottom: 1),
    this.crsInfo,
    this.description = '',
  });

  LatLng get center => LatLng((south + north) / 2.0, (west + east) / 2.0);
}

class GeoPdfParser {
  /// Phân tích file GeoPDF trên Background Isolate (chống đơ UI / ANR với file nặng)
  static Future<GeoPdfMetadata> parseFile(String filePath) async {
    try {
      return await Isolate.run(() {
        final bytes = File(filePath).readAsBytesSync();
        return parseBytes(bytes);
      });
    } catch (e) {
      debugPrint('Lỗi phân tích GeoPDF: $e');
      return const GeoPdfMetadata(isGeoPdf: false);
    }
  }

  /// Phân tích trực tiếp mảng byte của file PDF để tìm GeoPDF metadata
  static GeoPdfMetadata parseBytes(Uint8List bytes) {
    // PDF dictionary tags là ASCII nên latin1 giữ nguyên 1-1 vị trí byte mà không lỗi UTF-8
    final raw = latin1.decode(bytes, allowInvalid: true);

    // 1. Đọc MediaBox [mx0 my0 mx1 my1] của trang đầu tiên
    List<double> mediaBox = [0.0, 0.0, 612.0, 792.0];
    final mediaBoxMatch = RegExp(
      r'/MediaBox\s*\[\s*([-+]?\d*\.?\d+)\s+([-+]?\d*\.?\d+)\s+([-+]?\d*\.?\d+)\s+([-+]?\d*\.?\d+)\s*\]',
    ).firstMatch(raw);
    if (mediaBoxMatch != null) {
      mediaBox = [
        double.parse(mediaBoxMatch.group(1)!),
        double.parse(mediaBoxMatch.group(2)!),
        double.parse(mediaBoxMatch.group(3)!),
        double.parse(mediaBoxMatch.group(4)!),
      ];
    }

    // 2. Đọc thông tin WKT hệ quy chiếu (PROJCS / GEOGCS) nếu có
    final crsInfo = _parseWktCrs(raw);

    // 3. Tìm chuẩn ISO 32000-2 / Adobe Geospatial PDF (/VP ... /BBox [...] & /Measure .../GPTS [...] /LPTS [...])
    final vpBBox = _extractFirstNumberArray(raw, r'/VP\s*\[.*?/BBox\s*\[([^\]]+)\]') ??
        _extractFirstNumberArray(raw, r'/Type\s*/Viewport.*?/BBox\s*\[([^\]]+)\]');

    final gpts = _extractFirstNumberArray(raw, r'/GPTS\s*\[([^\]]+)\]');
    final lpts = _extractFirstNumberArray(raw, r'/LPTS\s*\[([^\]]+)\]');

    if (gpts != null && gpts.length >= 6) {
      // Nếu có Viewport BBox thì tính vùng crop chuẩn hóa so với MediaBox
      NormalizedCropRect cropRect = const NormalizedCropRect(left: 0, top: 0, right: 1, bottom: 1);
      if (vpBBox != null && vpBBox.length == 4) {
        final mx0 = math.min(mediaBox[0], mediaBox[2]);
        final mx1 = math.max(mediaBox[0], mediaBox[2]);
        final my0 = math.min(mediaBox[1], mediaBox[3]);
        final my1 = math.max(mediaBox[1], mediaBox[3]);
        final mWidth = (mx1 - mx0).abs();
        final mHeight = (my1 - my0).abs();

        if (mWidth > 0 && mHeight > 0) {
          final bxMin = math.min(vpBBox[0], vpBBox[2]);
          final bxMax = math.max(vpBBox[0], vpBBox[2]);
          final byMin = math.min(vpBBox[1], vpBBox[3]);
          final byMax = math.max(vpBBox[1], vpBBox[3]);

          // Ảnh PNG render có gốc trên-trái (y = my1 ứng với top = 0, y = my0 ứng với bottom = 1)
          final left = ((bxMin - mx0) / mWidth).clamp(0.0, 1.0);
          final right = ((bxMax - mx0) / mWidth).clamp(0.0, 1.0);
          final top = ((my1 - byMax) / mHeight).clamp(0.0, 1.0);
          final bottom = ((my1 - byMin) / mHeight).clamp(0.0, 1.0);

          if (right > left && bottom > top) {
            cropRect = NormalizedCropRect(left: left, top: top, right: right, bottom: bottom);
          }
        }
      }

      final bounds = _computeBoundsFromGptsAndLpts(gpts, lpts);
      if (bounds != null) {
        return GeoPdfMetadata(
          isGeoPdf: true,
          pageIndex: 0,
          south: bounds['south']!,
          north: bounds['north']!,
          west: bounds['west']!,
          east: bounds['east']!,
          cropRect: cropRect,
          crsInfo: crsInfo,
          description: crsInfo != null
              ? 'GeoPDF (${crsInfo.name})'
              : 'GeoPDF chuẩn ISO/Adobe',
        );
      }
    }

    // 4. Dự phòng chuẩn TerraGo GeoPDF (/LGIDict) nếu có
    if (raw.contains('/LGIDict')) {
      final neatline = _extractFirstNumberArray(raw, r'/Neatline\s*\[([^\]]+)\]');
      if (neatline != null && neatline.length >= 6) {
        // Nếu có GPTS hoặc Registration trong LGIDict
        final regPts = _extractFirstNumberArray(raw, r'/Registration\s*\[([^\]]+)\]');
        if (regPts != null && regPts.length >= 8) {
          final bounds = _computeBoundsFromGptsAndLpts(regPts, null);
          if (bounds != null) {
            return GeoPdfMetadata(
              isGeoPdf: true,
              pageIndex: 0,
              south: bounds['south']!,
              north: bounds['north']!,
              west: bounds['west']!,
              east: bounds['east']!,
              crsInfo: crsInfo,
              description: 'TerraGo GeoPDF',
            );
          }
        }
      }
    }

    return GeoPdfMetadata(isGeoPdf: false, crsInfo: crsInfo);
  }

  static List<double>? _extractFirstNumberArray(String raw, String pattern) {
    final match = RegExp(pattern, dotAll: true).firstMatch(raw);
    if (match == null) return null;
    final body = match.group(1) ?? '';
    final nums = RegExp(r'[-+]?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?')
        .allMatches(body)
        .map((m) => double.tryParse(m.group(0)!))
        .whereType<double>()
        .toList();
    return nums.isEmpty ? null : nums;
  }

  /// Tính khung tọa độ địa lý (south, north, west, east) cho toàn bộ Viewport (lx in [0..1], ly in [0..1])
  /// từ danh sách các cặp GPTS [lat0, lon0, lat1, lon1, ...] và LPTS [lx0, ly0, lx1, ly1, ...]
  static Map<String, double>? _computeBoundsFromGptsAndLpts(
    List<double> gpts,
    List<double>? lpts,
  ) {
    final pairCount = gpts.length ~/ 2;
    if (pairCount < 2) return null;

    final lats = <double>[];
    final lons = <double>[];
    for (int i = 0; i < pairCount; i++) {
      final lat = gpts[i * 2];
      final lon = gpts[i * 2 + 1];
      if (lat >= -90.0 && lat <= 90.0 && lon >= -180.0 && lon <= 180.0) {
        lats.add(lat);
        lons.add(lon);
      }
    }
    if (lats.isEmpty || lons.isEmpty) return null;

    // Nếu LPTS có đủ số điểm tương ứng, dùng hồi quy tuyến tính (Least Squares Affine)
    // để tính chính xác 4 góc (0,0), (1,0), (1,1), (0,1) ngay cả khi LPTS không nằm ở đúng góc
    if (lpts != null && lpts.length >= pairCount * 2 && pairCount >= 3) {
      final xs = <double>[];
      final ys = <double>[];
      for (int i = 0; i < pairCount; i++) {
        xs.add(lpts[i * 2]);
        ys.add(lpts[i * 2 + 1]);
      }

      final latCoeff = _solveAffine3(xs, ys, lats);
      final lonCoeff = _solveAffine3(xs, ys, lons);

      if (latCoeff != null && lonCoeff != null) {
        const corners = [
          [0.0, 0.0],
          [1.0, 0.0],
          [1.0, 1.0],
          [0.0, 1.0],
        ];
        double minLat = double.infinity, maxLat = -double.infinity;
        double minLon = double.infinity, maxLon = -double.infinity;

        for (final c in corners) {
          final lat = latCoeff[0] + latCoeff[1] * c[0] + latCoeff[2] * c[1];
          final lon = lonCoeff[0] + lonCoeff[1] * c[0] + lonCoeff[2] * c[1];
          if (lat < minLat) minLat = lat;
          if (lat > maxLat) maxLat = lat;
          if (lon < minLon) minLon = lon;
          if (lon > maxLon) maxLon = lon;
        }

        if (minLat >= -90 && maxLat <= 90 && minLon >= -180 && maxLon <= 180 && maxLat > minLat && maxLon > minLon) {
          return {
            'south': minLat,
            'north': maxLat,
            'west': minLon,
            'east': maxLon,
          };
        }
      }
    }

    // Fallback: lấy min/max trực tiếp từ GPTS
    return {
      'south': lats.reduce(math.min),
      'north': lats.reduce(math.max),
      'west': lons.reduce(math.min),
      'east': lons.reduce(math.max),
    };
  }

  /// Giải bình phương tối thiểu tuyến tính: z = a0 + a1*x + a2*y
  static List<double>? _solveAffine3(List<double> x, List<double> y, List<double> z) {
    final n = x.length;
    if (n < 3) return null;

    double sx = 0, sy = 0, sxx = 0, syy = 0, sxy = 0;
    double sz = 0, sxz = 0, syz = 0;

    for (int i = 0; i < n; i++) {
      sx += x[i];
      sy += y[i];
      sxx += x[i] * x[i];
      syy += y[i] * y[i];
      sxy += x[i] * y[i];
      sz += z[i];
      sxz += x[i] * z[i];
      syz += y[i] * z[i];
    }

    // Ma trận 3x3: [[n, sx, sy], [sx, sxx, sxy], [sy, sxy, syy]]
    final m = [
      [n.toDouble(), sx, sy, sz],
      [sx, sxx, sxy, sxz],
      [sy, sxy, syy, syz],
    ];

    // Khử Gauss với chọn phần tử trụ
    for (int col = 0; col < 3; col++) {
      int pivot = col;
      for (int row = col + 1; row < 3; row++) {
        if (m[row][col].abs() > m[pivot][col].abs()) pivot = row;
      }
      final tmp = m[col];
      m[col] = m[pivot];
      m[pivot] = tmp;

      if (m[col][col].abs() < 1e-12) return null;

      for (int row = col + 1; row < 3; row++) {
        final factor = m[row][col] / m[col][col];
        for (int k = col; k < 4; k++) {
          m[row][k] -= factor * m[col][k];
        }
      }
    }

    final a2 = m[2][3] / m[2][2];
    final a1 = (m[1][3] - m[1][2] * a2) / m[1][1];
    final a0 = (m[0][3] - m[0][1] * a1 - m[0][2] * a2) / m[0][0];
    return [a0, a1, a2];
  }

  static GeoPdfCrsInfo? _parseWktCrs(String raw) {
    final wktMatch = RegExp(r'/WKT\s*\(([^)]*(?:\([^)]*\)[^)]*)*)\)').firstMatch(raw);
    final wkt = wktMatch?.group(1) ?? '';

    final projMatch = RegExp(r'PROJCS\s*\[\s*"([^"]+)"').firstMatch(wkt.isNotEmpty ? wkt : raw);
    if (projMatch == null) return null;

    final name = projMatch.group(1)!;
    final scope = wkt.isNotEmpty ? wkt : raw.substring(projMatch.start, math.min(raw.length, projMatch.start + 1200));

    double? readParam(String paramName) {
      final m = RegExp(
        'PARAMETER\\s*\\[\\s*"$paramName"\\s*,\\s*([-+]?\\d+(?:\\.\\d+)?)\\s*\\]',
        caseSensitive: false,
      ).firstMatch(scope);
      return m != null ? double.tryParse(m.group(1)!) : null;
    }

    final centralMeridian = readParam('Central_Meridian');
    if (centralMeridian == null) return null;

    final scaleFactor = readParam('Scale_Factor') ??
        (name.toUpperCase().contains('UTM') ? 0.9996 : 0.9999);
    final falseEasting = readParam('False_Easting') ?? 500000.0;
    final falseNorthing = readParam('False_Northing') ?? 0.0;

    return GeoPdfCrsInfo(
      name: name,
      centralMeridian: centralMeridian,
      scaleFactor: scaleFactor,
      falseEasting: falseEasting,
      falseNorthing: falseNorthing,
    );
  }
}
