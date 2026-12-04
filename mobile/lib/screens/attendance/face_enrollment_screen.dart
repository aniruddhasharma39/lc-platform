import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import '../../config.dart';
import '../../services/api_client.dart';
import 'live_face_camera_screen.dart';

class FaceEnrollmentScreen extends StatefulWidget {
  final Map<String, dynamic> user;
  final String token;
  final VoidCallback? onEnrollmentComplete;

  const FaceEnrollmentScreen({
    super.key,
    required this.user,
    required this.token,
    this.onEnrollmentComplete,
  });

  @override
  State<FaceEnrollmentScreen> createState() => _FaceEnrollmentScreenState();
}

class _FaceEnrollmentScreenState extends State<FaceEnrollmentScreen> {
  bool _isLoading = false;
  bool _isCheckingStatus = true;
  bool _isEnrolled = false;
  String? _enrolledAt;
  double? _enrollConfidence;
  String? _faceId;
  String? _photoUrl;

  XFile? _capturedImage;
  bool _screenFlashEnabled = false;

  @override
  void initState() {
    super.initState();
    _fetchEnrollmentStatus();
  }

  Future<void> _fetchEnrollmentStatus() async {
    setState(() => _isCheckingStatus = true);
    try {
      final res = await ApiClient.instance.get(
        '$baseUrl/attendance/enrollment-status',
        fallbackToken: widget.token,
      );

      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (!mounted) return;
        setState(() {
          _isEnrolled = data['isFaceEnrolled'] == true;
          _enrolledAt = data['faceEnrolledAt'];
          _enrollConfidence = data['faceEnrollConfidence'] != null
              ? (data['faceEnrollConfidence'] as num).toDouble()
              : null;
          _faceId = data['faceId'];
          _photoUrl = data['faceImageKey'];
        });
      }
    } catch (e) {
      debugPrint('Error fetching face enrollment status: $e');
    } finally {
      if (mounted) setState(() => _isCheckingStatus = false);
    }
  }

  Future<void> _captureSelfie() async {
    try {
      final XFile? photo = await Navigator.push<XFile?>(
        context,
        MaterialPageRoute(
          builder: (_) => const LiveFaceCameraScreen(
            title: 'Enrollment Selfie Capture',
            subtitle: 'Align your face inside the oval frame',
          ),
        ),
      );

      if (photo != null && mounted) {
        setState(() {
          _capturedImage = photo;
        });
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Camera error: $e'), backgroundColor: Colors.red),
        );
      }
    }
  }

  Future<void> _submitEnrollment() async {
    if (_capturedImage == null) return;

    setState(() => _isLoading = true);
    try {
      final uri = Uri.parse('$baseUrl/attendance/enroll-face');
      final request = http.MultipartRequest('POST', uri);
      request.headers['Authorization'] = 'Bearer ${widget.token}';

      request.files.add(
        await http.MultipartFile.fromPath('image', _capturedImage!.path),
      );

      final streamedResponse = await request.send();
      final response = await http.Response.fromStream(streamedResponse);

      if (!mounted) return;

      if (response.statusCode >= 200 && response.statusCode < 300) {
        final data = json.decode(response.body);
        final confidence = data['confidence'] ?? 99.0;

        await _showSuccessDialog(confidence);
        if (!mounted) return;
        widget.onEnrollmentComplete?.call();
        await _fetchEnrollmentStatus();
      } else {
        final errorData = json.decode(response.body);
        final errorMsg = errorData['error'] ?? 'Facial indexing failed. Please try again.';
        _showErrorDialog(errorMsg);
      }
    } catch (e) {
      if (mounted) {
        _showErrorDialog('Network connection error: $e');
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _showSuccessDialog(dynamic confidence) async {
    return showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Row(
          children: [
            Icon(Icons.check_circle, color: Color(0xFF2E7D32), size: 28),
            SizedBox(width: 10),
            Text('Face Saved', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
          ],
        ),
        content: const Text(
          'Your face is registered for attendance.',
          style: TextStyle(fontSize: 14, color: Colors.black87),
        ),
        actions: [
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF0D47A1),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
            onPressed: () {
              Navigator.pop(ctx);
              if (mounted) Navigator.pop(context, true);
            },
            child: const Text('Done', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  void _showErrorDialog(String message) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Row(
          children: [
            Icon(Icons.error_outline, color: Colors.red, size: 26),
            SizedBox(width: 8),
            Text('Registration Notice', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
          ],
        ),
        content: Text(message, style: const TextStyle(fontSize: 14, color: Colors.black87)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Try Again'),
          ),
        ],
      ),
    );
  }

  void _showReenrollmentRequestSheet() {
    final reasonController = TextEditingController();
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => Padding(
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
            const Text(
              'Request Face Update',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Color(0xFF0D47A1)),
            ),
            const SizedBox(height: 8),
            const Text(
              'Enter a short reason to request a face photo update from your PWI / CPWI.',
              style: TextStyle(fontSize: 13, color: Colors.black87),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: reasonController,
              maxLines: 3,
              decoration: const InputDecoration(
                hintText: 'Enter reason...',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF0D47A1),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                ),
                onPressed: () async {
                  final reason = reasonController.text.trim();
                  if (reason.length < 5) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Please enter a short reason')),
                    );
                    return;
                  }
                  Navigator.pop(ctx);
                  await _submitReenrollmentRequest(reason);
                },
                child: const Text('Send Request', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _submitReenrollmentRequest(String reason) async {
    setState(() => _isLoading = true);
    try {
      final res = await http.post(
        Uri.parse('$baseUrl/attendance/request-reenrollment'),
        headers: {
          'Authorization': 'Bearer ${widget.token}',
          'Content-Type': 'application/json',
        },
        body: json.encode({'reason': reason}),
      );

      if (!mounted) return;

      if (res.statusCode >= 200 && res.statusCode < 300) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Re-enrollment request submitted to supervisor!'),
            backgroundColor: Color(0xFF2E7D32),
          ),
        );
      } else {
        final data = json.decode(res.body);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(data['error'] ?? 'Submission failed'), backgroundColor: Colors.red),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $e'), backgroundColor: Colors.red),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_isCheckingStatus) {
      return Scaffold(
        appBar: AppBar(title: const Text('Facial Registration')),
        body: const Center(child: CircularProgressIndicator()),
      );
    }

    // If already enrolled, show profile view with re-enrollment option
    if (_isEnrolled) {
      return _buildEnrolledProfileView();
    }

    // Active Enrollment Flow
    return Scaffold(
      backgroundColor: _screenFlashEnabled ? Colors.white : const Color(0xFFF8FAFC),
      appBar: AppBar(
        title: const Text('Face Registration', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
        backgroundColor: const Color(0xFF0D47A1),
        foregroundColor: Colors.white,
        actions: [
          IconButton(
            tooltip: 'Screen Light',
            icon: Icon(
              _screenFlashEnabled ? Icons.flashlight_on : Icons.flashlight_off,
              color: _screenFlashEnabled ? Colors.amber : Colors.white70,
            ),
            onPressed: () {
              setState(() => _screenFlashEnabled = !_screenFlashEnabled);
            },
          ),
        ],
      ),
      body: Column(
        children: [
          // Clean Light Staff Strip
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            color: Colors.white,
            child: Row(
              children: [
                CircleAvatar(
                  backgroundColor: const Color(0xFF0D47A1),
                  radius: 18,
                  child: Text(
                    (widget.user['fullName'] ?? 'U')[0].toUpperCase(),
                    style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        widget.user['fullName'] ?? 'Railway Staff',
                        style: const TextStyle(color: Color(0xFF0F172A), fontSize: 14, fontWeight: FontWeight.bold),
                      ),
                      Text(
                        '${widget.user['designation'] ?? 'Gateman'}',
                        style: const TextStyle(color: Color(0xFF64748B), fontSize: 12),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),

          // Center Photo Preview Area
          Expanded(
            child: Stack(
              alignment: Alignment.center,
              children: [
                Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Container(
                        width: 220,
                        height: 220,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: Colors.white,
                          border: Border.all(
                            color: _capturedImage != null ? const Color(0xFF16A34A) : const Color(0xFFCBD5E1),
                            width: 3,
                          ),
                          boxShadow: [
                            BoxShadow(color: Colors.black.withValues(alpha: 0.06), blurRadius: 12, offset: const Offset(0, 4)),
                          ],
                        ),
                        child: ClipOval(
                          child: _capturedImage != null
                              ? Image.file(File(_capturedImage!.path), fit: BoxFit.cover)
                              : const Icon(Icons.face_rounded, size: 88, color: Color(0xFF94A3B8)),
                        ),
                      ),
                      const SizedBox(height: 20),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 32),
                        child: Text(
                          _capturedImage != null
                              ? 'Check your photo and tap Save Photo'
                              : 'Take a clear front-facing photo in good light',
                          textAlign: TextAlign.center,
                          style: const TextStyle(color: Color(0xFF475569), fontSize: 14, fontWeight: FontWeight.w500),
                        ),
                      ),
                    ],
                  ),
                ),
                if (_isLoading)
                  Container(
                    color: Colors.black45,
                    child: const Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          CircularProgressIndicator(color: Colors.white),
                          SizedBox(height: 14),
                          Text('Saving photo...', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),

          // Bottom Control Bar
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: Colors.white,
              boxShadow: [
                BoxShadow(color: Colors.black.withValues(alpha: 0.06), blurRadius: 10, offset: const Offset(0, -3)),
              ],
            ),
            child: SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceAround,
                    children: [
                      _buildInstructionPill(Icons.wb_sunny_outlined, 'Good Light'),
                      _buildInstructionPill(Icons.remove_red_eye_outlined, 'Eyes Open'),
                      _buildInstructionPill(Icons.no_accounts_outlined, 'No Glasses'),
                    ],
                  ),
                  const SizedBox(height: 14),
                  if (_capturedImage == null)
                    SizedBox(
                      width: double.infinity,
                      height: 48,
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF0D47A1),
                          foregroundColor: Colors.white,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                        icon: const Icon(Icons.camera_alt_outlined),
                        label: const Text('Take Photo', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                        onPressed: _isLoading ? null : _captureSelfie,
                      ),
                    )
                  else
                    Row(
                      children: [
                        Expanded(
                          flex: 1,
                          child: OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              foregroundColor: const Color(0xFF0F172A),
                              side: const BorderSide(color: Color(0xFFCBD5E1)),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                              padding: const EdgeInsets.symmetric(vertical: 12),
                            ),
                            icon: const Icon(Icons.refresh, size: 18),
                            label: const Text('Retake'),
                            onPressed: _isLoading ? null : _captureSelfie,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          flex: 2,
                          child: ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF16A34A),
                              foregroundColor: Colors.white,
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                              padding: const EdgeInsets.symmetric(vertical: 12),
                            ),
                            icon: const Icon(Icons.check),
                            label: const Text('Save Photo', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
                            onPressed: _isLoading ? null : _submitEnrollment,
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInstructionPill(IconData icon, String text) {
    return Row(
      children: [
        Icon(icon, size: 14, color: const Color(0xFF64748B)),
        const SizedBox(width: 4),
        Text(text, style: const TextStyle(color: Color(0xFF64748B), fontSize: 11.5)),
      ],
    );
  }

  Widget _buildEnrolledProfileView() {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Face Registration', style: TextStyle(fontWeight: FontWeight.bold)),
        backgroundColor: const Color(0xFF0D47A1),
        foregroundColor: Colors.white,
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          children: [
            // Status Card
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: const Color(0xFFE8F5E9),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: const Color(0xFF81C784), width: 1.5),
              ),
              child: Column(
                children: [
                  if (_photoUrl != null && _photoUrl!.startsWith('http')) ...[
                    Stack(
                      alignment: Alignment.bottomRight,
                      children: [
                        CircleAvatar(
                          radius: 46,
                          backgroundColor: const Color(0xFF2E7D32),
                          child: CircleAvatar(
                            radius: 43,
                            backgroundImage: NetworkImage(_photoUrl!),
                            backgroundColor: Colors.white,
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.all(4),
                          decoration: const BoxDecoration(
                            color: Color(0xFF2E7D32),
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(Icons.check, color: Colors.white, size: 16),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                  ] else ...[
                    const Icon(Icons.verified_user, color: Color(0xFF2E7D32), size: 56),
                    const SizedBox(height: 10),
                  ],
                  const Text(
                    'Face Registered',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Color(0xFF1B5E20)),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    'Biometric Feature Profile Verified',
                    style: TextStyle(fontSize: 13, color: Color(0xFF388E3C)),
                  ),
                  const Divider(height: 24),
                  _buildDetailRow('Employee Name', widget.user['fullName'] ?? 'N/A'),
                  _buildDetailRow('Employee ID', widget.user['employeeId'] ?? 'N/A'),
                  _buildDetailRow('Designation', widget.user['designation'] ?? 'Gateman'),
                  _buildDetailRow('Confidence', '${_enrollConfidence ?? 99.0}%'),
                  if (_faceId != null)
                    _buildDetailRow('Biometric Identifier', _faceId!.length > 18 ? '${_faceId!.substring(0, 16)}...' : _faceId!),
                  if (_enrolledAt != null)
                    _buildDetailRow('Enrolled On', _enrolledAt!.split('T')[0]),
                  _buildDetailRow('Profile Lock', 'LOCKED (Tamper-Proof)'),
                ],
              ),
            ),
            const SizedBox(height: 24),

            // Security Policy Card
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: const Color(0xFFF1F5F9),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFCBD5E1)),
              ),
              child: const Row(
                children: [
                  Icon(Icons.shield_outlined, color: Color(0xFF475569), size: 28),
                  SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'Railway Security Rule: Registered facial feature vectors cannot be edited or overwritten by users directly.',
                      style: TextStyle(fontSize: 12.5, color: Color(0xFF334155), height: 1.4),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 28),

            // Re-enrollment Request Button
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: const Color(0xFF0D47A1),
                side: const BorderSide(color: Color(0xFF0D47A1)),
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
              icon: const Icon(Icons.history_edu),
              label: const Text('Request Face Profile Re-Enrollment', style: TextStyle(fontWeight: FontWeight.bold)),
              onPressed: _showReenrollmentRequestSheet,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDetailRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: const TextStyle(fontSize: 13, color: Colors.black54)),
          Text(value, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: Colors.black87)),
        ],
      ),
    );
  }
}
