import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:forest_gis/data/parsers/geopdf_parser.dart';
import 'package:forest_gis/data/parsers/vn2000_table_parser.dart';

void main() {
  group('GeoPdfParser & Vn2000TableParser', () {
    test('Giải mã chuẩn ISO 32000-2 GeoPDF với WKT UTM Zone 48N', () {
      const mockPdf = '''
%PDF-1.6
27 0 obj
<</Type/PROJCS/WKT(PROJCS["WGS_1984_UTM_Zone_48N",GEOGCS["GCS_WGS_1984",DATUM["D_WGS_1984",SPHEROID["WGS_1984",6378137.0,298.257223563]],PRIMEM["Greenwich",0.0],UNIT["Degree",0.0174532925199433]],PROJECTION["Transverse_Mercator"],PARAMETER["False_Easting",500000.0],PARAMETER["False_Northing",0.0],PARAMETER["Central_Meridian",105.0],PARAMETER["Scale_Factor",0.9996],PARAMETER["Latitude_Of_Origin",0.0],UNIT["Meter",1.0]])>>endobj
28 0 obj
<</Type/Measure/Subtype/GEO/Bounds[0 1 0 0 1 0 1 1 ]/GPTS[13.23666 106.17772 13.37146 106.17837 13.37094 106.28414 13.23615 106.28343 ]/LPTS[0 1 0 0 1 0 1 1 ]/GCS 27 0 R>>
endobj
29 0 obj
<<
/Type /Page
/MediaBox [0 0 612 792]
/VP[<</Type/Viewport/BBox[9.36059 779.04074 599.29395 11.27654]/Measure 28 0 R >>]
>>
endobj
%%EOF
''';
      final meta = GeoPdfParser.parseBytes(Uint8List.fromList(latin1.encode(mockPdf)));

      expect(meta.isGeoPdf, isTrue);
      expect(meta.crsInfo, isNotNull);
      expect(meta.crsInfo!.name, 'WGS_1984_UTM_Zone_48N');
      expect(meta.crsInfo!.centralMeridian, 105.0);
      expect(meta.crsInfo!.scaleFactor, 0.9996);
      expect(meta.crsInfo!.is3DegreeZone, isFalse);

      expect(meta.south, closeTo(13.23615, 0.0001));
      expect(meta.north, closeTo(13.37146, 0.0001));
      expect(meta.west, closeTo(106.17772, 0.0001));
      expect(meta.east, closeTo(106.28414, 0.0001));

      expect(meta.cropRect.left, closeTo(9.36059 / 612.0, 0.001));
      expect(meta.cropRect.right, closeTo(599.29395 / 612.0, 0.001));
      expect(meta.cropRect.top, closeTo((792.0 - 779.04074) / 792.0, 0.001));
      expect(meta.cropRect.bottom, closeTo((792.0 - 11.27654) / 792.0, 0.001));
    });

    test('Kiểm tra trực tiếp file GeoPDF mẫu của người dùng nếu có trên máy', () async {
      const samplePath =
          r'C:\Users\Vo Duc Minh\.gemini\antigravity\brain\dd4c2a5e-dd80-4cd4-8aa3-fa1c1c7219c7\.user_uploaded\media_1796484317914_4fcdd325.pdf';
      if (!File(samplePath).existsSync()) return;

      final meta = await GeoPdfParser.parseFile(samplePath);
      expect(meta.isGeoPdf, isTrue);
      expect(meta.crsInfo?.name, 'WGS_1984_UTM_Zone_48N');
      expect(meta.crsInfo?.centralMeridian, 105.0);
      expect(meta.crsInfo?.is3DegreeZone, isFalse);

      expect(meta.south, closeTo(13.23615, 0.0001));
      expect(meta.north, closeTo(13.37146, 0.0001));
      expect(meta.west, closeTo(106.17772, 0.0001));
      expect(meta.east, closeTo(106.28414, 0.0001));

      final points = await Vn2000TableParser.extractCoordinatesFromPdf(
        samplePath,
        centralMeridian: meta.crsInfo!.centralMeridian,
        is3DegreeZone: meta.crsInfo!.is3DegreeZone,
      );
      expect(points.length, equals(34));
      for (final p in points) {
        expect(p.latitude, inInclusiveRange(meta.south, meta.north));
        expect(p.longitude, inInclusiveRange(meta.west, meta.east));
      }
    });

    test('Parser bảng tọa độ xử lý được text bị ngắt từng chữ số xuống dòng', () {
      const splitDigits = '1\n6\n2\n7\n7\n6\n1\n1\n4\n7\n7\n0\n7\n6\n2\n6\n3\n0\n5\n7\n0\n1\n4\n7\n7\n0\n7\n6';
      final pts = Vn2000TableParser.parseCoordinatesFromText(
        splitDigits,
        centralMeridian: 105.0,
        is3DegreeZone: false,
      );
      expect(pts.length, 2);
      expect(pts[0].latitude, inInclusiveRange(13.35, 13.37));
      expect(pts[0].longitude, inInclusiveRange(106.17, 106.19));
    });
  });
}
