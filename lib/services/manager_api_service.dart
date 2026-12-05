import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import '../models/user_usage_model.dart';
import '../models/installed_device_model.dart';
import '../models/cloud_dataset_model.dart';

class ManagerDataBundle {
  final List<UserUsageSummary> users;
  final List<InstalledDeviceItem> devices;
  final List<CloudDatasetItem> datasets;
  final DateTime fetchedAt;
  final bool isFromCache;

  ManagerDataBundle({
    required this.users,
    required this.devices,
    required this.datasets,
    required this.fetchedAt,
    this.isFromCache = false,
  });

  int get totalOfficerCount => users.length;
  int get totalDeviceCount => devices.length;
  int get totalPlotCount => datasets.fold(0, (acc, item) => acc + item.plotCount);
  int get totalOpenCount => users.fold(0, (acc, item) => acc + item.tongSoLanMo);
}

class ManagerApiService {
  static const String defaultFirebaseBaseUrl =
      'https://vdm-gis-default-rtdb.asia-southeast1.firebasedatabase.app';

  static String customFirebaseBaseUrl = defaultFirebaseBaseUrl;

  static String get baseUrl {
    if (customFirebaseBaseUrl.trim().isEmpty) {
      return defaultFirebaseBaseUrl;
    }
    var clean = customFirebaseBaseUrl.trim();
    if (clean.endsWith('/')) {
      clean = clean.substring(0, clean.length - 1);
    }
    return clean;
  }

  /// Tải dữ liệu từ endpoint với cache-busting timestamp và timeout linh hoạt
  static Future<http.Response> _fetchFresh(String endpoint, {Duration timeout = const Duration(seconds: 15)}) async {
    final separator = endpoint.contains('?') ? '&' : '?';
    final freshUrl = '$endpoint${separator}t=${DateTime.now().millisecondsSinceEpoch}';
    return await http.get(
      Uri.parse(freshUrl),
      headers: {'Cache-Control': 'no-cache', 'Pragma': 'no-cache'},
    ).timeout(timeout);
  }

  /// Tải danh sách Tập dữ liệu rừng tối ưu (Ưu tiên metadata siêu nhẹ, tránh tải toàn bộ polygon nặng gây timeout)
  static Future<List<CloudDatasetItem>> _fetchDatasets(String base) async {
    final List<CloudDatasetItem> datasetsList = [];
    try {
      // 1. Thử tải từ node metadata siêu nhẹ (1KB, phản hồi ngay lập tức trong 0.2s)
      final metaRes = await _fetchFresh('$base/vdm_gis/dataset_metadata.json', timeout: const Duration(seconds: 8));
      if (metaRes.statusCode == 200 && metaRes.body != 'null' && metaRes.body.isNotEmpty) {
        final dynamic raw = jsonDecode(metaRes.body);
        if (raw is Map) {
          raw.forEach((k, v) {
            if (v is Map) {
              datasetsList.add(CloudDatasetItem.fromMap(k.toString(), Map<String, dynamic>.from(v)));
            }
          });
          if (datasetsList.isNotEmpty) return datasetsList;
        }
      }
    } catch (_) {}

    try {
      // 2. Thử truy vấn shallow để lấy danh sách key cực nhanh (không tải toàn bộ polygon tọa độ nặng)
      final shallowRes = await _fetchFresh('$base/vdm_gis/datasets.json?shallow=true', timeout: const Duration(seconds: 8));
      if (shallowRes.statusCode == 200 && shallowRes.body != 'null' && shallowRes.body.isNotEmpty) {
        final dynamic raw = jsonDecode(shallowRes.body);
        if (raw is Map) {
          final keys = raw.keys.map((e) => e.toString()).toList();
          final futures = keys.map((key) async {
            try {
              final encKey = Uri.encodeComponent(key);
              final gNameRes = await _fetchFresh('$base/vdm_gis/datasets/$encKey/groupName.json', timeout: const Duration(seconds: 6));
              final pCountRes = await _fetchFresh('$base/vdm_gis/datasets/$encKey/plotCount.json', timeout: const Duration(seconds: 6));
              final dTagRes = await _fetchFresh('$base/vdm_gis/datasets/$encKey/deviceTag.json', timeout: const Duration(seconds: 6));
              final upAtRes = await _fetchFresh('$base/vdm_gis/datasets/$encKey/updatedAt.json', timeout: const Duration(seconds: 6));

              String gName = key;
              if (gNameRes.statusCode == 200 && gNameRes.body != 'null') {
                try { gName = jsonDecode(gNameRes.body).toString(); } catch (_) { gName = gNameRes.body.replaceAll('"', ''); }
              }
              int pCount = 0;
              if (pCountRes.statusCode == 200 && pCountRes.body != 'null') {
                pCount = int.tryParse(pCountRes.body) ?? 0;
              }
              String dTag = '--';
              if (dTagRes.statusCode == 200 && dTagRes.body != 'null') {
                try { dTag = jsonDecode(dTagRes.body).toString(); } catch (_) { dTag = dTagRes.body.replaceAll('"', ''); }
              }
              String upAt = '';
              if (upAtRes.statusCode == 200 && upAtRes.body != 'null') {
                try { upAt = jsonDecode(upAtRes.body).toString(); } catch (_) { upAt = upAtRes.body.replaceAll('"', ''); }
              }

              return CloudDatasetItem(
                datasetKey: key,
                groupName: gName,
                deviceTag: dTag,
                plotCount: pCount,
                poiCount: 0,
                updatedAt: upAt,
              );
            } catch (_) {
              return CloudDatasetItem(
                datasetKey: key,
                groupName: key,
                deviceTag: '--',
                plotCount: 0,
                poiCount: 0,
                updatedAt: '',
              );
            }
          });

          final results = await Future.wait(futures);
          return results;
        }
      }
    } catch (_) {}

    return datasetsList;
  }

