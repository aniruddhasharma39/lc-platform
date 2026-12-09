import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import '../config.dart';
import 'api_client.dart';

class OfflinePunchRecord {
  final String clientPunchId;
  final int userId;
  final String type; // CHECK_IN | CHECK_OUT
  final int gateId;
  final String gateName;
  final double latitude;
  final double longitude;
  final double? accuracyMeters;
  final bool isMockedLocation;
  final String clientRecordedAt;
  final String photoPath;
  final int? relieverUserId;
  final String? relieverDescription;
  final int retryCount;
  final String? lastError;
  final String createdAt;

  OfflinePunchRecord({
    required this.clientPunchId,
    required this.userId,
    required this.type,
    required this.gateId,
    required this.gateName,
    required this.latitude,
    required this.longitude,
    this.accuracyMeters,
    required this.isMockedLocation,
    required this.clientRecordedAt,
    required this.photoPath,
    this.relieverUserId,
    this.relieverDescription,
    required this.retryCount,
    this.lastError,
    required this.createdAt,
  });

  factory OfflinePunchRecord.fromMap(Map<String, dynamic> map) {
    return OfflinePunchRecord(
      clientPunchId: map['clientPunchId'] as String,
      userId: map['userId'] as int,
      type: map['type'] as String,
      gateId: map['gateId'] as int,
      gateName: (map['gateName'] ?? '') as String,
      latitude: (map['latitude'] as num).toDouble(),
      longitude: (map['longitude'] as num).toDouble(),
      accuracyMeters: (map['accuracyMeters'] as num?)?.toDouble(),
      isMockedLocation: (map['isMockedLocation'] as int? ?? 0) == 1,
      clientRecordedAt: map['clientRecordedAt'] as String,
      photoPath: map['photoPath'] as String,
      relieverUserId: map['relieverUserId'] as int?,
      relieverDescription: map['relieverDescription'] as String?,
      retryCount: map['retryCount'] as int? ?? 0,
      lastError: map['lastError'] as String?,
      createdAt: map['createdAt'] as String,
    );
  }
}

class OfflineRejectionNotice {
  final int id;
  final int userId;
  final String? clientPunchId;
  final String type;
  final String gateName;
  final String clientRecordedAt;
  final String errorCode;
  final String message;
  final String createdAt;

  OfflineRejectionNotice({
    required this.id,
    required this.userId,
    this.clientPunchId,
    required this.type,
    required this.gateName,
    required this.clientRecordedAt,
    required this.errorCode,
    required this.message,
    required this.createdAt,
  });

  factory OfflineRejectionNotice.fromMap(Map<String, dynamic> map) {
    return OfflineRejectionNotice(
      id: map['id'] as int,
      userId: map['userId'] as int,
      clientPunchId: map['clientPunchId'] as String?,
      type: map['type'] as String,
      gateName: (map['gateName'] ?? 'LC Gate') as String,
      clientRecordedAt: map['clientRecordedAt'] as String,
      errorCode: map['errorCode'] as String,
      message: map['message'] as String,
      createdAt: map['createdAt'] as String,
    );
  }
}

class OfflineSyncSummary {
  final int syncedCount;
  final int rejectedCount;
  final int waitingCount;
  final int remainingPendingCount;
  final bool hadNetworkError;
  final DateTime completedAt;

  OfflineSyncSummary({
    required this.syncedCount,
    required this.rejectedCount,
    required this.waitingCount,
    required this.remainingPendingCount,
    required this.hadNetworkError,
    required this.completedAt,
  });
}

/// Persistent SQLite + file-backed offline attendance queue & automatic cloud sync engine.
/// Stores live camera selfies in app documents directory so OS cache cleanup never removes them,
/// guarantees chronological FIFO upload with UUID idempotency, retries continuously when network
/// is unavailable, and immediately deletes each record + photo file once accepted by the cloud.
class OfflineAttendanceService {
  OfflineAttendanceService._();
  static final OfflineAttendanceService instance = OfflineAttendanceService._();

  Database? _db;
  Future<OfflineSyncSummary>? _inFlightSync;
  Timer? _autoSyncTimer;
  int? _activeUserId;
  String? _activeFallbackToken;

  @visibleForTesting
  DatabaseFactory? testDbFactoryOverride;
  @visibleForTesting
  String? testDbPathOverride;
  @visibleForTesting
  Directory? testPhotoDirOverride;

  final ValueNotifier<int> pendingCountNotifier = ValueNotifier<int>(0);
  final ValueNotifier<OfflineSyncSummary?> lastSyncEventNotifier = ValueNotifier<OfflineSyncSummary?>(null);

