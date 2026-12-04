import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../config.dart';
import '../main.dart';
import '../utils/app_feedback.dart';

class ProfileScreen extends StatefulWidget {
  final Map<String, dynamic> user;
  const ProfileScreen({super.key, required this.user});

  @override
  State<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends State<ProfileScreen> {
  late Map<String, dynamic> _profile;
  bool _isLoading = false;

  @override
  void initState() {
    super.initState();
    _profile = Map<String, dynamic>.from(widget.user);
    _fetchFreshProfile();
  }

  Future<void> _fetchFreshProfile({bool isManual = false}) async {
    setState(() => _isLoading = true);
    try {
      final prefs = await SharedPreferences.getInstance();
      final token = prefs.getString('token') ?? '';
      final res = await http.get(
        Uri.parse('$baseUrl/auth/me'),
        headers: {'Authorization': 'Bearer $token'},
      );
      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (mounted) {
          setState(() {
            _profile = data;
          });
          if (isManual) {
            AppFeedback.showSuccess(context, 'Profile details refreshed successfully.');
          }
        }
      } else {
        if (mounted && isManual) {
          AppFeedback.showError(context, 'Failed to refresh profile (${res.statusCode}).');
        }
      }
    } catch (_) {
      if (mounted && isManual) {
        AppFeedback.showError(context, 'Unable to refresh profile. Check network connection.');
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  bool _isImageUrl(dynamic val) {
    if (val == null) return false;
    final str = val.toString().trim();
    if (str.startsWith('http://') || str.startsWith('https://')) {
      final lower = str.toLowerCase();
      if (lower.contains('/image/upload/') ||
          lower.endsWith('.png') ||
          lower.endsWith('.jpg') ||
          lower.endsWith('.jpeg') ||
          lower.endsWith('.webp') ||
          lower.endsWith('.gif')) {
        return true;
      }
    }
    return false;
  }

  String _humanizeKey(String key) {
    final cleanKey = key.trim();
    final normalized = cleanKey.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
    if (normalized == 'fullname' || normalized == 'name' || normalized == 'applicantname') return 'Full Name';
    if (normalized == 'mobile' || normalized == 'phone' || normalized == 'mobilenumber' || normalized == 'phonenumber') return 'Mobile Number';
    if (normalized == 'email' || normalized == 'emailaddress') return 'Email Address';
    if (normalized == 'employeeid' || normalized == 'empid') return 'Employee ID';
    if (normalized == 'department' || normalized == 'dept') return 'Department';
    if (normalized == 'gender') return 'Gender';
    if (normalized == 'roleid') return 'Role ID';
    if (cleanKey.startsWith('field_')) {
      final sub = cleanKey.substring(6);
      return sub.length > 6 ? 'Custom Field (${sub.substring(sub.length - 4)})' : 'Custom Field ($sub)';
    }
    final spaced = cleanKey
        .replaceAllMapped(RegExp(r'([A-Z])'), (m) => ' ${m[0]}')
        .replaceAll('_', ' ')
        .trim();
    if (spaced.isEmpty) return key;
    return spaced[0].toUpperCase() + spaced.substring(1);
  }

  void _showImageDialog(String url, String label) {
    showDialog(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.all(16),
        child: Stack(
          alignment: Alignment.topRight,
          children: [
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12)),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(label, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                  const SizedBox(height: 12),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: Image.network(
                      url,
                      fit: BoxFit.contain,
                      loadingBuilder: (c, child, p) => p == null
                          ? child
                          : const Center(child: Padding(padding: EdgeInsets.all(24), child: CircularProgressIndicator())),
                      errorBuilder: (c, e, s) =>
                          const Padding(padding: EdgeInsets.all(24), child: Text('Failed to load image')),
                    ),
                  ),
                ],
              ),
            ),
            Positioned(
              top: 4,
              right: 4,
              child: IconButton(
                icon: const CircleAvatar(
                    backgroundColor: Colors.black54,
                    radius: 14,
                    child: Icon(Icons.close, color: Colors.white, size: 16)),
                onPressed: () => Navigator.pop(ctx),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _showChangePasswordDialog() {
    final currentCtrl = TextEditingController();
    final newCtrl = TextEditingController();
    final confirmCtrl = TextEditingController();
    bool showCurrent = false;
    bool showNew = false;
    bool showConfirm = false;
    bool isSaving = false;
    String? inlineError;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            return AlertDialog(
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
              title: const Row(
                children: [
                  Icon(Icons.lock_reset, color: AppColors.primary),
                  SizedBox(width: 8),
                  Text('Change Password', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
                ],
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (inlineError != null) ...[
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        margin: const EdgeInsets.only(bottom: 12),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFEE2E2),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: const Color(0xFFFCA5A5)),
                        ),
                        child: Text(
                          inlineError!,
                          style: const TextStyle(fontSize: 12, color: Color(0xFFB91C1C), fontWeight: FontWeight.w500),
                        ),
                      ),
                    ],
                    TextField(
                      controller: currentCtrl,
                      obscureText: !showCurrent,
                      decoration: InputDecoration(
                        labelText: 'Current Password',
                        isDense: true,
                        border: const OutlineInputBorder(),
                        suffixIcon: IconButton(
                          icon: Icon(showCurrent ? Icons.visibility_off : Icons.visibility, size: 18),
                          onPressed: () => setDialogState(() => showCurrent = !showCurrent),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: newCtrl,
                      obscureText: !showNew,
                      decoration: InputDecoration(
                        labelText: 'New Password (min 6 chars)',
                        isDense: true,
                        border: const OutlineInputBorder(),
                        suffixIcon: IconButton(
                          icon: Icon(showNew ? Icons.visibility_off : Icons.visibility, size: 18),
                          onPressed: () => setDialogState(() => showNew = !showNew),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: confirmCtrl,
                      obscureText: !showConfirm,
                      decoration: InputDecoration(
                        labelText: 'Confirm New Password',
                        isDense: true,
                        border: const OutlineInputBorder(),
                        suffixIcon: IconButton(
                          icon: Icon(showConfirm ? Icons.visibility_off : Icons.visibility, size: 18),
                          onPressed: () => setDialogState(() => showConfirm = !showConfirm),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: isSaving ? null : () => Navigator.pop(dialogCtx),
                  child: const Text('Cancel'),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.primary,
                    foregroundColor: Colors.white,
                  ),
                  onPressed: isSaving
                      ? null
                      : () async {
                          final cur = currentCtrl.text;
                          final nextPwd = newCtrl.text.trim();
                          final conf = confirmCtrl.text.trim();

                          if (cur.isEmpty) {
                            setDialogState(() => inlineError = 'Please enter your current password.');
                            return;
                          }
                          if (nextPwd.length < 6) {
                            setDialogState(() => inlineError = 'New password must be at least 6 characters.');
                            return;
                          }
                          if (nextPwd != conf) {
                            setDialogState(() => inlineError = 'New password and confirm password do not match.');
                            return;
                          }
                          if (cur == nextPwd) {
                            setDialogState(() => inlineError = 'New password must be different from current password.');
                            return;
                          }

                          setDialogState(() {
                            isSaving = true;
                            inlineError = null;
                          });

                          try {
                            final prefs = await SharedPreferences.getInstance();
                            final token = prefs.getString('token') ?? '';
                            final res = await http.post(
                              Uri.parse('$baseUrl/auth/change-password'),
                              headers: {
                                'Authorization': 'Bearer $token',
                                'Content-Type': 'application/json',
                              },
                              body: json.encode({
                                'currentPassword': cur,
                                'newPassword': nextPwd,
                              }),
                            );
                            final data = json.decode(res.body);
                            if (res.statusCode == 200) {
                              if (dialogCtx.mounted) Navigator.pop(dialogCtx);
                              if (mounted) {
                                AppFeedback.showSuccess(
                                  context,
                                  (data is Map && data['message'] != null)
                                      ? data['message'].toString()
                                      : 'Password updated successfully.',
                                );
                              }
                            } else {
                              setDialogState(() {
                                isSaving = false;
                                inlineError = (data is Map && data['error'] != null)
                                    ? data['error'].toString()
                                    : 'Failed to update password (${res.statusCode}).';
                              });
                            }
                          } catch (_) {
                            setDialogState(() {
                              isSaving = false;
                              inlineError = 'Network error. Please check your connection.';
                            });
                          }
                        },
                  child: isSaving
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                        )
                      : const Text('Update Password'),
                ),
              ],
            );
          },
        );
      },
    ).whenComplete(() {
      currentCtrl.dispose();
      newCtrl.dispose();
      confirmCtrl.dispose();
    });
  }

  bool get _isSafetyFieldStaff {
    final roleStr = (_profile['role'] ?? '').toString().toLowerCase();
    final desigStr = (_profile['designation'] ?? '').toString().toLowerCase();
    return roleStr.contains('gateman') ||
        roleStr.contains('restkeeper') ||
        desigStr.contains('gateman') ||
        desigStr.contains('restkeeper');
  }

  DateTime? _parseDate(dynamic val) {
    if (val == null) return null;
    final s = val.toString().trim();
    if (s.isEmpty || s == 'null') return null;
    return DateTime.tryParse(s);
  }

  String _formatDateLabel(dynamic val) {
    final dt = _parseDate(val);
    if (dt == null) return 'Not Set';
    final d = dt.toLocal();
    return '${d.day.toString().padLeft(2, '0')}-${d.month.toString().padLeft(2, '0')}-${d.year}';
  }

  String _toIsoDate(DateTime dt) {
    return '${dt.year.toString().padLeft(4, '0')}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
  }

  Widget _buildQualificationBadge(String status) {
    Color bg;
    Color fg;
    String label;
    switch (status.toUpperCase()) {
      case 'VALID':
        bg = const Color(0xFFDCFCE7);
        fg = const Color(0xFF15803D);
        label = 'VALID';
        break;
      case 'DUE_SOON':
        bg = const Color(0xFFFEF3C7);
        fg = const Color(0xFFB45309);
        label = 'DUE SOON';
        break;
      case 'EXPIRED':
        bg = const Color(0xFFFEE2E2);
        fg = const Color(0xFFB91C1C);
        label = 'EXPIRED';
        break;
      default:
        bg = const Color(0xFFF1F5F9);
        fg = const Color(0xFF475569);
        label = 'NOT SET';
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(12)),
      child: Text(label, style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.bold, color: fg)),
    );
  }

  Future<void> _showEditQualificationsDialog() async {
    DateTime? pmeDate = _parseDate(_profile['pmeDate']);
    DateTime? pmeExpiry = _parseDate(_profile['pmeExpiryDate']);
    DateTime? rcDate = _parseDate(_profile['rcDate']);
    DateTime? rcExpiry = _parseDate(_profile['rcExpiryDate']);
    final pmeCertCtrl = TextEditingController(text: (_profile['pmeCertificateNo'] ?? '').toString());
    final rcInstCtrl = TextEditingController(text: (_profile['rcInstitute'] ?? '').toString());
    bool isSaving = false;
    String? inlineError;

    Future<void> pickDate({
      required BuildContext dialogCtx,
      required DateTime? initial,
      required void Function(DateTime) onPicked,
      required void Function(void Function()) setDialogState,
    }) async {
      final now = DateTime.now();
      final picked = await showDatePicker(
        context: dialogCtx,
        initialDate: initial ?? now,
        firstDate: DateTime(1990),
        lastDate: DateTime(now.year + 25),
      );
      if (picked != null) {
        setDialogState(() {
          onPicked(picked);
          inlineError = null;
        });
      }
    }

    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            Widget dateTile(String label, DateTime? value, VoidCallback onTap) {
              return InkWell(
                onTap: isSaving ? null : onTap,
                borderRadius: BorderRadius.circular(8),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    border: Border.all(color: Colors.grey.shade400),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(label, style: TextStyle(fontSize: 11, color: Colors.grey.shade600)),
                          const SizedBox(height: 2),
                          Text(
                            value == null ? 'Select date' : _formatDateLabel(value.toIso8601String()),
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: value == null ? FontWeight.normal : FontWeight.w600,
                              color: value == null ? Colors.grey.shade500 : const Color(0xFF0F172A),
                            ),
                          ),
                        ],
                      ),
                      const Icon(Icons.calendar_today_outlined, size: 18, color: AppColors.primary),
                    ],
                  ),
                ),
              );
            }

            return AlertDialog(
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
              title: const Text('Update PME & RC', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('PME (Periodical Medical Exam)', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: AppColors.primary)),
                    const SizedBox(height: 8),
                    dateTile('PME Date', pmeDate, () => pickDate(dialogCtx: ctx, initial: pmeDate, onPicked: (d) => pmeDate = d, setDialogState: setDialogState)),
                    const SizedBox(height: 8),
                    dateTile('PME Expiry Date', pmeExpiry, () => pickDate(dialogCtx: ctx, initial: pmeExpiry, onPicked: (d) => pmeExpiry = d, setDialogState: setDialogState)),
                    const SizedBox(height: 8),
                    TextField(
                      controller: pmeCertCtrl,
                      decoration: InputDecoration(
                        labelText: 'PME Certificate / Memo No. (Optional)',
                        isDense: true,
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                      ),
                    ),
                    const SizedBox(height: 14),
                    const Text('RC (Refresher Course)', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: AppColors.primary)),
                    const SizedBox(height: 8),
                    dateTile('RC Date', rcDate, () => pickDate(dialogCtx: ctx, initial: rcDate, onPicked: (d) => rcDate = d, setDialogState: setDialogState)),
                    const SizedBox(height: 8),
                    dateTile('RC Expiry Date', rcExpiry, () => pickDate(dialogCtx: ctx, initial: rcExpiry, onPicked: (d) => rcExpiry = d, setDialogState: setDialogState)),
                    const SizedBox(height: 8),
                    TextField(
                      controller: rcInstCtrl,
                      decoration: InputDecoration(
                        labelText: 'Training Institute (Optional)',
                        isDense: true,
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                      ),
                    ),
                    if (inlineError != null) ...[
                      const SizedBox(height: 10),
                      Text(inlineError!, style: const TextStyle(fontSize: 12, color: Colors.red)),
                    ],
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: isSaving ? null : () => Navigator.pop(dialogCtx),
                  child: const Text('Cancel'),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(backgroundColor: AppColors.primary, foregroundColor: Colors.white),
                  onPressed: isSaving
                      ? null
                      : () async {
                          if (pmeDate != null && pmeExpiry != null && pmeExpiry!.isBefore(pmeDate!)) {
                            setDialogState(() => inlineError = 'PME Expiry Date cannot be before PME Date.');
                            return;
                          }
                          if (rcDate != null && rcExpiry != null && rcExpiry!.isBefore(rcDate!)) {
                            setDialogState(() => inlineError = 'RC Expiry Date cannot be before RC Date.');
                            return;
                          }
                          setDialogState(() {
                            isSaving = true;
                            inlineError = null;
                          });
                          try {
                            final prefs = await SharedPreferences.getInstance();
                            final token = prefs.getString('token') ?? '';
                            final res = await http.patch(
                              Uri.parse('$baseUrl/auth/me/qualifications'),
                              headers: {
                                'Authorization': 'Bearer $token',
                                'Content-Type': 'application/json',
                              },
                              body: json.encode({
                                'pmeDate': pmeDate != null ? _toIsoDate(pmeDate!) : null,
                                'pmeExpiryDate': pmeExpiry != null ? _toIsoDate(pmeExpiry!) : null,
                                'pmeCertificateNo': pmeCertCtrl.text.trim(),
                                'rcDate': rcDate != null ? _toIsoDate(rcDate!) : null,
                                'rcExpiryDate': rcExpiry != null ? _toIsoDate(rcExpiry!) : null,
                                'rcInstitute': rcInstCtrl.text.trim(),
                              }),
                            );
                            final data = json.decode(res.body);
                            if (res.statusCode == 200) {
                              if (dialogCtx.mounted) Navigator.pop(dialogCtx);
                              if (mounted) {
                                setState(() {
                                  _profile['pmeDate'] = data['pmeDate'];
                                  _profile['pmeExpiryDate'] = data['pmeExpiryDate'];
                                  _profile['pmeCertificateNo'] = data['pmeCertificateNo'];
                                  _profile['pmeStatus'] = data['pmeStatus'];
                                  _profile['rcDate'] = data['rcDate'];
                                  _profile['rcExpiryDate'] = data['rcExpiryDate'];
                                  _profile['rcInstitute'] = data['rcInstitute'];
                                  _profile['rcStatus'] = data['rcStatus'];
                                });
                                AppFeedback.showSuccess(context, 'PME & RC details updated.');
                              }
                            } else {
                              setDialogState(() {
                                isSaving = false;
                                inlineError = (data is Map && data['error'] != null)
                                    ? data['error'].toString()
                                    : 'Failed to update (${res.statusCode}).';
                              });
                            }
                          } catch (_) {
                            setDialogState(() {
                              isSaving = false;
                              inlineError = 'Network error. Please try again.';
                            });
                          }
                        },
                  child: Text(isSaving ? 'Saving...' : 'Save'),
                ),
              ],
            );
          },
        );
      },
    ).whenComplete(() {
      pmeCertCtrl.dispose();
      rcInstCtrl.dispose();
    });
  }

  @override
  Widget build(BuildContext context) {
    final fullName = _profile['fullName'] ?? 'User';
    final roleName = _profile['role'] ?? 'Member';
    final email = _profile['email'] ?? 'N/A';
    final mobile = _profile['mobile'] ?? 'N/A';
    final empId = _profile['employeeId'] ?? 'N/A';
    final department = _profile['department'] ?? 'N/A';
    final status = _profile['status'] ?? 'APPROVED';
    final initials = fullName.length >= 2 ? fullName.substring(0, 2).toUpperCase() : 'U';

    Map<String, dynamic> metadata = {};
    try {
      if (_profile['metadata'] != null) {
        if (_profile['metadata'] is Map) {
          metadata = Map<String, dynamic>.from(_profile['metadata']);
        } else if (_profile['metadata'] is String) {
          metadata = json.decode(_profile['metadata']);
        }
      }
    } catch (_) {}

    final coreExclude = {
      'fullname', 'name', 'applicantname',
      'mobile', 'mobilenumber', 'phone', 'phonenumber',
      'email', 'emailaddress',
      'employeeid', 'empid',
      'department', 'dept',
      'role', 'roleid', 'password', 'status', 'id',
      // Internal system fields & confirmations
      'stationid', 'station', 'gateids', 'gateid',
      'declarationconfirmed', 'declaration', 'confirm', 'agreed', 'terms',
      'idcard', 'form'
    };
    final customEntries = metadata.entries.where((e) {
      final normK = e.key.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
      if (normK.contains('password') || coreExclude.contains(normK)) return false;
      final valStr = e.value?.toString().trim() ?? '';
      if (valStr.isEmpty || valStr == 'null' || valStr == '[]') return false;
      if (e.value is List && (e.value as List).isEmpty) return false;
      return true;
    }).toList();

    return Scaffold(
      backgroundColor: const Color(0xFFF5F7FA),
      appBar: AppBar(
        title: const Text('Profile Settings', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
        actions: [
          if (_isLoading)
            const Padding(
              padding: EdgeInsets.all(16),
              child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
            )
          else
            IconButton(
              icon: const Icon(Icons.refresh),
              tooltip: 'Refresh Profile',
              onPressed: () => _fetchFreshProfile(isManual: true),
            ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () => _fetchFreshProfile(isManual: true),
        child: SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
          child: Column(
            children: [
              // Top Hero Card
              Card(
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                  side: BorderSide(color: Colors.grey.shade300),
                ),
                color: Colors.white,
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    children: [
                      CircleAvatar(
                        radius: 36,
                        backgroundColor: AppColors.primary,
                        child: Text(
                          initials,
                          style: const TextStyle(fontSize: 26, fontWeight: FontWeight.bold, color: Colors.white),
                        ),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        fullName,
                        style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold, color: Colors.black87),
                      ),
                      const SizedBox(height: 6),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                            decoration: BoxDecoration(
                              color: AppColors.secondary.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Text(
                              roleName,
                              style: const TextStyle(
                                color: AppColors.secondary,
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          if (roleName.toLowerCase() != 'developer' && roleName.toLowerCase() != 'system admin') ...[
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                              decoration: BoxDecoration(
                                color: AppColors.success.withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Text(
                                status,
                                style: const TextStyle(
                                  color: AppColors.success,
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),

              // Account Information Section
              Card(
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                  side: BorderSide(color: Colors.grey.shade300),
                ),
                color: Colors.white,
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.badge_outlined, color: AppColors.primary, size: 20),
                          const SizedBox(width: 8),
                          const Text(
                            'Account Details',
                            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: AppColors.primary),
                          ),

                        ],
                      ),
                      const Divider(height: 24),
                      _buildInfoTile('Full Name', fullName, Icons.person),
                      _buildInfoTile('Employee ID', empId, Icons.badge),
                      _buildInfoTile('Department', department, Icons.business),
                      _buildInfoTile('Mobile Number', mobile, Icons.phone),
                      _buildInfoTile('Email Address', email, Icons.email),
                      _buildInfoTile('Assigned Role', roleName, Icons.security),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),

              if (customEntries.isNotEmpty && roleName.toLowerCase() != 'developer' && roleName.toLowerCase() != 'system admin') ...[
                // Registration Metadata Section
              Card(
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                  side: BorderSide(color: Colors.grey.shade300),
                ),
                color: Colors.white,
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.assignment_outlined, color: AppColors.secondary, size: 20),
                          const SizedBox(width: 8),
                          const Text(
                            'Registration Form Submissions',
                            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: AppColors.secondary),
                          ),
                        ],
                      ),
                      const Divider(height: 24),
                      if (customEntries.isEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 8),
                          child: Text(
                            'No additional custom registration fields submitted.',
                            style: TextStyle(color: Colors.grey, fontSize: 13, fontStyle: FontStyle.italic),
                          ),
                        )
                      else
                        ...customEntries.map((entry) {
                          final label = _humanizeKey(entry.key);
                          final isImg = _isImageUrl(entry.value);

                          return Padding(
                            padding: const EdgeInsets.only(bottom: 14),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  flex: 2,
                                  child: Text(
                                    label,
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                      color: Colors.grey.shade700,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  flex: 3,
                                  child: isImg
                                      ? Align(
                                          alignment: Alignment.centerLeft,
                                          child: InkWell(
                                            onTap: () => _showImageDialog(entry.value.toString(), label),
                                            child: Container(
                                              height: 60,
                                              width: 90,
                                              decoration: BoxDecoration(
                                                borderRadius: BorderRadius.circular(8),
                                                border: Border.all(color: Colors.grey.shade300),
                                              ),
                                              clipBehavior: Clip.antiAlias,
                                              child: Stack(
                                                alignment: Alignment.center,
                                                children: [
                                                  Image.network(
                                                    entry.value.toString(),
                                                    fit: BoxFit.cover,
                                                    width: double.infinity,
                                                    height: double.infinity,
                                                    errorBuilder: (_, _, _) => const Center(
                                                        child: Icon(Icons.broken_image, size: 20, color: Colors.grey)),
                                                  ),
                                                  Positioned(
                                                    bottom: 2,
                                                    right: 2,
                                                    child: Container(
                                                      padding: const EdgeInsets.all(2),
                                                      decoration: BoxDecoration(
                                                          color: Colors.black54, borderRadius: BorderRadius.circular(4)),
                                                      child: const Icon(Icons.zoom_in, color: Colors.white, size: 12),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        )
                                      : Text(
                                          entry.value.toString(),
                                          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
                                        ),
                                ),
                              ],
                            ),
                          );
                        }),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 20),
            ],
              if (_isSafetyFieldStaff) ...[
                Card(
                  elevation: 0,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                    side: BorderSide(color: Colors.grey.shade300),
                  ),
                  color: Colors.white,
                  child: Padding(
                    padding: const EdgeInsets.all(18),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const Expanded(
                              child: Row(
                                children: [
                                  Icon(Icons.medical_services_outlined, color: AppColors.primary, size: 20),
                                  SizedBox(width: 8),
                                  Flexible(
                                    child: Text(
                                      'PME & RC Qualifications',
                                      style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.bold, color: AppColors.primary),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            TextButton.icon(
                              onPressed: _showEditQualificationsDialog,
                              icon: const Icon(Icons.edit_outlined, size: 16),
                              label: const Text('Update', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5)),
                            ),
                          ],
                        ),
                        const Divider(height: 20),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const Text('PME (Medical)', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                            _buildQualificationBadge((_profile['pmeStatus'] ?? 'NOT_SET').toString()),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Exam: ${_formatDateLabel(_profile['pmeDate'])}  •  Expiry: ${_formatDateLabel(_profile['pmeExpiryDate'])}'
                          '${(_profile['pmeCertificateNo'] ?? '').toString().trim().isNotEmpty ? '  •  Memo: ${_profile['pmeCertificateNo']}' : ''}',
                          style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
                        ),
                        const SizedBox(height: 12),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const Text('RC (Refresher Course)', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                            _buildQualificationBadge((_profile['rcStatus'] ?? 'NOT_SET').toString()),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Course: ${_formatDateLabel(_profile['rcDate'])}  •  Expiry: ${_formatDateLabel(_profile['rcExpiryDate'])}'
                          '${(_profile['rcInstitute'] ?? '').toString().trim().isNotEmpty ? '  •  ${_profile['rcInstitute']}' : ''}',
                          style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 20),
              ],
              // Account Security / Change Password Card (Always visible)
              Card(
                elevation: 1,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: AppColors.primary.withValues(alpha: 0.1),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: const Icon(Icons.lock_reset, color: AppColors.primary, size: 22),
                      ),
                      const SizedBox(width: 12),
                      const Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Account Security',
                              style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: AppColors.primary),
                            ),
                            SizedBox(height: 2),
                            Text(
                              'Update your login password anytime',
                              style: TextStyle(fontSize: 12, color: Colors.black54),
                            ),
                          ],
                        ),
                      ),
                      ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.primary,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                        ),
                        onPressed: _showChangePasswordDialog,
                        child: const Text('Change Password', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold)),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 24),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildInfoTile(String title, String value, IconData icon) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: Colors.grey.shade500),
          const SizedBox(width: 10),
          Expanded(
            flex: 2,
            child: Text(
              title,
              style: TextStyle(fontSize: 13, color: Colors.grey.shade600, fontWeight: FontWeight.w500),
            ),
          ),
          Expanded(
            flex: 3,
            child: Text(
              value,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: Colors.black87),
            ),
          ),
        ],
      ),
    );
  }
}