  /// Tải dữ liệu toàn diện từ Firebase (Song song, chịu lỗi cao, không bao giờ bị đơ vì tập dữ liệu lớn)
  static Future<ManagerDataBundle> fetchAllData({bool forceFresh = true}) async {
    final base = baseUrl;
    String usersBody = '';
    String devicesBody = '';
    String datasetsBody = '';

    // 1. Tải danh sách Cán bộ (vdm_gis/thong_tin_su_dung_app.json)
    final Future<List<UserUsageSummary>> usersFuture = () async {
      final List<UserUsageSummary> list = [];
      try {
        http.Response res = await _fetchFresh('$base/vdm_gis/thong_tin_su_dung_app.json');
        if (res.body == 'null' || res.body.isEmpty) {
          final rootRes = await _fetchFresh('$base/thong_tin_su_dung_app.json');
          if (rootRes.statusCode == 200 && rootRes.body != 'null' && rootRes.body.isNotEmpty) {
            res = rootRes;
          }
        }
        if (res.statusCode == 200 && res.body.isNotEmpty && res.body != 'null') {
          usersBody = res.body;
          final dynamic raw = jsonDecode(res.body);
          if (raw is Map) {
            raw.forEach((k, v) {
              if (v is Map) {
                list.add(UserUsageSummary.fromFirebaseUserNode(
                  k.toString(),
                  Map<String, dynamic>.from(v),
                ));
              }
            });
          }
        }
        list.sort((a, b) => b.tongSoLanMo.compareTo(a.tongSoLanMo));
      } catch (e) {
        debugPrint('Lỗi tải Cán bộ từ Firebase: $e');
      }
      return list;
    }();

    // 2. Tải danh sách Thiết bị (vdm_gis/thiet_bi_cai_dat.json)
    final Future<List<InstalledDeviceItem>> devicesFuture = () async {
      final List<InstalledDeviceItem> list = [];
      try {
        http.Response res = await _fetchFresh('$base/vdm_gis/thiet_bi_cai_dat.json');
        if (res.body == 'null' || res.body.isEmpty) {
          final rootRes = await _fetchFresh('$base/thiet_bi_cai_dat.json');
          if (rootRes.statusCode == 200 && rootRes.body != 'null' && rootRes.body.isNotEmpty) {
            res = rootRes;
          }
        }
        if (res.statusCode == 200 && res.body.isNotEmpty && res.body != 'null') {
          devicesBody = res.body;
          final dynamic raw = jsonDecode(res.body);
          if (raw is Map) {
            raw.forEach((k, v) {
              if (v is Map) {
                list.add(InstalledDeviceItem.fromMap(
                  k.toString(),
                  Map<String, dynamic>.from(v),
                ));
              }
            });
          }
        }
      } catch (e) {
        debugPrint('Lỗi tải Thiết bị từ Firebase: $e');
      }
      return list;
    }();

    // 3. Tải danh sách Tập dữ liệu rừng tối ưu (Không tải polygon nặng)
    final Future<List<CloudDatasetItem>> datasetsFuture = _fetchDatasets(base);

    // Chạy đồng thời cả 3 tác vụ song song
    final results = await Future.wait([usersFuture, devicesFuture, datasetsFuture]);
    final usersList = results[0] as List<UserUsageSummary>;
    final devicesList = results[1] as List<InstalledDeviceItem>;
    final datasetsList = results[2] as List<CloudDatasetItem>;

    // Nếu không lấy được cán bộ hay thiết bị (có thể do rớt mạng), thử lấy từ bộ nhớ đệm offline
    if (usersList.isEmpty && devicesList.isEmpty) {
      final cachedBundle = await _loadLocalCache();
      if (cachedBundle != null && (cachedBundle.users.isNotEmpty || cachedBundle.devices.isNotEmpty)) {
        return cachedBundle;
      }
      // Kiểm tra kết nối mạng
      final isOnline = await testFirebaseConnection(base);
      if (!isOnline) {
        throw Exception('Không thể kết nối đến máy chủ Firebase. Vui lòng kiểm tra lại mạng 4G/Wifi hoặc URL máy chủ trong phần Cài đặt.');
      }
    }

    // Tự động dọn dẹp thiết bị và cán bộ trùng mã cài đặt / mã kích hoạt sau khi đã cấp quyền
    final dedup = deduplicateBundleData(usersList, devicesList);
    if (dedup.duplicateDeviceKeys.isNotEmpty || dedup.duplicateUserKeys.isNotEmpty) {
      await Future.wait([
        ...dedup.duplicateDeviceKeys.map(deleteDevice),
        ...dedup.duplicateUserKeys.map(deleteUser),
      ]);
      if (dedup.duplicateUserKeys.isNotEmpty && usersBody.isNotEmpty) {
        usersBody = _removeKeysFromJsonMap(usersBody, dedup.duplicateUserKeys.toSet());
      }
      if (dedup.duplicateDeviceKeys.isNotEmpty && devicesBody.isNotEmpty) {
        devicesBody = _removeKeysFromJsonMap(devicesBody, dedup.duplicateDeviceKeys.toSet());
      }
    }

    final bundle = ManagerDataBundle(
      users: usersList,
      devices: devicesList,
      datasets: datasetsList,
      fetchedAt: DateTime.now(),
      isFromCache: false,
    );

    // Lưu vào bộ nhớ đệm offline
    if (usersBody.isNotEmpty || devicesBody.isNotEmpty) {
      await _saveLocalCache(usersBody, devicesBody, datasetsBody);
    }

    return bundle;
  }

