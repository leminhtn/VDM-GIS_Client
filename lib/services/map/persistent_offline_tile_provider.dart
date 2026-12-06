import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:path_provider/path_provider.dart';

/// Provider gạch bản đồ lưu trữ vĩnh viễn vào bộ nhớ máy (Offline Persistent Tile Cache)
/// Tối ưu đa luồng kết nối, hỗ trợ bản đồ khu vực mặc định, không bao giờ bị trắng khi zoom xa.
class PersistentOfflineTileProvider extends TileProvider {
  final String baseLayerKey;
  static Directory? _cacheDirectory;
  static final Map<String, Uint8List> _memCache = {};

  /// Tái sử dụng HTTP Client với kết nối Keep-Alive (tránh mở lại SSL handshake)
  static final http.Client _sharedHttpClient = http.Client();

  /// Ghi nhận thời điểm lỗi mạng gần nhất để không bị treo chờ timeout khi đang Offline
  static DateTime? _lastNetworkFailAt;
  static bool get _isProbablyOffline {
    if (_lastNetworkFailAt == null) return false;
    return DateTime.now().difference(_lastNetworkFailAt!).inSeconds < 8;
  }

  PersistentOfflineTileProvider({
    required this.baseLayerKey,
    super.headers,
  });

  /// Thư mục lưu trữ gạch bản đồ vĩnh viễn (nằm trong Documents, không bị OS tự xóa)
  static Future<Directory> getCacheDir() async {
    if (_cacheDirectory != null) return _cacheDirectory!;
    final docsDir = await getApplicationDocumentsDirectory();
    final dir = Directory('${docsDir.path}/map_tile_cache');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    _cacheDirectory = dir;
    return dir;
  }

  /// Tính tổng dung lượng gạch bản đồ đã lưu trên máy
  static Future<double> getCacheSizeInMb() async {
    try {
      final dir = await getCacheDir();
      int totalBytes = 0;
      if (await dir.exists()) {
        await for (final file in dir.list(recursive: true, followLinks: false)) {
          if (file is File) {
            totalBytes += await file.length();
          }
        }
      }
      return totalBytes / (1024 * 1024);
    } catch (_) {
      return 0.0;
    }
  }

  /// Xóa toàn bộ bộ nhớ đệm gạch bản đồ
  static Future<void> clearAllCache() async {
    try {
      _memCache.clear();
      final dir = await getCacheDir();
      if (await dir.exists()) {
        await dir.delete(recursive: true);
        await dir.create(recursive: true);
      }
    } catch (e) {
      debugPrint('Lỗi xóa cache gạch bản đồ: $e');
    }
  }

  // ==========================================
  // QUẢN LÝ BẢN ĐỒ KHU VỰC NGOẠI TUYẾN MẶC ĐỊNH
  // ==========================================

  /// Lưu khu vực hiện tại làm "Bản đồ Mặc định" của máy
  static Future<void> saveDefaultRegion({
    required LatLngBounds bounds,
    String name = 'Khu vực làm việc mặc định',
  }) async {
    try {
      final dir = await getCacheDir();
      final file = File('${dir.path}/default_region.json');
      final data = {
        'name': name,
        'south': bounds.south,
        'west': bounds.west,
        'north': bounds.north,
        'east': bounds.east,
        'savedAt': DateTime.now().toIso8601String(),
      };
      await file.writeAsString(jsonEncode(data));
    } catch (e) {
      debugPrint('Lỗi lưu khu vực mặc định: $e');
    }
  }

  /// Lấy thông tin khu vực mặc định đã lưu
  static Future<Map<String, dynamic>?> getDefaultRegion() async {
    try {
      final dir = await getCacheDir();
      final file = File('${dir.path}/default_region.json');
      if (await file.exists()) {
        final content = await file.readAsString();
        return jsonDecode(content) as Map<String, dynamic>;
      }
    } catch (e) {
      debugPrint('Lỗi đọc khu vực mặc định: $e');
    }
    return null;
  }

