import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:forest_gis/domain/gis/gis_calculator.dart';
import 'package:forest_gis/data/parsers/kml_parser.dart';

void main() {
  test('Verify individual piece area for Lô 2 and Lô 99', () async {
    final file = File(r'C:\Users\Vo Duc Minh\.gemini\antigravity\brain\7bb7b0ee-0275-4751-b9d2-e1cc7381b8ac\.user_uploaded\media_1795309314867_197f0fc0.kmz');
    final result = await KmlParser.parseFile(file);

    // Kiểm tra Lô 2
    final plots2 = result.plots.where((p) => p.lo == '2').toList();
    expect(plots2.isNotEmpty, isTrue);

    print('Lô 2 has ${plots2.length} pieces:');
    final pieceAreas = <double>[];
    for (int i = 0; i < plots2.length; i++) {
      final p = plots2[i];
      final area = GisCalculator.calculateAreaInHectares(p.boundary);
      pieceAreas.add(area);
      print('  Piece $i: area = ${area.toStringAsFixed(2)} ha (p.dienTich = ${p.dienTich})');
    }

    // Các mảnh lớn của Lô 2 phải có diện tích khác nhau chứ không phải tất cả đều bằng nhau (22.45 ha)
    final distinctAreas = pieceAreas.map((a) => a.toStringAsFixed(1)).toSet();
    expect(distinctAreas.length, greaterThan(1), reason: 'Mỗi mảnh phải có diện tích riêng biệt!');

    final totalLotArea = GisCalculator.calculateTotalLotArea(plots2);
    print('Total area of Lô 2: ${totalLotArea.toStringAsFixed(2)} ha');
    expect(totalLotArea, greaterThan(20.0));

    // Lô 2: Từng mảnh con phải hiển thị diện tích riêng biệt chứ không hiển thị 24.24 ha
    for (final p in plots2) {
      final displayPiece = GisCalculator.getPlotPieceArea(p, allPlotsInLot: plots2);
      expect(displayPiece, lessThan(20.0), reason: 'Mảnh con của Lô 2 không được lấy diện tích tổng cả lô!');
    }

    // Kiểm tra Lô đơn (ví dụ 1 lô chỉ có 1 mảnh và có diện tích hồ sơ 12.99 ha)
    final singlePlot = plots2.first.copyWith(
      id: 'single_test_lot_8',
      lo: '8',
      dienTich: 12.99,
      attributes: {
        'dien_tich1': '12.99',
        'tenlo': '8',
      },
    );
    // Nhãn diện tích của Lô đơn (1 vùng) phải lấy đúng 100% diện tích hồ sơ (12.99 ha), không bị lệch do tính hình học
    final singleDisplayArea = GisCalculator.getPlotPieceArea(singlePlot, allPlotsInLot: [singlePlot]);
    expect(singleDisplayArea, equals(12.99));

    // Kiểm tra Lô 215
    final plots215 = result.plots.where((p) => p.lo == '215').toList();
    print('Lô 215 count: ${plots215.length}');
    for (var p in plots215) {
      print('  Lô 215 plot.dienTich: ${p.dienTich}');
      print('  Lô 215 boundary geom area: ${GisCalculator.calculateAreaInHectares(p.boundary)}');
      print('  Lô 215 attributes: ${p.attributes}');
    }
    final totalArea215 = GisCalculator.calculateTotalLotArea(plots215);
    print('Lô 215 total lot area: $totalArea215');
    // Phải lấy đúng diện tích trong dữ liệu hồ sơ (17.33 ha)
    expect(totalArea215, equals(17.33));
  });
}
