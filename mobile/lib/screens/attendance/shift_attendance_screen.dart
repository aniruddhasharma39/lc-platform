import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../config.dart';
import '../../services/api_client.dart';
import '../../services/offline_attendance_service.dart';
import 'face_enrollment_screen.dart';
import 'live_face_camera_screen.dart';

class ShiftAttendanceScreen extends StatefulWidget {
  final Map<String, dynamic> user;
  final String token;

  const ShiftAttendanceScreen({
    super.key,
    required this.user,
    required this.token,
  });

  @override
  State<ShiftAttendanceScreen> createState() => _ShiftAttendanceScreenState();
}

class _ShiftAttendanceScreenState extends State<ShiftAttendanceScreen> {
  bool _isLoading = true;
  bool _isSubmitting = false;
  bool _isSyncingNow = false;
  bool _isNetworkOffline = false;
  Map<String, dynamic>? _dutyData;
  int? _selectedGateId;

  Position? _currentPosition;
  double? _distanceMeters;
  bool _isInsideGeofence = false;
  String _locationStatusText = 'Fetching GPS location...';

  List<OfflinePunchRecord> _pendingPunches = [];
  List<OfflineRejectionNotice> _rejectionNotices = [];
  Timer? _autoRefreshTimer;

  int get _userId => (widget.user['id'] as num?)?.toInt() ?? 0;