  /// Xóa vĩnh viễn cán bộ khỏi Firebase trực tiếp trên app
  static Future<bool> deleteUser(String userKey) async {
    try {
      final base = baseUrl;
      final encodedKey = Uri.encodeComponent(userKey);
      await Future.wait([
        http.delete(Uri.parse('$base/vdm_gis/thong_tin_su_dung_app/$encodedKey.json')),
        http.delete(Uri.parse('$base/thong_tin_su_dung_app/$encodedKey.json')),
      ]);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Xóa vĩnh viễn thiết bị khỏi Firebase trực tiếp trên app
  static Future<bool> deleteDevice(String deviceKey) async {
    try {
      final base = baseUrl;
      final encodedKey = Uri.encodeComponent(deviceKey);
      await Future.wait([
        http.delete(Uri.parse('$base/vdm_gis/thiet_bi_cai_dat/$encodedKey.json')),
        http.delete(Uri.parse('$base/thiet_bi_cai_dat/$encodedKey.json')),
      ]);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Xóa toàn bộ dữ liệu người dùng và thiết bị trên Firebase (Reset sạch)
  static Future<bool> clearAllUsersAndDevices() async {
    try {
      final base = baseUrl;
      await Future.wait([
        http.delete(Uri.parse('$base/vdm_gis/thong_tin_su_dung_app.json')),
        http.delete(Uri.parse('$base/thong_tin_su_dung_app.json')),
        http.delete(Uri.parse('$base/vdm_gis/thiet_bi_cai_dat.json')),
        http.delete(Uri.parse('$base/thiet_bi_cai_dat.json')),
      ]);
      await clearLocalCache();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Xóa vĩnh viễn tập dữ liệu rừng khỏi Firebase trực tiếp trên app
  static Future<bool> deleteDataset(String datasetKey) async {
    try {
      final base = baseUrl;
      final encodedKey = Uri.encodeComponent(datasetKey);
      await Future.wait([
        http.delete(Uri.parse('$base/vdm_gis/datasets/$encodedKey.json')),
        http.delete(Uri.parse('$base/datasets/$encodedKey.json')),
        http.delete(Uri.parse('$base/vdm_gis/dataset_metadata/$encodedKey.json')),
        http.delete(Uri.parse('$base/dataset_metadata/$encodedKey.json')),
      ]);
      await clearLocalCache();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Xóa toàn bộ tất cả tập dữ liệu rừng trên Firebase
  static Future<bool> clearAllDatasets() async {
    try {
      final base = baseUrl;
      await Future.wait([
        http.delete(Uri.parse('$base/vdm_gis/datasets.json')),
        http.delete(Uri.parse('$base/datasets.json')),
        http.delete(Uri.parse('$base/vdm_gis/dataset_metadata.json')),
        http.delete(Uri.parse('$base/dataset_metadata.json')),
      ]);
      await clearLocalCache();
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<File> _getCacheFile() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/vdm_manager_offline_cache.json');
  }

  static Future<void> _saveLocalCache(String usersJson, String devicesJson, String datasetsJson) async {
    try {
      final file = await _getCacheFile();
      final cacheData = {
        'cachedAt': DateTime.now().toIso8601String(),
        'users': usersJson,
        'devices': devicesJson,
        'datasets': datasetsJson,
      };
      await file.writeAsString(jsonEncode(cacheData));
    } catch (_) {}
  }

  static Future<void> clearLocalCache() async {
    try {
      final file = await _getCacheFile();
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }

  static Future<ManagerDataBundle?> _loadLocalCache() async {
    try {
      final file = await _getCacheFile();
      if (!await file.exists()) return null;
      final content = await file.readAsString();
      final map = jsonDecode(content) as Map<String, dynamic>;
      final cachedAt = DateTime.tryParse(map['cachedAt'] as String? ?? '') ?? DateTime.now();

      final List<UserUsageSummary> usersList = [];
      final String? usersJson = map['users'] as String?;
      if (usersJson != null && usersJson.isNotEmpty && usersJson != 'null') {
        final dynamic raw = jsonDecode(usersJson);
        if (raw is Map) {
          raw.forEach((k, v) {
            if (v is Map) {
              usersList.add(UserUsageSummary.fromFirebaseUserNode(
                k.toString(),
                Map<String, dynamic>.from(v),
              ));
            }
          });
        }
      }

      final List<InstalledDeviceItem> devicesList = [];
      final String? devicesJson = map['devices'] as String?;
      if (devicesJson != null && devicesJson.isNotEmpty && devicesJson != 'null') {
        final dynamic raw = jsonDecode(devicesJson);
        if (raw is Map) {
          raw.forEach((k, v) {
            if (v is Map) {
              devicesList.add(InstalledDeviceItem.fromMap(
                k.toString(),
                Map<String, dynamic>.from(v),
              ));
            }
          });
        }
      }

      final List<CloudDatasetItem> datasetsList = [];
      final String? datasetsJson = map['datasets'] as String?;
      if (datasetsJson != null && datasetsJson.isNotEmpty && datasetsJson != 'null') {
        final dynamic raw = jsonDecode(datasetsJson);
        if (raw is Map) {
          raw.forEach((k, v) {
            if (v is Map) {
              datasetsList.add(CloudDatasetItem.fromMap(
                k.toString(),
                Map<String, dynamic>.from(v),
              ));
            }
          });
        }
      }

      return ManagerDataBundle(
        users: usersList,
        devices: devicesList,
        datasets: datasetsList,
        fetchedAt: cachedAt,
        isFromCache: true,
      );
    } catch (_) {
      return null;
    }
  }

  static String _normalizeCode(String code) => code.trim().toUpperCase();

  static bool _isValidCode(String code) {
    final norm = _normalizeCode(code);
    return norm.isNotEmpty && norm != '--';
  }

  static bool isDefaultOfficerName(String name) {
    final norm = name.trim().toLowerCase();
    return norm.isEmpty ||
        norm == '--' ||
        norm == 'cán bộ thực địa' ||
        norm == 'chưa cập nhật';
  }

  static InstalledDeviceItem selectPrimaryDevice(
    List<InstalledDeviceItem> group, {
    String? preferredKey,
  }) {
    if (preferredKey != null) {
      for (final d in group) {
        if (d.key == preferredKey) return d;
      }
    }
    final sorted = List<InstalledDeviceItem>.from(group)
      ..sort((a, b) {
        final aNamed = !isDefaultOfficerName(a.hoVaTen);
        final bNamed = !isDefaultOfficerName(b.hoVaTen);
        if (aNamed != bNamed) return aNamed ? -1 : 1;

        if (a.isActivated != b.isActivated) return a.isActivated ? -1 : 1;

        final upCmp = b.updatedAt.compareTo(a.updatedAt);
        if (upCmp != 0) return upCmp;

        return b.tongSoLanMo.compareTo(a.tongSoLanMo);
      });
    return sorted.first;
  }

  static UserUsageSummary selectPrimaryUser(
    List<UserUsageSummary> group, {
    String? preferredName,
  }) {
    final normPref = preferredName?.trim().toLowerCase() ?? '';
    final hasPref = normPref.isNotEmpty && !isDefaultOfficerName(normPref);

    final sorted = List<UserUsageSummary>.from(group)
      ..sort((a, b) {
        final aNamed = !isDefaultOfficerName(a.hoVaTen);
        final bNamed = !isDefaultOfficerName(b.hoVaTen);
        if (aNamed != bNamed) return aNamed ? -1 : 1;

        if (hasPref) {
          final aMatch = a.hoVaTen.trim().toLowerCase() == normPref;
          final bMatch = b.hoVaTen.trim().toLowerCase() == normPref;
          if (aMatch != bMatch) return aMatch ? -1 : 1;
        }

        final openCmp = b.tongSoLanMo.compareTo(a.tongSoLanMo);
        if (openCmp != 0) return openCmp;

        return b.lanCuoiHoatDong.compareTo(a.lanCuoiHoatDong);
      });
    return sorted.first;
  }

  /// Lọc bỏ các thiết bị và cán bộ bị trùng Mã cài đặt & Mã kích hoạt sau khi đã cấp quyền.
  /// Trả về danh sách key cần xóa khỏi Firebase, đồng thời cập nhật [usersList] và [devicesList].
  static ({List<String> duplicateDeviceKeys, List<String> duplicateUserKeys}) deduplicateBundleData(
    List<UserUsageSummary> usersList,
    List<InstalledDeviceItem> devicesList,
  ) {
    final duplicateDeviceKeys = <String>[];
    final duplicateUserKeys = <String>[];

    // 1. Nhóm thiết bị theo Mã cài đặt
    final devicesByCode = <String, List<InstalledDeviceItem>>{};
    for (final d in devicesList) {
      if (_isValidCode(d.maCaiDat)) {
        devicesByCode.putIfAbsent(_normalizeCode(d.maCaiDat), () => []).add(d);
      }
    }

    final activatedCodeToName = <String, String>{};
    final deviceKeysToRemove = <String>{};

    devicesByCode.forEach((normCode, group) {
      final hasActivated = group.any((d) => d.isActivated);
      if (!hasActivated) return;

      final winner = selectPrimaryDevice(group);
      activatedCodeToName[normCode] = winner.hoVaTen;

      if (group.length <= 1) return;
      final winnerActKey = _normalizeCode(winner.maKichHoat);

      for (final d in group) {
        if (d.key == winner.key) continue;
        if (_normalizeCode(d.maKichHoat) == winnerActKey) {
          deviceKeysToRemove.add(d.key);
          duplicateDeviceKeys.add(d.key);
        }
      }
    });

    if (deviceKeysToRemove.isNotEmpty) {
      devicesList.removeWhere((d) => deviceKeysToRemove.contains(d.key));
    }

    // 2. Nhóm cán bộ theo Mã cài đặt và xóa bản ghi trùng (vd: "Cán bộ thực địa" thừa)
    final usersByCode = <String, List<UserUsageSummary>>{};
    for (final u in usersList) {
      if (_isValidCode(u.maCaiDat)) {
        usersByCode.putIfAbsent(_normalizeCode(u.maCaiDat), () => []).add(u);
      }
    }

    final userKeysToRemove = <String>{};
    usersByCode.forEach((normCode, group) {
      if (group.length <= 1) return;
      if (!activatedCodeToName.containsKey(normCode)) return;

      final winner = selectPrimaryUser(group, preferredName: activatedCodeToName[normCode]);
      for (final u in group) {
        if (u.key == winner.key) continue;
        userKeysToRemove.add(u.key);
        duplicateUserKeys.add(u.key);
      }
    });

    if (userKeysToRemove.isNotEmpty) {
      usersList.removeWhere((u) => userKeysToRemove.contains(u.key));
    }

    return (
      duplicateDeviceKeys: duplicateDeviceKeys,
      duplicateUserKeys: duplicateUserKeys,
    );
  }

  static String _removeKeysFromJsonMap(String jsonBody, Set<String> keysToRemove) {
    try {
      final decoded = jsonDecode(jsonBody);
      if (decoded is Map) {
        for (final k in keysToRemove) {
          decoded.remove(k);
        }
        return jsonEncode(decoded);
      }
    } catch (_) {}
    return jsonBody;
  }

  /// Kích hoạt hoặc hủy kích hoạt / khóa thiết bị từ xa trên Firebase
  static Future<bool> setDeviceActivation(
    String deviceKey,
    bool isActivated, {
    String? installCode,
    String? activationKey,
  }) async {
    try {
      final base = baseUrl;
      final encKey = Uri.encodeComponent(deviceKey);
      final isBlocked = !isActivated;
      final patchPayload = {
        'isActivated': isActivated,
        'Đã kích hoạt': isActivated,
        'isBlocked': isBlocked,
        'Đã khóa': isBlocked,
        'trangThai': isActivated ? 'Đã kích hoạt' : 'Đã khóa',
        'updatedAt': DateTime.now().toIso8601String(),
      };
      final res = await http.patch(
        Uri.parse('$base/vdm_gis/thiet_bi_cai_dat/$encKey.json'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode(patchPayload),
      ).timeout(const Duration(seconds: 8));

      // Cập nhật song song node danh sách khóa và danh sách kích hoạt theo mã cài đặt
      if (installCode != null && installCode.isNotEmpty && installCode != '--') {
        final cleanCode = installCode.replaceAll(RegExp(r'[^A-Za-z0-9]'), '_');
        await http.put(
          Uri.parse('$base/vdm_gis/danh_sach_khoa/$cleanCode.json'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode(isBlocked),
        ).timeout(const Duration(seconds: 5)).catchError((_) => http.Response('', 500));

        await http.put(
          Uri.parse('$base/vdm_gis/danh_sach_kich_hoat/$cleanCode.json'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode(isActivated),
        ).timeout(const Duration(seconds: 5)).catchError((_) => http.Response('', 500));
      }

      // Nếu vừa cấp quyền kích hoạt: tìm và xóa các thiết bị / cán bộ trùng mã cài đặt & mã kích hoạt
      if (res.statusCode == 200 && isActivated && installCode != null && _isValidCode(installCode)) {
        await _cleanupDuplicatesForInstallCode(
          keepDeviceKey: deviceKey,
          installCode: installCode,
          activationKey: activationKey,
        );
      }

      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  static Future<void> _cleanupDuplicatesForInstallCode({
    required String keepDeviceKey,
    required String installCode,
    String? activationKey,
  }) async {
    try {
      final base = baseUrl;
      final normInstall = _normalizeCode(installCode);
      final normAct = activationKey != null ? _normalizeCode(activationKey) : '';

      final devRes = await _fetchFresh('$base/vdm_gis/thiet_bi_cai_dat.json');
      String? keptDeviceName;
      final dupDeviceKeys = <String>[];

      if (devRes.statusCode == 200 && devRes.body.isNotEmpty && devRes.body != 'null') {
        final raw = jsonDecode(devRes.body);
        if (raw is Map) {
          raw.forEach((k, v) {
            if (v is Map) {
              final item = InstalledDeviceItem.fromMap(k.toString(), Map<String, dynamic>.from(v));
              if (item.key == keepDeviceKey) {
                keptDeviceName = item.hoVaTen;
                return;
              }
              final sameInstall = _normalizeCode(item.maCaiDat) == normInstall;
              final sameAct = normAct.isEmpty || _normalizeCode(item.maKichHoat) == normAct;
              if (sameInstall && sameAct) {
                dupDeviceKeys.add(item.key);
              }
            }
          });
        }
      }

      final usrRes = await _fetchFresh('$base/vdm_gis/thong_tin_su_dung_app.json');
      final dupUserKeys = <String>[];
      if (usrRes.statusCode == 200 && usrRes.body.isNotEmpty && usrRes.body != 'null') {
        final raw = jsonDecode(usrRes.body);
        if (raw is Map) {
          final matchedUsers = <UserUsageSummary>[];
          raw.forEach((k, v) {
            if (v is Map) {
              final u = UserUsageSummary.fromFirebaseUserNode(k.toString(), Map<String, dynamic>.from(v));
              if (_normalizeCode(u.maCaiDat) == normInstall) {
                matchedUsers.add(u);
              }
            }
          });
          if (matchedUsers.length > 1) {
            final winner = selectPrimaryUser(matchedUsers, preferredName: keptDeviceName);
            for (final u in matchedUsers) {
              if (u.key != winner.key) {
                dupUserKeys.add(u.key);
              }
            }
          }
        }
      }

      if (dupDeviceKeys.isNotEmpty || dupUserKeys.isNotEmpty) {
        await Future.wait([
          ...dupDeviceKeys.map(deleteDevice),
          ...dupUserKeys.map(deleteUser),
        ]);
      }
    } catch (e) {
      debugPrint('Lỗi dọn thiết bị trùng mã cài đặt: $e');
    }
  }

  /// Kiểm tra kết nối tới Firebase
  static Future<bool> testFirebaseConnection(String url) async {
    try {
      var clean = url.trim();
      if (clean.endsWith('/')) {
        clean = clean.substring(0, clean.length - 1);
      }
      final testUri = Uri.parse('$clean/.json?shallow=true&t=${DateTime.now().millisecondsSinceEpoch}');
      final res = await http.get(testUri).timeout(const Duration(seconds: 5));
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// Đẩy thông tin phát hành bản cập nhật cho VDM GIS lên Firebase
  static Future<bool> publishAppUpdate({
    required int versionCode,
    required String versionName,
    required String apkUrl,
    required String releaseNotes,
  }) async {
    try {
      final base = baseUrl;
      final payload = {
        'versionCode': versionCode,
        'versionName': versionName,
        'apkUrl': apkUrl,
        'releaseNotes': releaseNotes,
        'publishedAt': DateTime.now().toIso8601String(),
      };
      final res = await http.put(
        Uri.parse('$base/vdm_gis/app_update.json'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode(payload),
      ).timeout(const Duration(seconds: 8));
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// Lấy thông tin bản cập nhật hiện tại của VDM GIS
  static Future<Map<String, dynamic>?> getAppUpdate() async {
    try {
      final base = baseUrl;
      final res = await http.get(Uri.parse('$base/vdm_gis/app_update.json')).timeout(const Duration(seconds: 6));
      if (res.statusCode == 200 && res.body.isNotEmpty && res.body != 'null') {
        return jsonDecode(res.body) as Map<String, dynamic>;
      }
    } catch (_) {}
    return null;
  }
}
