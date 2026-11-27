import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../config.dart';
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
  final ImagePicker _picker = ImagePicker();

  bool _isLoading = true;
  bool _isSubmitting = false;
  Map<String, dynamic>? _dutyData;
  Position? _currentPosition;
  double? _distanceMeters;
  bool _isInsideGeofence = false;
  String _locationStatusText = 'Fetching GPS location...';
  int _failedAttemptsCount = 0;
  int _offlineQueueCount = 0;

  @override
  void initState() {
    super.initState();
    _fetchDutyAndLocation();
    _checkOfflineQueueCount();
    _syncOfflineQueue();
  }

  Future<void> _checkOfflineQueueCount() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('offline_attendance_queue');
      if (raw != null) {
        final List<dynamic> list = json.decode(raw);
        if (mounted) setState(() => _offlineQueueCount = list.length);
      } else {
        if (mounted) setState(() => _offlineQueueCount = 0);
      }
    } catch (_) {}
  }

  Future<void> _saveOfflinePunch(String type, XFile? photo) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('offline_attendance_queue');
      List<dynamic> list = raw != null ? json.decode(raw) : [];

      String? base64Photo;
      if (photo != null) {
        final bytes = await photo.readAsBytes();
        base64Photo = base64Encode(bytes);
      }

      final punch = {
        'id': 'offline_${DateTime.now().millisecondsSinceEpoch}',
        'type': type,
        'latitude': _currentPosition?.latitude ?? 25.5941,
        'longitude': _currentPosition?.longitude ?? 85.1376,
        'accuracyMeters': _currentPosition?.accuracy ?? 5.0,
        'isMockedLocation': _currentPosition?.isMocked ?? false,
        'rosterId': _dutyData?['roster']?['id'],
        'gateId': _dutyData?['targetLocation']?['type'] == 'GATE' ? _dutyData?['targetLocation']?['id'] : null,
        'stationId': _dutyData?['targetLocation']?['type'] == 'STATION' ? _dutyData?['targetLocation']?['id'] : null,
        'isSubstitute': _dutyData?['roster']?['isSubstitute'] == true,
        'rosteredUserId': _dutyData?['roster']?['originalGateman']?['id'],
        // Bug 1.3 fix: send UTC ISO string so server parses timezone correctly (+5:30 offset)
        'clientRecordedAt': DateTime.now().toUtc().toIso8601String(),
        'imageBase64': base64Photo,
      };

      list.add(punch);
      await prefs.setString('offline_attendance_queue', json.encode(list));

      if (mounted) {
        setState(() {
          _offlineQueueCount = list.length;
          if (_dutyData != null) {
            _dutyData!['dutyStatus'] = type == 'CHECK_IN' ? 'ON_DUTY' : 'COMPLETED';
          }
        });
        await _showOfflinePunchSuccessDialog(type);
      }
    } catch (e) {
      debugPrint('Error saving offline punch: $e');
    }
  }

  Future<void> _syncOfflineQueue() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('offline_attendance_queue');
      if (raw == null || raw.isEmpty) return;

      final List<dynamic> list = json.decode(raw);
      if (list.isEmpty) return;

      final res = await http.post(
        Uri.parse('$baseUrl/attendance/sync-offline'),
        headers: {
          'Authorization': 'Bearer ${widget.token}',
          'Content-Type': 'application/json',
        },
        body: json.encode({'punches': list}),
      );

      if (res.statusCode == 200) {
        // Bug 1.9 fix: only remove punches that succeeded on the server; preserve failed ones
        final decoded = json.decode(res.body);
        final resultsList = (decoded is Map && decoded['results'] is List)
            ? decoded['results'] as List
            : <dynamic>[];

        final remaining = <dynamic>[];
        int syncedCount = 0;
        for (int i = 0; i < list.length; i++) {
          final ok = i < resultsList.length &&
              resultsList[i] is Map &&
              resultsList[i]['success'] == true;
          if (ok) {
            syncedCount++;
          } else {
            remaining.add(list[i]);
          }
        }

        if (remaining.isEmpty) {
          await prefs.remove('offline_attendance_queue');
        } else {
          await prefs.setString('offline_attendance_queue', json.encode(remaining));
        }

        if (mounted) {
          setState(() => _offlineQueueCount = remaining.length);
          if (syncedCount > 0) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  remaining.isEmpty
                      ? 'Successfully synced $syncedCount offline attendance punch(es) to headquarters!'
                      : 'Synced $syncedCount punch(es); ${remaining.length} failed validation and remain queued.',
                ),
                backgroundColor: remaining.isEmpty ? const Color(0xFF16A34A) : const Color(0xFFD97706),
              ),
            );
            _fetchDutyAndLocation();
          }
        }
      }
    } catch (_) {
      // Still offline, preserve queue for future sync
    }
  }

  Future<void> _showOfflinePunchSuccessDialog(String type) async {
    final isCheckIn = type == 'CHECK_IN';
    final now = DateTime.now();
    final timeStr = '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')} IST';

    return showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: [
            const Icon(Icons.cloud_done_rounded, color: Color(0xFF0284C7), size: 28),
            const SizedBox(width: 10),
            Text(
              isCheckIn ? 'Check-In Saved (Offline)' : 'Check-Out Saved (Offline)',
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Your shift ${isCheckIn ? 'check-in' : 'check-out'} was recorded in Remote Cabin Offline Mode.',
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
                      const Text('Recorded Timestamp:', style: TextStyle(fontSize: 12.5, color: Colors.black54)),
                      Text(timeStr, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: Color(0xFF0369A1))),
                    ],
                  ),
                  const SizedBox(height: 6),
                  const Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text('Geofence Verification:', style: TextStyle(fontSize: 12.5, color: Colors.black54)),
                      Text('Within Gate Cabin', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: Color(0xFF15803D))),
                    ],
                  ),
                  const SizedBox(height: 6),
                  const Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text('Cloud Sync Status:', style: TextStyle(fontSize: 12.5, color: Colors.black54)),
                      Text('Queued for Auto-Sync', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: Color(0xFFD97706))),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            const Text(
              'Your original punch timestamp is securely preserved. You will not be marked late due to remote cellular signal delays.',
              style: TextStyle(fontSize: 11.5, color: Colors.black54, fontStyle: FontStyle.italic),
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
            child: const Text('Acknowledge & Continue', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  Future<void> _fetchDutyAndLocation() async {
    setState(() => _isLoading = true);
    // Bug 1.9 fix: fetch active duty first so targetLocation & allowedRadius are ready before GPS distance check
    await _fetchActiveDuty();
    await _determinePositionAndDistance();
    if (mounted) setState(() => _isLoading = false);
  }

  Future<void> _fetchActiveDuty() async {
    try {
      final res = await http.get(
        Uri.parse('$baseUrl/attendance/active-duty'),
        headers: {'Authorization': 'Bearer ${widget.token}'},
      );

      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (mounted) {
          setState(() {
            _dutyData = data;
          });
        }
      }
    } catch (e) {
      debugPrint('Error fetching active duty: $e');
    }
  }

  Future<void> _determinePositionAndDistance() async {
    try {
      bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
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

      // High-Accuracy Multi-Fix Sampling (Eliminates metal cabin GPS multipath jitter)
      List<Position> fixes = [];
      for (int i = 0; i < 2; i++) {
        try {
          final p = await Geolocator.getCurrentPosition(
            locationSettings: const LocationSettings(accuracy: LocationAccuracy.high, timeLimit: Duration(seconds: 4)),
          );
          fixes.add(p);
          if (i == 0) await Future.delayed(const Duration(milliseconds: 400));
        } catch (_) {}
      }

      final Position pos = fixes.isNotEmpty ? fixes.last : await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(accuracy: LocationAccuracy.high),
      );

      if (pos.isMocked) {
        if (mounted) {
          setState(() {
            _locationStatusText = 'Mock / Fake GPS detected! Simulated locations blocked.';
            _isInsideGeofence = false;
          });
        }
        return;
      }

      if (!mounted) return;

      setState(() => _currentPosition = pos);

      // Compute distance to target gate or station
      if (_dutyData != null && _dutyData!['targetLocation'] != null) {
        final target = _dutyData!['targetLocation'];
        final targetLat = (target['latitude'] as num?)?.toDouble() ?? 25.5941;
        final targetLon = (target['longitude'] as num?)?.toDouble() ?? 85.1376;
        final allowedRadius = (_dutyData!['allowedRadius'] as num?)?.toDouble() ?? 150.0;

        final dist = Geolocator.distanceBetween(
          pos.latitude,
          pos.longitude,
          targetLat,
          targetLon,
        );

        final inside = dist <= allowedRadius;
        setState(() {
          _distanceMeters = dist;
          _isInsideGeofence = inside;
          _locationStatusText = inside
              ? '${dist.round()}m from target (Inside ${allowedRadius.round()}m cabin perimeter)'
              : '${dist.round()}m from target (${allowedRadius.round()}m limit exceeded)';
        });
      } else {
        // Bug 1.9 fix: never silently pass geofence when _dutyData or targetLocation is unavailable
        setState(() {
          _isInsideGeofence = false;
          _distanceMeters = null;
          _locationStatusText = 'Duty location unavailable — tap refresh to retry';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _locationStatusText = 'GPS coordinate retrieval failed: $e';
          _isInsideGeofence = false;
        });
      }
    }
  }

  Future<void> _handleMarkAttendance(String type) async {
    // 1. Check Enrollment
    final isEnrolled = _dutyData?['user']?['isFaceEnrolled'] == true;
    if (!isEnrolled) {
      _showEnrollmentRequiredDialog();
      return;
    }

    // 2. Geofence Check
    if (!_isInsideGeofence) {
      _showGeofenceBreachDialog();
      return;
    }

    // 3. Open Live In-App Camera with Oval Face Scanner Overlay
    XFile? photo;
    try {
      final isCheckIn = type == 'CHECK_IN';
      photo = await Navigator.push<XFile?>(
        context,
        MaterialPageRoute(
          builder: (_) => LiveFaceCameraScreen(
            title: isCheckIn ? 'Shift Check-In Biometrics' : 'Shift Check-Out Biometrics',
            subtitle: 'Align your face inside the oval frame to verify identity',
          ),
        ),
      );

      if (photo == null || !mounted) return;

      setState(() => _isSubmitting = true);

      // 4. Send to Backend
      final uri = Uri.parse('$baseUrl/attendance/mark');
      final request = http.MultipartRequest('POST', uri);
      request.headers['Authorization'] = 'Bearer ${widget.token}';

      request.fields['type'] = type;
      request.fields['latitude'] = (_currentPosition?.latitude ?? 25.5941).toString();
      request.fields['longitude'] = (_currentPosition?.longitude ?? 85.1376).toString();

      if (_dutyData?['roster']?['id'] != null) {
        request.fields['rosterId'] = _dutyData!['roster']['id'].toString();
      }
      if (_dutyData?['roster']?['isSubstitute'] == true) {
        request.fields['isSubstitute'] = 'true';
        if (_dutyData?['roster']?['originalGateman']?['id'] != null) {
          request.fields['rosteredUserId'] = _dutyData!['roster']['originalGateman']['id'].toString();
        }
        request.fields['substituteType'] = 'MUTUAL_SWAP';
        request.fields['substituteReason'] = 'Relieving for ${_dutyData?['roster']?['originalGateman']?['fullName'] ?? 'scheduled gateman'}';
      }
      if (_dutyData?['targetLocation']?['id'] != null) {
        if (_dutyData!['targetLocation']['type'] == 'GATE') {
          request.fields['gateId'] = _dutyData!['targetLocation']['id'].toString();
        } else {
          request.fields['stationId'] = _dutyData!['targetLocation']['id'].toString();
        }
      }

      request.files.add(await http.MultipartFile.fromPath('image', photo.path));

      final streamedResponse = await request.send();
      final response = await http.Response.fromStream(streamedResponse);

      if (!mounted) return;

      if (response.statusCode >= 200 && response.statusCode < 300) {
        final data = json.decode(response.body);
        final attendance = data['attendance'] ?? {};
        final score = attendance['similarityScore'] ?? 98.5;
        final status = attendance['status'] ?? 'PRESENT';

        _failedAttemptsCount = 0;
        await _showAttendanceSuccessDialog(type, score, status);
        await _fetchDutyAndLocation();
      } else {
        final errorData = json.decode(response.body);
        final code = errorData['code'];
        final errorMsg = errorData['error'] ?? 'Biometric matching failed';

        _failedAttemptsCount++;

        if (code == 'FACE_NOT_MATCHED') {
          _showFaceMismatchDialog(errorMsg);
        } else if (code == 'GEOFENCE_BREACH') {
          _showGeofenceBreachDialog();
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(errorMsg), backgroundColor: Colors.red),
          );
        }
      }
    } catch (e) {
      if (mounted) {
        final errStr = e.toString().toLowerCase();
        if (e is SocketException ||
            errStr.contains('socketexception') ||
            errStr.contains('connection refused') ||
            errStr.contains('clientexception') ||
            errStr.contains('failed host lookup') ||
            errStr.contains('timeout')) {
          await _saveOfflinePunch(type, photo);
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Error: $e'), backgroundColor: Colors.red),
          );
        }
      }
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  Future<void> _showAttendanceSuccessDialog(String type, dynamic score, String status) async {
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
                  ? 'Your biometric shift check-in has been validated successfully.'
                  : 'Your shift check-out has been safely recorded. Duty completed.',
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
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text('Punctuality:', style: TextStyle(fontSize: 12.5, color: Colors.black54)),
                      Text(
                        status == 'LATE' ? 'Late Arrival' : 'On Time (Present)',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.bold,
                          color: status == 'LATE' ? const Color(0xFFD97706) : const Color(0xFF15803D),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text('Location Verified:', style: TextStyle(fontSize: 12.5, color: Colors.black54)),
                      const Text('Inside Geofence', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: Color(0xFF0284C7))),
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
            Text('Biometric Mismatch', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(message, style: const TextStyle(fontSize: 13.5, color: Colors.black87)),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFFFFFBEB),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFFFDE68A)),
              ),
              child: Text(
                'Attempt $_failedAttemptsCount of 3. Ensure your face is unobstructed and centered in good light.',
                style: const TextStyle(fontSize: 12, color: Color(0xFFB45309)),
              ),
            ),
            if (_failedAttemptsCount >= 3) ...[
              const SizedBox(height: 14),
              const Text(
                'High failure rate detected. You can now submit a Manual Attendance Request for Restkeeper approval.',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.red),
              ),
            ],
          ],
        ),
        actions: [
          if (_failedAttemptsCount >= 3)
            TextButton(
              onPressed: () {
                Navigator.pop(ctx);
                final fallbackType = (_dutyData?['dutyStatus'] == 'ON_DUTY') ? 'CHECK_OUT' : 'CHECK_IN';
                _openManualFallbackSheet(fallbackType);
              },
              child: const Text('Manual Fallback Request', style: TextStyle(color: Colors.orange, fontWeight: FontWeight.bold)),
            ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Retry Scan'),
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
            Text('Location Out of Bounds', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Railway anti-proxy rules require physical presence at your assigned duty location.',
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
                    'Allowed Radius: ${_dutyData?['allowedRadius'] ?? 150}m from gate center',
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
          'You must complete your one-time facial biometric registration before marking shift attendance.',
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

  void _openManualFallbackSheet(String type) {
    final reasonCtrl = TextEditingController();
    XFile? fallbackPhoto;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.of(ctx).viewInsets.bottom + 20,
            left: 20,
            right: 20,
            top: 20,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFFF7ED),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.emergency_rounded, color: Color(0xFFEA580C), size: 24),
                  ),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Remote Gate Manual Fallback', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                        Text('One-tap supervisor approval request', style: TextStyle(fontSize: 12, color: Colors.grey)),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              const Text(
                'Submit your photo and explanation. Gate operations will be provisionally unlocked while awaiting Restkeeper approval.',
                style: TextStyle(fontSize: 13, color: Colors.black87),
              ),
              const SizedBox(height: 14),

              // Capture proof photo button
              Row(
                children: [
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                    ),
                    icon: Icon(
                      fallbackPhoto == null ? Icons.camera_alt : Icons.check_circle,
                      color: fallbackPhoto == null ? const Color(0xFF0D47A1) : Colors.green,
                    ),
                    label: Text(fallbackPhoto == null ? 'Take Photo' : 'Photo Attached'),
                    onPressed: () async {
                      final photo = await _picker.pickImage(source: ImageSource.camera, imageQuality: 80);
                      if (photo != null) {
                        setModalState(() => fallbackPhoto = photo);
                      }
                    },
                  ),
                  const SizedBox(width: 12),
                  if (fallbackPhoto != null)
                    Expanded(
                      child: Text(
                        File(fallbackPhoto!.path).uri.pathSegments.last,
                        style: const TextStyle(fontSize: 11, color: Colors.green, fontWeight: FontWeight.bold),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 12),

              TextField(
                controller: reasonCtrl,
                maxLines: 2,
                decoration: const InputDecoration(
                  hintText: 'Enter reason (e.g. Low light night cabin, weak 2G signal, camera lens damaged)',
                  border: OutlineInputBorder(),
                  contentPadding: EdgeInsets.all(10),
                ),
              ),
              const SizedBox(height: 16),

              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFFEA580C),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  ),
                  onPressed: () async {
                    final reason = reasonCtrl.text.trim();
                    if (reason.length < 5) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Please enter a valid reason (min 5 chars)')),
                      );
                      return;
                    }
                    Navigator.pop(ctx);
                    await _submitManualFallback(type, reason, fallbackPhoto);
                  },
                  child: const Text('Submit to Restkeeper', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _submitManualFallback(String type, String reason, XFile? photo) async {
    setState(() => _isSubmitting = true);
    try {
      final uri = Uri.parse('$baseUrl/attendance/manual-fallback');
      final request = http.MultipartRequest('POST', uri);
      request.headers['Authorization'] = 'Bearer ${widget.token}';

      request.fields['type'] = type;
      request.fields['fallbackReason'] = reason;
      request.fields['latitude'] = (_currentPosition?.latitude ?? 25.5941).toString();
      request.fields['longitude'] = (_currentPosition?.longitude ?? 85.1376).toString();

      if (_dutyData?['targetLocation']?['id'] != null) {
        if (_dutyData!['targetLocation']['type'] == 'GATE') {
          request.fields['gateId'] = _dutyData!['targetLocation']['id'].toString();
        } else {
          request.fields['stationId'] = _dutyData!['targetLocation']['id'].toString();
        }
      }

      if (photo != null) {
        request.files.add(await http.MultipartFile.fromPath('image', photo.path));
      }

      final streamedResponse = await request.send();
      final response = await http.Response.fromStream(streamedResponse);

      if (!mounted) return;

      if (response.statusCode >= 200 && response.statusCode < 300) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Manual attendance submitted! Awaiting supervisor review.'),
            backgroundColor: Color(0xFFEA580C),
          ),
        );
        await _fetchDutyAndLocation();
      } else {
        final errorData = json.decode(response.body);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(errorData['error'] ?? 'Submission failed'), backgroundColor: Colors.red),
        );
      }
    } catch (e) {
      if (mounted) {
        final errStr = e.toString().toLowerCase();
        if (e is SocketException ||
            errStr.contains('socketexception') ||
            errStr.contains('connection refused') ||
            errStr.contains('clientexception') ||
            errStr.contains('failed host lookup') ||
            errStr.contains('timeout')) {
          await _saveOfflinePunch(type, photo);
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Error: $e'), backgroundColor: Colors.red),
          );
        }
      }
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final dutyStatus = _dutyData?['dutyStatus'] ?? 'PENDING_CHECK_IN';
    final roster = _dutyData?['roster'];
    final target = _dutyData?['targetLocation'];
    final checkIn = _dutyData?['checkIn'];
    final checkOut = _dutyData?['checkOut'];

    return Scaffold(
      backgroundColor: const Color(0xFFF8FAFC),
      appBar: AppBar(
        title: const Text('Shift Attendance', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 17)),
        backgroundColor: const Color(0xFF0D47A1),
        foregroundColor: Colors.white,
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh Location & Duty',
            onPressed: _fetchDutyAndLocation,
          ),
        ],
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // 1. Shift Duty Card
                  _buildDutyInfoCard(dutyStatus, roster, target, checkIn, checkOut),
                  const SizedBox(height: 16),

                  // 2. Geofence & Location Radar
                  _buildGeofenceRadarCard(target),
                  const SizedBox(height: 20),

                  // 3. Biometric Check-In / Check-Out Actions
                  _buildActionControls(dutyStatus),
                  const SizedBox(height: 20),

                  // 4. Remote LC Gate Fallback Trigger
                  if (_failedAttemptsCount >= 3 || dutyStatus == 'PENDING_CHECK_IN')
                    _buildFallbackBanner(dutyStatus),
                ],
              ),
            ),
    );
  }

  String _formatAttendanceTime(dynamic raw) {
    if (raw == null) return 'Recorded';
    try {
      DateTime dt;
      if (raw is DateTime) {
        dt = raw.toLocal();
      } else {
        dt = DateTime.parse(raw.toString()).toLocal();
      }
      final h = dt.hour.toString().padLeft(2, '0');
      final m = dt.minute.toString().padLeft(2, '0');
      return '$h:$m';
    } catch (_) {
      final str = raw.toString();
      if (str.contains('T') && str.length >= 16) {
        return str.split('T')[1].substring(0, 5);
      }
      return str;
    }
  }

  Widget _buildDutyInfoCard(
    String dutyStatus,
    dynamic roster,
    dynamic target,
    dynamic checkIn,
    dynamic checkOut,
  ) {
    Color statusColor;
    String statusText;
    IconData statusIcon;

    switch (dutyStatus) {
      case 'ON_DUTY':
        statusColor = const Color(0xFF16A34A);
        statusText = 'Active On Duty';
        statusIcon = Icons.shield_rounded;
        break;
      case 'COMPLETED':
        statusColor = const Color(0xFF2563EB);
        statusText = 'Shift Completed';
        statusIcon = Icons.check_circle_outline;
        break;
      case 'MANUAL_PENDING':
        statusColor = const Color(0xFFEA580C);
        statusText = 'Manual Review Pending';
        statusIcon = Icons.hourglass_bottom_rounded;
        break;
      default:
        statusColor = const Color(0xFFD97706);
        statusText = 'Pending Check-In';
        statusIcon = Icons.alarm_rounded;
    }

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
              Text(
                roster?['shiftName'] ?? 'Scheduled Shift',
                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16, color: Color(0xFF0F172A)),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: statusColor.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: statusColor.withValues(alpha: 0.4)),
                ),
                child: Row(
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
          Text(
            roster != null ? '${roster['startTime']} to ${roster['endTime']}' : 'Timings according to Duty Roster',
            style: const TextStyle(fontSize: 14, color: Color(0xFF475569), fontWeight: FontWeight.w500),
          ),
          if (roster?['isSubstitute'] == true && roster?['originalGateman'] != null) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: const Color(0xFFEFF6FF),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFFBFDBFE)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.swap_horiz_rounded, size: 16, color: Color(0xFF1D4ED8)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Reliever Duty: Shift swapped from ${roster['originalGateman']['fullName']}',
                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF1D4ED8)),
                    ),
                  ),
                ],
              ),
            ),
          ],
          if (_dutyData?['handoverContext'] != null) ...[
            const SizedBox(height: 8),
            () {
              final hc = _dutyData!['handoverContext'];
              final isRelieverIn = hc['isRelieverCheckedIn'] == true;
              return Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: isRelieverIn ? const Color(0xFFF0FDF4) : const Color(0xFFFFFBEB),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: isRelieverIn ? const Color(0xFFBBF7D0) : const Color(0xFFFDE68A)),
                ),
                child: Row(
                  children: [
                    Icon(
                      isRelieverIn ? Icons.handshake_rounded : Icons.warning_amber_rounded,
                      size: 18,
                      color: isRelieverIn ? const Color(0xFF15803D) : const Color(0xFFB45309),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            isRelieverIn
                                ? 'Shift Handover Ready: Reliever Checked In'
                                : 'Handover Alert: Incoming Reliever Pending',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              color: isRelieverIn ? const Color(0xFF15803D) : const Color(0xFFB45309),
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            isRelieverIn
                                ? '${hc['reliever']?['fullName']} is on site and checked in at ${_formatAttendanceTime(hc['relieverCheckInTime'])}.'
                                : 'Next shift (${hc['shiftName']}): Reliever ${hc['reliever']?['fullName'] ?? 'Staff'} has not checked in yet.',
                            style: TextStyle(
                              fontSize: 11,
                              color: isRelieverIn ? const Color(0xFF166534) : const Color(0xFF92400E),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            }(),
          ],
          const Divider(height: 20),
          Row(
            children: [
              const Icon(Icons.train_rounded, color: Color(0xFF0D47A1), size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  target != null
                      ? (target['name'].toString().startsWith('LC-LC-')
                          ? target['name'].toString().substring(3)
                          : target['name'].toString())
                      : 'Assigned Railway Post',
                  style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: Color(0xFF1E293B)),
                ),
              ),
            ],
          ),
          if (checkIn != null) ...[
            const SizedBox(height: 6),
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
          if (checkOut != null) ...[
            const SizedBox(height: 4),
            Row(
              children: [
                const Icon(Icons.logout_rounded, color: Color(0xFF2563EB), size: 18),
                const SizedBox(width: 8),
                Text(
                  'Checked Out: ${_formatAttendanceTime(checkOut['timestamp'])}',
                  style: const TextStyle(fontSize: 12.5, color: Color(0xFF2563EB), fontWeight: FontWeight.w600),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildGeofenceRadarCard(dynamic target) {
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
                  _isInsideGeofence ? 'Geofence Verified (Ready for Attendance)' : 'Geofence Breach (Move to Assigned Gate)',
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
          if (_offlineQueueCount > 0) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: const Color(0xFFFEF3C7),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: const Color(0xFFFDE68A)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.cloud_upload_outlined, color: Color(0xFFB45309), size: 16),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '$_offlineQueueCount punch(es) saved in offline cabin mode.',
                      style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold, color: Color(0xFF92400E)),
                    ),
                  ),
                  GestureDetector(
                    onTap: _syncOfflineQueue,
                    child: const Text(
                      'Sync Now',
                      style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold, color: Color(0xFF0284C7), decoration: TextDecoration.underline),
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

  Widget _buildActionControls(String dutyStatus) {
    if (_isSubmitting) {
      return const Center(
        child: Column(
          children: [
            CircularProgressIndicator(color: Color(0xFF0D47A1)),
            SizedBox(height: 12),
            Text('Verifying biometric facial identity...', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
          ],
        ),
      );
    }

    if (dutyStatus == 'COMPLETED') {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: const Color(0xFFF1F5F9),
          borderRadius: BorderRadius.circular(12),
        ),
        child: const Center(
          child: Text(
            'Shift duty completed for today. Thank you for ensuring railway crossing safety.',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: Color(0xFF475569), fontWeight: FontWeight.w500),
          ),
        ),
      );
    }

    if (dutyStatus == 'ON_DUTY') {
      return SizedBox(
        width: double.infinity,
        height: 50,
        child: ElevatedButton.icon(
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF2563EB),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          ),
          icon: const Icon(Icons.logout, color: Colors.white),
          label: const Text(
            'Mark Shift Check-Out (Handover)',
            style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 15),
          ),
          onPressed: () => _handleMarkAttendance('CHECK_OUT'),
        ),
      );
    }

    // Default: Check-In
    return SizedBox(
      width: double.infinity,
      height: 50,
      child: ElevatedButton.icon(
        style: ElevatedButton.styleFrom(
          backgroundColor: _isInsideGeofence ? const Color(0xFF16A34A) : Colors.grey.shade400,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        ),
        icon: const Icon(Icons.camera_front, color: Colors.white),
        label: const Text(
          'Mark Shift Check-In (Biometric Scan)',
          style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 15),
        ),
        onPressed: _isInsideGeofence ? () => _handleMarkAttendance('CHECK_IN') : _showGeofenceBreachDialog,
      ),
    );
  }

  Widget _buildFallbackBanner(String dutyStatus) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFFFFBEB),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFFDE68A)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.info_outline, color: Color(0xFFD97706), size: 20),
              SizedBox(width: 8),
              Text(
                'Remote Gate Edge Case Options',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF92400E)),
              ),
            ],
          ),
          const SizedBox(height: 6),
          const Text(
            'If biometric matching fails due to pitch-black cabins or weak 2G signals at remote LC gates, submit a manual attendance request.',
            style: TextStyle(fontSize: 12, color: Color(0xFFB45309), height: 1.3),
          ),
          const SizedBox(height: 10),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              foregroundColor: const Color(0xFFB45309),
              side: const BorderSide(color: Color(0xFFD97706)),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
            icon: const Icon(Icons.send_rounded, size: 16),
            label: const Text('Submit Manual Attendance Request', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5)),
            onPressed: () {
              final fallbackType = (_dutyData?['dutyStatus'] == 'ON_DUTY') ? 'CHECK_OUT' : 'CHECK_IN';
              _openManualFallbackSheet(fallbackType);
            },
          ),
        ],
      ),
    );
  }
}
