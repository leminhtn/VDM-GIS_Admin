import 'package:flutter_test/flutter_test.dart';
import 'package:vdm_manager/models/installed_device_model.dart';
import 'package:vdm_manager/models/user_usage_model.dart';
import 'package:vdm_manager/services/manager_api_service.dart';

InstalledDeviceItem _makeDevice({
  required String key,
  required String hoVaTen,
  required String maCaiDat,
  required String maKichHoat,
  required bool isActivated,
  String updatedAt = '',
  int tongSoLanMo = 1,
}) {
  return InstalledDeviceItem(
    key: key,
    hoVaTen: hoVaTen,
    congTy: 'VDM',
    donVi: 'Phòng QLKT',
    dienThoai: '0900000000',
    tenThietBi: 'Samsung SM-A736B',
    hangMay: 'Samsung',
    model: 'SM-A736B',
    heDieuHanh: 'Android 16 (SDK 36)',
    timesCaiDat: '22:45 05/12/2026',
    lanCuoiMoApp: '22:45 05/12/2026',
    tongTimesSuDung: '0h 00m 30s',
    tongSoLanMo: tongSoLanMo,
    maCaiDat: maCaiDat,
    maKichHoat: maKichHoat,
    isActivated: isActivated,
    updatedAt: updatedAt,
  );
}

UserUsageSummary _makeUser({
  required String key,
  required String hoVaTen,
  required String maCaiDat,
  int tongSoLanMo = 1,
  String lanCuoiHoatDong = '22:45 05/12/2026',
}) {
  return UserUsageSummary(
    key: key,
    hoVaTen: hoVaTen,
    congTy: 'VDM',
    donVi: 'Phòng QLKT',
    dienThoai: '0900000000',
    thietBi: 'Samsung SM-A736B',
    hangMay: 'Samsung',
    model: 'SM-A736B',
    heDieuHanh: 'Android 16 (SDK 36)',
    timesCaiDat: '22:45 05/12/2026',
    tongTimesSuDung: '0h 00m 30s',
    tongSoLanMo: tongSoLanMo,
    lanCuoiHoatDong: lanCuoiHoatDong,
    deviceTag: 'tag',
    maCaiDat: maCaiDat,
    updatedAt: '2026-12-05T22:45:00',
    sessions: const [],
  );
}

void main() {
  group('ManagerApiService.deduplicateBundleData', () {
    test('removes duplicate default "Cán bộ thực địa" device and user when activated', () {
      final devices = [
        _makeDevice(
          key: 'dev_default',
          hoVaTen: 'Cán bộ thực địa',
          maCaiDat: 'DNKC-1307-EB3D',
          maKichHoat: '6581-4437',
          isActivated: true,
          tongSoLanMo: 5,
        ),
        _makeDevice(
          key: 'dev_le_minh',
          hoVaTen: 'Lê Minh',
          maCaiDat: 'DNKC-1307-EB3D',
          maKichHoat: '6581-4437',
          isActivated: true,
          tongSoLanMo: 1,
        ),
      ];
      final users = [
        _makeUser(
          key: 'usr_default',
          hoVaTen: 'Cán bộ thực địa',
          maCaiDat: 'DNKC-1307-EB3D',
          tongSoLanMo: 5,
        ),
        _makeUser(
          key: 'usr_le_minh',
          hoVaTen: 'Lê Minh',
          maCaiDat: 'DNKC-1307-EB3D',
          tongSoLanMo: 1,
        ),
      ];

      final res = ManagerApiService.deduplicateBundleData(users, devices);

      expect(res.duplicateDeviceKeys, ['dev_default']);
      expect(res.duplicateUserKeys, ['usr_default']);
      expect(devices.map((d) => d.key).toList(), ['dev_le_minh']);
      expect(users.map((u) => u.key).toList(), ['usr_le_minh']);
    });

    test('does not delete duplicate devices when neither is activated', () {
      final devices = [
        _makeDevice(
          key: 'dev_1',
          hoVaTen: 'Cán bộ thực địa',
          maCaiDat: 'AAAA-1111-2222',
          maKichHoat: '1234-5678',
          isActivated: false,
        ),
        _makeDevice(
          key: 'dev_2',
          hoVaTen: 'Nguyễn Văn A',
          maCaiDat: 'AAAA-1111-2222',
          maKichHoat: '1234-5678',
          isActivated: false,
        ),
      ];
      final users = <UserUsageSummary>[];

      final res = ManagerApiService.deduplicateBundleData(users, devices);

      expect(res.duplicateDeviceKeys, isEmpty);
      expect(devices.length, 2);
    });

    test('ignores devices with "--" or empty install code', () {
      final devices = [
        _makeDevice(
          key: 'dev_1',
          hoVaTen: 'Cán bộ thực địa',
          maCaiDat: '--',
          maKichHoat: '--',
          isActivated: true,
        ),
        _makeDevice(
          key: 'dev_2',
          hoVaTen: 'Trần Văn B',
          maCaiDat: '--',
          maKichHoat: '--',
          isActivated: true,
        ),
      ];
      final users = <UserUsageSummary>[];

      final res = ManagerApiService.deduplicateBundleData(users, devices);

      expect(res.duplicateDeviceKeys, isEmpty);
      expect(devices.length, 2);
    });
  });
}
