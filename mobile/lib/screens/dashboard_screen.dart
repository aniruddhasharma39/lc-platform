import 'dart:async';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:convert';
import '../config.dart';
import '../main.dart';
import 'roles_screen.dart';
import 'branding_screen.dart';
import 'registration_builder_screen.dart';
import 'cluster/cluster_main_screen.dart';
import 'profile_screen.dart';
import 'duty_roster_screen.dart';
import 'attendance/face_enrollment_screen.dart';
import 'attendance/shift_attendance_screen.dart';
import 'attendance/supervisor_attendance_screen.dart';

import 'device_registry/device_registry_screen.dart';
import 'lc_gates/lc_gates_screen.dart';
import 'reports/reports_screen.dart';
import 'cluster/full_screen_map_screen.dart';
import '../services/home_cache_service.dart';
import '../services/lc_gates_cache_service.dart';
import '../services/reports_cache_service.dart';
import '../utils/app_feedback.dart';
import '../utils/user_utils.dart';

class DashboardScreen extends StatefulWidget {
  final Map<String, dynamic> user;
  final VoidCallback onLogout;
  const DashboardScreen({super.key, required this.user, required this.onLogout});

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

const List<String> _canonicalModuleOrder = [
  'lc-gates',
  'reports',
  'cluster',
  'devices',
  'device-registry',
  'manage-users',
  'registration',
  'roles',
  'branding',
];

const List<Map<String, String>> _defaultModules = [
  {'name': 'My Gates', 'slug': 'lc-gates'},
  {'name': 'Reports', 'slug': 'reports'},
  {'name': 'Gate Management', 'slug': 'cluster'},
  {'name': 'Device Registry', 'slug': 'devices'},
  {'name': 'Manage Users', 'slug': 'manage-users'},
  {'name': 'Registration Builder', 'slug': 'registration'},
  {'name': 'Roles', 'slug': 'roles'},
  {'name': 'Branding', 'slug': 'branding'},
];

String _getModuleTitle(dynamic m) {
  final slug = (m['slug'] ?? '').toString();
  switch (slug) {
    case 'lc-gates':
      return 'My Gates';
    case 'reports':
      return 'Reports';
    case 'branding':
      return 'Branding';
    case 'cluster':
      return 'Gate Management';
    case 'devices':
    case 'device-registry':
      return 'Device Registry';
    case 'manage-users':
      return 'Manage Users';
    case 'registration':
      return 'Registration Builder';
    case 'roles':
      return 'Roles';
    default:
      final name = (m['name'] ?? '').toString();
      return name.isNotEmpty ? name : slug;
  }
}

List<dynamic> _sortModules(List<dynamic> rawModules) {
  final list = List<dynamic>.from(rawModules);
  list.sort((a, b) {
    final slugA = (a['slug'] ?? '').toString();
    final slugB = (b['slug'] ?? '').toString();
    int idxA = _canonicalModuleOrder.indexOf(slugA);
    int idxB = _canonicalModuleOrder.indexOf(slugB);
    if (idxA == -1) idxA = 999;
    if (idxB == -1) idxB = 999;
    if (idxA != idxB) return idxA.compareTo(idxB);
    return _getModuleTitle(a).compareTo(_getModuleTitle(b));
  });
  return list;
}

class _DashboardScreenState extends State<DashboardScreen> {
  final List<String> _viewHistory = [];
  List<dynamic> _users = [];
  List<dynamic> _roles = [];
  List<dynamic> _systemModules = _sortModules(_defaultModules);
  bool _isLoading = false;
  String _currentView = 'home';
  String _appName = 'LC Platform';
  Map<String, dynamic>? _dashboardSummary;
  bool _loadingSummary = true;
  DateTime? _lastSyncedAt;
  bool _isSyncing = false;
  int? _targetGateId;
  String? _targetGateTab;
  int? _activeGateId;
  bool _isFaceEnrolled = true;

  String get _userId => resolveCurrentUserId(user: widget.user);

  // Manage Users Search & Filter State
  final _userSearchCtrl = TextEditingController();
  String _userSearchQuery = '';
  String _userStatusFilter = 'ALL';
  String _userDepartmentFilter = 'ALL';
  List<dynamic> _allGates = [];
  List<dynamic> _allStations = [];
  final Map<int, int> _pendingRoleSelections = {};
  final Map<int, String> _requestApprovalStates = {}; // 'PENDING' | 'APPROVING' | 'APPROVED' | 'REJECTING'

  static const Map<String, int> _roleSeniority = {
    // Zonal Level (Apex Executives)
    'general manager': 0,
    'gm': 0,
    'principal chief engineer': 5,
    'principle chief engineer': 5,
    'pce': 5,

    // Engineering Department (Top-down Railway Seniority Order)
    'senior den': 10,
    'den': 20,
    'aden': 30,
    'cpwi': 40,
    'pwi': 50,
    'engineering supervisor': 50,
    'restkeeper': 60,
    'gateman': 70,

    // Operating Department
    'senior dom': 110,
    'dom': 120,
    'adom/aom': 130,
    'adom': 130,
    'aom': 130,
    'station master': 140,

    // Developer / Apex
    'developer': 1,
  };

  static String _getDepartmentForRole(String roleName) {
    final rn = roleName.trim().toLowerCase();
    if (rn == 'developer') return 'ADMIN';
    if (rn.contains('chief engineer') || rn == 'pce' || rn.contains('den') || rn.contains('cpwi') || rn.contains('pwi') || rn.contains('engineering') || rn.contains('restkeeper') || rn.contains('gateman')) {
      return 'ENGINEERING';
    }
    if (rn.contains('general manager') || rn == 'gm' || rn.contains('dom') || rn.contains('operating') || rn.contains('station master') || rn.contains('traffic')) {
      return 'OPERATING';
    }
    return 'OTHER';
  }

  String _cleanLcNumber(dynamic gateObjOrStr) {
    if (gateObjOrStr == null) return '';
    String raw = '';
    if (gateObjOrStr is Map) {
      raw = (gateObjOrStr['lcNumber'] ?? gateObjOrStr['name'] ?? '').toString();
      if (raw.isEmpty && gateObjOrStr['id'] != null) {
        final gId = gateObjOrStr['id'].toString();
        final match = _allGates.firstWhere(
          (g) => g is Map && g['id']?.toString() == gId,
          orElse: () => null,
        );
        if (match != null && match is Map) {
          raw = (match['lcNumber'] ?? match['name'] ?? '').toString();
        }
      }
    } else {
      raw = gateObjOrStr.toString();
    }
    raw = raw.trim();
    if (raw.isEmpty) return '';

    // If matches 'Gate 292' or '#292' or pure number '292'
    final gateIdMatch = RegExp(r'^(?:Gate\s+|#)?(\d+)$', caseSensitive: false).firstMatch(raw);
    if (gateIdMatch != null) {
      final gId = gateIdMatch.group(1);
      final match = _allGates.firstWhere(
        (g) => g is Map && g['id']?.toString() == gId,
        orElse: () => null,
      );
      if (match != null && match is Map && match['lcNumber'] != null && match['lcNumber'].toString().isNotEmpty) {
        return match['lcNumber'].toString().trim();
      }
    }

    // Strip parentheses e.g. '(Gate 292)' or '(Km ...)'
    String cleaned = raw.replaceAll(RegExp(r'\s*\([^)]*\)', caseSensitive: false), '');
    // Strip trailing '- Km 114/2-3'
    cleaned = cleaned.replaceAll(RegExp(r'\s*-\s*Km.*$', caseSensitive: false), '');
    // Replace 'Level Crossing 30' or 'Level Crossing-30' with 'LC-30'
    cleaned = cleaned.replaceAll(RegExp(r'^Level Crossing\s*-?\s*', caseSensitive: false), 'LC-');
    // Replace duplicate 'LC-LC-' or repetitive 'LC-' prefixes with a single clean 'LC-'
    cleaned = cleaned.replaceAll(RegExp(r'^(?:LC\s*[-–—:]?\s*)+', caseSensitive: false), 'LC-');
    cleaned = cleaned.trim();

    return cleaned.isNotEmpty ? cleaned : raw;
  }