  /// Kiểm tra xem một tọa độ có nằm trong khu vực mặc định hay không
  static Future<bool> isInsideDefaultRegion(LatLng point) async {
    try {
      final region = await getDefaultRegion();
      if (region == null) return false;
      final south = (region['south'] as num).toDouble();
      final west = (region['west'] as num).toDouble();
      final north = (region['north'] as num).toDouble();
      final east = (region['east'] as num).toDouble();

      return point.latitude >= south &&
          point.latitude <= north &&
          point.longitude >= west &&
          point.longitude <= east;
    } catch (_) {
      return false;
    }
  }

  /// Tự động nạp ngầm các mức zoom tổng quan (Zoom nhỏ z=6..12) cho khu vực
  /// Đảm bảo khi zoom xa thu nhỏ bản đồ không bao giờ bị màu trắng
  static Future<int> preloadOverviewTiles({
    required LatLngBounds bounds,
    required String urlTemplate,
    required String baseLayerKey,
    int minZoom = 7,
    int maxZoom = 12,
  }) async {
    final cacheDir = await getCacheDir();
    int count = 0;

    for (int z = minZoom; z <= maxZoom; z++) {
      final x1 = _lon2tile(bounds.west, z);
      final x2 = _lon2tile(bounds.east, z);
      final y1 = _lat2tile(bounds.north, z);
      final y2 = _lat2tile(bounds.south, z);
      final xMin = math.min(x1, x2);
      final xMax = math.max(x1, x2);
      final yMin = math.min(y1, y2);
      final yMax = math.max(y1, y2);

      for (int x = xMin; x <= xMax; x++) {
        for (int y = yMin; y <= yMax; y++) {
          final tileFile = File('${cacheDir.path}/$baseLayerKey/$z/${x}_$y.tile');
          if (!await tileFile.exists()) {
            final s = ((x + y).abs() % 4).toString();
            final url = urlTemplate
                .replaceAll('{z}', '$z')
                .replaceAll('{x}', '$x')
                .replaceAll('{y}', '$y')
                .replaceAll('{s}', s)
                .replaceAll('mt1.google.com', 'mt$s.google.com');

            try {
              final res = await _sharedHttpClient.get(
                Uri.parse(url),
                headers: {'User-Agent': 'Mozilla/5.0 (Linux; Android 10; DNKC_GIS)'},
              ).timeout(const Duration(seconds: 4));

              if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
                await tileFile.parent.create(recursive: true);
                await tileFile.writeAsBytes(res.bodyBytes);
                count++;
              }
            } catch (_) {}
          }
        }
      }
    }
    return count;
  }

  /// Tính toán số gạch bản đồ (tiles) cho một khu vực tọa độ và dải zoom
  static int countTilesForBounds(LatLngBounds bounds, int minZoom, int maxZoom) {
    int count = 0;
    for (int z = minZoom; z <= maxZoom; z++) {
      final x1 = _lon2tile(bounds.west, z);
      final x2 = _lon2tile(bounds.east, z);
      final y1 = _lat2tile(bounds.north, z);
      final y2 = _lat2tile(bounds.south, z);
      final xMin = math.min(x1, x2);
      final xMax = math.max(x1, x2);
      final yMin = math.min(y1, y2);
      final yMax = math.max(y1, y2);
      count += (xMax - xMin + 1) * (yMax - yMin + 1);
    }
    return count;
  }

  /// Tải trước toàn bộ gạch bản đồ cho một khu vực (cả tổng quan lẫn chi tiết)
  static Stream<double> downloadRegion({
    required LatLngBounds bounds,
    required int minZoom,
    required int maxZoom,
    required String urlTemplate,
    required String baseLayerKey,
    void Function(int downloaded, int total)? onProgress,
  }) async* {
    final cacheDir = await getCacheDir();
    final total = countTilesForBounds(bounds, minZoom, maxZoom);
    if (total == 0) return;

    int downloaded = 0;

    for (int z = minZoom; z <= maxZoom; z++) {
      final x1 = _lon2tile(bounds.west, z);
      final x2 = _lon2tile(bounds.east, z);
      final y1 = _lat2tile(bounds.north, z);
      final y2 = _lat2tile(bounds.south, z);
      final xMin = math.min(x1, x2);
      final xMax = math.max(x1, x2);
      final yMin = math.min(y1, y2);
      final yMax = math.max(y1, y2);

      for (int x = xMin; x <= xMax; x++) {
        for (int y = yMin; y <= yMax; y++) {
          final tileFile = File('${cacheDir.path}/$baseLayerKey/$z/${x}_$y.tile');
          if (!await tileFile.exists()) {
            final s = ((x + y).abs() % 4).toString();
            final url = urlTemplate
                .replaceAll('{z}', '$z')
                .replaceAll('{x}', '$x')
                .replaceAll('{y}', '$y')
                .replaceAll('{s}', s)
                .replaceAll('mt1.google.com', 'mt$s.google.com');

            try {
              final res = await _sharedHttpClient.get(
                Uri.parse(url),
                headers: {'User-Agent': 'Mozilla/5.0 (Linux; Android 10; DNKC_GIS)'},
              ).timeout(const Duration(seconds: 4));

              if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
                await tileFile.parent.create(recursive: true);
                await tileFile.writeAsBytes(res.bodyBytes);
              }
            } catch (_) {}
          }

          downloaded++;
          final progress = downloaded / total;
          onProgress?.call(downloaded, total);
          yield progress;
        }
      }
    }
  }

  static int _lon2tile(double lon, int zoom) =>
      ((lon + 180.0) / 360.0 * (1 << zoom)).floor().clamp(0, (1 << zoom) - 1);

  static int _lat2tile(double lat, int zoom) {
    final latRad = lat * math.pi / 180.0;
    final n = math.log(math.tan(latRad) + 1.0 / math.cos(latRad));
    final y = ((1.0 - n / math.pi) / 2.0 * (1 << zoom)).floor();
    return y.clamp(0, (1 << zoom) - 1);
  }

  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) {
    final url = getTileUrl(coordinates, options);
    final fallbackUrl = getTileFallbackUrl(coordinates, options);
    return PersistentTileImageProvider(
      url: url,
      fallbackUrl: fallbackUrl,
      coordinates: coordinates,
      baseLayerKey: baseLayerKey,
      headers: headers,
    );
  }
}