  @override
  void initState() {
    super.initState();
    OfflineAttendanceService.instance.pendingCountNotifier.addListener(_onQueueOrSyncChanged);
    OfflineAttendanceService.instance.lastSyncEventNotifier.addListener(_onQueueOrSyncChanged);
    _initializeScreen();
    // Auto-refresh live gate handover status every 15s while screen is open
    _autoRefreshTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (mounted && !_isSubmitting) {
        _fetchActiveDutyOnly();
      }
    });
  }

  @override
  void dispose() {
    _autoRefreshTimer?.cancel();
    OfflineAttendanceService.instance.pendingCountNotifier.removeListener(_onQueueOrSyncChanged);
    OfflineAttendanceService.instance.lastSyncEventNotifier.removeListener(_onQueueOrSyncChanged);
    super.dispose();
  }

  void _onQueueOrSyncChanged() {
    if (!mounted) return;
    _refreshLocalQueueAndRejections().then((_) {
      _fetchActiveDutyOnly();
    });
  }

  Future<void> _initializeScreen() async {
    await _refreshLocalQueueAndRejections();
    await _fetchDutyAndLocation();
    await _triggerManualOrInitialSync(silent: true);
  }

  Future<void> _refreshLocalQueueAndRejections() async {
    if (_userId <= 0) return;
    final pending = await OfflineAttendanceService.instance.getPendingPunches(_userId);
    final rejections = await OfflineAttendanceService.instance.getRejections(_userId);
    if (mounted) {
      setState(() {
        _pendingPunches = pending;
        _rejectionNotices = rejections;
      });
    }
  }

  Future<void> _triggerManualOrInitialSync({bool silent = false}) async {
    if (_userId <= 0 || _isSyncingNow) return;
    if (mounted) setState(() => _isSyncingNow = true);
    try {
      final defaultGateId = (_dutyData?['targetLocation']?['id'] as num?)?.toInt();
      final summary = await OfflineAttendanceService.instance.syncPendingPunches(
        userId: _userId,
        fallbackToken: widget.token,
        defaultGateId: defaultGateId,
      );
      await _refreshLocalQueueAndRejections();
      if (!mounted) return;

      if (summary.syncedCount > 0 || summary.rejectedCount > 0) {
        await _fetchDutyAndLocation();
      }

      if (!mounted) return;
      if (summary.syncedCount > 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Synced ${summary.syncedCount} offline punch(es) & verified in cloud!'),
            backgroundColor: const Color(0xFF16A34A),
          ),
        );
      } else if (!silent && summary.hadNetworkError && summary.remainingPendingCount > 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Still offline — punches remain safely queued in local DB and will auto-sync.'),
            backgroundColor: Color(0xFFD97706),
          ),
        );
      } else if (!silent && summary.waitingCount > 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Waiting for incoming reliever Check-In to upload from their phone before confirming Check-Out.'),
            backgroundColor: Color(0xFF0284C7),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isSyncingNow = false);
    }
  }

  Future<void> _fetchActiveDutyOnly() async {
    await _fetchActiveDuty();
    if (_dutyData != null && _currentPosition != null) {
      _recomputeDistance(_currentPosition!);
    }
  }

  Future<void> _fetchDutyAndLocation() async {
    if (mounted) setState(() => _isLoading = true);
    await _fetchActiveDuty();
    await _determinePositionAndDistance();
    await _refreshLocalQueueAndRejections();
    if (mounted) setState(() => _isLoading = false);
  }

  Future<void> _fetchActiveDuty() async {
    final cacheKey = 'cached_attendance_duty_$_userId';
    try {
      final query = _selectedGateId != null ? '?gateId=$_selectedGateId' : '';
      final res = await ApiClient.instance
          .get(
            '$baseUrl/attendance/active-duty$query',
            fallbackToken: widget.token,
          )
          .timeout(const Duration(seconds: 8));

      if (res.statusCode == 200) {
        final data = json.decode(res.body) as Map<String, dynamic>;
        try {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString(cacheKey, json.encode(data));
        } catch (_) {}
        if (mounted) {
          setState(() {
            _dutyData = data;
            _isNetworkOffline = false;
            _selectedGateId ??= (data['targetLocation']?['id'] as num?)?.toInt();
          });
        }
        return;
      }
    } catch (e) {
      debugPrint('Error fetching active duty (checking offline cache): $e');
      if (mounted) {
        setState(() => _isNetworkOffline = true);
      }
    }

    // Fallback to last cached gate assignment when completely offline
    if (_dutyData == null) {
      try {
        final prefs = await SharedPreferences.getInstance();
        final cachedRaw = prefs.getString(cacheKey);
        if (cachedRaw != null && cachedRaw.isNotEmpty) {
          final cached = json.decode(cachedRaw) as Map<String, dynamic>;
          if (mounted) {
            setState(() {
              _dutyData = cached;
              _isNetworkOffline = true;
              _selectedGateId ??= (cached['targetLocation']?['id'] as num?)?.toInt();
            });
          }
        }
      } catch (_) {}
    }
  }

  void _recomputeDistance(Position pos) {
    if (_dutyData != null && _dutyData!['targetLocation'] != null) {
      final target = _dutyData!['targetLocation'];
      final targetLat = (target['latitude'] as num?)?.toDouble();
      final targetLon = (target['longitude'] as num?)?.toDouble();
      if (targetLat == null || targetLon == null) {
        setState(() {
          _isInsideGeofence = false;
          _locationStatusText = 'Assigned LC Gate coordinates missing';
        });
        return;
      }
      final allowedRadius = (_dutyData!['allowedRadius'] as num?)?.toDouble() ?? 150.0;
      final dist = Geolocator.distanceBetween(pos.latitude, pos.longitude, targetLat, targetLon);
      final inside = dist <= allowedRadius;
      setState(() {
        _distanceMeters = dist;
        _isInsideGeofence = inside;
        _locationStatusText = inside
            ? '${dist.round()}m from gate (Inside ${allowedRadius.round()}m perimeter)'
            : '${dist.round()}m from gate (${allowedRadius.round()}m limit exceeded)';
      });
    } else {
      setState(() {
        _isInsideGeofence = false;
        _distanceMeters = null;
        _locationStatusText = _dutyData?['noGateAssigned'] == true
            ? 'No LC Gate assigned to your account'
            : 'Gate location unavailable — tap refresh';
      });
    }
  }

  Future<void> _determinePositionAndDistance() async {
    try {
      final serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        if (mounted) {
          setState(() {
            _locationStatusText = 'Location services disabled on device';
            _isInsideGeofence = false;
          });
        }
        return;
      }

      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
        if (permission == LocationPermission.denied) {
          if (mounted) {
            setState(() {
              _locationStatusText = 'Location permission denied';
              _isInsideGeofence = false;
            });
          }
          return;
        }
      }

      if (permission == LocationPermission.deniedForever) {
        if (mounted) {
          setState(() {
            _locationStatusText = 'Location permission permanently denied';
            _isInsideGeofence = false;
          });
        }
        return;
      }

      final List<Position> fixes = [];
      for (int i = 0; i < 2; i++) {
        try {
          final p = await Geolocator.getCurrentPosition(
            locationSettings: const LocationSettings(
              accuracy: LocationAccuracy.high,
              timeLimit: Duration(seconds: 4),
            ),
          );
          fixes.add(p);
          if (i == 0) await Future.delayed(const Duration(milliseconds: 350));
        } catch (_) {}
      }

      final Position pos = fixes.isNotEmpty
          ? fixes.last
          : await Geolocator.getCurrentPosition(
              locationSettings: const LocationSettings(
                accuracy: LocationAccuracy.high,
                timeLimit: Duration(seconds: 6),
              ),
            );

      if (pos.isMocked) {
        if (mounted) {
          setState(() {
            _currentPosition = pos;
            _locationStatusText = 'Mock / Fake GPS detected! Simulated locations are blocked.';
            _isInsideGeofence = false;
          });
        }
        return;
      }

      if (!mounted) return;
      setState(() => _currentPosition = pos);
      _recomputeDistance(pos);
    } catch (e) {
      if (mounted) {
        setState(() {
          _locationStatusText = 'GPS coordinate retrieval failed: $e';
          _isInsideGeofence = false;
        });
      }
    }
  }

  /// Determines effective duty status combining cloud state with unuploaded local SQLite punches.
  String _getEffectiveDutyStatus() {
    final serverStatus = (_dutyData?['dutyStatus'] ?? 'PENDING_CHECK_IN').toString();
    if (_pendingPunches.isEmpty) return serverStatus;
    final lastLocal = _pendingPunches.last;
    return lastLocal.type == 'CHECK_IN' ? 'ON_DUTY' : 'PENDING_CHECK_IN';
  }

  Future<void> _startCheckOutFlow() async {
    final isEnrolled = _dutyData?['user']?['isFaceEnrolled'] == true;
    if (!isEnrolled) {
      _showEnrollmentRequiredDialog();
      return;
    }
    if (_currentPosition?.isMocked == true) {
      _showMockGpsDialog();
      return;
    }
    if (!_isInsideGeofence) {
      _showGeofenceBreachDialog();
      return;
    }

    final target = _dutyData?['targetLocation'];
    final gateName = (target?['name'] ?? 'LC Gate').toString();
    final hc = _dutyData?['handoverContext'] as Map<String, dynamic>?;

    if (!_isNetworkOffline) {
      // Online Handover Confirmation Dialog
      final isRelieverIn = hc?['isRelieverCheckedIn'] == true;
      final reliever = hc?['reliever'] as Map<String, dynamic>?;
      if (!isRelieverIn || reliever == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Another gateman at this gate must Check-In first before you can Check-Out.'),
            backgroundColor: Colors.red,
          ),
        );
        return;
      }

      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Row(
            children: [
              Icon(Icons.check_circle, color: Color(0xFF16A34A), size: 26),
              SizedBox(width: 8),
              Expanded(
                child: Text('Confirm Gate Handover', style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.bold)),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFFF0FDF4),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFBBF7D0)),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.verified, color: Color(0xFF16A34A), size: 18),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '${reliever['fullName']} is checked in & ON_DUTY at $gateName.',
                        style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: Color(0xFF166534)),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              const Text(
                'Do you confirm that another gateman is physically present at the gate to take over duty?',
                style: TextStyle(fontSize: 13.5, color: Colors.black87),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF2563EB)),
              icon: const Icon(Icons.camera_front, size: 18, color: Colors.white),
              label: const Text('Confirm & Scan Face', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
              onPressed: () => Navigator.pop(ctx, true),
            ),
          ],
        ),
      );

      if (confirmed == true) {
        await _handleMarkAttendance(
          'CHECK_OUT',
          relieverUserId: (reliever['id'] as num?)?.toInt(),
          relieverDescription: 'Handed over to ${reliever['fullName']} at $gateName',
        );
      }
      return;
    }

    // Offline Check-Out Flow: Require Reliever Selection / Description + Confirmation
    final gateStaff = (hc?['gateStaffMembers'] as List?) ?? [];
    final result = await showDialog<Map<String, dynamic>?>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _OfflineHandoverDialog(
        gateName: gateName,
        gateStaff: gateStaff,
      ),
    );

    if (result != null) {
      await _handleMarkAttendance(
        'CHECK_OUT',
        relieverUserId: result['relieverUserId'] as int?,
        relieverDescription: result['relieverDescription'] as String?,
      );
    }
  }

  Future<void> _handleMarkAttendance(
    String type, {
    int? relieverUserId,
    String? relieverDescription,
  }) async {
    final isEnrolled = _dutyData?['user']?['isFaceEnrolled'] == true;
    if (!isEnrolled) {
      _showEnrollmentRequiredDialog();
      return;
    }

    if (_currentPosition?.isMocked == true) {
      _showMockGpsDialog();
      return;
    }

    if (!_isInsideGeofence) {
      _showGeofenceBreachDialog();
      return;
    }

    final targetGateId = (_dutyData?['targetLocation']?['id'] as num?)?.toInt();
    final gateName = (_dutyData?['targetLocation']?['name'] ?? 'LC Gate').toString();
    if (targetGateId == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No LC Gate assigned to your account.'), backgroundColor: Colors.red),
      );
      return;
    }

    XFile? photo;
    try {
      final isCheckIn = type == 'CHECK_IN';
      photo = await Navigator.push<XFile?>(
        context,
        MaterialPageRoute(
          builder: (_) => LiveFaceCameraScreen(
            title: isCheckIn ? 'Gate Check-In Biometrics' : 'Gate Check-Out Biometrics',
            subtitle: 'Align your face inside the oval frame to verify identity',
          ),
        ),
      );

      if (photo == null || !mounted) return;
      setState(() => _isSubmitting = true);

      final res = await ApiClient.instance.sendMultipartWithAuth(
        () async {
          final uri = Uri.parse('$baseUrl/attendance/mark');
          final req = http.MultipartRequest('POST', uri);
          req.fields['type'] = type;
          req.fields['latitude'] = (_currentPosition?.latitude ?? 25.5941).toString();
          req.fields['longitude'] = (_currentPosition?.longitude ?? 85.1376).toString();
          req.fields['accuracyMeters'] = (_currentPosition?.accuracy ?? 5.0).toString();
          req.fields['isMockedLocation'] = (_currentPosition?.isMocked ?? false).toString();
          req.fields['gateId'] = targetGateId.toString();
          if (relieverDescription != null && relieverDescription.trim().isNotEmpty) {
            req.fields['relieverDescription'] = relieverDescription.trim();
          }
          req.files.add(await http.MultipartFile.fromPath('image', photo!.path));
          return req;
        },
        fallbackToken: widget.token,
        timeout: const Duration(seconds: 25),
      );

      if (!mounted) return;

      if (res.statusCode >= 200 && res.statusCode < 300) {
        final data = json.decode(res.body);
        final attendance = data['attendance'] ?? {};
        final score = attendance['similarityScore'] ?? 98.5;

        await _showAttendanceSuccessDialog(type, score);
        await _fetchDutyAndLocation();
      } else if (res.statusCode >= 500 || res.statusCode == 408) {
        // Server unavailable: preserve offline queue safely
        await _queueOfflinePunch(
          type: type,
          gateId: targetGateId,
          gateName: gateName,
          photo: photo,
          relieverUserId: relieverUserId,
          relieverDescription: relieverDescription,
        );
      } else {
        final errorData = json.decode(res.body);
        final code = errorData['code'];
        final errorMsg = errorData['error'] ?? 'Verification failed';

        if (code == 'FACE_NOT_MATCHED' || code == 'PROXY_FACE_DETECTED') {
          _showFaceMismatchDialog(errorMsg);
        } else if (code == 'GEOFENCE_BREACH') {
          _showGeofenceBreachDialog();
        } else if (code == 'MOCK_LOCATION_DETECTED') {
          _showMockGpsDialog();
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(errorMsg), backgroundColor: Colors.red),
          );
          await _fetchDutyAndLocation();
        }
      }
    } catch (e) {
      if (!mounted) return;
      final errStr = e.toString().toLowerCase();
      final isNetworkFailure = e is SocketException ||
          e is TimeoutException ||
          errStr.contains('socketexception') ||
          errStr.contains('connection') ||
          errStr.contains('clientexception') ||
          errStr.contains('failed host lookup') ||
          errStr.contains('timeout');

      if (isNetworkFailure && photo != null) {
        await _queueOfflinePunch(
          type: type,
          gateId: targetGateId,
          gateName: gateName,
          photo: photo,
          relieverUserId: relieverUserId,
          relieverDescription: relieverDescription,
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $e'), backgroundColor: Colors.red),
        );
      }
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  Future<void> _queueOfflinePunch({
    required String type,
    required int gateId,
    required String gateName,
    required XFile photo,
    int? relieverUserId,
    String? relieverDescription,
  }) async {
    try {
      final bytes = await photo.readAsBytes();
      await OfflineAttendanceService.instance.enqueuePunch(
        userId: _userId,
        type: type,
        gateId: gateId,
        gateName: gateName,
        latitude: _currentPosition?.latitude ?? 25.5941,
        longitude: _currentPosition?.longitude ?? 85.1376,
        accuracyMeters: _currentPosition?.accuracy ?? 5.0,
        isMockedLocation: _currentPosition?.isMocked ?? false,
        photoBytes: bytes,
        relieverUserId: relieverUserId,
        relieverDescription: relieverDescription,
      );
      await _refreshLocalQueueAndRejections();
      if (mounted) {
        setState(() => _isNetworkOffline = true);
        await _showOfflinePunchSuccessDialog(type);
      }
    } catch (e) {
      debugPrint('Failed to persist punch in local SQLite DB: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to queue offline punch: $e'), backgroundColor: Colors.red),
        );
      }
    }
  }

  Future<void> _showOfflinePunchSuccessDialog(String type) async {
    final isCheckIn = type == 'CHECK_IN';
    final now = DateTime.now();
    final timeStr = '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';

    return showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: [
            const Icon(Icons.save_alt_rounded, color: Color(0xFF0284C7), size: 28),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                isCheckIn ? 'Check-In Queued Offline' : 'Check-Out Queued Offline',
                style: const TextStyle(fontSize: 16.5, fontWeight: FontWeight.bold),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Network is currently unavailable. Your live camera selfie and GPS coordinates for ${isCheckIn ? 'Check-In' : 'Check-Out'} have been saved safely in local device storage.',
              style: const TextStyle(fontSize: 13.5, color: Colors.black87),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFFF0F9FF),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFBAE6FD)),
              ),
              child: Column(
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text('Captured Time:', style: TextStyle(fontSize: 12.5, color: Colors.black54)),
                      Text(timeStr, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: Color(0xFF0369A1))),
                    ],
                  ),
                  const SizedBox(height: 6),
                  const Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text('Local Storage:', style: TextStyle(fontSize: 12.5, color: Colors.black54)),
                      Text('Photo + GPS Saved', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: Color(0xFF15803D))),
                    ],
                  ),
                  const SizedBox(height: 6),
                  const Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text('Cloud Verification:', style: TextStyle(fontSize: 12.5, color: Colors.black54)),
                      Text('Auto-Sync on Network', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: Color(0xFFD97706))),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF0284C7),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
            onPressed: () => Navigator.pop(ctx),
            child: const Text('OK, Got It', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  Future<void> _showAttendanceSuccessDialog(String type, dynamic score) async {
    final isCheckIn = type == 'CHECK_IN';
    return showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: [
            const Icon(Icons.verified, color: Color(0xFF16A34A), size: 28),
            const SizedBox(width: 10),
            Text(
              isCheckIn ? 'Check-In Confirmed' : 'Check-Out Confirmed',
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              isCheckIn
                  ? 'Your gate Check-In is verified. Another gateman must Check-In before you Check-Out.'
                  : 'Your gate Check-Out is verified. You can Check-In again anytime you return for duty.',
              style: const TextStyle(fontSize: 13.5, color: Colors.black87),
            ),
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFFF0FDF4),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFBBF7D0)),
              ),
              child: Column(
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text('Biometric Match:', style: TextStyle(fontSize: 12.5, color: Colors.black54)),
                      Text('$score% (Verified)', style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: Color(0xFF15803D))),
                    ],
                  ),
                  const SizedBox(height: 6),
                  const Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text('Location Verified:', style: TextStyle(fontSize: 12.5, color: Colors.black54)),
                      Text('Inside 150m Gate Perimeter', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: Color(0xFF0284C7))),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF15803D),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
            onPressed: () => Navigator.pop(ctx),
            child: const Text('OK, Got It', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  void _showFaceMismatchDialog(String message) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Row(
          children: [
            Icon(Icons.face_retouching_off, color: Colors.red, size: 26),
            SizedBox(width: 8),
            Text('Biometric Verification Failed', style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.bold)),
          ],
        ),
        content: Text(message, style: const TextStyle(fontSize: 13.5, color: Colors.black87)),
        actions: [
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Try Again'),
          ),
        ],
      ),
    );
  }

  void _showMockGpsDialog() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Row(
          children: [
            Icon(Icons.gps_off, color: Colors.red, size: 26),
            SizedBox(width: 8),
            Text('Fake / Mock GPS Blocked', style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.bold)),
          ],
        ),
        content: const Text(
          'Simulated / Mock GPS apps are strictly forbidden. Disable mock location apps in Developer Options and refresh GPS.',
          style: TextStyle(fontSize: 13.5, color: Colors.black87),
        ),
        actions: [
          ElevatedButton(
            onPressed: () {
              Navigator.pop(ctx);
              _determinePositionAndDistance();
            },
            child: const Text('Refresh GPS'),
          ),
        ],
      ),
    );
  }

  void _showGeofenceBreachDialog() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Row(
          children: [
            Icon(Icons.location_off_rounded, color: Colors.red, size: 26),
            SizedBox(width: 8),
            Text('Outside 150m Gate Perimeter', style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.bold)),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'You must be physically inside the 150m LC Gate perimeter to Check-In or Check-Out.',
              style: TextStyle(fontSize: 13.5, color: Colors.black87),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFFFEF2F2),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFFFECACA)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Your Distance: ${_distanceMeters != null ? '${_distanceMeters!.round()} meters' : 'Unknown'}',
                    style: const TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF991B1B), fontSize: 13),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Allowed Radius: ${_dutyData?['allowedRadius'] ?? 150}m from LC Gate',
                    style: const TextStyle(color: Color(0xFFB91C1C), fontSize: 12),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.pop(ctx);
              _determinePositionAndDistance();
            },
            child: const Text('Refresh GPS'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Understood'),
          ),
        ],
      ),
    );
  }

  void _showEnrollmentRequiredDialog() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: Colors.amber, size: 28),
            SizedBox(width: 8),
            Text('Face Not Enrolled', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
          ],
        ),
        content: const Text(
          'Complete your one-time face biometric registration first to enable gate Check-In and Check-Out.',
          style: TextStyle(fontSize: 13.5, color: Colors.black87),
        ),
        actions: [
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF0D47A1)),
            onPressed: () {
              Navigator.pop(context);
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => FaceEnrollmentScreen(
                    user: widget.user,
                    token: widget.token,
                    onEnrollmentComplete: _fetchDutyAndLocation,
                  ),
                ),
              );
            },
            child: const Text('Register Face Now', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  String _formatAttendanceTime(dynamic raw) {
    if (raw == null) return '-';
    try {
      final dt = (raw is DateTime ? raw : DateTime.parse(raw.toString())).toLocal();
      return '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
    } catch (_) {
      return raw.toString();
    }
  }

  @override
  Widget build(BuildContext context) {
    final effectiveStatus = _getEffectiveDutyStatus();
    final target = _dutyData?['targetLocation'];
    final checkIn = _dutyData?['checkIn'];
    final assignedGates = (_dutyData?['assignedGates'] as List?) ?? [];
    final todaySessions = (_dutyData?['todaySessions'] as List?) ?? [];

    return Scaffold(
      backgroundColor: const Color(0xFFF8FAFC),
      appBar: AppBar(
        title: const Text('Gate Attendance', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 17)),
        backgroundColor: const Color(0xFF0D47A1),
        foregroundColor: Colors.white,
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh Status & GPS',
            onPressed: _fetchDutyAndLocation,
          ),
        ],
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: _fetchDutyAndLocation,
              child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  if (_rejectionNotices.isNotEmpty) ...[
                    _buildOfflineRejectionsCard(),
                    const SizedBox(height: 14),
                  ],

                  if (assignedGates.length > 1 && effectiveStatus != 'ON_DUTY') ...[
                    _buildGateSelector(assignedGates),
                    const SizedBox(height: 14),
                  ],

                  if (_dutyData?['noGateAssigned'] == true) ...[
                    _buildNoGateAssignedCard(),
                  ] else ...[
                    _buildDutyInfoCard(effectiveStatus, target, checkIn),
                    const SizedBox(height: 16),

                    _buildGeofenceRadarCard(),
                    const SizedBox(height: 20),

                    _buildActionControls(effectiveStatus),

                    if (todaySessions.isNotEmpty) ...[
                      const SizedBox(height: 22),
                      _buildTodaySessionsCard(todaySessions),
                    ],
                  ],
                ],
              ),
            ),
    );
  }

  Widget _buildOfflineRejectionsCard() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFFEF2F2),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFFCA5A5), width: 1.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.error_outline_rounded, color: Color(0xFFDC2626), size: 22),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'Offline Attendance Rejected by Cloud',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5, color: Color(0xFF991B1B)),
                ),
              ),
              TextButton(
                onPressed: () async {
                  await OfflineAttendanceService.instance.clearRejections(_userId);
                  await _refreshLocalQueueAndRejections();
                },
                child: const Text('Dismiss', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
              ),
            ],
          ),
          const SizedBox(height: 6),
          ..._rejectionNotices.map(
            (n) => Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                '• ${n.type} (${_formatAttendanceTime(n.clientRecordedAt)} at ${n.gateName}): ${n.message}',
                style: const TextStyle(fontSize: 12, color: Color(0xFF7F1D1D)),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildGateSelector(List<dynamic> gates) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFCBD5E1)),
      ),
      child: DropdownButtonFormField<int>(
        decoration: const InputDecoration(
          labelText: 'Select Assigned LC Gate',
          border: InputBorder.none,
          isDense: true,
        ),
        value: _selectedGateId,
        items: gates.map<DropdownMenuItem<int>>((g) {
          return DropdownMenuItem<int>(
            value: (g['id'] as num).toInt(),
            child: Text((g['name'] ?? g['lcNumber'] ?? 'LC Gate').toString(), style: const TextStyle(fontSize: 13.5)),
          );
        }).toList(),
        onChanged: (val) {
          if (val == null || val == _selectedGateId) return;
          setState(() => _selectedGateId = val);
          _fetchDutyAndLocation();
        },
      ),
    );
  }

  Widget _buildNoGateAssignedCard() {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFFCA5A5)),
      ),
      child: Column(
        children: [
          const Icon(Icons.block_rounded, size: 48, color: Color(0xFFDC2626)),
          const SizedBox(height: 12),
          const Text(
            'No LC Gate Assigned',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Color(0xFF991B1B)),
          ),
          const SizedBox(height: 8),
          Text(
            _dutyData?['gateAssignmentError'] ??
                'Only staff assigned to an LC Gate can mark attendance (150m perimeter). Contact PWI / CPWI / Admin.',
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 13, color: Color(0xFF475569)),
          ),
        ],
      ),
    );
  }

  Widget _buildDutyInfoCard(String dutyStatus, dynamic target, dynamic checkIn) {
    final bool hasQueuedLocalCheckIn = _pendingPunches.any((p) => p.type == 'CHECK_IN');
    final Color statusColor;
    final String statusText;
    final IconData statusIcon;

    if (dutyStatus == 'ON_DUTY') {
      statusColor = const Color(0xFF16A34A);
      statusText = hasQueuedLocalCheckIn ? 'On Duty (Queued Offline)' : 'Active On Duty';
      statusIcon = Icons.shield_rounded;
    } else {
      statusColor = const Color(0xFF0284C7);
      statusText = 'Ready for Check-In';
      statusIcon = Icons.login_rounded;
    }

    final hc = _dutyData?['handoverContext'] as Map<String, dynamic>?;
    final isRelieverIn = hc?['isRelieverCheckedIn'] == true;
    final relieverName = hc?['reliever']?['fullName'];
    final relieverTime = _formatAttendanceTime(hc?['relieverCheckInTime']);
    final gateName = (target?['name'] ?? 'Assigned LC Gate').toString();

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFE2E8F0)),
        boxShadow: [
          BoxShadow(color: Colors.black.withValues(alpha: 0.04), blurRadius: 8, offset: const Offset(0, 2)),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Expanded(
                child: Text(
                  'Gate Biometric Duty',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16, color: Color(0xFF0F172A)),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: statusColor.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: statusColor.withValues(alpha: 0.4)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(statusIcon, color: statusColor, size: 14),
                    const SizedBox(width: 4),
                    Text(
                      statusText,
                      style: TextStyle(color: statusColor, fontWeight: FontWeight.bold, fontSize: 12),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              const Icon(Icons.train_rounded, color: Color(0xFF0D47A1), size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  gateName.startsWith('LC-LC-') ? gateName.substring(3) : gateName,
                  style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5, color: Color(0xFF1E293B)),
                ),
              ),
            ],
          ),
          if (checkIn != null && dutyStatus == 'ON_DUTY') ...[
            const SizedBox(height: 8),
            Row(
              children: [
                const Icon(Icons.login_rounded, color: Color(0xFF16A34A), size: 18),
                const SizedBox(width: 8),
                Text(
                  'Checked In: ${_formatAttendanceTime(checkIn['timestamp'])}',
                  style: const TextStyle(fontSize: 12.5, color: Color(0xFF16A34A), fontWeight: FontWeight.w600),
                ),
                if (checkIn['similarityScore'] != null)
                  Text(' (${checkIn['similarityScore']}% Match)', style: const TextStyle(fontSize: 11.5, color: Colors.grey)),
              ],
            ),
          ],
          if (dutyStatus == 'ON_DUTY') ...[
            const SizedBox(height: 12),
            if (_isNetworkOffline)
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFFF0F9FF),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: const Color(0xFFBAE6FD)),
                ),
                child: const Row(
                  children: [
                    Icon(Icons.cloud_off_rounded, size: 18, color: Color(0xFF0369A1)),
                    SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Offline Mode: You can Check-Out offline by entering the reliever present at the gate. Cloud will verify automatically when network returns.',
                        style: TextStyle(fontSize: 11.5, color: Color(0xFF0369A1), fontWeight: FontWeight.w600),
                      ),
                    ),
                  ],
                ),
              )
            else if (isRelieverIn)
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFFF0FDF4),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: const Color(0xFF86EFAC), width: 1.5),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.check_circle_rounded, size: 20, color: Color(0xFF16A34A)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '✓ ${relieverName ?? 'Reliever'} is checked in & present at ${hc?['gateName'] ?? 'gate'} ($relieverTime). Check-Out unlocked.',
                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF166534)),
                      ),
                    ),
                  ],
                ),
              )
            else
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFFFFFBEB),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: const Color(0xFFFDE68A)),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.lock_clock_rounded, size: 18, color: Color(0xFFB45309)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Handover Lock: Another gateman assigned to ${hc?['gateName'] ?? 'this gate'} must Check-In first before your Check-Out unlocks.',
                        style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: Color(0xFF92400E)),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildGeofenceRadarCard() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: _isInsideGeofence ? const Color(0xFFF0FDF4) : const Color(0xFFFEF2F2),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: _isInsideGeofence ? const Color(0xFFBBF7D0) : const Color(0xFFFECACA),
          width: 1.5,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                _isInsideGeofence ? Icons.radar_rounded : Icons.location_off_rounded,
                color: _isInsideGeofence ? const Color(0xFF16A34A) : const Color(0xFFDC2626),
                size: 22,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _isInsideGeofence ? '150m Gate Geofence Verified' : 'Outside 150m Gate Geofence',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 13.5,
                    color: _isInsideGeofence ? const Color(0xFF166534) : const Color(0xFF991B1B),
                  ),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.gps_fixed, size: 20),
                tooltip: 'Refresh GPS',
                onPressed: _determinePositionAndDistance,
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            _locationStatusText,
            style: TextStyle(
              fontSize: 12.5,
              color: _isInsideGeofence ? const Color(0xFF15803D) : const Color(0xFFB91C1C),
            ),
          ),
          if (_pendingPunches.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: const Color(0xFFFEF3C7),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFFFDE68A)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.cloud_upload_outlined, color: Color(0xFFB45309), size: 18),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${_pendingPunches.length} offline punch(es) stored locally.',
                          style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold, color: Color(0xFF92400E)),
                        ),
                        if (_pendingPunches.last.lastError != null)
                          Text(
                            _pendingPunches.last.lastError!,
                            style: const TextStyle(fontSize: 10.5, color: Color(0xFFB45309)),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 6),
                  TextButton(
                    onPressed: _isSyncingNow ? null : () => _triggerManualOrInitialSync(silent: false),
                    child: Text(
                      _isSyncingNow ? 'Syncing...' : 'Sync Now',
                      style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold, color: Color(0xFF0284C7)),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildActionControls(String effectiveStatus) {
    if (_isSubmitting) {
      return const Center(
        child: Column(
          children: [
            CircularProgressIndicator(color: Color(0xFF0D47A1)),
            SizedBox(height: 12),
            Text('Verifying face & GPS...', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
          ],
        ),
      );
    }

    if (effectiveStatus == 'ON_DUTY') {
      final hc = _dutyData?['handoverContext'] as Map<String, dynamic>?;
      final isRelieverIn = hc?['isRelieverCheckedIn'] == true;
      final canCheckOut = _isNetworkOffline || isRelieverIn;

      return SizedBox(
        width: double.infinity,
        height: 52,
        child: ElevatedButton.icon(
          style: ElevatedButton.styleFrom(
            backgroundColor: !canCheckOut
                ? Colors.grey.shade400
                : (_isNetworkOffline ? const Color(0xFF0284C7) : const Color(0xFF16A34A)),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          ),
          icon: Icon(
            !canCheckOut
                ? Icons.lock_outline
                : (_isNetworkOffline ? Icons.cloud_off_rounded : Icons.check_circle_rounded),
            color: Colors.white,
          ),
          label: Text(
            !canCheckOut
                ? 'Check-Out Locked (Wait for Reliever)'
                : (_isNetworkOffline
                    ? 'Check-Out Offline (With Handover Note)'
                    : 'Check-Out Verified ✓ (Handover Present)'),
            style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 14),
          ),
          onPressed: canCheckOut
              ? _startCheckOutFlow
              : () {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Another gateman must Check-In at this gate first to unlock Check-Out.'),
                      backgroundColor: Color(0xFFD97706),
                    ),
                  );
                },
        ),
      );
    }

    // Unlimited Check-In anytime when not ON_DUTY
    return SizedBox(
      width: double.infinity,
      height: 52,
      child: ElevatedButton.icon(
        style: ElevatedButton.styleFrom(
          backgroundColor: _isInsideGeofence ? const Color(0xFF16A34A) : Colors.grey.shade400,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        ),
        icon: const Icon(Icons.camera_front, color: Colors.white),
        label: Text(
          _isNetworkOffline
              ? 'Check-In Offline (Save Photo & GPS)'
              : 'Mark Gate Check-In (Biometric Scan)',
          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 14.5),
        ),
        onPressed: _isInsideGeofence ? () => _handleMarkAttendance('CHECK_IN') : _showGeofenceBreachDialog,
      ),
    );
  }

  Widget _buildTodaySessionsCard(List<dynamic> sessions) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.history_rounded, size: 18, color: Color(0xFF0D47A1)),
              SizedBox(width: 8),
              Text(
                "Today's Duty Sessions",
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: Color(0xFF0F172A)),
              ),
            ],
          ),
          const Divider(height: 18),
          ...sessions.reversed.map((s) {
            final ci = s['checkIn'];
            final co = s['checkOut'];
            final st = (s['status'] ?? 'ON_DUTY').toString();
            final mins = s['durationMinutes'] as int?;
            final durStr = mins != null ? '${mins ~/ 60}h ${mins % 60}m' : 'In Progress';
            return Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Row(
                children: [
                  Icon(
                    st == 'ON_DUTY' ? Icons.play_circle_fill : Icons.check_circle,
                    size: 18,
                    color: st == 'ON_DUTY' ? const Color(0xFF16A34A) : const Color(0xFF2563EB),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'IN: ${_formatAttendanceTime(ci?['timestamp'])}  →  OUT: ${co != null ? _formatAttendanceTime(co['timestamp']) : 'Active'}',
                          style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: Color(0xFF1E293B)),
                        ),
                        Text(
                          'Duration: $durStr • ${co?['relieverDescription'] ?? st}',
                          style: const TextStyle(fontSize: 11, color: Color(0xFF64748B)),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            );
          }),
        ],
      ),
    );
  }
}