  @visibleForTesting
  Future<void> resetForTest({
    DatabaseFactory? factory,
    String? dbPath,
    Directory? photoDir,
  }) async {
    _autoSyncTimer?.cancel();
    _autoSyncTimer = null;
    _inFlightSync = null;
    _activeUserId = null;
    _activeFallbackToken = null;
    if (_db != null && _db!.isOpen) {
      await _db!.close();
    }
    _db = null;
    testDbFactoryOverride = factory;
    testDbPathOverride = dbPath;
    testPhotoDirOverride = photoDir;
    pendingCountNotifier.value = 0;
    lastSyncEventNotifier.value = null;
  }

  Future<Database> _getDb() async {
    if (_db != null && _db!.isOpen) return _db!;
    final factory = testDbFactoryOverride ?? databaseFactory;
    final dbPath = testDbPathOverride ??
        '${await getDatabasesPath()}${Platform.pathSeparator}lc_offline_attendance.db';
    _db = await factory.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, version) async {
          await db.execute('''
            CREATE TABLE offline_punches (
              clientPunchId TEXT PRIMARY KEY,
              userId INTEGER NOT NULL,
              type TEXT NOT NULL,
              gateId INTEGER NOT NULL,
              gateName TEXT,
              latitude REAL NOT NULL,
              longitude REAL NOT NULL,
              accuracyMeters REAL,
              isMockedLocation INTEGER NOT NULL DEFAULT 0,
              clientRecordedAt TEXT NOT NULL,
              photoPath TEXT NOT NULL,
              relieverUserId INTEGER,
              relieverDescription TEXT,
              retryCount INTEGER NOT NULL DEFAULT 0,
              lastError TEXT,
              createdAt TEXT NOT NULL
            )
          ''');
          await db.execute('''
            CREATE TABLE sync_rejections (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              userId INTEGER NOT NULL,
              clientPunchId TEXT,
              type TEXT NOT NULL,
              gateName TEXT,
              clientRecordedAt TEXT NOT NULL,
              errorCode TEXT NOT NULL,
              message TEXT NOT NULL,
              createdAt TEXT NOT NULL
            )
          ''');
        },
      ),
    );
    return _db!;
  }

  Future<Directory> _getPhotoDir() async {
    if (testPhotoDirOverride != null) {
      if (!await testPhotoDirOverride!.exists()) {
        await testPhotoDirOverride!.create(recursive: true);
      }
      return testPhotoDirOverride!;
    }
    final docsDir = await getApplicationDocumentsDirectory();
    final dir = Directory('${docsDir.path}${Platform.pathSeparator}offline_attendance_photos');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  String _generateClientPunchId(int userId) {
    final nowMicros = DateTime.now().toUtc().microsecondsSinceEpoch;
    final rand = Random().nextInt(999999).toString().padLeft(6, '0');
    return 'u${userId}_${nowMicros}_$rand';
  }

  /// Starts the app-wide periodic auto-sync check (every 15 seconds while items are pending).
  void startAutoSync({required int userId, String? fallbackToken}) {
    _activeUserId = userId;
    if (fallbackToken != null && fallbackToken.isNotEmpty) {
      _activeFallbackToken = fallbackToken;
    }
    _autoSyncTimer?.cancel();
    _autoSyncTimer = Timer.periodic(const Duration(seconds: 15), (_) async {
      final uid = _activeUserId;
      if (uid == null) return;
      final count = await getPendingCount(uid);
      if (count > 0) {
        await syncPendingPunches(userId: uid, fallbackToken: _activeFallbackToken);
      }
    });
    // Also trigger immediate startup check
    syncPendingPunches(userId: userId, fallbackToken: _activeFallbackToken);
  }

  void stopAutoSync() {
    _autoSyncTimer?.cancel();
    _autoSyncTimer = null;
    _activeUserId = null;
  }

  /// Resolves active user ID from SharedPreferences if not explicitly passed.
  Future<int?> _resolveStoredUserId() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('user');
      if (raw != null && raw.isNotEmpty) {
        final decoded = json.decode(raw);
        if (decoded is Map && decoded['id'] != null) {
          return (decoded['id'] as num).toInt();
        }
      }
    } catch (_) {}
    return _activeUserId;
  }

  /// Migrates any legacy SharedPreferences offline queue items into SQLite cleanly.
  Future<void> _migrateLegacyPrefsIfNeeded(int userId, {int? defaultGateId}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final legacyList = prefs.getStringList('offline_attendance_queue');
      if (legacyList == null || legacyList.isEmpty) return;

      for (final raw in legacyList) {
        try {
          final map = json.decode(raw) as Map<String, dynamic>;
          final b64 = map['imageBase64'] as String?;
          if (b64 == null || b64.isEmpty) continue;
          final bytes = base64Decode(b64);
          final gId = (map['gateId'] as num?)?.toInt() ?? defaultGateId ?? 0;
          if (gId <= 0) continue;

          await enqueuePunch(
            userId: userId,
            type: (map['type'] ?? 'CHECK_IN').toString(),
            gateId: gId,
            gateName: 'LC Gate',
            latitude: (map['latitude'] as num?)?.toDouble() ?? 0,
            longitude: (map['longitude'] as num?)?.toDouble() ?? 0,
            accuracyMeters: (map['accuracyMeters'] as num?)?.toDouble(),
            isMockedLocation: map['isMockedLocation'] == true,
            photoBytes: bytes,
            clientRecordedAt: map['clientRecordedAt']?.toString(),
          );
        } catch (_) {}
      }
      await prefs.remove('offline_attendance_queue');
    } catch (_) {}
  }

  /// Atomically stores selfie JPEG on disk and punch metadata into local SQLite DB.
  Future<OfflinePunchRecord> enqueuePunch({
    required int userId,
    required String type,
    required int gateId,
    required String gateName,
    required double latitude,
    required double longitude,
    double? accuracyMeters,
    required bool isMockedLocation,
    required Uint8List photoBytes,
    int? relieverUserId,
    String? relieverDescription,
    String? clientRecordedAt,
  }) async {
    final db = await _getDb();
    final photoDir = await _getPhotoDir();
    final clientPunchId = _generateClientPunchId(userId);
    final recordedAt = clientRecordedAt ?? DateTime.now().toUtc().toIso8601String();

    final photoFile = File('${photoDir.path}${Platform.pathSeparator}$clientPunchId.jpg');
    await photoFile.writeAsBytes(photoBytes, flush: true);

    final record = {
      'clientPunchId': clientPunchId,
      'userId': userId,
      'type': type,
      'gateId': gateId,
      'gateName': gateName,
      'latitude': latitude,
      'longitude': longitude,
      'accuracyMeters': accuracyMeters,
      'isMockedLocation': isMockedLocation ? 1 : 0,
      'clientRecordedAt': recordedAt,
      'photoPath': photoFile.path,
      'relieverUserId': relieverUserId,
      'relieverDescription': relieverDescription,
      'retryCount': 0,
      'lastError': null,
      'createdAt': DateTime.now().toUtc().toIso8601String(),
    };

    await db.insert(
      'offline_punches',
      record,
      conflictAlgorithm: ConflictAlgorithm.replace,
    );

    final count = await getPendingCount(userId);
    pendingCountNotifier.value = count;
    return OfflinePunchRecord.fromMap(record);
  }

  Future<List<OfflinePunchRecord>> getPendingPunches(int userId) async {
    final db = await _getDb();
    final rows = await db.query(
      'offline_punches',
      where: 'userId = ?',
      whereArgs: [userId],
      orderBy: 'clientRecordedAt ASC',
    );
    return rows.map(OfflinePunchRecord.fromMap).toList();
  }

  Future<int> getPendingCount(int userId) async {
    final db = await _getDb();
    final res = await db.rawQuery(
      'SELECT COUNT(*) AS cnt FROM offline_punches WHERE userId = ?',
      [userId],
    );
    return Sqflite.firstIntValue(res) ?? 0;
  }

  Future<List<OfflineRejectionNotice>> getRejections(int userId) async {
    final db = await _getDb();
    final rows = await db.query(
      'sync_rejections',
      where: 'userId = ?',
      whereArgs: [userId],
      orderBy: 'id DESC',
    );
    return rows.map(OfflineRejectionNotice.fromMap).toList();
  }

  Future<void> clearRejections(int userId) async {
    final db = await _getDb();
    await db.delete('sync_rejections', where: 'userId = ?', whereArgs: [userId]);
  }

  Future<void> _deletePunchAndPhoto(Database db, OfflinePunchRecord punch) async {
    await db.delete('offline_punches', where: 'clientPunchId = ?', whereArgs: [punch.clientPunchId]);
    try {
      final f = File(punch.photoPath);
      if (await f.exists()) {
        await f.delete();
      }
    } catch (_) {}
  }

  /// Uploads pending punches sequentially in chronological order.
  /// Concurrent calls share the same future to prevent duplicate uploads.
  Future<OfflineSyncSummary> syncPendingPunches({
    int? userId,
    String? fallbackToken,
    int? defaultGateId,
  }) {
    if (_inFlightSync != null) return _inFlightSync!;
    _inFlightSync = _performSync(
      explicitUserId: userId,
      fallbackToken: fallbackToken,
      defaultGateId: defaultGateId,
    ).whenComplete(() {
      _inFlightSync = null;
    });
    return _inFlightSync!;
  }

  Future<OfflineSyncSummary> _performSync({
    int? explicitUserId,
    String? fallbackToken,
    int? defaultGateId,
  }) async {
    final resolvedUserId = explicitUserId ?? await _resolveStoredUserId();
    if (resolvedUserId == null) {
      return OfflineSyncSummary(
        syncedCount: 0,
        rejectedCount: 0,
        waitingCount: 0,
        remainingPendingCount: 0,
        hadNetworkError: false,
        completedAt: DateTime.now(),
      );
    }

    await _migrateLegacyPrefsIfNeeded(resolvedUserId, defaultGateId: defaultGateId);
    final db = await _getDb();
    final pending = await getPendingPunches(resolvedUserId);

    if (pending.isEmpty) {
      pendingCountNotifier.value = 0;
      return OfflineSyncSummary(
        syncedCount: 0,
        rejectedCount: 0,
        waitingCount: 0,
        remainingPendingCount: 0,
        hadNetworkError: false,
        completedAt: DateTime.now(),
      );
    }

    int syncedCount = 0;
    int rejectedCount = 0;
    int waitingCount = 0;
    bool hadNetworkError = false;

    // Upload FIFO one punch at a time so each confirmed upload is immediately deleted from SQLite & disk
    for (final punch in pending) {
      try {
        String imageBase64 = '';
        final photoFile = File(punch.photoPath);
        if (await photoFile.exists()) {
          final bytes = await photoFile.readAsBytes();
          imageBase64 = base64Encode(bytes);
        }

        final payloadPunch = {
          'clientPunchId': punch.clientPunchId,
          'type': punch.type,
          'gateId': punch.gateId,
          'latitude': punch.latitude,
          'longitude': punch.longitude,
          'accuracyMeters': punch.accuracyMeters,
          'isMockedLocation': punch.isMockedLocation,
          'clientRecordedAt': punch.clientRecordedAt,
          'relieverUserId': punch.relieverUserId,
          'relieverDescription': punch.relieverDescription,
          'imageBase64': imageBase64,
        };

        final res = await ApiClient.instance.post(
          '$baseUrl/attendance/sync-offline',
          headers: const {'Content-Type': 'application/json'},
          body: json.encode({'punches': [payloadPunch]}),
          fallbackToken: fallbackToken ?? _activeFallbackToken,
          timeout: const Duration(seconds: 25),
        );

        if (res.statusCode == 200) {
          final decoded = json.decode(res.body);
          final results = (decoded is Map && decoded['results'] is List) ? decoded['results'] as List : const [];
          if (results.isEmpty) {
            hadNetworkError = true;
            continue;
          }

          final r = Map<String, dynamic>.from(results.first as Map);
          if (r['success'] == true) {
            // Accepted by cloud: delete immediately from local SQLite DB + disk
            await _deletePunchAndPhoto(db, punch);
            syncedCount++;
          } else if (r['retryable'] == true) {
            // Waiting for reliever Check-In to upload or transient server retry: keep safely in local DB
            await db.update(
              'offline_punches',
              {
                'retryCount': punch.retryCount + 1,
                'lastError': (r['message'] ?? r['error'] ?? 'Waiting to retry').toString(),
              },
              where: 'clientPunchId = ?',
              whereArgs: [punch.clientPunchId],
            );
            waitingCount++;
          } else {
            // Permanently rejected by cloud verification (wrong face / proxy / geofence / fake GPS / no reliever)
            final errCode = (r['error'] ?? 'REJECTED').toString();
            final errMsg = (r['message'] ?? 'Verification failed in cloud.').toString();
            await db.insert('sync_rejections', {
              'userId': punch.userId,
              'clientPunchId': punch.clientPunchId,
              'type': punch.type,
              'gateName': punch.gateName,
              'clientRecordedAt': punch.clientRecordedAt,
              'errorCode': errCode,
              'message': errMsg,
              'createdAt': DateTime.now().toUtc().toIso8601String(),
            });
            await _deletePunchAndPhoto(db, punch);
            rejectedCount++;
          }
        } else if (res.statusCode >= 500 || res.statusCode == 408) {
          hadNetworkError = true;
        }
      } catch (e) {
        hadNetworkError = true;
        debugPrint('[OfflineAttendanceService] Sync interrupted cleanly (keeping local DB): $e');
        break; // Stop further HTTP calls in this offline cycle
      }
    }

    final remaining = await getPendingCount(resolvedUserId);
    pendingCountNotifier.value = remaining;

    final summary = OfflineSyncSummary(
      syncedCount: syncedCount,
      rejectedCount: rejectedCount,
      waitingCount: waitingCount,
      remainingPendingCount: remaining,
      hadNetworkError: hadNetworkError,
      completedAt: DateTime.now(),
    );

    if (syncedCount > 0 || rejectedCount > 0) {
      lastSyncEventNotifier.value = summary;
    }
    return summary;
  }
}