@immutable
class PersistentTileKey {
  final String url;
  final String baseLayerKey;
  final int x;
  final int y;
  final int z;

  const PersistentTileKey({
    required this.url,
    required this.baseLayerKey,
    required this.x,
    required this.y,
    required this.z,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PersistentTileKey &&
          other.url == url &&
          other.baseLayerKey == baseLayerKey &&
          other.x == x &&
          other.y == y &&
          other.z == z;

  @override
  int get hashCode => Object.hash(url, baseLayerKey, x, y, z);
}

class PersistentTileImageProvider extends ImageProvider<PersistentTileKey> {
  final String url;
  final String? fallbackUrl;
  final TileCoordinates coordinates;
  final String baseLayerKey;
  final Map<String, String> headers;

  PersistentTileImageProvider({
    required this.url,
    this.fallbackUrl,
    required this.coordinates,
    required this.baseLayerKey,
    required this.headers,
  });

  @override
  Future<PersistentTileKey> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture<PersistentTileKey>(
      PersistentTileKey(
        url: url,
        baseLayerKey: baseLayerKey,
        x: coordinates.x,
        y: coordinates.y,
        z: coordinates.z,
      ),
    );
  }

  @override
  ImageStreamCompleter loadImage(PersistentTileKey key, ImageDecoderCallback decode) {
    return MultiFrameImageStreamCompleter(
      codec: _loadAsync(key, decode),
      scale: 1.0,
      debugLabel: key.url,
      informationCollector: () => [
        DiagnosticsProperty<ImageProvider>('Image provider', this),
        DiagnosticsProperty<PersistentTileKey>('Image key', key),
      ],
    );
  }

  Future<ui.Codec> _loadAsync(PersistentTileKey key, ImageDecoderCallback decode) async {
    final memKey = '${key.baseLayerKey}_${key.z}_${key.x}_${key.y}';

    // 1. Kiểm tra RAM cache tốc độ cao
    final memBytes = PersistentOfflineTileProvider._memCache[memKey];
    if (memBytes != null && memBytes.isNotEmpty) {
      final buffer = await ui.ImmutableBuffer.fromUint8List(memBytes);
      return decode(buffer);
    }

    // 2. Kiểm tra bộ nhớ đĩa vĩnh viễn: map_tile_cache/{baseLayer}/{z}/{x}_{y}.tile
    final cacheDir = await PersistentOfflineTileProvider.getCacheDir();
    final tileFile = File('${cacheDir.path}/${key.baseLayerKey}/${key.z}/${key.x}_${key.y}.tile');

    if (await tileFile.exists()) {
      try {
        final bytes = await tileFile.readAsBytes();
        if (bytes.isNotEmpty) {
          if (PersistentOfflineTileProvider._memCache.length > 800) {
            PersistentOfflineTileProvider._memCache.clear();
          }
          PersistentOfflineTileProvider._memCache[memKey] = bytes;

          final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
          return await decode(buffer);
        }
      } catch (e) {
        debugPrint('Lỗi đọc tile cache từ đĩa: $e');
      }
    }

    // 3. Phân phối luồng tải Google sang 4 cụm máy chủ mt0, mt1, mt2, mt3 (bỏ qua ngay nếu vừa mất mạng)
    if (!PersistentOfflineTileProvider._isProbablyOffline) {
      final s = ((key.x + key.y).abs() % 4).toString();
      String effectiveUrl = key.url
          .replaceAll('{s}', s)
          .replaceAll('mt1.google.com', 'mt$s.google.com');

      try {
        final uri = Uri.parse(effectiveUrl);
        final reqHeaders = <String, String>{
          'User-Agent': 'Mozilla/5.0 (Linux; Android 10; DNKC_GIS)',
          'Accept': 'image/webp,image/apng,image/*,*/*;q=0.8',
          ...headers,
        };

        final response = await PersistentOfflineTileProvider._sharedHttpClient
            .get(uri, headers: reqHeaders)
            .timeout(const Duration(seconds: 4));

        if (response.statusCode == 200 && response.bodyBytes.isNotEmpty) {
          PersistentOfflineTileProvider._lastNetworkFailAt = null;
          final bytes = response.bodyBytes;

          // Lưu vào đĩa ngay lập tức
          tileFile.parent.create(recursive: true).then((_) {
            tileFile.writeAsBytes(bytes).catchError((_) => tileFile);
          });

          if (PersistentOfflineTileProvider._memCache.length > 800) {
            PersistentOfflineTileProvider._memCache.clear();
          }
          PersistentOfflineTileProvider._memCache[memKey] = bytes;

          final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
          return await decode(buffer);
        }
      } catch (_) {
        PersistentOfflineTileProvider._lastNetworkFailAt = DateTime.now();
      }
    }

    // 4. Nếu tải chính thất bại (và không mất mạng hoàn toàn): Tự động Fallback sang Esri World Imagery vệ tinh
    if (!PersistentOfflineTileProvider._isProbablyOffline) {
      String? effectiveFallback = fallbackUrl;
      if ((effectiveFallback == null || effectiveFallback.isEmpty) && key.baseLayerKey.contains('google')) {
        effectiveFallback =
            'https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/${key.z}/${key.y}/${key.x}';
      }

      if (effectiveFallback != null && effectiveFallback.isNotEmpty) {
        try {
          final fallbackUri = Uri.parse(effectiveFallback);
          final response = await PersistentOfflineTileProvider._sharedHttpClient
              .get(fallbackUri, headers: headers)
              .timeout(const Duration(seconds: 4));

          if (response.statusCode == 200 && response.bodyBytes.isNotEmpty) {
            PersistentOfflineTileProvider._lastNetworkFailAt = null;
            final bytes = response.bodyBytes;
            tileFile.parent.create(recursive: true).then((_) {
              tileFile.writeAsBytes(bytes).catchError((_) => tileFile);
            });
            final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
            return await decode(buffer);
          }
        } catch (_) {
          PersistentOfflineTileProvider._lastNetworkFailAt = DateTime.now();
        }
      }
    }

    // 5. OFFLINE PYRAMID FALLBACK: Tự động cắt từ gạch cha (khi phóng to) hoặc ghép từ gạch con (khi thu nhỏ)
    // Đảm bảo dù Offline và Zoom to hay Zoom nhỏ tối đa vẫn hiển thị bản đồ, không bị trắng!
    final fallbackBytes = await _tryOfflinePyramidFallback(cacheDir, key);
    if (fallbackBytes != null && fallbackBytes.isNotEmpty) {
      if (PersistentOfflineTileProvider._memCache.length > 800) {
        PersistentOfflineTileProvider._memCache.clear();
      }
      PersistentOfflineTileProvider._memCache[memKey] = fallbackBytes;
      final buffer = await ui.ImmutableBuffer.fromUint8List(fallbackBytes);
      return await decode(buffer);
    }

    // 6. Nếu khu vực này chưa từng có bất kỳ gạch nào trong máy: Trả về ảnh trong suốt
    final buffer = await ui.ImmutableBuffer.fromUint8List(TileProvider.transparentImage);
    return await decode(buffer);
  }

  /// Tìm và tái tạo gạch bản đồ từ bộ nhớ đệm trên đĩa (cả chiều phóng to lẫn thu nhỏ)
  Future<Uint8List?> _tryOfflinePyramidFallback(Directory cacheDir, PersistentTileKey key) async {
    final layerCandidates = <String>[
      key.baseLayerKey,
      'googleHybrid',
      'googleSatellite',
      'esriSatellite',
      'esriClarity',
      'openStreetMap',
      'openTopo',
    ].toSet().toList();

    // 1. Thử đọc đúng tọa độ (x, y, z) từ các lớp bản đồ khác nếu lớp hiện tại chưa có
    for (final layer in layerCandidates) {
      if (layer == key.baseLayerKey) continue;
      final altBytes = await _readTileBytes(cacheDir, layer, key.z, key.x, key.y);
      if (altBytes != null) return altBytes;
    }

    // 2. Phóng to (Overzoom): Tìm gạch cha ở mức zoom nhỏ hơn (pz = z-1 .. 0) và cắt đúng phần ô con
    for (final layer in layerCandidates) {
      final minPz = math.max(0, key.z - 12);
      for (int pz = key.z - 1; pz >= minPz; pz--) {
        final shift = key.z - pz;
        final px = key.x >> shift;
        final py = key.y >> shift;
        final parentBytes = await _readTileBytes(cacheDir, layer, pz, px, py);
        if (parentBytes != null) {
          final cropped = await _cropTileFromParent(parentBytes, key.x, key.y, shift);
          if (cropped != null) return cropped;
        }
      }
    }

    // 3. Thu nhỏ (Underzoom): Ghép từ gạch con ở mức zoom lớn hơn gần nhất (z+1, z+2)
    for (final layer in layerCandidates) {
      for (int dz = 1; dz <= 2; dz++) {
        final cz = key.z + dz;
        if (cz > 18) break;
        final composed = await _composeTileFromChildren(cacheDir, layer, key.x, key.y, cz, dz);
        if (composed != null) return composed;
      }
    }

    return null;
  }

  Future<Uint8List?> _readTileBytes(Directory cacheDir, String layer, int z, int x, int y) async {
    final memKey = '${layer}_${z}_${x}_$y';
    final mem = PersistentOfflineTileProvider._memCache[memKey];
    if (mem != null && mem.isNotEmpty) return mem;

    final f = File('${cacheDir.path}/$layer/$z/${x}_$y.tile');
    if (await f.exists()) {
      try {
        final bytes = await f.readAsBytes();
        if (bytes.isNotEmpty) return bytes;
      } catch (_) {}
    }
    return null;
  }

  /// Cắt 1/2^shift x 1/2^shift của gạch cha và phóng lên 256x256 bằng GPU Skia Canvas
  Future<Uint8List?> _cropTileFromParent(Uint8List parentBytes, int childX, int childY, int shift) async {
    ui.Codec? codec;
    ui.Image? parentImage;
    ui.Image? outImage;
    try {
      codec = await ui.instantiateImageCodec(parentBytes);
      final frame = await codec.getNextFrame();
      parentImage = frame.image;

      final scale = 1 << shift;
      final subX = childX & (scale - 1);
      final subY = childY & (scale - 1);

      final srcTileW = parentImage.width / scale;
      final srcTileH = parentImage.height / scale;
      final srcRect = Rect.fromLTWH(subX * srcTileW, subY * srcTileH, srcTileW, srcTileH);
      const dstRect = Rect.fromLTWH(0, 0, 256, 256);

      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      final paint = Paint()..filterQuality = FilterQuality.medium;
      canvas.drawImageRect(parentImage, srcRect, dstRect, paint);

      final picture = recorder.endRecording();
      outImage = await picture.toImage(256, 256);
      final byteData = await outImage.toByteData(format: ui.ImageByteFormat.png);
      return byteData?.buffer.asUint8List();
    } catch (_) {
      return null;
    } finally {
      parentImage?.dispose();
      outImage?.dispose();
      codec?.dispose();
    }
  }

  /// Ghép các gạch con có sẵn ở mức cz = z + dz vào thành 1 gạch 256x256
  Future<Uint8List?> _composeTileFromChildren(
    Directory cacheDir,
    String layer,
    int x,
    int y,
    int cz,
    int dz,
  ) async {
    final scale = 1 << dz;
    final startX = x * scale;
    final startY = y * scale;

    final List<({int dx, int dy, Uint8List bytes})> found = [];
    for (int dx = 0; dx < scale; dx++) {
      for (int dy = 0; dy < scale; dy++) {
        final b = await _readTileBytes(cacheDir, layer, cz, startX + dx, startY + dy);
        if (b != null) {
          found.add((dx: dx, dy: dy, bytes: b));
        }
      }
    }
    if (found.isEmpty) return null;

    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final paint = Paint()..filterQuality = FilterQuality.low;
    final cellSize = 256.0 / scale;
    ui.Image? outImage;

    try {
      for (final item in found) {
        ui.Codec? codec;
        ui.Image? childImg;
        try {
          codec = await ui.instantiateImageCodec(item.bytes);
          final frame = await codec.getNextFrame();
          childImg = frame.image;
          final src = Rect.fromLTWH(0, 0, childImg.width.toDouble(), childImg.height.toDouble());
          final dst = Rect.fromLTWH(item.dx * cellSize, item.dy * cellSize, cellSize, cellSize);
          canvas.drawImageRect(childImg, src, dst, paint);
        } catch (_) {
        } finally {
          childImg?.dispose();
          codec?.dispose();
        }
      }
      final picture = recorder.endRecording();
      outImage = await picture.toImage(256, 256);
      final byteData = await outImage.toByteData(format: ui.ImageByteFormat.png);
      return byteData?.buffer.asUint8List();
    } catch (_) {
      return null;
    } finally {
      outImage?.dispose();
    }
  }
}