class _OfflineHandoverDialog extends StatefulWidget {
  final String gateName;
  final List<dynamic> gateStaff;

  const _OfflineHandoverDialog({
    required this.gateName,
    required this.gateStaff,
  });

  @override
  State<_OfflineHandoverDialog> createState() => _OfflineHandoverDialogState();
}

class _OfflineHandoverDialogState extends State<_OfflineHandoverDialog> {
  final _descCtrl = TextEditingController();
  int? _selectedRelieverId;
  bool _confirmedPresent = false;
  String? _validationErr;

  @override
  void dispose() {
    _descCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      title: const Row(
        children: [
          Icon(Icons.cloud_off_rounded, color: Color(0xFF0284C7), size: 24),
          SizedBox(width: 8),
          Expanded(
            child: Text('Offline Handover Check-Out', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
      content: SingleChildScrollView(
        child: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'No internet to verify reliever live. Enter details of the gateman present at ${widget.gateName} (verified when network returns):',
                style: const TextStyle(fontSize: 12.5, color: Colors.black87),
              ),
              const SizedBox(height: 12),
              if (widget.gateStaff.isNotEmpty) ...[
                DropdownButtonFormField<int>(
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'Reliever Gateman (Optional Quick Pick)',
                    border: OutlineInputBorder(),
                    contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                  ),
                  value: _selectedRelieverId,
                  items: widget.gateStaff.map<DropdownMenuItem<int>>((s) {
                    final sid = (s['id'] as num).toInt();
                    final sName = (s['fullName'] ?? 'Gateman').toString();
                    final sEmp = (s['employeeId'] ?? '').toString();
                    return DropdownMenuItem<int>(
                      value: sid,
                      child: Text('$sName ($sEmp)', style: const TextStyle(fontSize: 13)),
                    );
                  }).toList(),
                  onChanged: (val) {
                    setState(() {
                      _selectedRelieverId = val;
                      final found = widget.gateStaff.firstWhere(
                        (s) => (s['id'] as num).toInt() == val,
                        orElse: () => null,
                      );
                      if (found != null && _descCtrl.text.trim().isEmpty) {
                        _descCtrl.text = '${found['fullName']} checked in & present at ${widget.gateName}';
                      }
                      _validationErr = null;
                    });
                  },
                ),
                const SizedBox(height: 10),
              ],
              TextField(
                controller: _descCtrl,
                maxLines: 2,
                decoration: const InputDecoration(
                  labelText: 'Reliever & Handover Description *',
                  hintText: 'e.g. Deepesh Singh present and checked in at gate',
                  border: OutlineInputBorder(),
                  contentPadding: EdgeInsets.all(10),
                ),
                onChanged: (_) {
                  if (_validationErr != null) setState(() => _validationErr = null);
                },
              ),
              const SizedBox(height: 8),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: _confirmedPresent,
                onChanged: (v) => setState(() {
                  _confirmedPresent = v == true;
                  _validationErr = null;
                }),
                title: const Text(
                  'I confirm this reliever gateman is physically present at the gate.',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                ),
                controlAffinity: ListTileControlAffinity.leading,
              ),
              if (_validationErr != null) ...[
                const SizedBox(height: 4),
                Text(_validationErr!, style: const TextStyle(fontSize: 11.5, color: Colors.red, fontWeight: FontWeight.w600)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, null),
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF0284C7)),
          onPressed: () {
            final text = _descCtrl.text.trim();
            if (text.length < 4) {
              setState(() => _validationErr = 'Enter reliever description (min 4 characters).');
              return;
            }
            if (!_confirmedPresent) {
              setState(() => _validationErr = 'Please tick confirmation that reliever is present.');
              return;
            }
            Navigator.pop(context, {
              'relieverUserId': _selectedRelieverId,
              'relieverDescription': text,
            });
          },
          child: const Text('Scan Face & Queue Check-Out', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
        ),
      ],
    );
  }
}