  Widget _buildExamChip(String type, String? expiryDate, String? status) {
    if (expiryDate == null && (status == null || status == 'NOT_SET')) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        decoration: BoxDecoration(
          color: const Color(0xFFF1F5F9),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: const Color(0xFFCBD5E1)),
        ),
        child: Text('$type: Not Recorded', style: const TextStyle(fontSize: 10.5, color: Color(0xFF64748B), fontWeight: FontWeight.w600)),
      );
    }

    final statUpper = (status ?? '').toUpperCase();
    final Color color;
    final String label;
    final IconData icon;

    final expStr = expiryDate != null ? expiryDate.split('T')[0] : '';

    if (statUpper == 'EXPIRED') {
      color = const Color(0xFFDC2626);
      label = expStr.isNotEmpty ? '$type EXPIRED ($expStr)' : '$type EXPIRED';
      icon = Icons.cancel_outlined;
    } else if (statUpper == 'DUE_SOON') {
      color = const Color(0xFFD97706);
      label = expStr.isNotEmpty ? '$type Due Soon ($expStr)' : '$type Due Soon';
      icon = Icons.warning_amber_rounded;
    } else {
      color = const Color(0xFF059669);
      label = expStr.isNotEmpty ? '$type Valid ($expStr)' : '$type Valid';
      icon = Icons.check_circle_outline_rounded;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: color),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: color),
          ),
        ],
      ),
    );
  }

  // Notifications State
  List<dynamic> _notifications = [];
  int _unreadNotifsCount = 0;
  Timer? _notifsTimer;

  bool get _canManageUsers =>
      _isDeveloper ||
      ((widget.user['allowedModules'] as List?)?.contains('manage-users') ?? false);

  bool get _isDeveloper {
    final r = (widget.user['role'] ?? '').toString().trim().toLowerCase();
    final d = (widget.user['designation'] ?? '').toString().trim().toLowerCase();
    return r == 'developer' || r == 'admin' || r == 'administrator' || r == 'system admin' ||
           d == 'developer' || d == 'admin' || d == 'administrator' || d == 'system admin';
  }

  String get _cleanedRole {
    final r = (widget.user['role'] ?? '').toString().trim().toLowerCase();
    if (r.isNotEmpty) return r;
    return (widget.user['designation'] ?? '').toString().trim().toLowerCase();
  }

  // Field staff who punch biometric attendance (Gateman & Restkeeper)
  bool get _isAttendanceStaff =>
      _cleanedRole.contains('gateman') || _cleanedRole.contains('restkeeper');

  // Field supervisors who author rosters, oversee sections, and approve re-enrollments
  bool get _isFieldSupervisor =>
      _cleanedRole.contains('pwi') ||
      _cleanedRole.contains('cpwi');

  // Divisional Executives (Sr. DEN, DEN, ADEN, Sr. DOM, DOM)
  bool get _isDivisionalOfficer =>
      _cleanedRole.contains('den') || _cleanedRole.contains('dom');

  // Station Master
  bool get _isStationMaster =>
      _cleanedRole.contains('station master');

  // Apex Administrators
  bool get _isSystemAdmin =>
      _isDeveloper || _cleanedRole == 'system admin';

  // Anyone with gate staffing monitoring rights (excluding Gateman & Restkeeper field staff)
  bool get _canViewGateStaffingMonitor =>
      !_isAttendanceStaff &&
      (_isFieldSupervisor || _isDivisionalOfficer || _isStationMaster || _isSystemAdmin);

  // Zonal Apex Executives (General Manager, Principal Chief Engineer)
  bool get _isZonalLevel {
    final role = _cleanedRole;
    final desig = (widget.user['designation'] ?? '').toString().toLowerCase();
    final div = (widget.user['division'] ?? '').toString().toLowerCase();
    return role.contains('general manager') ||
        role.contains('chief engineer') ||
        desig.contains('general manager') ||
        desig.contains('chief engineer') ||
        div == 'all divisions';
  }

  Widget _buildDrawerItem(String title, IconData icon, String viewSlug) {
    final isSelected = _currentView == viewSlug || (viewSlug == 'duty-roster' && _currentView == 'roster');
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
      child: ListTile(
        dense: true,
        tileColor: isSelected ? AppColors.primary : Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        title: Text(
          title,
          style: TextStyle(
            fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
            color: isSelected ? Colors.white : const Color(0xFF1E293B),
            fontSize: 13.5,
          ),
        ),
        leading: Icon(
          icon,
          color: isSelected ? Colors.white : const Color(0xFF64748B),
        ),
        onTap: () {
          _switchView(viewSlug);
          Navigator.pop(context);
        },
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    _loadCachedModules();
    _loadInitialHomeCache().then((_) {
      _syncDashboardSummary(forceFullReload: false);
    });
    _fetchAuxiliaryData();
    _fetchNotifications();
    _fetchFaceEnrollmentStatus();
    _notifsTimer = Timer.periodic(const Duration(seconds: 30), (_) => _fetchNotifications());
  }

  Future<void> _loadInitialHomeCache() async {
    final cached = await HomeCacheService.instance.getCachedDashboard(_userId);
    if (cached != null && mounted) {
      setState(() {
        _dashboardSummary = Map<String, dynamic>.from(cached.data);
        _lastSyncedAt = cached.lastSyncedAt;
        _loadingSummary = false;
        final gates = _dashboardSummary!['gates'] as List? ?? [];
        if (_allGates.isEmpty && gates.isNotEmpty) {
          _allGates = gates;
        }
        if (gates.isNotEmpty && _activeGateId == null) {
          _activeGateId = gates[0]['id'];
        }
      });
    }
  }

  Future<void> _loadCachedModules() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final cached = prefs.getString('cached_modules');
      if (cached != null && cached.isNotEmpty) {
        final data = json.decode(cached);
        if (data is List && data.isNotEmpty && mounted) {
          setState(() {
            _systemModules = _sortModules(data);
          });
        }
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _notifsTimer?.cancel();
    _userSearchCtrl.dispose();
    super.dispose();
  }

  Future<String> _getToken() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString('token') ?? '';
  }

  bool _isLoggingOut = false;

  Future<bool> _tryRefreshAccessToken() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final refreshToken = prefs.getString('refreshToken');
      if (refreshToken == null || refreshToken.isEmpty) return false;
      final res = await http.post(
        Uri.parse('$baseUrl/auth/refresh'),
        headers: {'Content-Type': 'application/json'},
        body: json.encode({'refreshToken': refreshToken}),
      ).timeout(const Duration(seconds: 6));
      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (data is Map && data['token'] != null) {
          await prefs.setString('token', data['token'].toString());
          if (data['refreshToken'] != null) {
            await prefs.setString('refreshToken', data['refreshToken'].toString());
          }
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  Future<void> _handleSessionExpired() async {
    if (_isLoggingOut) return;
    // Try refreshing access token once before forcing logout
    if (await _tryRefreshAccessToken()) {
      return;
    }
    if (_isLoggingOut) return;
    _isLoggingOut = true;
    _notifsTimer?.cancel();
    HomeCacheService.instance.clearUserCache(_userId);
    LCGatesCacheService.instance.hardClear(_userId);
    ReportsCacheService.instance.clearUserCache(_userId);
    widget.onLogout();
  }

  Future<void> _fetchNotifications() async {
    try {
      final token = await _getToken();
      if (token.isEmpty) return;
      final res = await http.get(
        Uri.parse('$baseUrl/notifications'),
        headers: {'Authorization': 'Bearer $token'},
      );
      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (mounted && data is Map) {
          setState(() {
            _notifications = List.from(data['notifications'] ?? []);
            final rawCount = data['unreadCount'];
            _unreadNotifsCount = rawCount is int ? rawCount : (int.tryParse(rawCount?.toString() ?? '0') ?? 0);
          });
        }
      } else if (res.statusCode == 401) {
        await _handleSessionExpired();
      }
    } catch (_) {}
  }

  Future<void> _fetchFaceEnrollmentStatus() async {
    final rn = (widget.user['role'] ?? widget.user['designation'] ?? '').toString().toLowerCase();
    if (!rn.contains('gateman') && !rn.contains('restkeeper')) return;

    try {
      final token = await _getToken();
      if (token.isEmpty) return;
      final res = await http.get(
        Uri.parse('$baseUrl/attendance/enrollment-status'),
        headers: {'Authorization': 'Bearer $token'},
      );
      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (mounted && data is Map) {
          setState(() {
            _isFaceEnrolled = data['isFaceEnrolled'] == true;
          });
        }
      }
    } catch (_) {}
  }

  Future<void> _clearAllNotifications() async {
    if (mounted) {
      setState(() {
        _notifications.clear();
        _unreadNotifsCount = 0;
      });
      AppFeedback.showInfo(context, 'All notifications cleared.');
    }
    try {
      final token = await _getToken();
      await http.post(
        Uri.parse('$baseUrl/notifications/clear-all'),
        headers: {'Authorization': 'Bearer $token'},
      );
    } catch (_) {}
  }

  Future<void> _markAllNotifsRead() async {
    try {
      final token = await _getToken();
      await http.post(
        Uri.parse('$baseUrl/notifications/read-all'),
        headers: {'Authorization': 'Bearer $token'},
      );
      if (mounted) {
        setState(() {
          for (var n in _notifications) {
            n['read'] = true;
            n['isRead'] = true;
          }
          _unreadNotifsCount = 0;
        });
        AppFeedback.showSuccess(context, 'All notifications marked as read.');
      }
    } catch (_) {}
  }

  Future<void> _markNotificationRead(String id) async {
    try {
      final token = await _getToken();
      await http.put(
        Uri.parse('$baseUrl/notifications/$id/read'),
        headers: {'Authorization': 'Bearer $token'},
      );
      if (mounted) {
        setState(() {
          final item = _notifications.firstWhere((n) => n['id'].toString() == id, orElse: () => null);
          if (item != null && (item['read'] != true && item['isRead'] != true)) {
            item['read'] = true;
            item['isRead'] = true;
            if (_unreadNotifsCount > 0) _unreadNotifsCount--;
          }
        });
      }
    } catch (_) {}
  }

  Future<void> _dismissNotification(String id) async {
    if (mounted) {
      setState(() {
        final item = _notifications.firstWhere((n) => n['id'].toString() == id, orElse: () => null);
        if (item != null && (item['read'] != true && item['isRead'] != true) && _unreadNotifsCount > 0) {
          _unreadNotifsCount--;
        }
        _notifications.removeWhere((n) => n['id'].toString() == id);
      });
      AppFeedback.showInfo(context, 'Notification dismissed.');
    }
    try {
      final token = await _getToken();
      await http.delete(
        Uri.parse('$baseUrl/notifications/$id'),
        headers: {'Authorization': 'Bearer $token'},
      );
    } catch (_) {}
  }

  String _formatRelativeTime(dynamic dateStr) {
    if (dateStr == null) return '';
    try {
      final date = DateTime.parse(dateStr.toString()).toLocal();
      final diff = DateTime.now().difference(date);
      if (diff.inSeconds < 60) return 'Just now';
      if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
      if (diff.inHours < 24) return '${diff.inHours}h ago';
      if (diff.inDays < 7) return '${diff.inDays}d ago';
      return '${date.day}/${date.month}/${date.year}';
    } catch (_) {
      return '';
    }
  }

  void _showNotificationsSheet() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) {
        return StatefulBuilder(
          builder: (context, setSheetState) {
            return Container(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.of(context).size.height * 0.78,
              ),
              decoration: const BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Drag Handle
                  Container(
                    margin: const EdgeInsets.only(top: 10, bottom: 6),
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: Colors.grey.shade300,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),

                  // Header
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
                    child: Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(7),
                          decoration: BoxDecoration(
                            color: AppColors.primary.withOpacity(0.1),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: const Icon(Icons.notifications_active, color: AppColors.primary, size: 20),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  const Flexible(
                                    child: Text(
                                      'Notifications',
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold, color: AppColors.textMain),
                                    ),
                                  ),
                                  if (_unreadNotifsCount > 0) ...[
                                    const SizedBox(width: 8),
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                      decoration: BoxDecoration(
                                        color: AppColors.danger,
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                      child: Text(
                                        '$_unreadNotifsCount new',
                                        style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                              const Text(
                                'Swipe left/right or tap ✕ to dismiss',
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 11, color: Colors.grey),
                              ),
                            ],
                          ),
                        ),
                        if (_notifications.isNotEmpty) ...[
                          if (_notifications.any((n) => n['read'] != true && n['isRead'] != true))
                            TextButton.icon(
                              style: TextButton.styleFrom(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                                minimumSize: Size.zero,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              onPressed: () async {
                                await _markAllNotifsRead();
                                setSheetState(() {});
                              },
                              icon: const Icon(Icons.done_all, size: 14, color: AppColors.primary),
                              label: const Text(
                                'Mark read',
                                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: AppColors.primary),
                              ),
                            ),
                          const SizedBox(width: 4),
                          TextButton.icon(
                            style: TextButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                              minimumSize: Size.zero,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            onPressed: () async {
                              await _clearAllNotifications();
                              setSheetState(() {});
                            },
                            icon: Icon(Icons.delete_sweep_outlined, size: 15, color: Colors.red.shade600),
                            label: Text(
                              'Clear all',
                              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: Colors.red.shade600),
                            ),
                          ),
                          const SizedBox(width: 4),
                        ],
                        IconButton(
                          icon: const Icon(Icons.close, size: 20, color: Colors.grey),
                          onPressed: () => Navigator.pop(sheetContext),
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(),
                        ),
                      ],
                    ),
                  ),

                  const Divider(height: 1, thickness: 1),

                  // Notifications List
                  Expanded(
                    child: _notifications.isEmpty
                        ? Padding(
                            padding: const EdgeInsets.symmetric(vertical: 50, horizontal: 24),
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(Icons.notifications_none_rounded, size: 58, color: Colors.grey.shade400),
                                const SizedBox(height: 12),
                                const Text(
                                  'No notifications yet',
                                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: AppColors.textMain),
                                ),
                                const SizedBox(height: 4),
                                const Text(
                                  "You're all caught up! New gate alerts, approvals, and updates will appear here.",
                                  textAlign: TextAlign.center,
                                  style: TextStyle(fontSize: 12, color: Colors.grey),
                                ),
                              ],
                            ),
                          )
                        : ListView.separated(
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                            shrinkWrap: true,
                            itemCount: _notifications.length,
                            separatorBuilder: (_, _) => const SizedBox(height: 8),
                            itemBuilder: (context, index) {
                              final item = _notifications[index];
                              final isRead = item['read'] == true || item['isRead'] == true;
                              final notifType = (item['type'] ?? 'info').toString();
                              final itemId = item['id'].toString();
                              final rawPriority = (item['priority'] ?? '').toString().toUpperCase();
                              final titleLower = (item['title'] ?? '').toString().toLowerCase();

                              final String priorityCode = rawPriority.isNotEmpty
                                  ? rawPriority
                                  : (notifType == 'device_offline' || titleLower.contains('offline') || titleLower.contains('extended') || titleLower.contains('gate open'))
                                      ? 'P1'
                                      : (notifType == 'user_request' || notifType == 'request')
                                          ? 'P2'
                                          : (notifType == 'cluster_created' || notifType == 'device_registered')
                                              ? 'P4'
                                              : 'P3';

                              final String priorityLabel = (item['priorityLabel'] ?? '').toString().isNotEmpty
                                  ? item['priorityLabel'].toString().toUpperCase()
                                  : (priorityCode == 'P1'
                                      ? 'CRITICAL'
                                      : priorityCode == 'P2'
                                          ? 'HIGH'
                                          : priorityCode == 'P4'
                                              ? 'SETUP'
                                              : 'INFO');

                              Color badgeBg = const Color(0xFFE0F2FE);
                              Color badgeFg = const Color(0xFF0369A1);
                              Color cardBg = const Color(0xFFF0F7FF);
                              Color cardBorder = const Color(0xFF0284C7).withValues(alpha: 0.45);
                              if (priorityCode == 'P1') {
                                badgeBg = const Color(0xFFFEE2E2);
                                badgeFg = const Color(0xFFB91C1C);
                                cardBg = const Color(0xFFFFF5F5);
                                cardBorder = const Color(0xFFFCA5A5);
                              } else if (priorityCode == 'P2') {
                                badgeBg = const Color(0xFFFEF3C7);
                                badgeFg = const Color(0xFFB45309);
                                cardBg = const Color(0xFFFFFBEB);
                                cardBorder = const Color(0xFFFCD34D);
                              } else if (priorityCode == 'P4') {
                                badgeBg = const Color(0xFFF1F5F9);
                                badgeFg = const Color(0xFF475569);
                                cardBg = const Color(0xFFF8FAFC);
                                cardBorder = const Color(0xFFCBD5E1);
                              }

                              IconData typeIcon = Icons.notifications;
                              Color iconColor = badgeFg;
                              Color iconBg = badgeBg;

                              if (notifType == 'device_offline' || titleLower.contains('offline')) {
                                typeIcon = Icons.cloud_off_rounded;
                                iconColor = const Color(0xFFB91C1C);
                                iconBg = const Color(0xFFFEE2E2);
                              } else if (titleLower.contains('extended') || titleLower.contains('delay')) {
                                typeIcon = Icons.warning_amber_rounded;
                                iconColor = const Color(0xFFB91C1C);
                                iconBg = const Color(0xFFFEE2E2);
                              } else if (titleLower.contains('gate open')) {
                                typeIcon = Icons.lock_open_rounded;
                                iconColor = const Color(0xFFB91C1C);
                                iconBg = const Color(0xFFFEE2E2);
                              } else if (notifType == 'user_request' || notifType == 'request') {
                                typeIcon = Icons.person_add_alt_1_rounded;
                                iconColor = const Color(0xFFB45309);
                                iconBg = const Color(0xFFFEF3C7);
                              } else if (notifType == 'cluster_created' || notifType == 'cluster' || notifType == 'gate_created' || notifType == 'gate' || titleLower.contains('gate active')) {
                                typeIcon = Icons.meeting_room_outlined;
                                iconColor = const Color(0xFF475569);
                                iconBg = const Color(0xFFF1F5F9);
                              } else if (notifType == 'device_registered' || notifType == 'device' || titleLower.contains('controller') || titleLower.contains('sensor')) {
                                typeIcon = Icons.router_rounded;
                                iconColor = const Color(0xFF0F766E);
                                iconBg = const Color(0xFFCCFBF1);
                              } else if (titleLower.contains('approved') || titleLower.contains('welcome')) {
                                typeIcon = Icons.verified_user_rounded;
                                iconColor = const Color(0xFF0369A1);
                                iconBg = const Color(0xFFE0F2FE);
                              }

                              return Dismissible(
                                key: Key(itemId),
                                direction: DismissDirection.horizontal,
                                background: Container(
                                  decoration: BoxDecoration(
                                    color: Colors.red.shade400,
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  alignment: Alignment.centerLeft,
                                  padding: const EdgeInsets.symmetric(horizontal: 18),
                                  child: Row(
                                    children: const [
                                      Icon(Icons.delete_outline, color: Colors.white, size: 20),
                                      SizedBox(width: 6),
                                      Text('Dismiss', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13)),
                                    ],
                                  ),
                                ),
                                secondaryBackground: Container(
                                  decoration: BoxDecoration(
                                    color: Colors.red.shade400,
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  alignment: Alignment.centerRight,
                                  padding: const EdgeInsets.symmetric(horizontal: 18),
                                  child: Row(
                                    mainAxisAlignment: MainAxisAlignment.end,
                                    children: const [
                                      Text('Dismiss', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13)),
                                      SizedBox(width: 6),
                                      Icon(Icons.delete_outline, color: Colors.white, size: 20),
                                    ],
                                  ),
                                ),
                                onDismissed: (direction) {
                                  _dismissNotification(itemId);
                                  setSheetState(() {});
                                },
                                child: InkWell(
                                  onTap: () {
                                    // Bug 2.7 fix: call only _dismissNotification to avoid concurrent AppSetting race
                                    _dismissNotification(itemId);
                                    Navigator.pop(sheetContext);
                                    if (item['targetModule'] != null || item['link'] != null) {
                                      _switchView(item['targetModule'] ?? item['link']);
                                    }
                                  },
                                  borderRadius: BorderRadius.circular(10),
                                  child: Container(
                                    padding: const EdgeInsets.all(12),
                                    decoration: BoxDecoration(
                                      color: isRead ? Colors.white : cardBg,
                                      borderRadius: BorderRadius.circular(10),
                                      border: Border.all(
                                        color: isRead ? Colors.grey.shade200 : cardBorder,
                                        width: isRead ? 1 : 1.5,
                                      ),
                                      boxShadow: [
                                        BoxShadow(
                                          color: Colors.black.withValues(alpha: 0.02),
                                          blurRadius: 4,
                                          offset: const Offset(0, 2),
                                        )
                                      ],
                                    ),
                                    child: Row(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        // Type Icon Avatar
                                        Container(
                                          padding: const EdgeInsets.all(8),
                                          decoration: BoxDecoration(
                                            color: iconBg,
                                            shape: BoxShape.circle,
                                          ),
                                          child: Icon(typeIcon, color: iconColor, size: 20),
                                        ),
                                        const SizedBox(width: 12),

                                        // Content
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              Row(
                                                children: [
                                                  Container(
                                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                                    margin: const EdgeInsets.only(right: 6),
                                                    decoration: BoxDecoration(
                                                      color: badgeBg,
                                                      borderRadius: BorderRadius.circular(4),
                                                      border: Border.all(color: badgeFg.withValues(alpha: 0.3)),
                                                    ),
                                                    child: Text(
                                                      priorityLabel,
                                                      style: TextStyle(
                                                        fontSize: 9.5,
                                                        fontWeight: FontWeight.w800,
                                                        color: badgeFg,
                                                        letterSpacing: 0.4,
                                                      ),
                                                    ),
                                                  ),
                                                  Expanded(
                                                    child: Text(
                                                      item['title'] ?? 'Notification',
                                                      style: TextStyle(
                                                        fontWeight: isRead ? FontWeight.w600 : FontWeight.bold,
                                                        fontSize: 13.5,
                                                        color: isRead ? Colors.grey.shade800 : const Color(0xFF0F172A),
                                                      ),
                                                      maxLines: 1,
                                                      overflow: TextOverflow.ellipsis,
                                                    ),
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Text(
                                                    _formatRelativeTime(item['createdAt']),
                                                    style: TextStyle(
                                                      fontSize: 11,
                                                      color: Colors.grey.shade500,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                              const SizedBox(height: 4),
                                              Text(
                                                item['message'] ?? '',
                                                style: TextStyle(
                                                  fontSize: 12.5,
                                                  color: Colors.grey.shade700,
                                                  height: 1.3,
                                                ),
                                              ),
                                              if (item['link'] != null) ...[
                                                const SizedBox(height: 6),
                                                Row(
                                                  children: const [
                                                    Text(
                                                      'Tap to view details',
                                                      style: TextStyle(
                                                        fontSize: 11,
                                                        fontWeight: FontWeight.w600,
                                                        color: AppColors.primary,
                                                      ),
                                                    ),
                                                    SizedBox(width: 2),
                                                    Icon(Icons.arrow_forward, size: 11, color: AppColors.primary),
                                                  ],
                                                ),
                                              ],
                                            ],
                                          ),
                                        ),
                                        const SizedBox(width: 6),

                                        // Individual "x" icon to dismiss
                                        IconButton(
                                          icon: Icon(Icons.close, size: 16, color: Colors.grey.shade400),
                                          padding: EdgeInsets.zero,
                                          constraints: const BoxConstraints(),
                                          tooltip: 'Dismiss',
                                          onPressed: () {
                                            _dismissNotification(itemId);
                                            setSheetState(() {});
                                          },
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _syncDashboardSummary({bool forceFullReload = false}) async {
    if (_isSyncing) return;
    setState(() => _isSyncing = true);

    try {
      final token = await _getToken();
      if (token.isEmpty) {
        if (mounted) setState(() => _isSyncing = false);
        return;
      }

      final result = await HomeCacheService.instance.syncDashboard(
        userId: _userId,
        token: token,
        forceFullReload: forceFullReload,
      );

      if (mounted) {
        if (result.status == HomeSyncStatus.unauthorized) {
          await _handleSessionExpired();
          return;
        }
        if (result.cacheData != null) {
          setState(() {
            _dashboardSummary = Map<String, dynamic>.from(result.cacheData!.data);
            _lastSyncedAt = result.cacheData!.lastSyncedAt;
            _loadingSummary = false;
            final gates = _dashboardSummary!['gates'] as List? ?? [];
            if (_allGates.isEmpty && gates.isNotEmpty) {
              _allGates = gates;
            }
            if (gates.isNotEmpty && _activeGateId == null) {
              _activeGateId = gates[0]['id'];
            }
          });

          if (forceFullReload && result.status != HomeSyncStatus.offline) {
            AppFeedback.showSuccess(context, 'Dashboard synchronized successfully.');
          }
        } else {
          setState(() {
            _loadingSummary = false;
          });
          if (forceFullReload) {
            AppFeedback.showError(context, 'Unable to synchronize dashboard. Check network.');
          }
        }
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _loadingSummary = false;
        });
      }
    } finally {
      if (mounted) {
        setState(() => _isSyncing = false);
        _fetchFaceEnrollmentStatus();
      }
    }
  }

  String _formatSyncTime(DateTime? time) {
    if (time == null) return 'Never';
    final diff = DateTime.now().difference(time);
    if (diff.inSeconds < 45) return 'just now';
    if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
    if (diff.inHours < 24) return '${diff.inHours}h ago';
    return '${time.day}/${time.month} ${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
  }

  void _switchView(String newView) {
    if (_currentView == newView) return;
    _viewHistory.add(_currentView);
    setState(() => _currentView = newView);
  }

  void _handleBack() {
    if (_currentView == 'reports' ||
        _currentView == 'duty-roster' ||
        _currentView == 'manage-users' ||
        _currentView == 'branding' ||
        _currentView == 'registration' ||
        _currentView == 'cluster' ||
        _currentView == 'devices' ||
        _currentView == 'roles') {
      _viewHistory.clear();
      setState(() => _currentView = 'home');
      return;
    }
    if (_viewHistory.isNotEmpty) {
      final prev = _viewHistory.removeLast();
      setState(() => _currentView = prev);
    } else if (_currentView != 'home') {
      setState(() => _currentView = 'home');
    }
  }

  void _navigateToGate(int gateId, [String tab = 'about']) {
    _viewHistory.add(_currentView);
    setState(() {
      _targetGateId = gateId;
      _targetGateTab = tab;
      _currentView = 'lc-gates';
    });
  }

  Future<void> _fetchAuxiliaryData({bool force = false}) async {
    if (!force && _roles.isNotEmpty && _users.isNotEmpty) return;
    setState(() => _isLoading = true);
    final token = await _getToken();
    final headers = {'Authorization': 'Bearer $token'};
    try {
      final futures = <Future<http.Response>>[
        _canManageUsers
            ? http.get(Uri.parse('$baseUrl/users'), headers: headers)
            : Future.value(http.Response('{"users":[],"pendingRequests":[]}', 200)),
        http.get(Uri.parse('$baseUrl/roles'), headers: headers),
        http.get(Uri.parse('$baseUrl/modules'), headers: headers),
        http.get(Uri.parse('$baseUrl/settings/branding')),
      ];
      final results = await Future.wait(futures);

      final resUsers = results[0];
      final resRoles = results[1];
      final resMods = results[2];
      final resBranding = results[3];

      if (resRoles.statusCode == 401 || resMods.statusCode == 401 || resUsers.statusCode == 401) {
        await _handleSessionExpired();
        return;
      }

      setState(() {
        try {
          final data = json.decode(resUsers.body);
          _users = data is Map && data['users'] != null ? data['users'] : [];
          _pendingRequests = data is Map && data['pendingRequests'] != null ? data['pendingRequests'] : [];
          if (data is Map && data['gates'] != null && data['gates'] is List) {
            _allGates = data['gates'];
          } else if (_allGates.isEmpty && _dashboardSummary?['gates'] != null && _dashboardSummary!['gates'] is List) {
            _allGates = _dashboardSummary!['gates'];
          }
          if (data is Map && data['stations'] != null && data['stations'] is List) {
            _allStations = data['stations'];
          }
        } catch (_) {}
        
        try {
          final rolesData = json.decode(resRoles.body);
          _roles = rolesData is List ? rolesData : [];
        } catch (_) {}

        // Pre-fill default role selection for pending requests based on user request
        for (var req in _pendingRequests) {
          final reqId = req['id'];
          if (reqId != null && !_pendingRoleSelections.containsKey(reqId)) {
            int? rId = req['requestedRoleId'];
            if (rId == null && req['data'] != null) {
              try {
                final d = json.decode(req['data']);
                if (d['roleId'] != null) rId = int.tryParse(d['roleId'].toString());
                else if (d['requestedRoleId'] != null) rId = int.tryParse(d['requestedRoleId'].toString());
              } catch (_) {}
            }
            final allowedRoles = _getAllowedAssignableRoles(req);
            if (rId != null && allowedRoles.any((r) => r['id'] == rId)) {
              _pendingRoleSelections[reqId] = rId;
            } else if (allowedRoles.isNotEmpty) {
              _pendingRoleSelections[reqId] = allowedRoles[0]['id'];
            }
          }
        }
        
        try {
          final modsData = json.decode(resMods.body);
          if (modsData is List && modsData.isNotEmpty) {
            _systemModules = _sortModules(modsData);
            SharedPreferences.getInstance().then((prefs) {
              prefs.setString('cached_modules', json.encode(_systemModules));
            });
          }
        } catch (_) {}

        try {
          final brandingData = json.decode(resBranding.body);
          if (brandingData is Map && brandingData['appName'] != null) {
            _appName = brandingData['appName'];
            SharedPreferences.getInstance().then((prefs) {
              prefs.setString('cached_branding', json.encode(brandingData));
            });
          }
        } catch (_) {}
      });
    } catch (e) {
      print(e);
    } finally {
      setState(() => _isLoading = false);
    }
  }

  List<dynamic> _pendingRequests = [];

  Future<void> _showApprovalConfirmationDialog(
    BuildContext context,
    Map<String, dynamic> req,
    int? targetRoleId,
    String assignedRoleName,
    String displayName,
  ) async {
    final reqStation = req['station'];
    int? chosenStationId = req['stationId'] ?? (reqStation is Map ? reqStation['id'] : null);
    final List<dynamic> requestedGates = req['requestedGates'] is List ? req['requestedGates'] : [];

    final isGateman = assignedRoleName.toLowerCase().contains('gateman') && !assignedRoleName.toLowerCase().contains('restkeeper');
    final isRestkeeper = assignedRoleName.toLowerCase().contains('restkeeper');

    // Pre-populate chosenStationIds with requested station(s)
    final Set<int> chosenStationIds = {};
    if (req['stationIds'] is List) {
      for (var sid in req['stationIds']) {
        final sId = sid is int ? sid : int.tryParse(sid.toString());
        if (sId != null) chosenStationIds.add(sId);
      }
    }
    if (chosenStationId != null) {
      chosenStationIds.add(chosenStationId);
    }
    for (var rg in requestedGates) {
      if (rg is Map) {
        final sId = rg['stationId'] ?? rg['station']?['id'];
        final parsed = sId is int ? sId : int.tryParse(sId?.toString() ?? '');
        if (parsed != null) chosenStationIds.add(parsed);
      }
    }

    // Pre-populate selectedGateIds with requested gates if any
    final Set<int> selectedGateIds = {};
    for (var rg in requestedGates) {
      if (rg is Map && rg['id'] != null) {
        final gId = rg['id'] is int ? rg['id'] as int : int.tryParse(rg['id'].toString());
        if (gId != null) selectedGateIds.add(gId);
      } else if (rg is int) {
        selectedGateIds.add(rg);
      }
    }
    if (req['gateIds'] is List) {
      for (var id in req['gateIds']) {
        final gId = id is int ? id : int.tryParse(id.toString());
        if (gId != null) selectedGateIds.add(gId);
      }
    }

    // For Gateman, strictly restrict to at most 1 gate
    if (isGateman && selectedGateIds.length > 1) {
      final first = selectedGateIds.first;
      selectedGateIds.clear();
      selectedGateIds.add(first);
    }

    // Build unified list of available gates
    final availableGates = List<dynamic>.from(_allGates);
    for (var rg in requestedGates) {
      if (rg is Map && rg['id'] != null && !availableGates.any((g) => g['id']?.toString() == rg['id']?.toString())) {
        availableGates.add(rg);
      }
    }

    // Build unified list of available stations
    final availableStations = List<dynamic>.from(_allStations);
    if (reqStation is Map && reqStation['id'] != null && !availableStations.any((s) => s['id']?.toString() == reqStation['id']?.toString())) {
      availableStations.add(reqStation);
    }
    for (var g in availableGates) {
      if (g is Map && g['station'] is Map && g['station']['id'] != null) {
        final st = g['station'];
        if (!availableStations.any((s) => s['id']?.toString() == st['id']?.toString())) {
          availableStations.add(st);
        }
      }
    }

    // Filter available gates by candidate's division if specified
    final reqDiv = (req['division'] ?? '').toString().trim().toLowerCase();
    final divisionGates = reqDiv.isNotEmpty
        ? availableGates.where((g) {
            if (g is! Map) return true;
            final gDiv = (g['division'] ?? g['station']?['division'] ?? '').toString().trim().toLowerCase();
            return gDiv.isEmpty || gDiv == reqDiv;
          }).toList()
        : availableGates;

    // Filter stations by candidate's division if specified
    final divisionStations = reqDiv.isNotEmpty
        ? availableStations.where((s) {
            if (s is! Map) return true;
            final sDiv = (s['division'] ?? '').toString().trim().toLowerCase();
            return sDiv.isEmpty || sDiv == reqDiv;
          }).toList()
        : availableStations;

    String gateSearch = '';

    final confirmed = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            // Filter gates by search query
            final displayedGates = divisionGates.where((g) {
              if (g is! Map) return true;
              if (gateSearch.trim().isNotEmpty) {
                final query = gateSearch.trim().toLowerCase();
                final clean = _cleanLcNumber(g).toLowerCase();
                final loc = (g['locationName'] ?? '').toString().toLowerCase();
                final st = (g['station']?['name'] ?? '').toString().toLowerCase();
                if (!clean.contains(query) && !loc.contains(query) && !st.contains(query)) {
                  return false;
                }
              }
              return true;
            }).toList();

            return Container(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.of(ctx).size.height * 0.88,
              ),
              padding: EdgeInsets.only(
                left: 20,
                right: 20,
                top: 20,
                bottom: MediaQuery.of(ctx).viewInsets.bottom + 20,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Title row
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: const Color(0xFFDCFCE7),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: const Icon(Icons.verified_user_rounded, color: AppColors.success, size: 22),
                      ),
                      const SizedBox(width: 12),
                      const Expanded(
                        child: Text(
                          'Confirm Registration Approval',
                          style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold, color: Color(0xFF1E293B)),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close, size: 20, color: Colors.grey),
                        onPressed: () => Navigator.pop(ctx, false),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),

                  // Scrollable body
                  Expanded(
                    child: SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // Candidate overview card
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: const Color(0xFFF8FAFC),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: Colors.grey.shade200),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                  children: [
                                    Expanded(
                                      child: Text(
                                        'Candidate: $displayName',
                                        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                      decoration: BoxDecoration(
                                        color: const Color(0xFFEFF6FF),
                                        borderRadius: BorderRadius.circular(6),
                                        border: Border.all(color: const Color(0xFFBFDBFE)),
                                      ),
                                      child: Text(
                                        assignedRoleName,
                                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF1D4ED8)),
                                      ),
                                    ),
                                  ],
                                ),
                                if (req['division'] != null || req['zone'] != null) ...[
                                  const SizedBox(height: 4),
                                  Text(
                                    'Jurisdiction: ${req['division'] ?? ''}${req['zone'] != null ? ' (${req['zone']})' : ''}',
                                    style: TextStyle(fontSize: 12.5, color: Colors.grey.shade700),
                                  ),
                                ],
                                if (reqStation != null && reqStation is Map) ...[
                                  const SizedBox(height: 2),
                                  Text(
                                    'Requested Station: ${reqStation['name'] ?? ''} (${reqStation['code'] ?? ''})',
                                    style: TextStyle(fontSize: 12.5, color: Colors.grey.shade700),
                                  ),
                                ],
                                if (req['pmeExpiryDate'] != null || req['rcExpiryDate'] != null) ...[
                                  const SizedBox(height: 8),
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 4,
                                    children: [
                                      _buildExamChip('PME', req['pmeExpiryDate']?.toString(), req['pmeStatus']?.toString()),
                                      _buildExamChip('RC', req['rcExpiryDate']?.toString(), req['rcStatus']?.toString()),
                                    ],
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(height: 16),

                          // Station Assignment Section
                          if (isGateman) ...[
                            // Gateman: Single Station Dropdown
                            const Text(
                              'Station Assignment (Single Station Only):',
                              style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: Color(0xFF1E293B)),
                            ),
                            const SizedBox(height: 6),
                            DropdownButtonFormField<int?>(
                              value: divisionStations.any((s) => s['id'] == chosenStationId) ? chosenStationId : null,
                              isExpanded: true,
                              decoration: InputDecoration(
                                border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                hintText: 'Select Base Station',
                              ),
                              items: [
                                const DropdownMenuItem<int?>(
                                  value: null,
                                  child: Text('Auto-resolve from Selected Gate', style: TextStyle(fontStyle: FontStyle.italic, color: Colors.grey)),
                                ),
                                ...divisionStations.map((st) {
                                  final sId = st['id'] is int ? st['id'] as int : int.tryParse(st['id'].toString());
                                  final sName = st['name'] ?? '';
                                  final sCode = st['code'] ?? '';
                                  return DropdownMenuItem<int?>(
                                    value: sId,
                                    child: Text('$sName ($sCode)', overflow: TextOverflow.ellipsis),
                                  );
                                }),
                              ],
                              onChanged: (val) {
                                setModalState(() {
                                  chosenStationId = val;
                                  chosenStationIds.clear();
                                  if (val != null) chosenStationIds.add(val);
                                });
                              },
                            ),
                          ] else ...[
                            // Multi-Station Selection for Restkeeper, PWI, CPWI, etc.
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text(
                                  'Assigned Stations (${chosenStationIds.length} Selected):',
                                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: Color(0xFF1E293B)),
                                ),
                                Row(
                                  children: [
                                    TextButton(
                                      style: TextButton.styleFrom(
                                        padding: EdgeInsets.zero,
                                        minimumSize: Size.zero,
                                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                      ),
                                      onPressed: () {
                                        setModalState(() {
                                          for (var s in divisionStations) {
                                            final sId = s['id'] is int ? s['id'] as int : int.tryParse(s['id'].toString());
                                            if (sId != null) chosenStationIds.add(sId);
                                          }
                                        });
                                      },
                                      child: const Text('All Stations', style: TextStyle(fontSize: 12, color: Color(0xFF1D4ED8), fontWeight: FontWeight.bold)),
                                    ),
                                    const SizedBox(width: 8),
                                    TextButton(
                                      style: TextButton.styleFrom(
                                        padding: EdgeInsets.zero,
                                        minimumSize: Size.zero,
                                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                      ),
                                      onPressed: () {
                                        setModalState(() => chosenStationIds.clear());
                                      },
                                      child: const Text('Clear', style: TextStyle(fontSize: 12, color: AppColors.danger)),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            if (divisionStations.isEmpty)
                              const Text('No stations available in candidate division.', style: TextStyle(fontSize: 12, color: Colors.grey, fontStyle: FontStyle.italic))
                            else
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.all(8),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFF8FAFC),
                                  borderRadius: BorderRadius.circular(8),
                                  border: Border.all(color: Colors.grey.shade200),
                                ),
                                constraints: const BoxConstraints(maxHeight: 120),
                                child: SingleChildScrollView(
                                  child: Wrap(
                                    spacing: 6,
                                    runSpacing: 6,
                                    children: divisionStations.map((st) {
                                      final sId = st['id'] is int ? st['id'] as int : int.tryParse(st['id'].toString());
                                      if (sId == null) return const SizedBox.shrink();
                                      final isSelected = chosenStationIds.contains(sId);
                                      final sName = st['name'] ?? '';
                                      final sCode = st['code'] ?? '';
                                      return FilterChip(
                                        selected: isSelected,
                                        label: Text(
                                          '$sName ($sCode)',
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
                                            color: isSelected ? Colors.white : const Color(0xFF1E293B),
                                          ),
                                        ),
                                        selectedColor: const Color(0xFF1D4ED8),
                                        checkmarkColor: Colors.white,
                                        backgroundColor: Colors.white,
                                        shape: RoundedRectangleBorder(
                                          borderRadius: BorderRadius.circular(6),
                                          side: BorderSide(
                                            color: isSelected ? const Color(0xFF1D4ED8) : Colors.grey.shade300,
                                          ),
                                        ),
                                        visualDensity: VisualDensity.compact,
                                        onSelected: (selected) {
                                          setModalState(() {
                                            if (selected) {
                                              chosenStationIds.add(sId);
                                            } else {
                                              chosenStationIds.remove(sId);
                                            }
                                          });
                                        },
                                      );
                                    }).toList(),
                                  ),
                                ),
                              ),
                          ],
                          const SizedBox(height: 16),

                          // LC Gate Assignment Header
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                isGateman
                                    ? 'Assigned LC Gate (Single Gate Only):'
                                    : 'Assigned LC Gate(s): (${selectedGateIds.length})',
                                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: Color(0xFF1E293B)),
                              ),
                              if (selectedGateIds.isNotEmpty)
                                TextButton(
                                  style: TextButton.styleFrom(
                                    padding: EdgeInsets.zero,
                                    minimumSize: Size.zero,
                                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                  ),
                                  onPressed: () {
                                    setModalState(() => selectedGateIds.clear());
                                  },
                                  child: const Text('Clear All', style: TextStyle(fontSize: 12, color: AppColors.danger)),
                                ),
                            ],
                          ),
                          const SizedBox(height: 6),

                          // Quick selection shortcuts (Multi-select roles only: Restkeeper, CPWI, PWI, etc.)
                          if (!isGateman) ...[
                            Wrap(
                              spacing: 8,
                              runSpacing: 6,
                              children: [
                                ActionChip(
                                  avatar: const Icon(Icons.add, size: 16, color: Color(0xFF1D4ED8)),
                                  label: Text(
                                    chosenStationIds.isNotEmpty
                                        ? 'Gates for Selected Stations'
                                        : 'All Station Gates',
                                    style: const TextStyle(fontSize: 11.5),
                                  ),
                                  onPressed: () {
                                    setModalState(() {
                                      for (var g in divisionGates) {
                                        if (g is Map && g['id'] != null) {
                                          final gId = g['id'] is int ? g['id'] as int : int.tryParse(g['id'].toString());
                                          final gStationId = g['stationId'] ?? g['station']?['id'];
                                          final gSId = gStationId is int ? gStationId : int.tryParse(gStationId?.toString() ?? '');
                                          if (gId != null && (chosenStationIds.isEmpty || (gSId != null && chosenStationIds.contains(gSId)))) {
                                            selectedGateIds.add(gId);
                                          }
                                        }
                                      }
                                    });
                                  },
                                ),
                                ActionChip(
                                  avatar: const Icon(Icons.select_all, size: 16, color: Color(0xFF1D4ED8)),
                                  label: const Text('All Section Gates', style: TextStyle(fontSize: 11.5)),
                                  onPressed: () {
                                    setModalState(() {
                                      for (var g in divisionGates) {
                                        if (g is Map && g['id'] != null) {
                                          final gId = g['id'] is int ? g['id'] as int : int.tryParse(g['id'].toString());
                                          if (gId != null) selectedGateIds.add(gId);
                                        }
                                      }
                                    });
                                  },
                                ),
                                ActionChip(
                                  avatar: const Icon(Icons.clear, size: 16, color: Colors.grey),
                                  label: const Text('Divisional (0 Gates)', style: TextStyle(fontSize: 11.5)),
                                  onPressed: () {
                                    setModalState(() => selectedGateIds.clear());
                                  },
                                ),
                              ],
                            ),
                          ] else ...[
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              decoration: BoxDecoration(
                                color: const Color(0xFFF1F5F9),
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(color: Colors.grey.shade300),
                              ),
                              child: const Row(
                                children: [
                                  Icon(Icons.info_outline, size: 14, color: Color(0xFF64748B)),
                                  SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      'Gateman is strictly restricted to exactly one designated LC gate.',
                                      style: TextStyle(fontSize: 11, color: Color(0xFF475569), fontStyle: FontStyle.italic),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                          const SizedBox(height: 10),

                          // Selected Gates Chips
                          if (selectedGateIds.isNotEmpty) ...[
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: const Color(0xFFF1F5F9),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                children: selectedGateIds.map((gId) {
                                  final gMatch = divisionGates.firstWhere(
                                    (g) => g is Map && g['id'] == gId,
                                    orElse: () => null,
                                  );
                                  final label = gMatch != null ? _cleanLcNumber(gMatch) : 'Gate #$gId';
                                  return Chip(
                                    labelPadding: const EdgeInsets.symmetric(horizontal: 4),
                                    visualDensity: VisualDensity.compact,
                                    backgroundColor: const Color(0xFFE0E7FF),
                                    deleteIcon: const Icon(Icons.close, size: 14),
                                    onDeleted: () {
                                      setModalState(() => selectedGateIds.remove(gId));
                                    },
                                    label: Text(label, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Color(0xFF1E1B4B))),
                                  );
                                }).toList(),
                              ),
                            ),
                            const SizedBox(height: 10),
                          ],

                          // Search Filter
                          TextField(
                            decoration: InputDecoration(
                              prefixIcon: const Icon(Icons.search, size: 18),
                              hintText: 'Search LC Gates...',
                              hintStyle: const TextStyle(fontSize: 12),
                              isDense: true,
                              contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                              border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                            ),
                            onChanged: (val) {
                              setModalState(() => gateSearch = val);
                            },
                          ),
                          const SizedBox(height: 8),

                          // Checkbox List of Gates
                          Container(
                            decoration: BoxDecoration(
                              border: Border.all(color: Colors.grey.shade300),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            constraints: const BoxConstraints(maxHeight: 200),
                            child: displayedGates.isEmpty
                                ? const Padding(
                                    padding: EdgeInsets.all(16),
                                    child: Center(
                                      child: Text(
                                        'No matching gates found',
                                        style: TextStyle(color: Colors.grey, fontSize: 12, fontStyle: FontStyle.italic),
                                      ),
                                    ),
                                  )
                                : ListView.separated(
                                    shrinkWrap: true,
                                    itemCount: displayedGates.length,
                                    separatorBuilder: (c, i) => Divider(height: 1, color: Colors.grey.shade200),
                                    itemBuilder: (ctx, idx) {
                                      final g = displayedGates[idx];
                                      if (g is! Map) return const SizedBox.shrink();
                                      final gId = g['id'] is int ? g['id'] as int : int.tryParse(g['id'].toString());
                                      if (gId == null) return const SizedBox.shrink();
                                      final clean = _cleanLcNumber(g);
                                      final loc = (g['locationName'] != null && g['locationName'].toString().isNotEmpty)
                                          ? g['locationName'].toString()
                                          : '';
                                      final stName = (g['station'] != null && g['station']['name'] != null)
                                          ? g['station']['name'].toString()
                                          : '';
                                      final isReq = requestedGates.any((rg) => rg['id']?.toString() == gId.toString());
                                      final isChecked = selectedGateIds.contains(gId);

                                      return CheckboxListTile(
                                        dense: true,
                                        visualDensity: VisualDensity.compact,
                                        contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                                        value: isChecked,
                                        activeColor: const Color(0xFF1D4ED8),
                                        title: Row(
                                          children: [
                                            Text(clean, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                                            if (isReq) ...[
                                              const SizedBox(width: 6),
                                              Container(
                                                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                                decoration: BoxDecoration(
                                                  color: const Color(0xFFDCFCE7),
                                                  borderRadius: BorderRadius.circular(4),
                                                  border: Border.all(color: const Color(0xFF86EFAC)),
                                                ),
                                                child: const Text('Requested', style: TextStyle(fontSize: 10, color: Color(0xFF166534), fontWeight: FontWeight.bold)),
                                              ),
                                            ],
                                          ],
                                        ),
                                        subtitle: Text(
                                          '$loc${stName.isNotEmpty ? ' • $stName' : ''}',
                                          style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                        onChanged: (val) {
                                          setModalState(() {
                                            if (isGateman) {
                                              selectedGateIds.clear();
                                              if (val == true) {
                                                selectedGateIds.add(gId);
                                              }
                                            } else {
                                              if (val == true) {
                                                selectedGateIds.add(gId);
                                              } else {
                                                selectedGateIds.remove(gId);
                                              }
                                            }
                                          });
                                        },
                                      );
                                    },
                                  ),
                          ),
                        ],
                      ),
                    ),
                  ),

                  // Bottom Action Buttons
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () => Navigator.pop(ctx, false),
                          style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 12)),
                          child: const Text('Cancel'),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: (isGateman && selectedGateIds.isEmpty) ? Colors.grey : AppColors.success,
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                          ),
                          onPressed: (isGateman && selectedGateIds.isEmpty) ? null : () => Navigator.pop(ctx, true),
                          child: Text(
                            isGateman
                                ? (selectedGateIds.isEmpty ? 'Select Gate to Approve' : 'Approve & Assign (1 Gate)')
                                : (selectedGateIds.isEmpty
                                    ? 'Approve & Assign (Divisional)'
                                    : 'Approve & Assign (${selectedGateIds.length} Gate${selectedGateIds.length == 1 ? '' : 's'})'),
                            style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            );
          },
        );
      },
    );

    if (confirmed == true) {
      if (!mounted) return;
      if (isGateman && selectedGateIds.length != 1) {
        AppFeedback.showWarning(context, 'A Gateman must be assigned to strictly ONE Level Crossing Gate.');
        return;
      }
      if (isRestkeeper && selectedGateIds.isEmpty) {
        AppFeedback.showWarning(context, 'A Restkeeper must be assigned to at least one Level Crossing Gate in their section.');
        return;
      }

      final body = <String, dynamic>{};
      if (targetRoleId != null) {
        body['roleId'] = targetRoleId;
      }
      if (isGateman) {
        if (chosenStationId != null) {
          body['stationId'] = chosenStationId;
        }
      } else {
        if (chosenStationIds.isNotEmpty) {
          body['stationIds'] = chosenStationIds.toList();
          body['stationId'] = chosenStationId ?? chosenStationIds.first;
        } else if (chosenStationId != null) {
          body['stationId'] = chosenStationId;
        }
      }
      // Strictly send whatever the approver selected:
      body['gateIds'] = selectedGateIds.toList();

      _actionUser(req['id'], 'approve', body, true, displayName, assignedRoleName);
    }
  }

  Future<void> _actionUser(
    int id,
    String action, [
    Map<String, dynamic>? body,
    bool isRequest = false,
    String? targetName,
    String? roleName,
  ]) async {
    if (isRequest && mounted) {
      setState(() {
        _requestApprovalStates[id] = action == 'approve' ? 'APPROVING' : 'REJECTING';
      });
    }

    final token = await _getToken();
    final endpoint = isRequest ? 'request/$id/$action' : '$id/$action';
    try {
      final res = await http.put(
        Uri.parse('$baseUrl/users/$endpoint'),
        headers: {'Authorization': 'Bearer $token', 'Content-Type': 'application/json'},
        body: body != null ? json.encode(body) : null
      );
      if (res.statusCode >= 200 && res.statusCode < 300) {
        dynamic resData;
        try {
          resData = json.decode(res.body);
        } catch (_) {}

        final confirmedName = (resData is Map && resData['fullName'] != null && resData['fullName'].toString().trim().isNotEmpty)
            ? resData['fullName'].toString().trim()
            : (targetName != null && targetName.trim().isNotEmpty ? targetName.trim() : 'User');

        final confirmedRole = (resData is Map && resData['role'] is Map && resData['role']['name'] != null)
            ? resData['role']['name'].toString()
            : (resData is Map && resData['designation'] != null
                ? resData['designation'].toString()
                : (roleName ?? 'Official Role'));

        if (isRequest && action == 'approve' && mounted) {
          setState(() {
            _requestApprovalStates[id] = 'APPROVED';
          });
        }

        if (mounted) {
          if (action == 'approve') {
            AppFeedback.showSuccess(context, 'Registration for "$confirmedName" approved successfully as "$confirmedRole"!');
          } else if (action == 'reject') {
            final emailSent = resData is Map && resData['emailSent'] == true;
            final recipientEmail = (resData is Map ? resData['recipientEmail']?.toString() : null) ?? '';
            final rejectToast = emailSent && recipientEmail.isNotEmpty
                ? 'Registration for "$confirmedName" rejected and cleared. Notification email sent to $recipientEmail.'
                : 'Registration request for "$confirmedName" rejected and cleared.';
            AppFeedback.showInfo(context, rejectToast);
          } else if (action == 'deactivate') {
            AppFeedback.showWarning(context, 'User "$confirmedName" has been deactivated and access revoked.');
          } else if (action == 'reactivate') {
            AppFeedback.showSuccess(context, 'User "$confirmedName" has been reactivated successfully.');
          } else {
            AppFeedback.showSuccess(context, 'Action completed for "$confirmedName".');
          }
        }

        if (isRequest && action == 'approve') {
          // Pause 650ms to let the user see the green APPROVED ✓ state before removing
          await Future.delayed(const Duration(milliseconds: 650));
        }

        if (isRequest && mounted) {
          setState(() {
            _requestApprovalStates.remove(id);
          });
        }

        _fetchAuxiliaryData(force: true);
      } else {
        if (isRequest && mounted) {
          setState(() {
            _requestApprovalStates.remove(id);
          });
        }
        String errMsg = 'Failed to perform $action on user (HTTP ${res.statusCode})';
        try {
          final data = json.decode(res.body);
          if (data is Map && (data['error'] != null || data['message'] != null)) {
            errMsg = (data['error'] ?? data['message']).toString();
          }
        } catch (_) {}
        if (mounted) {
          AppFeedback.showError(context, errMsg);
        }
      }
    } catch (e) {
      if (isRequest && mounted) {
        setState(() {
          _requestApprovalStates.remove(id);
        });
      }
      if (mounted) {
        AppFeedback.showError(context, 'Failed to perform $action on user: $e');
      }
    }
  }

  Future<void> _showRejectRequestDialog(int reqId, String displayName) async {
    final reasonCtrl = TextEditingController();
    final quickReasons = [
      'Incorrect Station / Gate selected',
      'Invalid Employee ID',
      'Wrong Role / Designation selected',
      'Unclear ID card photo',
    ];

    final submittedReason = await showDialog<String>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (context, setModalState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          title: Row(
            children: const [
              Icon(Icons.cancel_outlined, color: AppColors.danger, size: 22),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Reject Registration Request',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
              ),
            ],
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Specify why you are rejecting "$displayName". An email with this reason will be sent so they can register again with corrected details.',
                  style: const TextStyle(fontSize: 12.5, color: Color(0xFF475569), height: 1.4),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: quickReasons.map((r) => ActionChip(
                    label: Text(r, style: const TextStyle(fontSize: 11)),
                    backgroundColor: const Color(0xFFF8FAFC),
                    side: const BorderSide(color: Color(0xFFE2E8F0)),
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 0),
                    onPressed: () {
                      setModalState(() {
                        reasonCtrl.text = r;
                      });
                    },
                  )).toList(),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: reasonCtrl,
                  maxLines: 3,
                  autofocus: true,
                  decoration: InputDecoration(
                    labelText: 'Rejection Reason *',
                    hintText: 'Enter specific reason for applicant...',
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                    isDense: true,
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogCtx, null),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.danger,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
              ),
              onPressed: () {
                final text = reasonCtrl.text.trim();
                if (text.isEmpty) {
                  AppFeedback.showWarning(context, 'Please enter a rejection reason.');
                  return;
                }
                Navigator.pop(dialogCtx, text);
              },
              child: const Text('Reject & Send Email', style: TextStyle(fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ),
    );

    reasonCtrl.dispose();
    if (submittedReason != null && submittedReason.isNotEmpty) {
      await _actionUser(reqId, 'reject', {'reason': submittedReason}, true, displayName);
    }
  }

  Future<void> _deleteUser(int id, String userName) async {
    final token = await _getToken();
    try {
      final res = await http.delete(
        Uri.parse('$baseUrl/users/$id'),
        headers: {
          'Authorization': 'Bearer $token',
          'Content-Type': 'application/json',
        },
      );
      if (res.statusCode >= 200 && res.statusCode < 300) {
        _fetchAuxiliaryData(force: true);
        if (mounted) {
          AppFeedback.showSuccess(context, 'User "$userName" deleted permanently.');
        }
      } else {
        String errMsg = 'Failed to delete user (HTTP ${res.statusCode})';
        try {
          final data = json.decode(res.body);
          if (data is Map && (data['error'] != null || data['message'] != null)) {
            errMsg = (data['error'] ?? data['message']).toString();
          }
        } catch (_) {}
        if (mounted) {
          AppFeedback.showError(context, errMsg);
        }
      }
    } catch (e) {
      if (mounted) {
        AppFeedback.showError(context, 'Failed to delete user: $e');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading && _systemModules.isEmpty) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      );
    }
    
    IconData getIconForModule(String slug) {
      switch (slug) {
        case 'lc-gates': return Icons.meeting_room_outlined;
        case 'reports': return Icons.assessment_outlined;
        case 'manage-users': return Icons.group;
        case 'roles': return Icons.security;
        case 'branding': return Icons.brush;
        case 'registration': return Icons.description;
        case 'cluster': return Icons.device_hub;
        case 'devices':
        case 'device-registry': return Icons.developer_board;
        default: return Icons.extension;
      }
    }

    return PopScope(
      canPop: _currentView == 'home' && _viewHistory.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _handleBack();
      },
      child: Scaffold(
        appBar: AppBar(
        centerTitle: false,
        titleSpacing: 0,
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              margin: const EdgeInsets.only(right: 8),
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(6),
                image: const DecorationImage(
                  image: AssetImage('assets/app_icon.png'),
                  fit: BoxFit.cover,
                ),
              ),
            ),
            Flexible(
              child: Text(
                _appName,
                style: const TextStyle(fontWeight: FontWeight.bold, color: AppColors.primary, fontSize: 18),
                overflow: TextOverflow.ellipsis,
                maxLines: 1,
              ),
            ),
          ],
        ),
        backgroundColor: AppColors.surface,
        actions: [
          if (_currentView == 'manage-users')
            IconButton(
              icon: const Icon(Icons.refresh, size: 20),
              tooltip: 'Refresh',
              onPressed: () => _fetchAuxiliaryData(force: true),
              padding: const EdgeInsets.all(8),
              constraints: const BoxConstraints(),
            ),
          // Bell Icon before avatar icon in header in the right top corner
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Stack(
              clipBehavior: Clip.none,
              alignment: Alignment.center,
              children: [
                IconButton(
                  icon: const Icon(Icons.notifications, color: AppColors.primary, size: 24),
                  tooltip: 'Notifications',
                  onPressed: _showNotificationsSheet,
                  padding: const EdgeInsets.all(8),
                  constraints: const BoxConstraints(),
                ),
                if (_unreadNotifsCount > 0)
                  Positioned(
                    top: 4,
                    right: 4,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                      decoration: BoxDecoration(
                        color: AppColors.danger,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: Colors.white, width: 1.5),
                      ),
                      constraints: const BoxConstraints(minWidth: 16, minHeight: 16),
                      child: Center(
                        child: Text(
                          _unreadNotifsCount > 9 ? '9+' : '$_unreadNotifsCount',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 9,
                            fontWeight: FontWeight.bold,
                            height: 1.0,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 4),
          // Avatar Icon in right top corner
          InkWell(
            onTap: () {
              Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => ProfileScreen(user: widget.user)),
              );
            },
            borderRadius: BorderRadius.circular(18),
            child: Tooltip(
              message: 'Profile Settings',
              child: CircleAvatar(
                radius: 16,
                backgroundColor: AppColors.primary,
                child: Text(
                  widget.user['fullName'] != null && widget.user['fullName'].toString().isNotEmpty
                      ? widget.user['fullName'].toString().substring(0, widget.user['fullName'].toString().length >= 2 ? 2 : 1).toUpperCase()
                      : 'U',
                  style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.bold),
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
        ],
      ),
      drawer: Drawer(
        child: ListView(
          padding: const EdgeInsets.only(bottom: 16),
          children: [
            DrawerHeader(
              decoration: const BoxDecoration(
                color: AppColors.surface,
                border: Border(bottom: BorderSide(color: Color(0xFFE5E7EB), width: 1)),
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      CircleAvatar(
                        radius: 24,
                        backgroundColor: AppColors.secondary,
                        child: Text(
                          widget.user['fullName'] != null && widget.user['fullName'].toString().isNotEmpty
                              ? widget.user['fullName'].toString().substring(0, widget.user['fullName'].toString().length >= 2 ? 2 : 1).toUpperCase()
                              : 'U',
                          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 16),
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              widget.user['fullName'] ?? 'User',
                              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 2),
                            Text(
                              widget.user['role'] ?? '',
                              style: const TextStyle(color: Colors.grey, fontSize: 13),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  // Profile Settings button below role and above divider before Home
                  InkWell(
                    onTap: () {
                      Navigator.pop(context);
                      Navigator.push(
                        context,
                        MaterialPageRoute(builder: (_) => ProfileScreen(user: widget.user)),
                      );
                    },
                    borderRadius: BorderRadius.circular(8),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: AppColors.primary.withOpacity(0.08),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: AppColors.primary.withOpacity(0.25)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: const [
                          Icon(Icons.person_outline_rounded, size: 16, color: AppColors.primary),
                          SizedBox(width: 6),
                          Text(
                            'Profile Settings',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: AppColors.primary,
                            ),
                          ),
                          SizedBox(width: 4),
                          Icon(Icons.chevron_right, size: 16, color: AppColors.primary),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1, thickness: 1, color: Color(0xFFE5E7EB)),
            if (_isZonalLevel) ...[
              _buildDrawerItem('Home', Icons.home_rounded, 'home'),
              _buildDrawerItem('My Gates', Icons.traffic_rounded, 'lc-gates'),
              _buildDrawerItem('Reports', Icons.assessment_rounded, 'reports'),
              _buildDrawerItem('Division Duty Roster', Icons.calendar_month_rounded, 'duty-roster'),
              _buildDrawerItem('Manage Users', Icons.manage_accounts_rounded, 'manage-users'),
            ] else ...[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
              child: ListTile(
                dense: true,
                tileColor: _currentView == 'home' ? AppColors.primary : Colors.transparent,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  title: Text(
                    'Home',
                    style: TextStyle(
                      fontWeight: _currentView == 'home' ? FontWeight.bold : FontWeight.w500,
                      color: _currentView == 'home' ? Colors.white : const Color(0xFF1E293B),
                      fontSize: 13.5,
                    ),
                  ),
                  leading: Icon(
                    Icons.home,
                    color: _currentView == 'home' ? Colors.white : const Color(0xFF64748B),
                  ),
                  onTap: () {
                    _switchView('home');
                    Navigator.pop(context);
                  },
                ),
              ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
              child: ListTile(
                dense: true,
                tileColor: _currentView == 'duty-roster' ? AppColors.primary : Colors.transparent,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                title: Text(
                  _cleanedRole.contains('gateman')
                      ? 'My Duty Shifts'
                      : 'Gate Roster',
                  style: TextStyle(
                    fontWeight: _currentView == 'duty-roster' ? FontWeight.bold : FontWeight.w500,
                    color: _currentView == 'duty-roster' ? Colors.white : const Color(0xFF1E293B),
                    fontSize: 13.5,
                  ),
                ),
                leading: Icon(
                  Icons.calendar_month_rounded,
                  color: _currentView == 'duty-roster' ? Colors.white : const Color(0xFF64748B),
                ),
                onTap: () {
                  _switchView('duty-roster');
                  Navigator.pop(context);
                },
              ),
            ),
            if (_isAttendanceStaff)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                child: ListTile(
                  dense: true,
                  tileColor: Colors.transparent,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  title: const Text(
                    'Facial Biometrics',
                    style: TextStyle(
                      fontWeight: FontWeight.w500,
                      color: Color(0xFF1E293B),
                      fontSize: 13.5,
                    ),
                  ),
                  leading: const Icon(
                    Icons.face_retouching_natural,
                    color: Color(0xFF64748B),
                  ),
                  trailing: _isFaceEnrolled
                      ? const Icon(Icons.check_circle, color: Color(0xFF16A34A), size: 16)
                      : const Icon(Icons.warning_amber_rounded, color: Color(0xFFD97706), size: 16),
                  onTap: () async {
                    final nav = Navigator.of(context);
                    nav.pop();
                    final token = await _getToken();
                    if (!mounted) return;
                    await nav.push(
                      MaterialPageRoute(
                        builder: (ctx) => FaceEnrollmentScreen(
                          user: widget.user,
                          token: token,
                          onEnrollmentComplete: _fetchFaceEnrollmentStatus,
                        ),
                      ),
                    );
                    _fetchFaceEnrollmentStatus();
                  },
                ),
              ),
            if (_isAttendanceStaff)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                child: ListTile(
                  dense: true,
                  tileColor: Colors.transparent,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  title: const Text(
                    'Shift Attendance',
                    style: TextStyle(
                      fontWeight: FontWeight.w500,
                      color: Color(0xFF1E293B),
                      fontSize: 13.5,
                    ),
                  ),
                  leading: const Icon(
                    Icons.how_to_reg_rounded,
                    color: Color(0xFF64748B),
                  ),
                  onTap: () async {
                    final nav = Navigator.of(context);
                    nav.pop();
                    final token = await _getToken();
                    if (!mounted) return;
                    await nav.push(
                      MaterialPageRoute(
                        builder: (ctx) => ShiftAttendanceScreen(
                          user: widget.user,
                          token: token,
                        ),
                      ),
                    );
                  },
                ),
              ),
            if (_canViewGateStaffingMonitor)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                child: ListTile(
                  dense: true,
                  tileColor: Colors.transparent,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  title: const Text(
                    'Staff Attendance',
                    style: TextStyle(
                      fontWeight: FontWeight.w500,
                      color: Color(0xFF1E293B),
                      fontSize: 13.5,
                    ),
                  ),
                  leading: const Icon(
                    Icons.grid_view_rounded,
                    color: Color(0xFF64748B),
                  ),
                  onTap: () async {
                    final nav = Navigator.of(context);
                    nav.pop();
                    final token = await _getToken();
                    if (!mounted) return;
                    await nav.push(
                      MaterialPageRoute(
                        builder: (ctx) => SupervisorAttendanceScreen(
                          user: widget.user,
                          token: token,
                        ),
                      ),
                    );
                  },
                ),
              ),
            ..._systemModules.where((m) {
              final slug = (m['slug'] ?? '').toString().toLowerCase();
              final name = (m['name'] ?? '').toString().toLowerCase();
              if (slug.contains('scope') || name.contains('scope')) return false;
              // Device Registry is strictly exclusive to Developer / System Admin
              if (m['slug'] == 'devices' || m['slug'] == 'device-registry') {
                final r = (widget.user['role'] ?? '').toString().toLowerCase();
                return r == 'developer' || r == 'system admin';
              }
              if (widget.user['role'] == 'Developer') return true;
              final allowed = widget.user['allowedModules'];
              return allowed is List && allowed.contains(m['slug']);
            }).map((m) {
              final isSelected = _currentView == m['slug'];
              return Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                child: ListTile(
                  dense: true,
                  tileColor: isSelected ? AppColors.primary : Colors.transparent,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  title: Text(
                    _getModuleTitle(m),
                    style: TextStyle(
                      fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                      color: isSelected ? Colors.white : const Color(0xFF1E293B),
                      fontSize: 13.5,
                    ),
                  ),
                  leading: Icon(
                    getIconForModule(m['slug']),
                    color: isSelected ? Colors.white : const Color(0xFF64748B),
                  ),
                  onTap: () {
                    _switchView(m['slug']);
                    Navigator.pop(context);
                  },
                ),
              );
            }),
            ],

            ListTile(
              title: const Text('Logout', style: TextStyle(color: AppColors.danger)),
              leading: const Icon(Icons.logout, color: AppColors.danger),
              onTap: () {
                HomeCacheService.instance.clearUserCache(_userId);
                LCGatesCacheService.instance.hardClear(_userId);
                ReportsCacheService.instance.clearUserCache(_userId);
                widget.onLogout();
              },
            ),
          ],
        ),
      ),
      body: _buildBody(),
    ),
  );
}

  Widget _buildBody() {
    if (_currentView == 'home') return _buildUserDashboard();
    if (_currentView == 'duty-roster' || _currentView == 'roster') {
      return DutyRosterScreen(user: widget.user, onBack: _handleBack);
    }
    if (_currentView == 'lc-gates') {
      return LCGatesScreen(
        user: widget.user,
        initialGateId: _targetGateId,
        initialTab: _targetGateTab,
        onBack: _handleBack,
      );
    }
    if (_currentView == 'reports') {
      return ReportsScreen(
        user: widget.user,
        onBack: () {
          _viewHistory.clear();
          setState(() => _currentView = 'home');
        },
      );
    }
    if (_currentView == 'manage-users') return _buildAdminDashboard();
    if (_currentView == 'roles') return RolesScreen(user: widget.user);
    if (_currentView == 'branding') return BrandingScreen(user: widget.user);
    if (_currentView == 'registration') return RegistrationBuilderScreen(user: widget.user);
    if (_currentView == 'cluster') return ClusterMainScreen(user: widget.user);
    if (_currentView == 'devices' || _currentView == 'device-registry') return DeviceRegistryScreen(user: widget.user);
    if (_currentView == 'profile') return ProfileScreen(user: widget.user);
    
    return Center(child: Text('Module $_currentView not implemented yet.'));
  }

  Widget _buildUserDashboard() {
    final summary = _dashboardSummary;
    // Configured gates only (exclude unconfigured gates from KPIs & Assigned Gate Cycles)
    final allSummaryGates = (summary != null && summary['gates'] is List) ? List<dynamic>.from(summary['gates']) : [];
    final gates = allSummaryGates.where((g) {
      if (g is! Map) return false;
      final st = (g['status'] ?? '').toString().toUpperCase();
      return g['isConfigured'] != false && st != 'UNCONFIGURED';
    }).toList();
    final totalConfiguredLCGates = summary?['totalConfiguredGates'] ?? summary?['totalConfiguredClusters'] ?? summary?['totalDevices'];
    final totalUnconfiguredLCGates = (summary?['totalUnconfiguredGates'] as num?)?.toInt() ?? 0;
    final totalLCGates = totalConfiguredLCGates ?? gates.length;
    final totalCyclesToday = summary?['totalCyclesToday'] ?? 0;
    final totalOpenGates = summary?['totalOpenGates'] ?? 0;
    final totalClosedGates = summary?['totalClosedGates'] ?? 0;
    final avgOpenFormatted = summary?['avgOpenFormatted']?.toString() ?? '--';
    final avgClosedFormatted = summary?['avgClosedFormatted']?.toString() ?? '--';
    final roleName = widget.user['role']?.toString() ?? 'User';

    return RefreshIndicator(
      onRefresh: () async {
        await _syncDashboardSummary(forceFullReload: true);
        await _fetchNotifications();
      },
      child: SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Hero Welcome Banner
            Container(
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF0F172A), Color(0xFF1E293B)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                borderRadius: BorderRadius.circular(16),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withOpacity(0.12),
                    blurRadius: 12,
                    offset: const Offset(0, 4),
                  )
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: double.infinity,
                    child: Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        Text(
                          'Hello, ${widget.user['fullName'] ?? 'User'}',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                          decoration: BoxDecoration(
                            color: const Color(0xFF0284C7).withOpacity(0.25),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(color: const Color(0xFF38BDF8).withOpacity(0.4)),
                          ),
                          child: Text(
                            roleName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Color(0xFF38BDF8),
                              fontSize: 11,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Level Crossing Operations & KPI Dashboard',
                    style: TextStyle(
                      color: Colors.grey.shade400,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 18),

            // Mandatory Facial Biometrics Registration Banner (Strictly For Gateman & Restkeeper)
            if (!_isFaceEnrolled && _isAttendanceStaff) ...[
              InkWell(
                onTap: () async {
                  final nav = Navigator.of(context);
                  final token = await _getToken();
                  if (!mounted) return;
                  await nav.push(
                    MaterialPageRoute(
                      builder: (ctx) => FaceEnrollmentScreen(
                        user: widget.user,
                        token: token,
                        onEnrollmentComplete: _fetchFaceEnrollmentStatus,
                      ),
                    ),
                  );
                  _fetchFaceEnrollmentStatus();
                },
                borderRadius: BorderRadius.circular(12),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFEF2F2),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: const Color(0xFFF87171), width: 1.5),
                    boxShadow: [
                      BoxShadow(color: Colors.red.withValues(alpha: 0.08), blurRadius: 6, offset: const Offset(0, 2)),
                    ],
                  ),
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFEE2E2),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: const Icon(Icons.face_retouching_natural, color: Color(0xFFDC2626), size: 22),
                      ),
                      const SizedBox(width: 12),
                      const Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Action Required: Register Face Biometrics',
                              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5, color: Color(0xFF991B1B)),
                            ),
                            SizedBox(height: 2),
                            Text(
                              'One-time facial registration required before shift check-in',
                              style: TextStyle(fontSize: 11.5, color: Color(0xFFB91C1C)),
                            ),
                          ],
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                        decoration: BoxDecoration(
                          color: const Color(0xFFDC2626),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: const Text('Register', style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold)),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
            ],

            // Duty Roster Quick Access Card
            InkWell(
              onTap: () {
                Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => DutyRosterScreen(user: widget.user)),
                );
              },
              borderRadius: BorderRadius.circular(12),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: const Color(0xFFCBD5E1)),
                  boxShadow: [
                    BoxShadow(color: Colors.black.withValues(alpha: 0.03), blurRadius: 6, offset: const Offset(0, 2)),
                  ],
                ),
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: const Color(0xFFEFF6FF),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: const Icon(Icons.assignment_ind_rounded, color: Color(0xFF1D4ED8), size: 22),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _cleanedRole.contains('gateman')
                                ? 'My Duty Shifts'
                                : 'Gate Roster',
                            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5, color: Color(0xFF0F172A)),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _cleanedRole.contains('gateman')
                                ? 'View your assigned LC Gate shifts & duty timings'
                                : (_isFieldSupervisor
                                    ? 'Manage daily, weekly, monthly & yearly gate shifts'
                                    : 'View daily, weekly, monthly & yearly gate shifts'),
                            style: TextStyle(fontSize: 11.5, color: Colors.grey.shade600),
                          ),
                        ],
                      ),
                    ),
                    const Icon(Icons.arrow_forward_ios_rounded, size: 14, color: AppColors.primary),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 10),

            // Shift Attendance (Biometric Check-In / Check-Out) Quick Access Card (Strictly For Gateman & Restkeeper)
            if (_isAttendanceStaff) ...[
              InkWell(
                onTap: () async {
                  final nav = Navigator.of(context);
                  final token = await _getToken();
                  if (!mounted) return;
                  await nav.push(
                    MaterialPageRoute(builder: (_) => ShiftAttendanceScreen(user: widget.user, token: token)),
                  );
                },
                borderRadius: BorderRadius.circular(12),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: const Color(0xFFCBD5E1)),
                    boxShadow: [
                      BoxShadow(color: Colors.black.withValues(alpha: 0.03), blurRadius: 6, offset: const Offset(0, 2)),
                    ],
                  ),
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: const Color(0xFFECFDF5),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: const Icon(Icons.how_to_reg_rounded, color: Color(0xFF059669), size: 22),
                      ),
                      const SizedBox(width: 12),
                      const Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Shift Attendance (Check-In / Out)',
                              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5, color: Color(0xFF0F172A)),
                            ),
                            SizedBox(height: 2),
                            Text(
                              'Mark GPS-geofenced biometric facial attendance',
                              style: TextStyle(fontSize: 11.5, color: Color(0xFF64748B)),
                            ),
                          ],
                        ),
                      ),
                      const Icon(Icons.arrow_forward_ios_rounded, size: 14, color: AppColors.primary),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 10),
            ],
            if (_canViewGateStaffingMonitor) ...[
              const SizedBox(height: 10),
              InkWell(
                onTap: () async {
                  final nav = Navigator.of(context);
                  final token = await _getToken();
                  if (!mounted) return;
                  await nav.push(
                    MaterialPageRoute(builder: (_) => SupervisorAttendanceScreen(user: widget.user, token: token)),
                  );
                },
                borderRadius: BorderRadius.circular(12),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: const Color(0xFFCBD5E1)),
                    boxShadow: [
                      BoxShadow(color: Colors.black.withValues(alpha: 0.03), blurRadius: 6, offset: const Offset(0, 2)),
                    ],
                  ),
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: const Color(0xFFEFF6FF),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: const Icon(Icons.grid_view_rounded, color: Color(0xFF2563EB), size: 22),
                      ),
                      const SizedBox(width: 12),
                      const Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Staff Attendance',
                              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5, color: Color(0xFF0F172A)),
                            ),
                            SizedBox(height: 2),
                            Text(
                              'Check gate attendance & approve requests',
                              style: TextStyle(fontSize: 11.5, color: Color(0xFF64748B)),
                            ),
                          ],
                        ),
                      ),
                      const Icon(Icons.arrow_forward_ios_rounded, size: 14, color: AppColors.primary),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 16),

            // Top KPI Metric Cards Grid (6 Metric Tiles)
            Row(
              children: [
                Expanded(
                  child: _buildKpiCard(
                    title: 'Total LC Gates',
                    value: _loadingSummary ? '-' : '$totalLCGates',
                    icon: Icons.meeting_room_outlined,
                    iconColor: const Color(0xFF0284C7),
                    iconBg: const Color(0xFFE0F2FE),
                    subtitle: _loadingSummary
                        ? null
                        : (totalUnconfiguredLCGates > 0
                            ? '$totalLCGates configured (+$totalUnconfiguredLCGates unconfigured)'
                            : (summary != null ? 'Configured hardware gates' : null)),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _buildKpiCard(
                    title: 'Cycles Today',
                    value: _loadingSummary ? '-' : '$totalCyclesToday',
                    icon: Icons.history,
                    iconColor: const Color(0xFFD97706),
                    iconBg: const Color(0xFFFEF3C7),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: _buildKpiCard(
                    title: 'Currently Opened',
                    value: _loadingSummary ? '-' : '$totalOpenGates',
                    icon: Icons.lock_open_rounded,
                    iconColor: const Color(0xFFDC2626),
                    iconBg: const Color(0xFFFEE2E2),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _buildKpiCard(
                    title: 'Currently Closed',
                    value: _loadingSummary ? '-' : '$totalClosedGates',
                    icon: Icons.lock_rounded,
                    iconColor: const Color(0xFF059669),
                    iconBg: const Color(0xFFD1FAE5),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: _buildKpiCard(
                    title: 'Avg Open Time',
                    value: _loadingSummary ? '-' : avgOpenFormatted,
                    icon: Icons.timer_outlined,
                    iconColor: const Color(0xFF0284C7),
                    iconBg: const Color(0xFFE0F2FE),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _buildKpiCard(
                    title: 'Avg Closed Time',
                    value: _loadingSummary ? '-' : avgClosedFormatted,
                    icon: Icons.lock_clock_outlined,
                    iconColor: const Color(0xFFD97706),
                    iconBg: const Color(0xFFFEF3C7),
                  ),
                ),
              ],
            ),

            // Live Synchronization & Freshness Status Bar
            Container(
              margin: const EdgeInsets.only(top: 12, bottom: 4),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: BoxDecoration(
                color: const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: const Color(0xFFE2E8F0),
                ),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Row(
                      children: [
                        Icon(
                          _isSyncing ? Icons.sync_rounded : Icons.check_circle_outline_rounded,
                          size: 14,
                          color: _isSyncing ? const Color(0xFF0284C7) : const Color(0xFF059669),
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            _isSyncing
                                ? 'Synchronizing live gate telemetry...'
                                : 'Verified • Synced ${_formatSyncTime(_lastSyncedAt)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w500,
                              color: Color(0xFF475569),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  InkWell(
                    onTap: _isSyncing ? null : () => _syncDashboardSummary(forceFullReload: true),
                    borderRadius: BorderRadius.circular(4),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                      child: Row(
                        children: [
                          if (_isSyncing)
                            const SizedBox(
                              width: 10,
                              height: 10,
                              child: CircularProgressIndicator(strokeWidth: 1.5, color: Color(0xFF0284C7)),
                            )
                          else
                            const Icon(Icons.refresh, size: 14, color: Color(0xFF0284C7)),
                          const SizedBox(width: 3),
                          const Text(
                            'Sync',
                            style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Color(0xFF0284C7)),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 20),

            // Gate Cycles Transition Slider
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  'Assigned Gate Cycles',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: Color(0xFF0F172A),
                  ),
                ),
                if (gates.isNotEmpty)
                  Text(
                    '${gates.length} gates',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Colors.grey.shade600),
                  ),
              ],
            ),

            const SizedBox(height: 12),

            if (_loadingSummary && gates.isEmpty)
              Container(
                height: 180,
                alignment: Alignment.center,
                child: const CircularProgressIndicator(),
              )
            else if (gates.isEmpty)
              Container(
                padding: const EdgeInsets.all(24),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.grey.shade200),
                ),
                alignment: Alignment.center,
                child: Column(
                  children: [
                    Icon(Icons.meeting_room_outlined, size: 40, color: Colors.grey.shade400),
                    const SizedBox(height: 8),
                    const Text(
                      'No LC Gates assigned yet',
                      style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Assigned scope group gates will appear here.',
                      style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
                    ),
                  ],
                ),
              )
            else
              SizedBox(
                height: 260,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: gates.length,
                  separatorBuilder: (_, __) => const SizedBox(width: 14),
                  itemBuilder: (context, index) {
                    final raw = gates[index];
                    if (raw is! Map) return const SizedBox.shrink();
                    final gate = Map<String, dynamic>.from(raw);
                    final gateId = gate['id'] is int ? gate['id'] as int : int.tryParse(gate['id']?.toString() ?? '') ?? 0;
                    final lcNumber = gate['lcNumber']?.toString() ?? 'LC-GATE';
                    final location = gate['locationName'] ?? '';
                    final zone = gate['zone'] ?? '';
                    final division = gate['division'] ?? '';
                    final gateStatus = (gate['status'] ?? 'NO_TELEMETRY').toString().toUpperCase();
                    final isOpen = gateStatus == 'OPEN';
                    final isClosed = gateStatus == 'CLOSED';
                    final isNoTelemetry = !isOpen && !isClosed;
                    final todayCycles = gate['todayCycles'] ?? 0;
                    final totalCycles = gate['totalCycles'] ?? 0;
                    final gateAvgOpen = gate['avgOpenFormatted']?.toString() ?? '--';
                    final gateAvgClosed = gate['avgClosedFormatted']?.toString() ?? '--';
                    final lastClosedFormatted = gate['lastClosedFormatted'] ?? 'No recorded closure';
                    final isSolar = gate['powerSource'] == 'SOLAR';
                    final isSelected = _activeGateId == gateId;

                    return InkWell(
                      onTap: () => _navigateToGate(gateId, 'about'),
                      borderRadius: BorderRadius.circular(14),
                      child: Container(
                        width: 295,
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: isSelected ? const Color(0xFFF0F9FF) : Colors.white,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: isSelected ? const Color(0xFF0284C7) : Colors.grey.shade200,
                            width: isSelected ? 2 : 1,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: isSelected
                                  ? const Color(0xFF0284C7).withOpacity(0.12)
                                  : Colors.black.withOpacity(0.03),
                              blurRadius: 8,
                              offset: const Offset(0, 3),
                            )
                          ],
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            // Header Row
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Flexible(
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Flexible(
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                          decoration: BoxDecoration(
                                            color: const Color(0xFF0F172A),
                                            borderRadius: BorderRadius.circular(6),
                                          ),
                                          child: Text(
                                            lcNumber,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              color: Colors.white,
                                              fontWeight: FontWeight.bold,
                                              fontSize: 12,
                                            ),
                                          ),
                                        ),
                                      ),
                                      if (isSolar) ...[
                                        const SizedBox(width: 6),
                                        Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                          decoration: BoxDecoration(
                                            color: Colors.amber.shade50,
                                            borderRadius: BorderRadius.circular(4),
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(Icons.wb_sunny_rounded, size: 10, color: Colors.amber.shade800),
                                              const SizedBox(width: 2),
                                              Text(
                                                'Solar',
                                                style: TextStyle(
                                                  fontSize: 10,
                                                  fontWeight: FontWeight.bold,
                                                  color: Colors.amber.shade800,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                  decoration: BoxDecoration(
                                    color: isNoTelemetry
                                        ? const Color(0xFFF1F5F9)
                                        : (isOpen ? const Color(0xFFFEE2E2) : const Color(0xFFD1FAE5)),
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(
                                      color: isNoTelemetry
                                          ? const Color(0xFFCBD5E1)
                                          : (isOpen ? const Color(0xFFFECACA) : const Color(0xFFA7F3D0)),
                                    ),
                                  ),
                                  child: Text(
                                    isNoTelemetry ? '● WAITING FOR STATUS' : (isOpen ? '● OPEN' : '● CLOSED'),
                                    style: TextStyle(
                                      color: isNoTelemetry
                                          ? const Color(0xFF475569)
                                          : (isOpen ? const Color(0xFFDC2626) : const Color(0xFF059669)),
                                      fontSize: 10,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                              ],
                            ),

                            // Location
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  location,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 13,
                                    color: Color(0xFF0F172A),
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                Text(
                                  [
                                    if (zone.toString().isNotEmpty) zone.toString(),
                                    if (division.toString().isNotEmpty) '$division Division',
                                  ].join(' • ').isEmpty
                                      ? '—'
                                      : [
                                          if (zone.toString().isNotEmpty) zone.toString(),
                                          if (division.toString().isNotEmpty) '$division Division',
                                        ].join(' • '),
                                  style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ],
                            ),

                            // Metric Box with Cycles & Average Open/Closed Timings
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                              decoration: BoxDecoration(
                                color: isSelected ? Colors.white : Colors.grey.shade50,
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(color: Colors.grey.shade200),
                              ),
                              child: Column(
                                children: [
                                  Row(
                                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                    children: [
                                      Row(
                                        children: [
                                          const Icon(Icons.history, color: Color(0xFF0284C7), size: 18),
                                          const SizedBox(width: 8),
                                          Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              const Text(
                                                'CYCLES TODAY',
                                                style: TextStyle(
                                                  fontSize: 9,
                                                  fontWeight: FontWeight.bold,
                                                  color: Colors.grey,
                                                ),
                                              ),
                                              Text(
                                                '$todayCycles times',
                                                style: const TextStyle(
                                                  fontSize: 13,
                                                  fontWeight: FontWeight.bold,
                                                  color: Color(0xFF0F172A),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ],
                                      ),
                                      Text(
                                        'Total: $totalCycles',
                                        style: TextStyle(fontSize: 10.5, color: Colors.grey.shade600),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFFF1F5F9),
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: Row(
                                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                      children: [
                                        Flexible(
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              const Icon(Icons.lock_open, size: 11, color: Color(0xFF0284C7)),
                                              const SizedBox(width: 3),
                                              Flexible(
                                                child: Text(
                                                  'Avg Open: $gateAvgOpen',
                                                  overflow: TextOverflow.ellipsis,
                                                  style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                        Container(width: 1, height: 12, margin: const EdgeInsets.symmetric(horizontal: 4), color: Colors.grey.shade300),
                                        Flexible(
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              const Icon(Icons.lock_outline, size: 11, color: Color(0xFFD97706)),
                                              const SizedBox(width: 3),
                                              Flexible(
                                                child: Text(
                                                  'Avg Closed: $gateAvgClosed',
                                                  overflow: TextOverflow.ellipsis,
                                                  style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),

                            // Last Closed Time
                            Row(
                              children: [
                                Icon(Icons.schedule, size: 13, color: Colors.grey.shade500),
                                const SizedBox(width: 4),
                                Expanded(
                                  child: Text(
                                    'Last Closed: $lastClosedFormatted',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: Colors.grey.shade700,
                                      fontWeight: FontWeight.w500,
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ],
                            ),

                            // Full-width Action Button
                            SizedBox(
                              width: double.infinity,
                              child: ElevatedButton.icon(
                                onPressed: () => _navigateToGate(gateId, 'about'),
                                icon: const Icon(Icons.info_outline, size: 14),
                                label: const Text('View Gate Details & Logs', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold)),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: const Color(0xFF0F172A),
                                  foregroundColor: Colors.white,
                                  padding: const EdgeInsets.symmetric(vertical: 7),
                                  minimumSize: Size.zero,
                                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),

            const SizedBox(height: 24),

            // India LC Gate Clusters Map Card (Dedicated Entry Point)
            Container(
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: Colors.grey.shade200),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withOpacity(0.03),
                    blurRadius: 10,
                    offset: const Offset(0, 3),
                  ),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: const Color(0xFFE0F2FE),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: const Icon(Icons.map_rounded, color: Color(0xFF0284C7), size: 20),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text(
                                    'India LC Gates Map',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.bold,
                                      color: Color(0xFF0F172A),
                                    ),
                                  ),
                                  Text(
                                    '${gates.length} assigned railway gates',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 11.5, color: Colors.grey.shade600),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Row(
                        children: [
                          Container(
                            width: 8,
                            height: 8,
                            decoration: const BoxDecoration(
                              color: Color(0xFF059669),
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 4),
                          Text('$totalClosedGates', style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Color(0xFF059669))),
                          const SizedBox(width: 8),
                          Container(
                            width: 8,
                            height: 8,
                            decoration: const BoxDecoration(
                              color: Color(0xFFDC2626),
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 4),
                          Text('$totalOpenGates', style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Color(0xFFDC2626))),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  ElevatedButton.icon(
                    onPressed: () async {
                      final token = await _getToken();
                      if (!mounted) return;
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => FullScreenMapScreen(
                            user: widget.user,
                            token: token,
                            initialGates: gates,
                            onNavigateToGate: _navigateToGate,
                          ),
                        ),
                      );
                    },
                    icon: const Icon(Icons.explore_outlined, size: 18),
                    label: const Text('View All Gates on Map', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF0F172A),
                      foregroundColor: Colors.white,
                      minimumSize: const Size(double.infinity, 44),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      elevation: 0,
                    ),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }

  Widget _buildKpiCard({
    required String title,
    required String value,
    String? subtitle,
    required IconData icon,
    required Color iconColor,
    required Color iconBg,
  }) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.grey.shade200),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.02),
            blurRadius: 6,
            offset: const Offset(0, 2),
          )
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Text(
                  title.toUpperCase(),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                    color: Colors.grey.shade600,
                    letterSpacing: 0.5,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: iconBg,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(icon, color: iconColor, size: 16),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            value,
            style: const TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.bold,
              color: Color(0xFF0F172A),
            ),
          ),
          if (subtitle != null && subtitle.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              subtitle,
              style: TextStyle(fontSize: 10.5, color: Colors.grey.shade500),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildAdminDashboard() {
    return DefaultTabController(
      length: 2,
      child: Column(
        children: [
          TabBar(
            labelColor: AppColors.primary,
            tabs: [
              const Tab(text: 'Existing Users'),
              Tab(text: 'Pending Approval (${_pendingRequests.length})'),
            ]
          ),
          Expanded(
            child: TabBarView(
              children: [
                _buildExistingUsersTab(),
                _buildPendingUsersTab(_pendingRequests),
              ]
            )
          )
        ],
      ),
    );
  }

  List<dynamic> _getAllowedAssignableRoles(Map<String, dynamic> req) {
    if (_isDeveloper) {
      return _roles;
    }

    // Backend provides authorized role names explicitly in req['allowedRoleNames'] if available
    final rawAllowedNames = req['allowedRoleNames'];
    if (rawAllowedNames is List && rawAllowedNames.isNotEmpty) {
      final allowedSet = rawAllowedNames.map((e) => e.toString().toLowerCase().trim()).toSet();
      return _roles.where((r) {
        final rName = (r['name'] ?? '').toString().toLowerCase().trim();
        if (rName == 'developer' || r['id'] == 1) return false;
        return allowedSet.contains(rName);
      }).toList();
    }

    // Fallback: Railway hierarchy seniority matrix
    final viewerRole = (widget.user['role'] ?? '').toString();
    final seniorityMap = <String, int>{
      'General Manager': 0,
      'Principal Chief Engineer': 0,
      'Senior DOM': 1,
      'Senior DEN': 1,
      'DOM': 2,
      'DEN': 2,
      'ADOM/AOM': 3,
      'ADEN': 3,
      'CPWI': 4,
      'PWI': 5,
      'Engineering Supervisor': 5,
      'Supervisor': 5,
      'Restkeeper': 6,
      'Station Master': 6,
      'Gateman': 7,
    };

    final deptMap = <String, String>{
      'General Manager': 'Operations',
      'Principal Chief Engineer': 'Engineering',
      'Senior DOM': 'Operations',
      'DOM': 'Operations',
      'ADOM/AOM': 'Operations',
      'Station Master': 'Operations',
      'Senior DEN': 'Engineering',
      'DEN': 'Engineering',
      'ADEN': 'Engineering',
      'CPWI': 'Engineering',
      'PWI': 'Engineering',
      'Engineering Supervisor': 'Engineering',
      'Supervisor': 'Engineering',
      'Restkeeper': 'Engineering',
      'Gateman': 'Engineering',
    };

    final viewerSeniority = seniorityMap[viewerRole] ?? 99;
    final viewerDept = deptMap[viewerRole] ?? (widget.user['department'] ?? '').toString();

    return _roles.where((r) {
      final rName = (r['name'] ?? '').toString();

      // Rule 1: Developer role can only be assigned by Developer
      if (rName.toLowerCase() == 'developer' || r['id'] == 1) {
        return false;
      }

      // Exclude umbrella administrative roles
      if (rName == 'Zone Officer' || rName == 'Division Officer') {
        return false;
      }

      // Rule 2: Subordinates only (strictly lower authority = higher seniority number)
      final targetSeniority = seniorityMap[rName];
      if (targetSeniority == null || targetSeniority <= viewerSeniority) {
        return false;
      }

      // Rule 3: Department match
      final targetDept = deptMap[rName];
      if (targetDept != null && viewerDept.isNotEmpty && targetDept.toLowerCase() != viewerDept.toLowerCase()) {
        return false;
      }

      return true;
    }).toList();
  }

  Widget _buildPendingUsersTab(List<dynamic> pending) {
    if (_isLoading) return const Center(child: CircularProgressIndicator());
    if (pending.isEmpty) return const Center(child: Text('No pending requests.'));
    
    return ListView.builder(
      padding: const EdgeInsets.all(16),
      itemCount: pending.length,
      itemBuilder: (c, i) {
        final req = pending[i];
        final reqId = req['id'];
        final reqData = json.decode(req['data'] ?? '{}');
        final form = req['form'] is Map ? Map<String, dynamic>.from(req['form'] as Map) : null;

        // Resolve requested role ID and role name from request or form data
        int? reqRoleId = req['requestedRoleId'];
        if (reqRoleId == null && reqData is Map) {
          if (reqData['roleId'] != null) {
            reqRoleId = int.tryParse(reqData['roleId'].toString());
          } else if (reqData['requestedRoleId'] != null) {
            reqRoleId = int.tryParse(reqData['requestedRoleId'].toString());
          }
        }

        String? reqRoleName = req['requestedRoleName'];
        if (reqRoleName == null && reqRoleId != null) {
          final found = _roles.firstWhere(
            (r) => r['id'] == reqRoleId,
            orElse: () => null,
          );
          if (found != null) {
            reqRoleName = found['name'];
          }
        }
        if (reqRoleName == null && req['designation'] != null) {
          reqRoleName = req['designation'];
        }

        // Resolve allowed assignable roles for the current viewer
        final allowedRoles = _getAllowedAssignableRoles(req);

        // Determine currently selected role: strictly default to requested role (e.g. Senior DEN)
        int? selectedRole = _pendingRoleSelections[reqId];
        if (selectedRole == null || !allowedRoles.any((r) => r['id'] == selectedRole)) {
          if (reqRoleId != null && allowedRoles.any((r) => r['id'] == reqRoleId)) {
            selectedRole = reqRoleId;
          } else if (allowedRoles.isNotEmpty) {
            // Match by name or default to requested role before index 0
            final match = allowedRoles.firstWhere(
              (r) => reqRoleName != null && (r['name'] ?? '').toString().toLowerCase().trim() == reqRoleName.toLowerCase().trim(),
              orElse: () => null,
            );
            selectedRole = match != null ? match['id'] : allowedRoles[0]['id'];
          } else {
            selectedRole = null;
          }
          if (selectedRole != null && reqId != null) {
            _pendingRoleSelections[reqId] = selectedRole;
          }
        }

        // Track in-flight approval status for smooth Pending -> Approving -> Approved transition
        final reqState = _requestApprovalStates[reqId] ?? 'PENDING';
        final isProcessing = reqState == 'APPROVING' || reqState == 'APPROVED' || reqState == 'REJECTING';

        Widget statusBadge;
        if (reqState == 'APPROVING') {
          statusBadge = Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(color: Colors.blue.shade100, borderRadius: BorderRadius.circular(16)),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 10,
                  height: 10,
                  child: CircularProgressIndicator(strokeWidth: 2, color: Colors.blue.shade900),
                ),
                const SizedBox(width: 6),
                Text('APPROVING...', style: TextStyle(color: Colors.blue.shade900, fontSize: 10, fontWeight: FontWeight.bold)),
              ],
            ),
          );
        } else if (reqState == 'APPROVED') {
          statusBadge = Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(color: Colors.green.shade100, borderRadius: BorderRadius.circular(16)),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.check_circle_rounded, size: 12, color: Colors.green.shade900),
                const SizedBox(width: 4),
                Text('APPROVED ✓', style: TextStyle(color: Colors.green.shade900, fontSize: 10, fontWeight: FontWeight.bold)),
              ],
            ),
          );
        } else if (reqState == 'REJECTING') {
          statusBadge = Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(color: Colors.red.shade100, borderRadius: BorderRadius.circular(16)),
            child: Text('REJECTING...', style: TextStyle(color: Colors.red.shade900, fontSize: 10, fontWeight: FontWeight.bold)),
          );
        } else {
          statusBadge = Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(color: Colors.orange.shade100, borderRadius: BorderRadius.circular(16)),
            child: Text('PENDING', style: TextStyle(color: Colors.orange.shade900, fontSize: 10, fontWeight: FontWeight.bold)),
          );
        }

        // Find best display name for user
        String displayName = reqData['fullName'] ?? '';
        if (displayName.isEmpty) {
          for (var entry in reqData.entries) {
            final info = _resolveFieldInfo(form, entry.key);
            if (info['label'].toString().toLowerCase().contains('name') && entry.value.toString().isNotEmpty) {
              displayName = entry.value.toString();
              break;
            }
          }
        }
        if (displayName.isEmpty) displayName = 'Pending User';
        
        return Card(
          elevation: 2,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          color: Colors.white,
          margin: const EdgeInsets.only(bottom: 16),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Expanded(
                      child: Text(displayName, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 18, color: AppColors.primary)),
                    ),
                    statusBadge,
                  ],
                ),
                if (form != null && form['name'] != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text('Form: ${form['name']}', style: TextStyle(fontSize: 12, color: Colors.grey.shade600, fontStyle: FontStyle.italic)),
                  ),
                if (req['hasConflict'] == true) ...[
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.only(top: 10, bottom: 2),
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFEE2E2),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0xFFFCA5A5)),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Icon(Icons.warning_amber_rounded, size: 18, color: Color(0xFFB91C1C)),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Conflict: ${((req['conflictReasons'] as List?) ?? []).join(" • ")}',
                            style: const TextStyle(color: Color(0xFFB91C1C), fontSize: 12, fontWeight: FontWeight.bold),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const Divider(height: 24),
                ...reqData.entries.where((e) {
                  final kLower = e.key.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
                  if (kLower.contains('password')) return false;
                  // Skip raw role ID fields from being dumped as generic attributes
                  if (kLower == 'roleid' || kLower == 'requestedroleid' || kLower == 'role') return false;
                  // Skip internal system fields and null/empty attributes
                  if (kLower == 'stationid' || kLower == 'gateids' || kLower == 'gateid' ||
                      kLower == 'declarationconfirmed' || kLower == 'confirm' ||
                      kLower == 'declaration' || kLower == 'agreed' || kLower == 'terms' ||
                      kLower == 'idcard' || kLower == 'form') return false;
                  final valStr = e.value?.toString().trim() ?? '';
                  if (valStr.isEmpty || valStr == 'null' || valStr == '[]') return false;
                  if (e.value is List && (e.value as List).isEmpty) return false;
                  return true;
                }).map((e) {
                  final fieldInfo = _resolveFieldInfo(form, e.key);
                  final label = fieldInfo['label'] ?? e.key;
                  final isImg = _isImageUrl(e.value, fieldInfo['type']);

                  return Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(flex: 2, child: Text(label, style: TextStyle(color: Colors.grey.shade700, fontSize: 13, fontWeight: FontWeight.w600))),
                        Expanded(
                          flex: 3, 
                          child: isImg
                              ? Align(alignment: Alignment.centerLeft, child: _buildImageThumbnail(e.value.toString(), label))
                              : Text(e.value.toString(), style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500)),
                        ),
                      ],
                    ),
                  );
                }),
                const SizedBox(height: 8),

                // Clean Station and Requested Gate display
                Builder(
                  builder: (context) {
                    final reqStation = req['station'];
                    final stationStr = reqStation is Map
                        ? '${reqStation['name'] ?? ''} (${reqStation['code'] ?? ''})'.trim()
                        : (reqData['station']?.toString() ?? '');

                    final List<dynamic> requestedGates = req['requestedGates'] is List ? req['requestedGates'] : [];
                    String requestedGateStr = '';
                    if (requestedGates.isNotEmpty) {
                      requestedGateStr = requestedGates.map((g) => _cleanLcNumber(g)).where((s) => s.isNotEmpty).join(', ');
                    } else if (reqData['gateids'] != null || reqData['gateId'] != null) {
                      final rawG = reqData['gateids'] ?? reqData['gateId'];
                      if (rawG is List) {
                        requestedGateStr = rawG.map((g) => _cleanLcNumber(g)).where((s) => s.isNotEmpty).join(', ');
                      } else {
                        requestedGateStr = _cleanLcNumber(rawG);
                      }
                    }

                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (stationStr.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(flex: 2, child: Text('Station', style: TextStyle(color: Colors.grey.shade700, fontSize: 13, fontWeight: FontWeight.w600))),
                                Expanded(flex: 3, child: Text(stationStr, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Color(0xFF1E293B)))),
                              ],
                            ),
                          ),
                        if (requestedGateStr.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(flex: 2, child: Text('Requested Gate', style: TextStyle(color: Colors.grey.shade700, fontSize: 13, fontWeight: FontWeight.w600))),
                                Expanded(
                                  flex: 3,
                                  child: Align(
                                    alignment: Alignment.centerLeft,
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                      decoration: BoxDecoration(
                                        color: const Color(0xFFEFF6FF),
                                        borderRadius: BorderRadius.circular(6),
                                        border: Border.all(color: const Color(0xFFBFDBFE)),
                                      ),
                                      child: Text(
                                        requestedGateStr,
                                        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: Color(0xFF1D4ED8)),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 6),

                // Railway Safety Exam & Course Status for Pending Candidate
                if (req['pmeExpiryDate'] != null || req['rcExpiryDate'] != null || (reqRoleName ?? '').toLowerCase().contains('gateman') || (reqRoleName ?? '').toLowerCase().contains('restkeeper')) ...[
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.only(bottom: 12),
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0xFFE2E8F0)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Row(
                          children: [
                            Icon(Icons.medical_services_outlined, size: 14, color: AppColors.primary),
                            SizedBox(width: 6),
                            Text('Safety & Medical Qualifications:', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: Color(0xFF334155))),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          children: [
                            _buildExamChip('PME', req['pmeExpiryDate']?.toString(), req['pmeStatus']?.toString()),
                            _buildExamChip('RC', req['rcExpiryDate']?.toString(), req['rcStatus']?.toString()),
                          ],
                        ),
                        if (req['pmeCertificateNo'] != null && req['pmeCertificateNo'].toString().trim().isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text('PME Memo No: ${req['pmeCertificateNo']}', style: const TextStyle(fontSize: 11, color: Color(0xFF64748B))),
                        ],
                        if (req['rcInstitute'] != null && req['rcInstitute'].toString().trim().isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text('RC Training Institute: ${req['rcInstitute']}', style: const TextStyle(fontSize: 11, color: Color(0xFF64748B))),
                        ],
                      ],
                    ),
                  ),
                ],

                // Role approval section:
                // Admin only can change/assign a role. Other users strictly approve the requested role.
                if (_isDeveloper && allowedRoles.isNotEmpty) ...[
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.only(bottom: 12),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: const Color(0xFFEFF6FF),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0xFFBFDBFE)),
                    ),
                    child: Row(
                      children: [
                        const Icon(Icons.verified_user_outlined, size: 18, color: Color(0xFF1D4ED8)),
                        const SizedBox(width: 8),
                        Text('Requested Role: ', style: TextStyle(fontSize: 13, color: Colors.grey.shade700, fontWeight: FontWeight.w600)),
                        Expanded(
                          child: Text(
                            reqRoleName ?? 'Role #$reqRoleId',
                            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: Color(0xFF1D4ED8)),
                          ),
                        ),
                      ],
                    ),
                  ),
                  DropdownButtonFormField<int>(
                    value: selectedRole,
                    decoration: InputDecoration(
                      labelText: 'Assign Role (Admin Override)',
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8)
                    ),
                    items: allowedRoles.map((e) => DropdownMenuItem<int>(
                      value: e['id'],
                      child: Text('${e['name']}${e['id'] == reqRoleId ? ' (Requested)' : ''}'),
                    )).toList(),
                    onChanged: isProcessing ? null : (v) {
                      if (v != null) {
                        setState(() {
                          _pendingRoleSelections[reqId] = v;
                        });
                      }
                    },
                  ),
                ] else ...[
                  // Non-admin approvers: Locked to requested role, zero dropdown tampering
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    decoration: BoxDecoration(
                      color: const Color(0xFFEFF6FF),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0xFFBFDBFE)),
                    ),
                    child: Row(
                      children: [
                        const Icon(Icons.verified_user_rounded, size: 20, color: Color(0xFF1D4ED8)),
                        const SizedBox(width: 10),
                        Text(
                          'Role to Approve: ',
                          style: TextStyle(fontSize: 13, color: Colors.grey.shade700, fontWeight: FontWeight.w600),
                        ),
                        Expanded(
                          child: Text(
                            reqRoleName ?? 'Requested Official Role',
                            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Color(0xFF1D4ED8)),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 20),
                Row(
                  children: [
                    Expanded(
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: (req['hasConflict'] == true || isProcessing) ? Colors.grey : AppColors.success,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                          padding: const EdgeInsets.symmetric(vertical: 12)
                        ),
                        onPressed: isProcessing ? null : () {
                          if (req['hasConflict'] == true) {
                            final reasons = ((req['conflictReasons'] as List?) ?? []).join('; ');
                            AppFeedback.showError(
                              context,
                              'Cannot approve: $reasons. Please reject this request or resolve the duplicate user first.',
                            );
                            return;
                          }
                          final targetRoleToAssign = _isDeveloper ? (selectedRole ?? reqRoleId) : reqRoleId;
                          String assignedRoleName = reqRoleName ?? 'Official Role';
                          if (_isDeveloper && selectedRole != null) {
                            final matchedRole = allowedRoles.firstWhere((r) => r['id'] == selectedRole, orElse: () => null);
                            if (matchedRole != null && matchedRole['name'] != null) {
                              assignedRoleName = matchedRole['name'];
                            }
                          }
                          _showApprovalConfirmationDialog(
                            context,
                            req,
                            targetRoleToAssign,
                            assignedRoleName,
                            displayName,
                          );
                        },
                        child: reqState == 'APPROVING'
                            ? Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: const [
                                  SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)),
                                  SizedBox(width: 8),
                                  Text('Approving...', style: TextStyle(fontWeight: FontWeight.bold, color: Colors.white)),
                                ],
                              )
                            : (reqState == 'APPROVED'
                                ? Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: const [
                                      Icon(Icons.check_circle_rounded, size: 16, color: Colors.white),
                                      SizedBox(width: 6),
                                      Text('Approved ✓', style: TextStyle(fontWeight: FontWeight.bold, color: Colors.white)),
                                    ],
                                  )
                                : const Text('Approve', style: TextStyle(fontWeight: FontWeight.bold, color: Colors.white))),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: AppColors.danger,
                          side: const BorderSide(color: AppColors.danger),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                          padding: const EdgeInsets.symmetric(vertical: 12)
                        ),
                        onPressed: isProcessing ? null : () => _showRejectRequestDialog(reqId, displayName),
                        child: reqState == 'REJECTING'
                            ? const Text('Rejecting...', style: TextStyle(fontWeight: FontWeight.bold))
                            : const Text('Reject', style: TextStyle(fontWeight: FontWeight.bold)),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      }
    );
  }
  Map<String, dynamic> _resolveFieldInfo(Map<String, dynamic>? form, String key) {
    if (form != null && form['schema'] != null) {
      try {
        final schemaRaw = form['schema'];
        final schema = schemaRaw is String ? json.decode(schemaRaw) : schemaRaw;
        final fields = schema is Map ? (schema['fields'] as List? ?? []) : (schema is List ? schema : []);
        
        Map<String, dynamic>? findInList(List<dynamic> list) {
          for (var item in list) {
            if (item is Map) {
              if (item['type'] == 'section' && item['children'] is List) {
                final found = findInList(item['children']);
                if (found != null) return found;
              } else if (item['name'] == key || item['id'] == key) {
                return Map<String, dynamic>.from(item);
              }
            }
          }
          return null;
        }

        final match = findInList(fields);
        if (match != null && match['label'] != null && match['label'].toString().trim().isNotEmpty) {
          return {
            'label': match['label'].toString(),
            'type': match['type']?.toString() ?? 'text'
          };
        }
      } catch (_) {}
    }

    return {'label': _humanizeKey(key), 'type': 'text'};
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
    if (normalized == 'roleid') return 'Requested Role ID';
    if (cleanKey.startsWith('field_')) {
      final sub = cleanKey.substring(6);
      return sub.length > 6 ? 'Custom Field (${sub.substring(sub.length - 4)})' : 'Custom Field ($sub)';
    }
    final spaced = cleanKey.replaceAllMapped(RegExp(r'([A-Z])'), (m) => ' ${m[0]}').replaceAll('_', ' ').trim();
    if (spaced.isEmpty) return key;
    return spaced[0].toUpperCase() + spaced.substring(1);
  }

  bool _isImageUrl(dynamic val, String? type) {
    if (val == null) return false;
    final str = val.toString().trim();
    if (type == 'image') return true;
    if (str.startsWith('http://') || str.startsWith('https://')) {
      final lower = str.toLowerCase();
      if (lower.contains('/image/upload/') || lower.endsWith('.png') || lower.endsWith('.jpg') || lower.endsWith('.jpeg') || lower.endsWith('.webp') || lower.endsWith('.gif')) {
        return true;
      }
    }
    return false;
  }

  Widget _buildImageThumbnail(String url, String label) {
    return InkWell(
      onTap: () {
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
                          loadingBuilder: (c, child, p) => p == null ? child : const Center(child: Padding(padding: EdgeInsets.all(24), child: CircularProgressIndicator())),
                          errorBuilder: (c, e, s) => const Padding(padding: EdgeInsets.all(24), child: Text('Failed to load image')),
                        ),
                      ),
                    ],
                  ),
                ),
                Positioned(
                  top: 4,
                  right: 4,
                  child: IconButton(
                    icon: const CircleAvatar(backgroundColor: Colors.black54, radius: 14, child: Icon(Icons.close, color: Colors.white, size: 16)),
                    onPressed: () => Navigator.pop(ctx),
                  ),
                ),
              ],
            ),
          ),
        );
      },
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
              url,
              fit: BoxFit.cover,
              width: double.infinity,
              height: double.infinity,
              errorBuilder: (context, error, stackTrace) => const Center(child: Icon(Icons.broken_image, size: 20, color: Colors.grey)),
            ),
            Positioned(
              bottom: 2,
              right: 2,
              child: Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(4)),
                child: const Icon(Icons.zoom_in, color: Colors.white, size: 12),
              ),
            )
          ],
        ),
      ),
    );
  }

  String? _expandedRole;

  Widget _buildDeptFilterChip(String dept, String label) {
    final isSelected = _userDepartmentFilter == dept;
    return ChoiceChip(
      label: Text(
        label,
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
          color: isSelected ? Colors.white : Colors.grey.shade700,
        ),
      ),
      selected: isSelected,
      selectedColor: AppColors.primary,
      backgroundColor: Colors.grey.shade100,
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: isSelected ? AppColors.primary : Colors.grey.shade300),
      ),
      onSelected: (_) {
        setState(() => _userDepartmentFilter = dept);
      },
    );
  }

  Widget _buildStatusFilterChip(String status, String label) {
    final isSelected = _userStatusFilter == status;
    return ChoiceChip(
      label: Text(
        label,
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
          color: isSelected ? Colors.white : Colors.grey.shade700,
        ),
      ),
      selected: isSelected,
      selectedColor: AppColors.primary,
      backgroundColor: Colors.grey.shade100,
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: isSelected ? AppColors.primary : Colors.grey.shade300),
      ),
      onSelected: (_) {
        setState(() => _userStatusFilter = status);
      },
    );
  }

  Widget _buildExistingUsersTab() {
    if (_isLoading) return const Center(child: CircularProgressIndicator());

    // Compute department counts across all non-pending users
    final nonPendingUsers = _users.where((u) => u['status'] != 'PENDING').toList();
    final totalCount = nonPendingUsers.length;
    final engCount = nonPendingUsers.where((u) => _getDepartmentForRole((u['role']?['name'] ?? '').toString()) == 'ENGINEERING').length;
    final opsCount = nonPendingUsers.where((u) => _getDepartmentForRole((u['role']?['name'] ?? '').toString()) == 'OPERATING').length;
    final adminCount = nonPendingUsers.where((u) => _getDepartmentForRole((u['role']?['name'] ?? '').toString()) == 'ADMIN').length;

    // Filter users based on search query, department, and status filter
    final filteredUsers = _users.where((u) {
      if (u['status'] == 'PENDING') return false;

      // Department filter
      if (_userDepartmentFilter != 'ALL') {
        final rName = (u['role']?['name'] ?? '').toString();
        final userDept = _getDepartmentForRole(rName);
        if (userDept != _userDepartmentFilter) return false;
      }

      // Status filter
      if (_userStatusFilter != 'ALL' && u['status'] != _userStatusFilter) {
        return false;
      }

      // Search query
      if (_userSearchQuery.trim().isNotEmpty) {
        final q = _userSearchQuery.trim().toLowerCase();
        final name = (u['fullName'] ?? '').toString().toLowerCase();
        final empId = (u['employeeId'] ?? '').toString().toLowerCase();
        final dept = (u['department'] ?? '').toString().toLowerCase();
        final email = (u['email'] ?? '').toString().toLowerCase();
        final mobile = (u['mobile'] ?? '').toString().toLowerCase();
        final role = (u['role']?['name'] ?? '').toString().toLowerCase();

        final matches = name.contains(q) ||
            empId.contains(q) ||
            dept.contains(q) ||
            email.contains(q) ||
            mobile.contains(q) ||
            role.contains(q);

        if (!matches) return false;
      }

      return true;
    }).toList();
    
    final Map<String, List<dynamic>> grouped = {};
    for (var u in filteredUsers) {
      final rn = (u['role']?['name'] ?? 'Unknown').toString();
      if (!grouped.containsKey(rn)) grouped[rn] = [];
      grouped[rn]!.add(u);
    }

    // Sort roles strictly by Indian Railways seniority hierarchy
    final sortedRoles = grouped.keys.toList()
      ..sort((a, b) {
        final rankA = _roleSeniority[a.trim().toLowerCase()] ?? 999;
        final rankB = _roleSeniority[b.trim().toLowerCase()] ?? 999;
        if (rankA != rankB) return rankA.compareTo(rankB);
        return a.compareTo(b);
      });
    
    return Column(
      children: [
        // Search & Filter Header
        Container(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          color: Colors.white,
          child: Column(
            children: [
              // Search Input Field
              TextField(
                controller: _userSearchCtrl,
                onChanged: (val) {
                  setState(() => _userSearchQuery = val);
                },
                decoration: InputDecoration(
                  hintText: 'Search by name, ID, email, or dept...',
                  hintStyle: TextStyle(fontSize: 13, color: Colors.grey.shade500),
                  prefixIcon: const Icon(Icons.search, size: 20, color: AppColors.primary),
                  suffixIcon: _userSearchQuery.isNotEmpty
                      ? IconButton(
                          icon: const Icon(Icons.clear, size: 18),
                          onPressed: () {
                            _userSearchCtrl.clear();
                            setState(() => _userSearchQuery = '');
                          },
                        )
                      : null,
                  filled: true,
                  fillColor: Colors.grey.shade50,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: BorderSide(color: Colors.grey.shade300),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: BorderSide(color: Colors.grey.shade300),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: const BorderSide(color: AppColors.primary, width: 1.5),
                  ),
                ),
              ),
              const SizedBox(height: 10),

              // Department Filter Tabs
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    _buildDeptFilterChip('ALL', 'All ($totalCount)'),
                    const SizedBox(width: 6),
                    _buildDeptFilterChip('ENGINEERING', 'Engineering ($engCount)'),
                    const SizedBox(width: 6),
                    _buildDeptFilterChip('OPERATING', 'Operating ($opsCount)'),
                    if (adminCount > 0) ...[
                      const SizedBox(width: 6),
                      _buildDeptFilterChip('ADMIN', 'Developer ($adminCount)'),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 8),

              // Status Filter Chips Row
              Row(
                children: [
                  const Text('Status: ', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.grey)),
                  const SizedBox(width: 4),
                  Wrap(
                    spacing: 6,
                    children: [
                      _buildStatusFilterChip('ALL', 'All'),
                      _buildStatusFilterChip('APPROVED', 'Active'),
                      _buildStatusFilterChip('DEACTIVATED', 'Deactivated'),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ),
        const Divider(height: 1),

        // List Content
        Expanded(
          child: sortedRoles.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.search_off_rounded, size: 48, color: Colors.grey.shade400),
                        const SizedBox(height: 12),
                        Text(
                          'No users match your filters',
                          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16, color: Colors.grey.shade700),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'Try searching with a different keyword or reset filters.',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 13, color: Colors.grey.shade500),
                        ),
                        if (_userSearchQuery.isNotEmpty || _userStatusFilter != 'ALL' || _userDepartmentFilter != 'ALL') ...[
                          const SizedBox(height: 16),
                          OutlinedButton.icon(
                            icon: const Icon(Icons.refresh, size: 16),
                            label: const Text('Reset Filters'),
                            onPressed: () {
                              _userSearchCtrl.clear();
                              setState(() {
                                _userSearchQuery = '';
                                _userStatusFilter = 'ALL';
                                _userDepartmentFilter = 'ALL';
                              });
                              AppFeedback.showInfo(context, 'User search and department filters cleared.');
                            },
                          ),
                        ],
                      ],
                    ),
                  ),
                )
              : ListView(
                  padding: const EdgeInsets.all(16),
                  children: sortedRoles.map((roleName) {
                    final usersInRole = grouped[roleName]!;
                    final isExpanded = _expandedRole == roleName;
                    return Card(
                      margin: const EdgeInsets.only(bottom: 8),
                      child: Column(
                        children: [
                          ListTile(
                            onTap: () {
                              setState(() {
                                _expandedRole = isExpanded ? null : roleName;
                              });
                            },
                            leading: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              decoration: BoxDecoration(color: AppColors.secondary, borderRadius: BorderRadius.circular(16)),
                              child: Text('${usersInRole.length}', style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold)),
                            ),
                            title: Row(
                              children: [
                                Expanded(
                                  child: Text(roleName, style: const TextStyle(fontWeight: FontWeight.bold)),
                                ),
                                if (roleName.toLowerCase() == 'senior den' || roleName.toLowerCase() == 'senior dom') ...[
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFFFEF3C7),
                                      borderRadius: BorderRadius.circular(4),
                                      border: Border.all(color: const Color(0xFFF59E0B)),
                                    ),
                                    child: const Text(
                                      'Dept Admin',
                                      style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Color(0xFF92400E)),
                                    ),
                                  ),
                                ] else if (roleName.toLowerCase() == 'developer') ...[
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFFEDE9FE),
                                      borderRadius: BorderRadius.circular(4),
                                      border: Border.all(color: const Color(0xFF8B5CF6)),
                                    ),
                                    child: const Text(
                                      'Apex Admin',
                                      style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Color(0xFF5B21B6)),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            trailing: Icon(isExpanded ? Icons.keyboard_arrow_up : Icons.keyboard_arrow_down),
                          ),
                          if (isExpanded)
                            Container(
                              color: Colors.grey[50],
                              padding: const EdgeInsets.all(12),
                              child: Column(
                                children: usersInRole.map((u) {
                                  Map<String, dynamic> metadata = {};
                                  try {
                                    if (u['metadata'] != null) {
                                      metadata = json.decode(u['metadata']);
                                    }
                                  } catch (_) {}
                                  
                                  List<Widget> metaWidgets = [];
                                  final seenKeys = <String>{
                                    'fullname', 'name', 'applicantname',
                                    'employeeid', 'empid',
                                    'department', 'dept',
                                    'role', 'roleid', 'status', 'password', 'id',
                                    'station', 'stationid', 'assignedgates', 'gateids', 'gateid',
                                    'zone', 'division', 'designation', 'mobile', 'email',
                                    'mobilenumber', 'emailaddress',
                                    'declarationconfirmed', 'confirm', 'declaration', 'agreed',
                                    'terms', 'idcard', 'form'
                                  };
                                  final seenVals = <String>{};

                                  void addMetaRow(String label, dynamic val) {
                                    if (val == null) return;
                                    final sVal = val.toString().trim();
                                    if (sVal.isEmpty) return;
                                    final normKey = label.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
                                    if (seenVals.contains(sVal.toLowerCase()) && normKey != 'zone' && normKey != 'division') return;

                                    final isImg = _isImageUrl(val, null);
                                    if (!isImg) seenVals.add(sVal.toLowerCase());

                                    metaWidgets.add(
                                      Padding(
                                        padding: const EdgeInsets.only(bottom: 6),
                                        child: Row(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Expanded(flex: 2, child: Text(label, style: const TextStyle(color: Colors.grey, fontSize: 12, fontWeight: FontWeight.w500))),
                                            Expanded(
                                              flex: 3, 
                                              child: isImg
                                                  ? Align(alignment: Alignment.centerLeft, child: _buildImageThumbnail(sVal, label))
                                                  : Text(sVal, style: const TextStyle(fontWeight: FontWeight.w500, fontSize: 12)),
                                            ),
                                          ],
                                        ),
                                      ),
                                    );
                                  }

                                  if (u['mobile'] != null && u['mobile'].toString().trim().isNotEmpty) {
                                    addMetaRow('Mobile Number', u['mobile']);
                                  }
                                  if (u['email'] != null && u['email'].toString().trim().isNotEmpty) {
                                    addMetaRow('Email Address', u['email']);
                                  }

                                  final desig = (u['designation'] ?? roleName).toString();
                                  final uDivision = (u['division'] ?? 'Mumbai CST').toString();
                                  final uZone = (u['zone'] ?? 'Central Railway').toString();

                                  addMetaRow('Designation', desig);
                                  addMetaRow('Zone', uZone);
                                  addMetaRow('Division', uDivision);

                                  // Extract Station
                                  String stationDisplay = '';
                                  if (u['station'] is Map) {
                                    final sName = u['station']['name'] ?? '';
                                    final sCode = u['station']['code'] ?? '';
                                    stationDisplay = sCode.toString().isNotEmpty ? '$sName ($sCode)' : sName.toString();
                                  } else if (metadata['station'] != null && metadata['station'].toString().trim().isNotEmpty) {
                                    stationDisplay = metadata['station'].toString().trim();
                                  }

                                  // Extract Assigned Gates (clean LC numbers)
                                  final assignedGatesList = (u['assignedGates'] as List?) ?? [];
                                  List<String> cleanGates = [];
                                  for (var ag in assignedGatesList) {
                                    final g = ag is Map ? (ag['gate'] ?? ag) : null;
                                    if (g != null) {
                                      final clean = _cleanLcNumber(g);
                                      if (clean.isNotEmpty && !cleanGates.contains(clean)) cleanGates.add(clean);
                                    }
                                  }
                                  if (cleanGates.isEmpty && metadata['gateids'] is List) {
                                    for (var rawG in metadata['gateids']) {
                                      final clean = _cleanLcNumber(rawG);
                                      if (clean.isNotEmpty && !cleanGates.contains(clean)) cleanGates.add(clean);
                                    }
                                  }

                                  final normRoleLower = roleName.trim().toLowerCase();
                                  if (normRoleLower == 'gateman') {
                                    if (stationDisplay.isNotEmpty) {
                                      addMetaRow('Station', stationDisplay);
                                    }
                                    addMetaRow(
                                      'Assigned Gate(s)',
                                      cleanGates.isNotEmpty ? cleanGates.join(', ') : 'Not Assigned',
                                    );
                                  } else if (normRoleLower == 'restkeeper') {
                                    if (stationDisplay.isNotEmpty) {
                                      addMetaRow('Station (Gate Rounds)', stationDisplay);
                                    }
                                    addMetaRow(
                                      'Supervised LC Gates',
                                      cleanGates.isNotEmpty ? cleanGates.join(', ') : (stationDisplay.isNotEmpty ? 'All Gates under $stationDisplay' : 'Station Fleet Gates'),
                                    );
                                  } else if (normRoleLower == 'pwi' || normRoleLower == 'engineering supervisor') {
                                    if (stationDisplay.isNotEmpty) {
                                      addMetaRow('Supervised Section', stationDisplay);
                                    }
                                    addMetaRow(
                                      'Supervised Gates',
                                      cleanGates.isNotEmpty ? cleanGates.join(', ') : 'Section LC Gates',
                                    );
                                  } else if (normRoleLower == 'cpwi') {
                                    if (stationDisplay.isNotEmpty) {
                                      addMetaRow('Chief Section Jurisdiction', stationDisplay);
                                    }
                                    addMetaRow(
                                      'Supervised Gates',
                                      cleanGates.isNotEmpty ? cleanGates.join(', ') : 'Sub-Division Fleet Gates',
                                    );
                                  } else if (normRoleLower == 'station master') {
                                    if (stationDisplay.isNotEmpty) {
                                      addMetaRow('Station', stationDisplay);
                                    }
                                    addMetaRow(
                                      'Jurisdiction Gate(s)',
                                      cleanGates.isNotEmpty
                                          ? cleanGates.join(', ')
                                          : (stationDisplay.isNotEmpty ? 'All Gates under $stationDisplay' : 'Station Fleet Gates'),
                                    );
                                  } else if (normRoleLower.contains('den')) {
                                    addMetaRow('Jurisdiction Scope', 'All Engineering Gates in $uDivision Division');
                                  } else if (normRoleLower.contains('dom')) {
                                    addMetaRow('Jurisdiction Scope', 'All Operating Gates in $uDivision Division');
                                  } else if (normRoleLower == 'developer') {
                                    addMetaRow('Jurisdiction Scope', 'System-Wide (All Zones & Gates)');
                                  } else {
                                    if (cleanGates.isNotEmpty) {
                                      addMetaRow('Assigned Gate(s)', cleanGates.join(', '));
                                    } else if (stationDisplay.isNotEmpty) {
                                      addMetaRow('Station', stationDisplay);
                                    }
                                  }

                                  // Add any extra custom metadata fields
                                  metadata.forEach((k, v) {
                                    if (k.toLowerCase().contains('password')) return;
                                    final normK = k.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
                                    if (seenKeys.contains(normK)) return;

                                    final valStr = v?.toString().trim() ?? '';
                                    if (valStr.isEmpty || valStr == 'null' || valStr == '[]') return;

                                    final displayKey = _humanizeKey(k);
                                    final normDisplay = displayKey.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
                                    if (seenKeys.contains(normDisplay)) return;
                                    addMetaRow(displayKey, v);
                                  });

                                  return Card(
                                    elevation: 0,
                                    margin: const EdgeInsets.only(bottom: 12),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(8),
                                      side: BorderSide(color: Colors.grey.shade300)
                                    ),
                                    child: Padding(
                                      padding: const EdgeInsets.all(16),
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Row(
                                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                            children: [
                                              Expanded(
                                                child: Column(
                                                  crossAxisAlignment: CrossAxisAlignment.start,
                                                  children: [
                                                    Text(u['fullName'] ?? 'Unknown', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                                                    Text('${u['employeeId']} | ${u['department']}', style: const TextStyle(color: Colors.grey, fontSize: 13)),
                                                  ],
                                                ),
                                              ),
                                              Container(
                                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                                decoration: BoxDecoration(color: u['status'] == 'APPROVED' ? AppColors.success : Colors.grey, borderRadius: BorderRadius.circular(16)),
                                                child: Text(u['status'], style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold)),
                                              ),
                                            ],
                                          ),
                                          // Railway Safety Qualifications (PME & RC) row on user card:
                                          if (u['pmeExpiryDate'] != null || u['rcExpiryDate'] != null || normRoleLower == 'gateman' || normRoleLower == 'restkeeper') ...[
                                            const SizedBox(height: 8),
                                            Wrap(
                                              spacing: 6,
                                              runSpacing: 4,
                                              children: [
                                                _buildExamChip('PME', u['pmeExpiryDate']?.toString(), u['pmeStatus']?.toString()),
                                                _buildExamChip('RC', u['rcExpiryDate']?.toString(), u['rcStatus']?.toString()),
                                              ],
                                            ),
                                          ],
                                          if (metaWidgets.isNotEmpty) ...[
                                            const Divider(height: 24),
                                            ...metaWidgets
                                          ],
                                          const SizedBox(height: 12),
                                          Row(
                                            mainAxisAlignment: MainAxisAlignment.end,
                                            children: [
                                              Builder(
                                                builder: (context) {
                                                  final isSelf = u['id'] == widget.user['id'] || u['employeeId'] == widget.user['employeeId'];
                                                  final targetRole = (u['role'] is Map ? u['role']['name'] : u['role']?.toString()) ?? '';
                                                  final isDeveloper = targetRole == 'Developer';

                                                  if (isSelf) {
                                                    return Container(
                                                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                                                      decoration: BoxDecoration(
                                                        color: const Color(0xFFEFF6FF),
                                                        borderRadius: BorderRadius.circular(6),
                                                        border: Border.all(color: const Color(0xFFBFDBFE)),
                                                      ),
                                                      child: Row(
                                                        mainAxisSize: MainAxisSize.min,
                                                        children: const [
                                                          Icon(Icons.person, size: 14, color: AppColors.primary),
                                                          SizedBox(width: 4),
                                                          Text(
                                                            'Current User (You)',
                                                            style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: AppColors.primary),
                                                          ),
                                                        ],
                                                      ),
                                                    );
                                                  }

                                                  if (isDeveloper) {
                                                    return Container(
                                                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                                                      decoration: BoxDecoration(
                                                        color: const Color(0xFFF1F5F9),
                                                        borderRadius: BorderRadius.circular(6),
                                                      ),
                                                      child: const Text(
                                                        'Root Developer Account',
                                                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Color(0xFF64748B)),
                                                      ),
                                                    );
                                                  }

                                                  final isDeactivated = u['status'] == 'DEACTIVATED';
                                                  final actionName = isDeactivated ? 'reactivate' : 'deactivate';
                                                  final userName = (u['fullName'] ?? 'User').toString();

                                                  return TextButton.icon(
                                                    style: TextButton.styleFrom(foregroundColor: isDeactivated ? AppColors.success : AppColors.danger),
                                                    icon: Icon(isDeactivated ? Icons.check_circle : Icons.block, size: 16),
                                                    label: Text(isDeactivated ? 'Reactivate' : 'Deactivate'),
                                                    onPressed: () async {
                                                      final confirm = await showDialog<bool>(
                                                        context: context,
                                                        builder: (context) => AlertDialog(
                                                          title: Text('Confirm ${isDeactivated ? 'Reactivation' : 'Deactivation'}'),
                                                          content: Text('Are you sure you want to $actionName user "$userName"?'),
                                                          actions: [
                                                            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
                                                            ElevatedButton(
                                                              onPressed: () => Navigator.pop(context, true),
                                                              style: ElevatedButton.styleFrom(backgroundColor: isDeactivated ? AppColors.success : AppColors.danger),
                                                              child: const Text('Confirm', style: TextStyle(color: Colors.white)),
                                                            ),
                                                          ],
                                                        ),
                                                      );
                                                      if (confirm == true) {
                                                        _actionUser(u['id'], actionName, null, false, userName);
                                                      }
                                                    },
                                                  );
                                                },
                                              ),
                                              // Only Developer role is authorized to see permanent Delete User button
                                              if (_isDeveloper && u['id'] != widget.user['id']) ...[
                                                const SizedBox(width: 8),
                                                TextButton.icon(
                                                  style: TextButton.styleFrom(foregroundColor: AppColors.danger),
                                                  icon: const Icon(Icons.delete_forever_rounded, size: 16, color: AppColors.danger),
                                                  label: const Text('Delete User', style: TextStyle(color: AppColors.danger, fontWeight: FontWeight.bold)),
                                                  onPressed: () async {
                                                    final userName = (u['fullName'] ?? 'User').toString();
                                                    final userRole = (u['role']?['name'] ?? 'User').toString();
                                                    
                                                    final confirm = await showDialog<bool>(
                                                      context: context,
                                                      builder: (context) => AlertDialog(
                                                        title: Row(
                                                          children: const [
                                                            Icon(Icons.delete_forever_rounded, color: AppColors.danger),
                                                            SizedBox(width: 8),
                                                            Text('Delete User Account'),
                                                          ],
                                                        ),
                                                        content: Column(
                                                          mainAxisSize: MainAxisSize.min,
                                                          crossAxisAlignment: CrossAxisAlignment.start,
                                                          children: [
                                                            Text('Are you sure you want to permanently delete user "$userName"?', style: const TextStyle(fontWeight: FontWeight.bold)),
                                                            const SizedBox(height: 6),
                                                            Text('Role: $userRole', style: TextStyle(fontSize: 12, color: Colors.grey.shade700)),
                                                            const SizedBox(height: 8),
                                                            Text(
                                                              'This will permanently delete their account credentials, scope group memberships, and revoke active sessions. This action cannot be undone.',
                                                              style: TextStyle(fontSize: 12.5, color: Colors.grey.shade600),
                                                            ),
                                                          ],
                                                        ),
                                                        actions: [
                                                          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
                                                          ElevatedButton(
                                                            onPressed: () => Navigator.pop(context, true),
                                                            style: ElevatedButton.styleFrom(backgroundColor: AppColors.danger),
                                                            child: const Text('Delete Permanently', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                                                          ),
                                                        ],
                                                      ),
                                                    );
                                                    if (confirm == true) {
                                                      _deleteUser(u['id'], userName);
                                                    }
                                                  },
                                                ),
                                              ],
                                            ],
                                          ),
                                        ],
                                      ),
                                    ),
                                  );
                                }).toList(),
                              ),
                            ),
                        ],
                      ),
                    );
                  }).toList(),
                ),
        ),
      ],
    );
  }
}



