import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'dart:convert';
import 'package:image_picker/image_picker.dart';
import 'package:http_parser/http_parser.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config.dart';
import '../main.dart';
import '../services/api_client.dart';
import '../services/safe_image_picker.dart';
import '../utils/app_feedback.dart';
import '../widgets/roster_ai_review_dialog.dart';

enum _RosterPeriod { daily, weekly, monthly, yearly }

class DutyRosterScreen extends StatefulWidget {
  final Map<String, dynamic> user;
  final VoidCallback? onBack;

  const DutyRosterScreen({super.key, required this.user, this.onBack});

  @override
  State<DutyRosterScreen> createState() => _DutyRosterScreenState();
}

class _DutyRosterScreenState extends State<DutyRosterScreen> with SingleTickerProviderStateMixin {
  late TabController _tabController;
  DateTime _selectedDate = DateTime.now();
  List<Map<String, dynamic>>? _pendingScannedAssignments;
  List<String>? _pendingScannedTargetDates;

  int? _stationId;
  Map<String, dynamic>? _stationData;
  List<dynamic> _stations = [];
  List<dynamic> _gates = [];
  List<dynamic> _shifts = [];
  String _shiftConfigName = 'Standard 3-Shift 8hr';
  List<dynamic> _gatemen = [];
  List<dynamic> _roster = [];
  List<dynamic> _myShifts = [];
  List<dynamic> _swapRequestsIncoming = [];

  // Unified Gate Roster State
  _RosterPeriod _selectedPeriod = _RosterPeriod.weekly;
  bool _dailyAllGates = false;
  int? _selectedWeeklyGateId;
  DateTime _weeklyStartDate = DateTime.now();
  Map<String, dynamic>? _weeklyRosterData;
  bool _isLoadingWeekly = false;
  bool _isPublishingWeekly = false;
  bool _hasUnsavedChanges = false;
  final Map<String, String> _weeklyDraft = {};
  final ImagePicker _imagePicker = ImagePicker();

  // Local allocations map: key is "${gateId}_${shiftName}", value is gatemanUserId
  final Map<String, int?> _selectedAssignments = {};

  bool _isLoading = true;
  bool _isPublishing = false;
  String _errorMessage = '';
  String _selectedDivisionFilter = 'All Divisions';

  bool get _isZonalOfficer {
    final roleName = ((widget.user['role'] is Map ? widget.user['role']['name'] : widget.user['role']?.toString()) ?? '').toLowerCase();
    final desig = (widget.user['designation'] ?? '').toString().toLowerCase();
    final div = (widget.user['division'] ?? '').toString().toLowerCase();
    return roleName.contains('general manager') ||
        roleName.contains('chief engineer') ||
        desig.contains('general manager') ||
        desig.contains('chief engineer') ||
        div == 'all divisions' ||
        div.isEmpty;
  }

  void _onDivisionFilterChanged(String newDivision) {
    setState(() {
      _selectedDivisionFilter = newDivision;
    });

    if (newDivision == 'All Divisions') {
      final stationWithGates = _stations.firstWhere(
        (st) => (st['_count']?['gates'] ?? 0) > 0,
        orElse: () => _stations.isNotEmpty ? _stations.first : null,
      );
      if (stationWithGates != null) {
        setState(() {
          _stationId = stationWithGates['id'] as int;
          _stationData = stationWithGates;
          _selectedWeeklyGateId = null;
          _gates.clear();
        });
        _loadRosterData().then((_) {
          if (_gates.isNotEmpty) {
            _selectedWeeklyGateId = _gates[0]['id'] as int;
            _loadWeeklyRosterData();
          }
        });
      }
      return;
    }

    final matchingStations = _stations.where((st) {
      final d = st['division']?.toString().trim();
      return d != null && d.toLowerCase() == newDivision.toLowerCase();
    }).toList();

    if (matchingStations.isNotEmpty) {
      final stationWithGates = matchingStations.firstWhere(
        (st) => (st['_count']?['gates'] ?? 0) > 0,
        orElse: () => matchingStations.first,
      );
      setState(() {
        _stationId = stationWithGates['id'] as int;
        _stationData = stationWithGates;
        _selectedWeeklyGateId = null;
        _gates.clear();
      });
      _loadRosterData().then((_) {
        if (_gates.isNotEmpty) {
          _selectedWeeklyGateId = _gates[0]['id'] as int;
          _loadWeeklyRosterData();
        }
      });
    }
  }

  Widget _buildZonalDivisionSelector() {
    final divisions = <String>['All Divisions'];
    for (final st in _stations) {
      final d = st['division']?.toString().trim();
      if (d != null && d.isNotEmpty && d != 'null' && !divisions.contains(d)) {
        divisions.add(d);
      }
    }

    final currentDiv = divisions.contains(_selectedDivisionFilter) ? _selectedDivisionFilter : 'All Divisions';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFFEFF6FF),
        border: Border(bottom: BorderSide(color: Colors.blue.shade200, width: 1)),
      ),
      child: Row(
        children: [
          const Icon(Icons.domain_rounded, size: 18, color: Color(0xFF1E40AF)),
          const SizedBox(width: 8),
          const Text(
            'Division Filter:',
            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF1E40AF)),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Container(
              height: 36,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: Colors.blue.shade300),
              ),
              child: DropdownButtonHideUnderline(
                child: DropdownButton<String>(
                  value: currentDiv,
                  isDense: true,
                  isExpanded: true,
                  style: const TextStyle(fontSize: 13, color: Color(0xFF1E293B), fontWeight: FontWeight.w600),
                  items: divisions.map((div) {
                    return DropdownMenuItem<String>(
                      value: div,
                      child: Text(div),
                    );
                  }).toList(),
                  onChanged: (val) {
                    if (val != null) {
                      _onDivisionFilterChanged(val);
                    }
                  },
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  bool get _isDutyStaff {
    final roleName = ((widget.user['role'] is Map ? widget.user['role']['name'] : widget.user['role']?.toString()) ?? '').toLowerCase();
    final desig = (widget.user['designation'] ?? '').toString().toLowerCase();
    return roleName.contains('gateman') ||
        roleName.contains('restkeeper') ||
        desig.contains('gateman') ||
        desig.contains('restkeeper');
  }

  bool get _isGateman => _isDutyStaff;

  bool get _canManageRoster {
    final roleName = ((widget.user['role'] is Map ? widget.user['role']['name'] : widget.user['role']?.toString()) ?? '').toLowerCase();
    final desig = (widget.user['designation'] ?? '').toString().toLowerCase();
    // Strictly restricted to PWI (Primary author) and CPWI (Secondary/Section Incharge) + Developer/Admin
    return roleName == 'developer' ||
        roleName == 'admin' ||
        roleName.contains('pwi') ||
        roleName.contains('cpwi') ||
        desig.contains('pwi') ||
        desig.contains('sse/p.way') ||
        desig.contains('je/p.way');
  }

  String get _weeklyGateNumber {
    final gate = _weeklyRosterData?['gate'];
    if (gate != null && gate['lcNumber'] != null && gate['lcNumber'].toString().isNotEmpty) {
      return gate['lcNumber'].toString();
    }
    if (_selectedWeeklyGateId != null && _gates.isNotEmpty) {
      final matching = _gates.firstWhere(
        (g) => g['id'] == _selectedWeeklyGateId,
        orElse: () => {},
      );
      if (matching['lcNumber'] != null && matching['lcNumber'].toString().isNotEmpty) {
        return matching['lcNumber'].toString();
      }
    }
    return '';
  }

  @override
  void initState() {
    super.initState();
    // 2 tabs for all: Duty staff has (My Shifts, Weekly LC Roster), Supervisors have (Weekly LC Roster, Daily Matrix)
    _tabController = TabController(length: 2, vsync: this);
    _tabController.addListener(() {
      if (mounted) setState(() {});
    });

    // Snap _weeklyStartDate to Sunday
    final dayOffset = _weeklyStartDate.weekday % 7;
    _weeklyStartDate = _weeklyStartDate.subtract(Duration(days: dayOffset));

    if (widget.user['stationId'] != null) {
      _stationId = widget.user['stationId'] is int
          ? widget.user['stationId'] as int
          : int.tryParse(widget.user['stationId'].toString());
    }

    _loadRosterData().then((_) {
      if (_gates.isNotEmpty) {
        if (_selectedWeeklyGateId == null || !_gates.any((g) => g['id'] == _selectedWeeklyGateId)) {
          _selectedWeeklyGateId = _gates[0]['id'] as int;
        }
        _loadWeeklyRosterData();
      }
    });

    if (_isDutyStaff) {
      _loadMyShifts();
    }
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  Future<String> _getToken() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString('token') ?? '';
  }

  String _formatDate(DateTime d) {
    final y = d.year.toString().padLeft(4, '0');
    final m = d.month.toString().padLeft(2, '0');
    final day = d.day.toString().padLeft(2, '0');
    return '$y-$m-$day';
  }

  String _formatDisplayDate(DateTime d) {
    final now = DateTime.now();
    final isToday = d.year == now.year && d.month == now.month && d.day == now.day;
    final months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    final days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    final weekday = days[d.weekday - 1];
    final mStr = months[d.month - 1];
    if (isToday) {
      return 'Today ($weekday, ${d.day} $mStr ${d.year})';
    }
    return '$weekday, ${d.day} $mStr ${d.year}';
  }

  Future<void> _loadRosterData() async {
    setState(() {
      _isLoading = true;
      _errorMessage = '';
    });

    try {
      final token = await _getToken();
      final dateStr = _formatDate(_selectedDate);
      final queryParams = <String, String>{'date': dateStr};
      if (_stationId != null) queryParams['stationId'] = _stationId.toString();

      final uri = Uri.parse('$baseUrl/roster').replace(queryParameters: queryParams);
      final res = await ApiClient.instance.get(uri.toString(), fallbackToken: token);

      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (!mounted) return;
        setState(() {
          _stationData = data['station'];
          if (_stationData != null && _stationData!['id'] != null) {
            _stationId = _stationData!['id'] as int;
          }
          if (data['stations'] is List) {
            _stations = data['stations'];
          }
          _gates = data['gates'] ?? [];
          final shiftCfg = data['shiftConfig'] ?? {};
          _shifts = shiftCfg['shifts'] ?? [];
          _shiftConfigName = shiftCfg['name'] ?? 'Shift Schedule';
          _gatemen = data['gatemen'] ?? [];
          _roster = data['roster'] ?? [];

          // Prepopulate assignments map from existing server roster entries
          _selectedAssignments.clear();
          for (var r in _roster) {
            final key = '${r['gateId']}_${r['shiftName']}';
            _selectedAssignments[key] = r['gatemanId'];
          }
          _isLoading = false;
        });
      } else {
        if (!mounted) return;
        setState(() {
          _errorMessage = 'Failed to load roster data (${res.statusCode})';
          _isLoading = false;
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = 'Network error loading roster: $e';
        _isLoading = false;
      });
    }
  }

  Future<void> _loadMyShifts() async {
    try {
      final token = await _getToken();
      final res = await ApiClient.instance.get(
        '$baseUrl/roster/my-shifts',
        fallbackToken: token,
      );
      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (mounted) {
          setState(() {
            _myShifts = data['shifts'] ?? [];
          });
        }
      }
      _loadSwapRequests();
    } catch (_) {}
  }

  Future<void> _loadSwapRequests() async {
    try {
      final token = await _getToken();
      final res = await ApiClient.instance.get(
        '$baseUrl/roster/swap-requests/my',
        fallbackToken: token,
      );
      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (mounted) {
          setState(() {
            _swapRequestsIncoming = data['incoming'] ?? [];
          });
        }
      }
    } catch (_) {}
  }

  Future<void> _respondToSwapRequest(int swapId, String action) async {
    try {
      final token = await _getToken();
      final res = await ApiClient.instance.post(
        '$baseUrl/roster/swap-requests/$swapId/respond',
        headers: const {'Content-Type': 'application/json'},
        body: json.encode({'action': action}),
        fallbackToken: token,
      );
      if (!mounted) return;
      if (res.statusCode == 200) {
        final msg = action == 'ACCEPT'
            ? 'Duty swap accepted! You are now assigned to this shift.'
            : 'Duty swap request declined.';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(msg),
            backgroundColor: action == 'ACCEPT' ? const Color(0xFF16A34A) : Colors.grey.shade700,
          ),
        );
        _loadMyShifts();
      } else {
        final err = json.decode(res.body)['error'] ?? 'Action failed';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(err), backgroundColor: Colors.red),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $e'), backgroundColor: Colors.red),
        );
      }
    }
  }

  Future<void> _cancelSwapRequest(int swapId) async {
    try {
      final token = await _getToken();
      final res = await ApiClient.instance.post(
        '$baseUrl/roster/swap-requests/$swapId/cancel',
        fallbackToken: token,
      );
      if (!mounted) return;
      if (res.statusCode == 200) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Swap request cancelled.'), backgroundColor: Colors.orange),
        );
        _loadMyShifts();
      }
    } catch (_) {}
  }

  Future<void> _showSwapDialog(Map<String, dynamic> shift) async {
    final gateId = shift['gateId'];
    if (gateId == null) return;

    List<dynamic> peers = [];
    bool isLoadingPeers = true;
    String? loadError;
    int? selectedPeerId;
    final reasonController = TextEditingController(text: 'Mutual Duty Exchange');

    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (modalCtx) {
        return StatefulBuilder(
          builder: (context, setModalState) {
            if (isLoadingPeers && peers.isEmpty && loadError == null) {
              _getToken().then((token) async {
                try {
                  final res = await ApiClient.instance.get(
                    '$baseUrl/roster/gate-peers/$gateId',
                    fallbackToken: token,
                  );
                  if (res.statusCode == 200) {
                    final data = json.decode(res.body);
                    final peerList = data['peers'] ?? [];
                    setModalState(() {
                      peers = peerList;
                      isLoadingPeers = false;
                      if (peers.isNotEmpty) {
                        selectedPeerId = peers[0]['id'];
                      }
                    });
                  } else {
                    setModalState(() {
                      isLoadingPeers = false;
                      loadError = 'Failed to load assigned gatemen (${res.statusCode})';
                    });
                  }
                } catch (e) {
                  setModalState(() {
                    isLoadingPeers = false;
                    loadError = 'Network error: $e';
                  });
                }
              });
            }

            return Padding(
              padding: EdgeInsets.only(
                left: 20,
                right: 20,
                top: 20,
                bottom: MediaQuery.of(context).viewInsets.bottom + 20,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: const Color(0xFFEFF6FF),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: const Icon(Icons.swap_horiz_rounded, color: Color(0xFF1D4ED8), size: 22),
                          ),
                          const SizedBox(width: 10),
                          const Text(
                            'Duty Handover / Swap',
                            style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
                          ),
                        ],
                      ),
                      IconButton(
                        icon: const Icon(Icons.close),
                        onPressed: () => Navigator.pop(modalCtx),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: const Color(0xFFE2E8F0)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${shift['gateNumber']} • ${shift['shiftName']}',
                          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Date: ${shift['date']} (${shift['startTime']} - ${shift['endTime']})',
                          style: const TextStyle(fontSize: 12, color: Colors.black54),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  const Text(
                    'Select Assigned Co-Gateman to Relieve You:',
                    style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                  ),
                  const SizedBox(height: 8),
                  if (isLoadingPeers)
                    const Center(child: Padding(padding: EdgeInsets.all(16), child: CircularProgressIndicator()))
                  else if (loadError != null)
                    Text(loadError!, style: const TextStyle(color: Colors.red, fontSize: 12))
                  else if (peers.isEmpty)
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFEF2F2),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: const Color(0xFFFECACA)),
                      ),
                      child: const Row(
                        children: [
                          Icon(Icons.info_outline, color: Colors.red, size: 18),
                          SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'No other co-gatemen are assigned to this gate. To swap duties, another gateman must be assigned to this gate.',
                              style: TextStyle(fontSize: 12, color: Color(0xFF991B1B)),
                            ),
                          ),
                        ],
                      ),
                    )
                  else
                    DropdownButtonFormField<int>(
                      value: selectedPeerId,
                      decoration: InputDecoration(
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      ),
                      items: peers.map<DropdownMenuItem<int>>((p) {
                        return DropdownMenuItem<int>(
                          value: p['id'] as int,
                          child: Text(
                            '${p['fullName']} (${p['employeeId']})',
                            style: const TextStyle(fontSize: 13),
                          ),
                        );
                      }).toList(),
                      onChanged: (val) {
                        if (val != null) {
                          setModalState(() => selectedPeerId = val);
                        }
                      },
                    ),
                  const SizedBox(height: 14),
                  const Text(
                    'Reason for Handover:',
                    style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: reasonController,
                    decoration: InputDecoration(
                      hintText: 'e.g. Urgent personal work, Family emergency',
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    ),
                  ),
                  const SizedBox(height: 18),
                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF0D47A1),
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                      onPressed: peers.isEmpty || selectedPeerId == null
                          ? null
                          : () async {
                              final token = await _getToken();
                              try {
                                final res = await ApiClient.instance.post(
                                  '$baseUrl/roster/swap-request',
                                  headers: const {'Content-Type': 'application/json'},
                                  body: json.encode({
                                    'rosterId': shift['id'],
                                    'receiverId': selectedPeerId,
                                    'reason': reasonController.text.trim(),
                                    'targetDate': shift['date'],
                                  }),
                                  fallbackToken: token,
                                );
                                if (!mounted) return;
                                Navigator.pop(modalCtx);
                                if (res.statusCode == 200) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                      content: Text('Duty swap request sent! Once accepted, it takes effect immediately.'),
                                      backgroundColor: Color(0xFF16A34A),
                                    ),
                                  );
                                  _loadMyShifts();
                                } else {
                                  final err = json.decode(res.body)['error'] ?? 'Failed to send swap request';
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(content: Text(err), backgroundColor: Colors.red),
                                  );
                                }
                              } catch (e) {
                                if (mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(content: Text('Error: $e'), backgroundColor: Colors.red),
                                  );
                                }
                              }
                            },
                      child: const Text('Send Swap Request', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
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

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _selectedDate,
      firstDate: DateTime(2020),
      lastDate: DateTime.now().add(const Duration(days: 90)),
      helpText: 'SELECT ROSTER DATE',
    );
    if (picked != null && picked != _selectedDate) {
      setState(() => _selectedDate = picked);
      _loadRosterData();
    }
  }

  void _nextDay() {
    setState(() => _selectedDate = _selectedDate.add(const Duration(days: 1)));
    _loadRosterData();
  }

  void _previousDay() {
    setState(() => _selectedDate = _selectedDate.subtract(const Duration(days: 1)));
    _loadRosterData();
  }

  Widget _buildExamBadge(String type, String? status) {
    final stat = (status ?? 'NOT_SET').toUpperCase();
    final Color color;
    final String label;

    if (stat == 'VALID') {
      color = const Color(0xFF059669);
      label = '$type: Valid';
    } else if (stat == 'DUE_SOON') {
      color = const Color(0xFFD97706);
      label = '$type: Due';
    } else if (stat == 'EXPIRED') {
      color = const Color(0xFFDC2626);
      label = '$type: Expired';
    } else {
      color = const Color(0xFF64748B);
      label = '$type: -';
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Text(
        label,
        style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.bold, color: color),
      ),
    );
  }

  Map<String, Color> _getShiftColors(String code) {
    if (code == 'W/R') {
      return {'text': const Color(0xFFB45309), 'bg': const Color(0xFFFEF3C7)};
    } else if (code == 'N/R') {
      return {'text': const Color(0xFFC2410C), 'bg': const Color(0xFFFFEDD5)};
    } else if (code == '-') {
      return {'text': const Color(0xFF64748B), 'bg': const Color(0xFFF1F5F9)};
    } else if (code.contains(',') || code.contains('&')) {
      return {'text': const Color(0xFF7E22CE), 'bg': const Color(0xFFF3E8FF)};
    }

    final shiftPalette = [
      {'text': const Color(0xFF15803D), 'bg': const Color(0xFFDCFCE7)}, // Green
      {'text': const Color(0xFF4338CA), 'bg': const Color(0xFFEEF2FF)}, // Indigo
      {'text': const Color(0xFF0369A1), 'bg': const Color(0xFFE0F2FE)}, // Sky Blue
      {'text': const Color(0xFF0F766E), 'bg': const Color(0xFFCCFBF1)}, // Teal
      {'text': const Color(0xFF7C3AED), 'bg': const Color(0xFFF3E8FF)}, // Purple
      {'text': const Color(0xFFD97706), 'bg': const Color(0xFFFEF3C7)}, // Amber
    ];

    for (int i = 0; i < _shifts.length; i++) {
      final s = _shifts[i];
      final start = (s['startTime'] ?? '').toString();
      final end = (s['endTime'] ?? '').toString();
      final sStartHr = start.split(':').first.padLeft(2, '0');
      final sEndHr = (end == '24:00' ? '24' : end.split(':').first).padLeft(2, '0');
      if (code == '$sStartHr-$sEndHr' || code == '${start.split(':').first}-${end.split(':').first}') {
        return shiftPalette[i % shiftPalette.length];
      }
    }

    if (code == '07-19') {
      return {'text': const Color(0xFF15803D), 'bg': const Color(0xFFDCFCE7)};
    } else if (code == '19-24') {
      return {'text': const Color(0xFF4338CA), 'bg': const Color(0xFFEEF2FF)};
    } else if (code == '00-07') {
      return {'text': const Color(0xFF0369A1), 'bg': const Color(0xFFE0F2FE)};
    }

    return {'text': const Color(0xFF0F766E), 'bg': const Color(0xFFCCFBF1)};
  }

  void _openStationSelectionDialog() {
    if (_stations.isEmpty) return;
    String searchQuery = '';

    final divisions = <String>['All Divisions'];
    for (final st in _stations) {
      final d = st['division']?.toString().trim();
      if (d != null && d.isNotEmpty && d != 'null' && !divisions.contains(d)) {
        divisions.add(d);
      }
    }

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            final filteredStations = _stations.where((st) {
              final gatesCount = st['_count']?['gates'] ?? 0;
              if (gatesCount <= 0) return false;
              if (_isZonalOfficer && _selectedDivisionFilter != 'All Divisions') {
                final d = st['division']?.toString().trim();
                if (d == null || d.toLowerCase() != _selectedDivisionFilter.toLowerCase()) {
                  return false;
                }
              }
              final q = searchQuery.trim().toLowerCase();
              if (q.isEmpty) return true;
              final name = (st['name'] ?? '').toString().toLowerCase();
              final code = (st['code'] ?? '').toString().toLowerCase();
              return name.contains(q) || code.contains(q);
            }).toList();

            return SafeArea(
              child: Padding(
                padding: EdgeInsets.only(
                  left: 18,
                  right: 18,
                  top: 20,
                  bottom: MediaQuery.of(ctx).viewInsets.bottom + 16,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Row(
                          children: [
                            Icon(Icons.train_outlined, color: AppColors.primary, size: 22),
                            SizedBox(width: 8),
                            Text('Select Station', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
                          ],
                        ),
                        IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(ctx)),
                      ],
                    ),
                    const SizedBox(height: 8),
                    if (_isZonalOfficer && divisions.length > 1) ...[
                      Row(
                        children: [
                          const Icon(Icons.domain_rounded, size: 16, color: Color(0xFF1E40AF)),
                          const SizedBox(width: 6),
                          const Text(
                            'Division:',
                            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: Color(0xFF1E40AF)),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Container(
                              height: 34,
                              padding: const EdgeInsets.symmetric(horizontal: 10),
                              decoration: BoxDecoration(
                                color: const Color(0xFFF1F5F9),
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(color: Colors.blue.shade200),
                              ),
                              child: DropdownButtonHideUnderline(
                                child: DropdownButton<String>(
                                  value: divisions.contains(_selectedDivisionFilter) ? _selectedDivisionFilter : 'All Divisions',
                                  isDense: true,
                                  isExpanded: true,
                                  style: const TextStyle(fontSize: 12.5, color: Color(0xFF1E293B), fontWeight: FontWeight.w600),
                                  items: divisions.map((div) {
                                    return DropdownMenuItem<String>(
                                      value: div,
                                      child: Text(div),
                                    );
                                  }).toList(),
                                  onChanged: (val) {
                                    if (val == null) return;
                                    setSheetState(() {
                                      _selectedDivisionFilter = val;
                                    });
                                    setState(() {
                                      _selectedDivisionFilter = val;
                                    });
                                  },
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                    ],
                    TextField(
                      decoration: InputDecoration(
                        hintText: 'Search station by name or code...',
                        prefixIcon: const Icon(Icons.search, size: 20),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        isDense: true,
                        filled: true,
                        fillColor: const Color(0xFFF1F5F9),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
                      ),
                      onChanged: (val) => setSheetState(() => searchQuery = val),
                    ),
                    const SizedBox(height: 12),
                    ConstrainedBox(
                      constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.45),
                      child: filteredStations.isEmpty
                          ? const Center(
                              child: Padding(
                                padding: EdgeInsets.all(24),
                                child: Text('No stations match search criteria.'),
                              ),
                            )
                          : ListView.separated(
                              shrinkWrap: true,
                              itemCount: filteredStations.length,
                              separatorBuilder: (context, index) => const Divider(height: 1),
                              itemBuilder: (context, idx) {
                                final st = filteredStations[idx];
                                final isSelected = st['id'] == _stationId;
                                final gatesCount = (st['_count'] is Map && st['_count']['gates'] != null)
                                    ? st['_count']['gates'] as int
                                    : ((st['gates'] is List) ? (st['gates'] as List).length : null);
                                final subtitleText = gatesCount != null && gatesCount > 0
                                    ? '${st['division'] ?? 'Division'} • $gatesCount LC Gate${gatesCount == 1 ? '' : 's'}'
                                    : '${st['division'] ?? 'Division'} • 0 LC Gates';

                                return ListTile(
                                  contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                  leading: Container(
                                    padding: const EdgeInsets.all(8),
                                    decoration: BoxDecoration(
                                      color: isSelected ? AppColors.primary.withValues(alpha: 0.12) : const Color(0xFFF1F5F9),
                                      shape: BoxShape.circle,
                                    ),
                                    child: Icon(Icons.location_on, size: 18, color: isSelected ? AppColors.primary : Colors.grey.shade600),
                                  ),
                                  title: Text(
                                    '${st['name']} (${st['code']})',
                                    style: TextStyle(
                                      fontWeight: isSelected ? FontWeight.bold : FontWeight.w600,
                                      fontSize: 14,
                                      color: isSelected ? AppColors.primary : const Color(0xFF0F172A),
                                    ),
                                  ),
                                  subtitle: Text(
                                    subtitleText,
                                    style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
                                  ),
                                  trailing: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (gatesCount != null && gatesCount > 0)
                                        Container(
                                          margin: const EdgeInsets.only(right: 6),
                                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                          decoration: BoxDecoration(
                                            color: const Color(0xFFDCFCE7),
                                            borderRadius: BorderRadius.circular(4),
                                            border: Border.all(color: const Color(0xFF86EFAC)),
                                          ),
                                          child: Text(
                                            '$gatesCount Gate${gatesCount == 1 ? '' : 's'}',
                                            style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Color(0xFF166534)),
                                          ),
                                        ),
                                      if (isSelected) const Icon(Icons.check_circle, color: AppColors.primary, size: 20),
                                    ],
                                  ),
                                  onTap: () {
                                    Navigator.pop(ctx);
                                    if (st['id'] != _stationId) {
                                      setState(() {
                                        _stationId = st['id'];
                                        _stationData = st;
                                        _selectedWeeklyGateId = null;
                                        _gates.clear();
                                      });
                                      _loadRosterData().then((_) {
                                        if (_gates.isNotEmpty) {
                                          _selectedWeeklyGateId = _gates[0]['id'] as int;
                                          _loadWeeklyRosterData();
                                        }
                                      });
                                    }
                                  },
                                );
                              },
                            ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  void _openShiftConfigDialog() {
    final List<Map<String, String>> localShifts = _shifts.map((s) => {
      'id': (s['id'] ?? '').toString(),
      'name': (s['name'] ?? '').toString(),
      'startTime': (s['startTime'] ?? '').toString(),
      'endTime': (s['endTime'] ?? '').toString(),
    }).toList();

    String templateName = _shiftConfigName;
    bool applyToGateOnly = false;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            return SafeArea(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.85),
                child: SingleChildScrollView(
                  padding: EdgeInsets.only(
                    left: 18,
                    right: 18,
                    top: 16,
                    bottom: MediaQuery.of(ctx).viewInsets.bottom + 20,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Row(
                            children: [
                              Icon(Icons.tune_rounded, color: AppColors.primary, size: 22),
                              SizedBox(width: 8),
                              Text('Shift Timings', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
                            ],
                          ),
                          IconButton(
                            icon: const Icon(Icons.close),
                            onPressed: () => Navigator.pop(ctx),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),

                      // Apply To Scope
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF1F5F9),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: const Color(0xFFE2E8F0)),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Apply to:',
                              style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF334155)),
                            ),
                            const SizedBox(height: 6),
                            Row(
                              children: [
                                Expanded(
                                  child: InkWell(
                                    onTap: () => setModalState(() => applyToGateOnly = false),
                                    borderRadius: BorderRadius.circular(8),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 8),
                                      decoration: BoxDecoration(
                                        color: !applyToGateOnly ? AppColors.primary : Colors.white,
                                        borderRadius: BorderRadius.circular(8),
                                        border: Border.all(
                                          color: !applyToGateOnly ? AppColors.primary : Colors.grey.shade300,
                                        ),
                                      ),
                                      alignment: Alignment.center,
                                      child: Text(
                                        'All Gates (${_stationData?['name'] ?? 'Station'})',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.bold,
                                          color: !applyToGateOnly ? Colors.white : const Color(0xFF475569),
                                        ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: InkWell(
                                    onTap: _selectedWeeklyGateId != null
                                        ? () => setModalState(() => applyToGateOnly = true)
                                        : null,
                                    borderRadius: BorderRadius.circular(8),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 8),
                                      decoration: BoxDecoration(
                                        color: applyToGateOnly ? AppColors.primary : Colors.white,
                                        borderRadius: BorderRadius.circular(8),
                                        border: Border.all(
                                          color: applyToGateOnly ? AppColors.primary : Colors.grey.shade300,
                                        ),
                                      ),
                                      alignment: Alignment.center,
                                      child: Text(
                                        _weeklyGateNumber.isNotEmpty ? 'This Gate ($_weeklyGateNumber)' : 'This Gate',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.bold,
                                          color: applyToGateOnly ? Colors.white : const Color(0xFF475569),
                                        ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),

                      // Quick Presets
                      const Text('Presets:', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF334155))),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            side: BorderSide(color: templateName.contains('8hr') ? AppColors.primary : Colors.grey.shade300),
                            backgroundColor: templateName.contains('8hr') ? AppColors.primary.withValues(alpha: 0.08) : Colors.white,
                          ),
                          onPressed: () {
                            setModalState(() {
                              templateName = 'Standard 3-Shift 8hr';
                              localShifts.clear();
                              localShifts.addAll([
                                {'id': 'shift_1', 'name': 'Morning Shift', 'startTime': '06:00', 'endTime': '14:00'},
                                {'id': 'shift_2', 'name': 'Evening Shift', 'startTime': '14:00', 'endTime': '22:00'},
                                {'id': 'shift_3', 'name': 'Night Shift', 'startTime': '22:00', 'endTime': '06:00'},
                              ]);
                            });
                          },
                          child: const Text('3 Shifts (8h)', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            side: BorderSide(color: templateName.contains('12hr') ? AppColors.primary : Colors.grey.shade300),
                            backgroundColor: templateName.contains('12hr') ? AppColors.primary.withValues(alpha: 0.08) : Colors.white,
                          ),
                          onPressed: () {
                            setModalState(() {
                              templateName = 'Standard 2-Shift 12hr';
                              localShifts.clear();
                              localShifts.addAll([
                                {'id': 'shift_1', 'name': 'Day Shift', 'startTime': '08:00', 'endTime': '20:00'},
                                {'id': 'shift_2', 'name': 'Night Shift', 'startTime': '20:00', 'endTime': '08:00'},
                              ]);
                            });
                          },
                          child: const Text('2 Shifts (12h)', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            side: BorderSide(color: (templateName.contains('LC-91') || templateName.contains('Split')) ? AppColors.primary : Colors.grey.shade300),
                            backgroundColor: (templateName.contains('LC-91') || templateName.contains('Split')) ? AppColors.primary.withValues(alpha: 0.08) : Colors.white,
                          ),
                          onPressed: () {
                            setModalState(() {
                              templateName = 'Split 3-Shift';
                              localShifts.clear();
                              localShifts.addAll([
                                {'id': 'shift_1', 'name': 'Day Shift', 'startTime': '07:00', 'endTime': '19:00'},
                                {'id': 'shift_2', 'name': 'Evening Shift', 'startTime': '19:00', 'endTime': '24:00'},
                                {'id': 'shift_3', 'name': 'Night Shift', 'startTime': '00:00', 'endTime': '07:00'},
                              ]);
                            });
                          },
                          child: const Text('3 Shifts (Split)', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),

                  // Active Shifts List
                  const Text('Shifts:', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF334155))),
                  const SizedBox(height: 6),
                  ...localShifts.asMap().entries.map((entry) {
                    final idx = entry.key;
                    final s = entry.value;
                    return Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: const Color(0xFFE2E8F0)),
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 22,
                            height: 22,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(color: AppColors.primary, borderRadius: BorderRadius.circular(11)),
                            child: Text('${idx + 1}', style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.bold)),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            flex: 3,
                            child: TextFormField(
                              key: ValueKey('${templateName}_${idx}_${s['id']}'),
                              initialValue: s['name'],
                              decoration: const InputDecoration(isDense: true, border: InputBorder.none, hintText: 'Shift Name'),
                              style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold),
                              onChanged: (val) => s['name'] = val,
                            ),
                          ),
                          InkWell(
                            onTap: () async {
                              final parts = s['startTime']!.split(':');
                              final initial = TimeOfDay(hour: int.tryParse(parts[0]) ?? 6, minute: int.tryParse(parts[1]) ?? 0);
                              final picked = await showTimePicker(context: ctx, initialTime: initial);
                              if (picked != null) {
                                setModalState(() {
                                  s['startTime'] = '${picked.hour.toString().padLeft(2, '0')}:${picked.minute.toString().padLeft(2, '0')}';
                                });
                              }
                            },
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(4), border: Border.all(color: Colors.grey.shade300)),
                              child: Text(s['startTime']!, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: AppColors.primary)),
                            ),
                          ),
                          const Padding(
                            padding: EdgeInsets.symmetric(horizontal: 4),
                            child: Text('-', style: TextStyle(fontWeight: FontWeight.bold)),
                          ),
                          InkWell(
                            onTap: () async {
                              final parts = s['endTime']!.split(':');
                              final initial = TimeOfDay(hour: int.tryParse(parts[0]) ?? 14, minute: int.tryParse(parts[1]) ?? 0);
                              final picked = await showTimePicker(context: ctx, initialTime: initial);
                              if (picked != null) {
                                setModalState(() {
                                  s['endTime'] = '${picked.hour.toString().padLeft(2, '0')}:${picked.minute.toString().padLeft(2, '0')}';
                                });
                              }
                            },
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(4), border: Border.all(color: Colors.grey.shade300)),
                              child: Text(s['endTime']!, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: AppColors.primary)),
                            ),
                          ),
                          if (localShifts.length > 1) ...[
                            IconButton(
                              icon: const Icon(Icons.remove_circle_outline, color: Colors.red, size: 18),
                              onPressed: () => setModalState(() => localShifts.removeAt(idx)),
                            ),
                          ],
                        ],
                      ),
                    );
                  }),
                  if (localShifts.length < 6)
                    TextButton.icon(
                      icon: const Icon(Icons.add, size: 16),
                      label: const Text('Add Shift', style: TextStyle(fontSize: 12)),
                      onPressed: () {
                        setModalState(() {
                          final num = localShifts.length + 1;
                          final prevEnd = localShifts.isNotEmpty ? (localShifts.last['endTime'] ?? '00:00') : '00:00';
                          final normalizedStart = prevEnd == '24:00' ? '00:00' : prevEnd;
                          final parts = normalizedStart.split(':');
                          final startH = int.tryParse(parts[0]) ?? 0;
                          final startM = parts.length > 1 ? parts[1] : '00';
                          final endH = (startH + 8) % 24;
                          final endStr = '${endH.toString().padLeft(2, '0')}:$startM';
                          localShifts.add({'id': 'shift_$num', 'name': 'Shift $num', 'startTime': normalizedStart, 'endTime': endStr});
                          templateName = 'Custom Shift Schedule';
                        });
                      },
                    ),
                  const SizedBox(height: 12),

                  // Save Button
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppColors.primary,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                      ),
                      onPressed: () async {
                        final seenSlots = <String>{};
                        for (int i = 0; i < localShifts.length; i++) {
                          final s = localShifts[i];
                          final sName = (s['name'] ?? '').trim();
                          final start = (s['startTime'] ?? '').trim();
                          final end = (s['endTime'] ?? '').trim();
                          if (sName.isEmpty) {
                            AppFeedback.showError(context, 'Shift ${i + 1} needs a name.');
                            return;
                          }
                          if (start == end) {
                            AppFeedback.showError(context, '$sName start and end time cannot be the same.');
                            return;
                          }
                          final slot = '$start-$end';
                          if (seenSlots.contains(slot)) {
                            AppFeedback.showError(context, 'Duplicate shift timing ($slot).');
                            return;
                          }
                          seenSlots.add(slot);
                        }
                        Navigator.pop(ctx);
                        await _saveShiftConfig(
                          templateName,
                          localShifts,
                          targetGateId: applyToGateOnly ? _selectedWeeklyGateId : null,
                        );
                      },
                      child: const Text('Save', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                    ),
                  ),
                ],
              ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _saveShiftConfig(String name, List<Map<String, String>> shifts, {int? targetGateId}) async {
    setState(() => _isLoading = true);
    try {
      final token = await _getToken();
      final body = {
        'stationId': _stationId,
        'gateId': targetGateId,
        'name': name,
        'shifts': shifts,
      };

      final res = await ApiClient.instance.post(
        '$baseUrl/shifts/config',
        headers: const {'Content-Type': 'application/json'},
        body: json.encode(body),
        fallbackToken: token,
      );

      if (res.statusCode == 200) {
        if (mounted) {
          AppFeedback.showSuccess(
            context,
            targetGateId != null
                ? 'Shift timings applied specifically to $_weeklyGateNumber.'
                : 'Shift timings applied across ${_stationData?['name'] ?? 'station'} fleet.',
          );
        }
        _loadRosterData().then((_) {
          if (_selectedWeeklyGateId != null) {
            _loadWeeklyRosterData();
          }
        });
      } else {
        if (mounted) {
          AppFeedback.showError(context, 'Failed to update shift schedule.');
          setState(() => _isLoading = false);
        }
      }
    } catch (e) {
      if (mounted) {
        AppFeedback.showError(context, 'Error saving shifts: $e');
        setState(() => _isLoading = false);
      }
    }
  }

  Future<void> _publishRoster() async {
    if (_isPublishing) return;

    final assignments = <Map<String, dynamic>>[];
    for (var g in _gates) {
      final gateId = g['id'] as int;
      for (var s in _shifts) {
        final shiftName = s['name'].toString();
        final key = '${gateId}_$shiftName';
        final gatemanId = _selectedAssignments[key];
        if (gatemanId != null && gatemanId > 0) {
          assignments.add({
            'gateId': gateId,
            'shiftName': shiftName,
            'startTime': s['startTime'],
            'endTime': s['endTime'],
            'gatemanId': gatemanId,
          });
        }
      }
    }

    if (assignments.isEmpty) {
      AppFeedback.showWarning(context, 'Please assign at least one Gateman to a shift before publishing.');
      return;
    }

    setState(() => _isPublishing = true);

    try {
      final token = await _getToken();
      final dateStr = _formatDate(_selectedDate);

      final body = {
        'stationId': _stationId,
        'date': dateStr,
        'assignments': assignments,
      };

      final res = await ApiClient.instance.post(
        '$baseUrl/roster/publish',
        headers: const {'Content-Type': 'application/json'},
        body: json.encode(body),
        fallbackToken: token,
      );

      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        final count = data['count'] ?? assignments.length;
        if (mounted) {
          AppFeedback.showSuccess(
            context,
            'Duty roster published for $dateStr! $count shift(s) allocated. Notifications sent to assigned Gatemen & supervisors.',
          );
        }
        _loadRosterData();
      } else {
        final err = json.decode(res.body)['error'] ?? 'Failed to publish roster.';
        if (mounted) {
          AppFeedback.showError(context, err);
        }
      }
    } catch (e) {
      if (mounted) {
        AppFeedback.showError(context, 'Network error publishing roster: $e');
      }
    } finally {
      if (mounted) {
        setState(() => _isPublishing = false);
      }
    }
  }


  // =========================================================================
  // WEEKLY LC GATE ROSTER (LC-91 Physical Chart Model)
  // =========================================================================

  Future<void> _loadWeeklyRosterData({int? gateId, DateTime? weekStart}) async {
    final gid = gateId ?? _selectedWeeklyGateId ?? (_gates.isNotEmpty ? _gates[0]['id'] : null);
    if (gid == null) return;
    _selectedWeeklyGateId = gid;

    DateTime start = weekStart ?? _weeklyStartDate;
    // Snap to Sunday (weekday 7 in Dart)
    final dayOffset = start.weekday % 7;
    start = start.subtract(Duration(days: dayOffset));
    _weeklyStartDate = start;

    setState(() => _isLoadingWeekly = true);
    try {
      final token = await _getToken();
      final weekStartStr = _formatDate(start);
      final modeParam = _selectedPeriod == _RosterPeriod.yearly ? '&mode=PERMANENT' : '';
      final uri = Uri.parse('$baseUrl/roster/weekly?gateId=$gid&weekStartDate=$weekStartStr$modeParam');
      final res = await ApiClient.instance.get(uri.toString(), fallbackToken: token);

      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (mounted) {
          setState(() {
            _weeklyRosterData = data;
            if (data['shiftConfig'] != null && data['shiftConfig']['shifts'] is List) {
              _shifts = data['shiftConfig']['shifts'];
              _shiftConfigName = data['shiftConfig']['name'] ?? 'Shift Schedule';
            }
            _weeklyDraft.clear();
            _hasUnsavedChanges = false;
            final matrix = (data['matrix'] as List?) ?? [];
            for (final staff in matrix) {
              final uid = staff['userId'].toString();
              final schedule = staff['schedule'] as Map<String, dynamic>? ?? {};
              schedule.forEach((day, item) {
                _weeklyDraft['${uid}_$day'] = (item['shiftCode'] ?? '-').toString();
              });
            }
            _isLoadingWeekly = false;
          });
        }
      } else {
        if (mounted) setState(() => _isLoadingWeekly = false);
      }
    } catch (e) {
      debugPrint('Error loading weekly roster: $e');
      if (mounted) setState(() => _isLoadingWeekly = false);
    }
  }

  Future<void> _nextWeek() async {
    if (!await _confirmDiscardUnsavedChanges()) return;
    _loadWeeklyRosterData(weekStart: _weeklyStartDate.add(const Duration(days: 7)));
  }

  Future<void> _previousWeek() async {
    if (!await _confirmDiscardUnsavedChanges()) return;
    _loadWeeklyRosterData(weekStart: _weeklyStartDate.subtract(const Duration(days: 7)));
  }

  Future<void> _pickWeekStartDate() async {
    if (!await _confirmDiscardUnsavedChanges()) return;
    if (!mounted) return;
    final picked = await showDatePicker(
      context: context,
      initialDate: _weeklyStartDate,
      firstDate: DateTime(2020),
      lastDate: DateTime.now().add(const Duration(days: 180)),
      helpText: 'SELECT WEEK START DATE',
    );
    if (picked != null) {
      _loadWeeklyRosterData(weekStart: picked);
    }
  }

  String _formatMonthYear(DateTime dt) {
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    return '${months[dt.month - 1]} ${dt.year}';
  }

  Future<void> _previousMonth() async {
    if (!await _confirmDiscardUnsavedChanges()) return;
    final prevMonth = DateTime(_weeklyStartDate.year, _weeklyStartDate.month - 1, 1);
    final offset = prevMonth.weekday % 7;
    _loadWeeklyRosterData(weekStart: prevMonth.subtract(Duration(days: offset)));
  }

  Future<void> _nextMonth() async {
    if (!await _confirmDiscardUnsavedChanges()) return;
    final nextMonth = DateTime(_weeklyStartDate.year, _weeklyStartDate.month + 1, 1);
    final offset = nextMonth.weekday % 7;
    _loadWeeklyRosterData(weekStart: nextMonth.subtract(Duration(days: offset)));
  }

  Future<bool> _confirmDiscardUnsavedChanges() async {
    if (!_hasUnsavedChanges) return true;
    final discard = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Unsaved Changes'),
        content: const Text('You have unsaved roster edits. Discard them?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Stay')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFDC2626), foregroundColor: Colors.white),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Discard'),
          ),
        ],
      ),
    );
    if (discard == true) {
      setState(() => _hasUnsavedChanges = false);
      return true;
    }
    return false;
  }

  List<String> _collectRosterWarnings() {
    final warnings = <String>[];
    if (_weeklyRosterData == null) return warnings;

    final allDays = (_weeklyRosterData!['days'] as List?) ?? [];
    final selectedDateStr = _formatDate(_selectedDate);
    final daysToCheck = _selectedPeriod == _RosterPeriod.daily
        ? allDays.where((d) => d['date']?.toString() == selectedDateStr).toList()
        : allDays;
    final matrix = (_weeklyRosterData!['matrix'] as List?) ?? [];
    if (matrix.isEmpty) {
      return ['No Gatemen or Restkeepers assigned to this LC Gate. Tap "Add Gateman" first.'];
    }
    if (daysToCheck.isEmpty) {
      return ['No dates available to publish for this period.'];
    }

    final expectedCodes = <String>[];
    for (final s in _shifts) {
      if (s is! Map) continue;
      final start = (s['startTime'] ?? '').toString();
      final end = (s['endTime'] ?? '').toString();
      if (start.isEmpty || end.isEmpty) continue;
      final sh = start.split(':')[0].padLeft(2, '0');
      final eh = (end == '24:00' ? '24' : end.split(':')[0]).padLeft(2, '0');
      expectedCodes.add('$sh-$eh');
    }

    int totalAssigned = 0;
    final emptyDays = <String>[];

    for (final d in daysToCheck) {
      final dayName = d['dayOfWeek']?.toString() ?? '';
      final shortDay = dayName.length >= 3 ? dayName.substring(0, 3) : dayName;
      final counts = <String, int>{};

      for (final staff in matrix) {
        final uid = staff['userId']?.toString() ?? '';
        final code = _weeklyDraft['${uid}_$dayName'] ?? '-';
        if (code == '-' || code == 'W/R' || code == 'N/R') continue;
        counts[code] = (counts[code] ?? 0) + 1;
        totalAssigned++;
      }

      if (counts.isEmpty) {
        emptyDays.add(shortDay);
        continue;
      }

      final dups = counts.entries.where((e) => e.value > 1).map((e) => e.key).toList();
      final missing = expectedCodes.where((exp) => (counts[exp] ?? 0) == 0).toList();

      if (dups.isNotEmpty || missing.isNotEmpty) {
        final parts = <String>[];
        if (dups.isNotEmpty) parts.add('Duplicate: ${dups.join(', ')}');
        if (missing.isNotEmpty) parts.add('Missing: ${missing.join(', ')}');
        warnings.add('$shortDay — ${parts.join(' | ')}');
      }
    }

    if (totalAssigned == 0) {
      return ['No shifts assigned yet. Please assign shifts before publishing.'];
    }

    if (emptyDays.isNotEmpty) {
      warnings.add('No shifts assigned: ${emptyDays.join(', ')}');
    }
    return warnings;
  }

  Future<void> _selectPeriod(_RosterPeriod period) async {
    if (_selectedPeriod == period) return;
    if (!await _confirmDiscardUnsavedChanges()) return;
    setState(() {
      _selectedPeriod = period;
      if (period != _RosterPeriod.daily) {
        _dailyAllGates = false;
      }
    });
    if (period == _RosterPeriod.daily && _dailyAllGates) {
      _loadRosterData();
    } else if (period == _RosterPeriod.daily) {
      final sundayOffset = _selectedDate.weekday % 7;
      _loadWeeklyRosterData(weekStart: _selectedDate.subtract(Duration(days: sundayOffset)));
    } else {
      _loadWeeklyRosterData();
    }
  }

  Future<void> _publishActiveRoster() async {
    if (_selectedPeriod == _RosterPeriod.daily && _dailyAllGates) {
      await _publishRoster();
      return;
    }
    if (_selectedWeeklyGateId == null || _weeklyRosterData == null) return;

    final warnings = _collectRosterWarnings();
    if (warnings.isNotEmpty) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Row(
            children: [
              Icon(Icons.error_outline_rounded, color: Color(0xFFDC2626)),
              SizedBox(width: 8),
              Text('Cannot Publish Roster', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ...warnings.map((w) => Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text('• $w', style: const TextStyle(fontSize: 12.5)),
                  )),
              const SizedBox(height: 6),
              const Text(
                'Please assign every shift without duplicates before publishing.',
                style: TextStyle(fontSize: 12, color: Color(0xFF64748B)),
              ),
            ],
          ),
          actions: [
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: AppColors.primary, foregroundColor: Colors.white),
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Fix Shifts'),
            ),
          ],
        ),
      );
      return;
    }

    if (_pendingScannedAssignments != null && _pendingScannedAssignments!.isNotEmpty) {
      final pendingAssigns = _pendingScannedAssignments!;
      final pendingDates = _pendingScannedTargetDates;
      _pendingScannedAssignments = null;
      _pendingScannedTargetDates = null;
      await _executePublishWeekly(
        mode: 'SPECIFIC_WEEK',
        overrideAssignments: pendingAssigns,
        overrideTargetDates: pendingDates,
        overrideWeekStartDate: _formatDate(_weeklyStartDate),
      );
      return;
    }

    if (_selectedPeriod == _RosterPeriod.weekly) {
      _openPublishScopeDialog();
      return;
    }

    if (_selectedPeriod == _RosterPeriod.yearly) {
      final confirm = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Publish Yearly Master Cycle'),
          content: const Text('This will apply as the repeating Master Cycle for the full year and notify assigned Gatemen.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Publish')),
          ],
        ),
      );
      if (confirm == true) {
        await _executePublishWeekly(mode: 'PERMANENT');
      }
      return;
    }

    if (_selectedPeriod == _RosterPeriod.daily) {
      final dateStr = _formatDate(_selectedDate);
      const dayNames = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
      final dayOfWeek = dayNames[_selectedDate.weekday % 7];
      final confirm = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Publish Daily Roster'),
          content: Text('Publish shifts for ${_formatDisplayDate(_selectedDate)} only?'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Publish')),
          ],
        ),
      );
      if (confirm != true) return;

      final matrix = (_weeklyRosterData!['matrix'] as List?) ?? [];
      final assignments = <Map<String, dynamic>>[];
      for (final staff in matrix) {
        final uid = staff['userId'];
        final code = _weeklyDraft['${uid}_$dayOfWeek'] ?? '-';
        String startTime = '00:00';
        String endTime = '00:00';
        bool isSplit = false;
        String? secStart;
        String? secEnd;
        String? shiftName;
        if (code == 'W/R' || code == 'N/R' || code == '-') {
          startTime = '00:00';
          endTime = '00:00';
        } else if (code.contains(',') || code.contains('&')) {
          isSplit = true;
          startTime = '00:00';
          endTime = '07:00';
          secStart = '19:00';
          secEnd = '24:00';
        } else {
          final resolved = _resolveShiftTimingFromCode(code);
          startTime = resolved['startTime']!;
          endTime = resolved['endTime']!;
          shiftName = resolved['shiftName'];
        }
        assignments.add({
          'gatemanId': uid,
          'gatemanUserId': uid,
          'date': dateStr,
          'dayOfWeek': dayOfWeek,
          'shiftCode': code,
          'startTime': startTime,
          'endTime': endTime,
          'isSplitShift': isSplit,
          'secondaryStartTime': secStart,
          'secondaryEndTime': secEnd,
          'shiftName': shiftName,
        });
      }
      await _executePublishWeekly(
        mode: 'SPECIFIC_WEEK',
        overrideAssignments: assignments,
        overrideTargetDates: [dateStr],
        overrideWeekStartDate: dateStr,
      );
      return;
    }

    // Monthly: expand weekly pattern across all days of the selected month
    final monthLabel = _formatMonthYear(_weeklyStartDate);
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Publish Monthly Roster'),
        content: Text('Apply this weekly shift pattern to all dates in $monthLabel and notify Gatemen?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Publish')),
        ],
      ),
    );
    if (confirm != true) return;

    final year = _weeklyStartDate.year;
    final month = _weeklyStartDate.month;
    final daysInMonth = DateTime(year, month + 1, 0).day;
    const dayNames = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
    final matrix = (_weeklyRosterData!['matrix'] as List?) ?? [];
    final targetDates = <String>[];
    final assignments = <Map<String, dynamic>>[];

    for (int d = 1; d <= daysInMonth; d++) {
      final dt = DateTime(year, month, d);
      final dateStr = _formatDate(dt);
      final dayOfWeek = dayNames[dt.weekday % 7];
      targetDates.add(dateStr);
      for (final staff in matrix) {
        final uid = staff['userId'];
        final code = _weeklyDraft['${uid}_$dayOfWeek'] ?? '-';
        String startTime = '00:00';
        String endTime = '00:00';
        bool isSplit = false;
        String? secStart;
        String? secEnd;
        String? shiftName;
        if (code == 'W/R' || code == 'N/R' || code == '-') {
          startTime = '00:00';
          endTime = '00:00';
        } else if (code.contains(',') || code.contains('&')) {
          isSplit = true;
          startTime = '00:00';
          endTime = '07:00';
          secStart = '19:00';
          secEnd = '24:00';
        } else {
          final resolved = _resolveShiftTimingFromCode(code);
          startTime = resolved['startTime']!;
          endTime = resolved['endTime']!;
          shiftName = resolved['shiftName'];
        }
        assignments.add({
          'gatemanId': uid,
          'gatemanUserId': uid,
          'date': dateStr,
          'dayOfWeek': dayOfWeek,
          'shiftCode': code,
          'startTime': startTime,
          'endTime': endTime,
          'isSplitShift': isSplit,
          'secondaryStartTime': secStart,
          'secondaryEndTime': secEnd,
          'shiftName': shiftName,
        });
      }
    }

    await _executePublishWeekly(
      mode: 'SPECIFIC_WEEK',
      overrideAssignments: assignments,
      overrideTargetDates: targetDates,
      overrideWeekStartDate: targetDates.first,
    );
  }

  void _showShiftPickerSheet(int userId, String staffName, String dayOfWeek, String dateStr) {
    if (!_canManageRoster) return;

    final currentCode = _weeklyDraft['${userId}_$dayOfWeek'] ?? '-';

    // Map shiftCode -> assigned staff name (from OTHER staff on this same day) to prevent double-booking
    final takenByOther = <String, String>{};
    final matrix = (_weeklyRosterData?['matrix'] as List?) ?? [];
    for (final staff in matrix) {
      final otherId = staff['userId'];
      if (otherId == userId) continue;
      final otherCode = _weeklyDraft['${otherId}_$dayOfWeek'] ?? '-';
      if (otherCode != '-' && otherCode != 'W/R' && otherCode != 'N/R') {
        takenByOther[otherCode] = (staff['fullName'] ?? 'Another Gateman').toString();
      }
    }

    final options = <Map<String, dynamic>>[];

    final shiftPalette = [
      const Color(0xFF16A34A), // Green
      const Color(0xFF4F46E5), // Indigo
      const Color(0xFF0284C7), // Blue
      const Color(0xFF0891B2), // Cyan
      const Color(0xFF7C3AED), // Purple
      const Color(0xFFD97706), // Amber
    ];

    if (_shifts.isNotEmpty) {
      for (int i = 0; i < _shifts.length; i++) {
        final s = _shifts[i];
        final name = s['name'] ?? 'Shift ${i + 1}';
        final start = (s['startTime'] ?? '00:00').toString();
        final end = (s['endTime'] ?? '00:00').toString();

        final startHour = start.split(':')[0].padLeft(2, '0');
        final endHour = (end == '24:00' ? '24' : end.split(':')[0]).padLeft(2, '0');
        final code = '$startHour-$endHour';
        final color = shiftPalette[i % shiftPalette.length];

        options.add({
          'code': code,
          'label': '$name ($start - $end)',
          'desc': '$name Duty Timing',
          'color': color,
        });
      }
    } else {
      options.addAll([
        {'code': '07-19', 'label': 'Day Shift (07:00 - 19:00)', 'desc': '12h Standard Day Duty', 'color': const Color(0xFF16A34A)},
        {'code': '19-24', 'label': 'Evening Shift (19:00 - 24:00)', 'desc': '5h Night Duty Part 1', 'color': const Color(0xFF4F46E5)},
        {'code': '00-07', 'label': 'Night Shift (00:00 - 07:00)', 'desc': '7h Night Duty Part 2', 'color': const Color(0xFF0284C7)},
      ]);
    }

    if (_shifts.length == 3 && options.any((o) => o['code'] == '00-07') && options.any((o) => o['code'] == '19-24')) {
      options.add({
        'code': '00-07, 19-24',
        'label': 'Split Shift (00-07 & 19-24)',
        'desc': 'Continuous 24h Coverage Split',
        'color': const Color(0xFF9333EA),
      });
    }

    options.addAll([
      {'code': 'W/R', 'label': 'Weekly Rest (W/R)', 'desc': '30 Hours Mandatory Consecutive Rest', 'color': const Color(0xFFD97706)},
      {'code': 'N/R', 'label': 'Night Rest (N/R)', 'desc': 'Post-Night Shift Rest Period', 'color': const Color(0xFFEA580C)},
      {'code': '-', 'label': 'Relief / Off Duty (-)', 'desc': 'Covered by Restkeeper or Spare', 'color': const Color(0xFF64748B)},
    ]);

    if (currentCode != '-' && !options.any((o) => o['code'] == currentCode)) {
      options.insert(0, {
        'code': currentCode,
        'label': 'Custom Shift ($currentCode)',
        'desc': 'Current Assigned Code',
        'color': const Color(0xFF0D9488),
      });
    }

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      builder: (ctx) {
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.78),
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('Assign Shift: $dayOfWeek', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                          Text('$staffName • $dateStr', style: const TextStyle(fontSize: 12, color: Color(0xFF64748B))),
                        ],
                      ),
                      IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(ctx)),
                    ],
                  ),
                  const Divider(),
                  ...options.map((opt) {
                    final code = opt['code'] as String;
                    final label = opt['label'] as String;
                    final color = opt['color'] as Color;
                    final isSelected = currentCode == code;
                    final assignedTo = takenByOther[code];
                    final isTaken = assignedTo != null && !isSelected;

                    return ListTile(
                      dense: true,
                      enabled: !isTaken,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      leading: Container(
                        width: 48,
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: isTaken ? const Color(0xFFF1F5F9) : color.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: isTaken ? const Color(0xFFCBD5E1) : color, width: 1.5),
                        ),
                        child: Text(
                          code,
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 11,
                            color: isTaken ? const Color(0xFF94A3B8) : color,
                          ),
                        ),
                      ),
                      title: Text(
                        label,
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 13.5,
                          color: isTaken ? const Color(0xFF94A3B8) : const Color(0xFF0F172A),
                        ),
                      ),
                      subtitle: isTaken
                          ? Text('Already assigned to $assignedTo', style: const TextStyle(fontSize: 11, color: Color(0xFF94A3B8)))
                          : null,
                      trailing: isSelected
                          ? const Icon(Icons.check_circle, color: Color(0xFF16A34A))
                          : (isTaken ? const Icon(Icons.lock_outline, size: 16, color: Color(0xFF94A3B8)) : null),
                      onTap: isTaken
                          ? null
                          : () {
                              Navigator.pop(ctx);
                              setState(() {
                                _weeklyDraft['${userId}_$dayOfWeek'] = code;
                                _hasUnsavedChanges = true;
                              });
                            },
                    );
                  }),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  void _openPublishScopeDialog() {
    if (_selectedWeeklyGateId == null || _weeklyRosterData == null) return;
    final hasOverrides = _weeklyRosterData!['hasOverridesThisWeek'] == true;
    final weekStartStr = _weeklyRosterData!['weekStartDate'] ?? '';

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Row(
                      children: [
                        Icon(Icons.rule_folder_outlined, color: AppColors.primary, size: 22),
                        SizedBox(width: 8),
                        Text('Select Roster Application Scope', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                      ],
                    ),
                    IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(ctx)),
                  ],
                ),
                Text(
                  'Choose whether this updated roster applies as the Permanent Master Cycle (all 52 weeks) or as a temporary exception for this week only.',
                  style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
                ),
                const SizedBox(height: 16),

                // Option 1: Permanent Master Cycle (Yearly 52 Weeks)
                InkWell(
                  onTap: () {
                    Navigator.pop(ctx);
                    _executePublishWeekly(mode: 'PERMANENT');
                  },
                  borderRadius: BorderRadius.circular(10),
                  child: Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFFEFF6FF),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: const Color(0xFF93C5FD), width: 1.5),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          padding: const EdgeInsets.all(8),
                          decoration: const BoxDecoration(color: Color(0xFF1D4ED8), shape: BoxShape.circle),
                          child: const Icon(Icons.all_inclusive, color: Colors.white, size: 20),
                        ),
                        const SizedBox(width: 12),
                        const Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Permanent Master Cycle (Yearly)',
                                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5, color: Color(0xFF1E3A8A)),
                              ),
                              SizedBox(height: 3),
                              Text(
                                'Applies automatically to all 52 weeks (365 days). Standard cyclical roster sanctioned by SSE/P.WAY & ADEN. No weekly manual re-entry needed.',
                                style: TextStyle(fontSize: 11, color: Color(0xFF334155), height: 1.3),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),

                // Option 2: Specific Week Only (Temporary Exception)
                InkWell(
                  onTap: () {
                    Navigator.pop(ctx);
                    _executePublishWeekly(mode: 'SPECIFIC_WEEK');
                  },
                  borderRadius: BorderRadius.circular(10),
                  child: Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFFFBEB),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: const Color(0xFFFCD34D), width: 1.5),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          padding: const EdgeInsets.all(8),
                          decoration: const BoxDecoration(color: Color(0xFFD97706), shape: BoxShape.circle),
                          child: const Icon(Icons.date_range, color: Colors.white, size: 20),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Specific Week Only ($weekStartStr)',
                                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5, color: Color(0xFF92400E)),
                              ),
                              const SizedBox(height: 3),
                              const Text(
                                'Temporary override for this week only (e.g. sick leave, PME course, or Restkeeper relief). Leaves the permanent cycle for all other weeks completely untouched.',
                                style: TextStyle(fontSize: 11, color: Color(0xFF334155), height: 1.3),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),

                // Option 3: Reset Week to Permanent Cycle (if overrides exist)
                if (hasOverrides) ...[
                  const SizedBox(height: 12),
                  InkWell(
                    onTap: () {
                      Navigator.pop(ctx);
                      _executePublishWeekly(mode: 'RESET');
                    },
                    borderRadius: BorderRadius.circular(10),
                    child: Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF1F5F9),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: const Color(0xFFCBD5E1)),
                      ),
                      child: const Row(
                        children: [
                          Icon(Icons.restart_alt, color: Color(0xFF64748B), size: 22),
                          SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Reset This Week to Permanent Cycle',
                                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF334155)),
                                ),
                                Text(
                                  'Clears all temporary overrides for this week and reverts back to the standard cycle.',
                                  style: TextStyle(fontSize: 11, color: Color(0xFF64748B)),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  Map<String, String> _resolveShiftTimingFromCode(String code, [List<dynamic>? customTimings]) {
    if (code == 'W/R') return {'startTime': '00:00', 'endTime': '00:00', 'shiftName': 'Weekly Rest (W/R)'};
    if (code == 'N/R') return {'startTime': '00:00', 'endTime': '00:00', 'shiftName': 'Night Rest (N/R)'};
    if (code == '-') return {'startTime': '00:00', 'endTime': '00:00', 'shiftName': 'Off / Not Assigned'};
    if (code.contains('+')) {
      final parts = code.split('+').map((p) => p.trim()).where((p) => p.isNotEmpty).toList();
      if (parts.length >= 2) {
        final primary = _resolveShiftTimingFromCode(parts[0], customTimings);
        if (parts[1] == 'N/R' || parts[1] == 'W/R') {
          return {
            'startTime': primary['startTime']!,
            'endTime': primary['endTime']!,
            'shiftName': '${primary['shiftName']} + ${parts[1]}',
          };
        }
        final secondary = _resolveShiftTimingFromCode(parts[1], customTimings);
        return {
          'startTime': primary['startTime']!,
          'endTime': primary['endTime']!,
          'shiftName': 'Split Shift (${parts[0]} & ${parts[1]})',
          'isSplitShift': 'true',
          'secondaryStart': secondary['startTime']!,
          'secondaryEnd': secondary['endTime']!,
        };
      }
    }

    final sources = [...?(customTimings), ..._shifts];
    for (final s in sources) {
      if (s is! Map) continue;
      final start = (s['startTime'] ?? '').toString();
      final end = (s['endTime'] ?? '').toString();
      final sCode = (s['code'] ?? '').toString();
      if (start.isEmpty || end.isEmpty) continue;
      final sStartHr = start.split(':').first.padLeft(2, '0');
      final sEndHr = (end == '24:00' ? '24' : end.split(':').first).padLeft(2, '0');
      if (code == sCode || code == '$sStartHr-$sEndHr' || code == '${start.split(':').first}-${end.split(':').first}' || code == '$start-$end') {
        return {
          'startTime': start,
          'endTime': end,
          'shiftName': (s['name'] ?? 'Shift ($start - $end)').toString(),
        };
      }
    }

    const known = {
      '06-14': {'startTime': '06:00', 'endTime': '14:00', 'shiftName': 'Morning Shift (06:00 - 14:00)'},
      '14-22': {'startTime': '14:00', 'endTime': '22:00', 'shiftName': 'Evening Shift (14:00 - 22:00)'},
      '22-06': {'startTime': '22:00', 'endTime': '06:00', 'shiftName': 'Night Shift (22:00 - 06:00)'},
      '08-20': {'startTime': '08:00', 'endTime': '20:00', 'shiftName': 'Day Shift (08:00 - 20:00)'},
      '20-08': {'startTime': '20:00', 'endTime': '08:00', 'shiftName': 'Night Shift (20:00 - 08:00)'},
      '07-19': {'startTime': '07:00', 'endTime': '19:00', 'shiftName': 'Day Shift (07:00 - 19:00)'},
      '19-24': {'startTime': '19:00', 'endTime': '24:00', 'shiftName': 'Evening Shift (19:00 - 24:00)'},
      '00-07': {'startTime': '00:00', 'endTime': '07:00', 'shiftName': 'Night Shift (00:00 - 07:00)'},
      '09-17': {'startTime': '09:00', 'endTime': '17:00', 'shiftName': 'General Shift (09:00 - 17:00)'},
    };
    if (known.containsKey(code)) return Map<String, String>.from(known[code]!);

    final m = RegExp(r'^(\d{1,2})(?::(\d{2}))?-(\d{1,2})(?::(\d{2}))?$').firstMatch(code);
    if (m != null) {
      final p0 = m.group(1)!.padLeft(2, '0');
      final m0 = m.group(2) ?? '00';
      final p1 = m.group(3)!.padLeft(2, '0');
      final m1 = m.group(4) ?? '00';
      final start = '$p0:$m0';
      final end = p1 == '24' ? '24:00' : '$p1:$m1';
      return {'startTime': start, 'endTime': end, 'shiftName': 'Shift ($start - $end)'};
    }

    return {'startTime': '08:00', 'endTime': '20:00', 'shiftName': 'Shift $code'};
  }

  Future<void> _executePublishWeekly({
    required String mode,
    bool overwriteConfirmed = false,
    List<Map<String, dynamic>>? overrideAssignments,
    List<String>? overrideTargetDates,
    int? overrideGateId,
    String? overrideWeekStartDate,
  }) async {
    final targetGateId = overrideGateId ?? _selectedWeeklyGateId;
    if (targetGateId == null || (overrideAssignments == null && _weeklyRosterData == null)) return;

    final assignments = <Map<String, dynamic>>[];

    if (overrideAssignments != null) {
      assignments.addAll(overrideAssignments);
    } else if (mode != 'RESET') {
      final days = (_weeklyRosterData!['days'] as List?) ?? [];
      final matrix = (_weeklyRosterData!['matrix'] as List?) ?? [];
      for (final staff in matrix) {
        final uid = staff['userId'];
        for (final d in days) {
          final dayOfWeek = d['dayOfWeek'].toString();
          final dateStr = d['date'].toString();
          final code = _weeklyDraft['${uid}_$dayOfWeek'] ?? '-';

          String startTime = '00:00';
          String endTime = '00:00';
          bool isSplit = false;
          String? secStart;
          String? secEnd;
          String? shiftName;

          if (code == 'W/R' || code == 'N/R' || code == '-') {
            startTime = '00:00';
            endTime = '00:00';
          } else if (code.contains(',') || code.contains('&')) {
            isSplit = true;
            startTime = '00:00';
            endTime = '07:00';
            secStart = '19:00';
            secEnd = '24:00';
          } else {
            final resolved = _resolveShiftTimingFromCode(code);
            startTime = resolved['startTime']!;
            endTime = resolved['endTime']!;
            shiftName = resolved['shiftName'];
          }

          assignments.add({
            'gatemanId': uid,
            'gatemanUserId': uid,
            'date': dateStr,
            'dayOfWeek': dayOfWeek,
            'shiftCode': code,
            if (shiftName != null) 'shiftName': shiftName,
            'startTime': startTime,
            'endTime': endTime,
            'isSplitShift': isSplit,
            'secondaryStart': secStart,
            'secondaryEnd': secEnd,
          });
        }
      }
    }

    setState(() => _isPublishingWeekly = true);
    try {
      final token = await _getToken();
      final body = {
        'gateId': targetGateId,
        'weekStartDate': overrideWeekStartDate ?? _weeklyRosterData?['weekStartDate'] ?? _formatDate(_weeklyStartDate),
        'mode': mode,
        'overwriteConfirmed': overwriteConfirmed,
        if (overrideTargetDates != null && overrideTargetDates.isNotEmpty) 'targetDates': overrideTargetDates,
        if (mode != 'RESET') 'assignments': assignments,
      };

      final res = await ApiClient.instance.post(
        '$baseUrl/roster/publish-weekly',
        headers: const {'Content-Type': 'application/json'},
        body: json.encode(body),
        fallbackToken: token,
      );

      if (res.statusCode == 409) {
        // Question 1 (Option A): Overwrite Confirmation Dialog
        final conflictData = json.decode(res.body);
        final promptMsg = conflictData['message'] ??
            'Existing shifts found for these dates. Overwrite and update with the newly scanned chart?';

        if (!mounted) return;
        final shouldOverwrite = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (dialogCtx) => AlertDialog(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            title: const Row(
              children: [
                Icon(Icons.warning_amber_rounded, color: Color(0xFFD97706), size: 26),
                SizedBox(width: 10),
                Text('Existing Shifts Found', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(promptMsg, style: const TextStyle(fontSize: 13.5, color: Color(0xFF1E293B))),
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFFFBEB),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: const Color(0xFFFDE68A)),
                  ),
                  child: const Text(
                    'Overwriting will replace previously saved shift allocations with the newly reviewed roster schedule.',
                    style: TextStyle(fontSize: 11, color: Color(0xFF92400E)),
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogCtx, false),
                child: const Text('Cancel / Keep Old', style: TextStyle(fontWeight: FontWeight.bold, color: Colors.grey)),
              ),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFFD97706),
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                ),
                icon: const Icon(Icons.sync_rounded, size: 16),
                onPressed: () => Navigator.pop(dialogCtx, true),
                label: const Text('Overwrite & Update', style: TextStyle(fontWeight: FontWeight.bold)),
              ),
            ],
          ),
        );

        if (shouldOverwrite == true) {
          await _executePublishWeekly(
            mode: mode,
            overwriteConfirmed: true,
            overrideAssignments: overrideAssignments,
            overrideTargetDates: overrideTargetDates,
            overrideGateId: overrideGateId,
            overrideWeekStartDate: overrideWeekStartDate,
          );
        }
        return;
      }

      if (res.statusCode >= 200 && res.statusCode < 300) {
        final data = json.decode(res.body);
        final msg = data['message'] ?? 'Roster changes published successfully!';
        if (mounted) {
          AppFeedback.showSuccess(context, msg);
        }
        await _loadWeeklyRosterData(gateId: targetGateId);
      } else {
        final err = json.decode(res.body)['error'] ?? 'Failed to publish weekly roster.';
        if (mounted) AppFeedback.showError(context, err);
      }
    } catch (e) {
      if (mounted) AppFeedback.showError(context, 'Network error publishing weekly roster: $e');
    } finally {
      if (mounted) setState(() => _isPublishingWeekly = false);
    }
  }

  Future<void> _openRosterScanPicker() async {
    String selectedPeriod = 'AUTO';
    String selectedRegime = 'AUTO';

    final periods = [
      {'id': 'AUTO', 'label': 'Auto'},
      {'id': 'DAILY', 'label': 'Daily'},
      {'id': 'WEEKLY', 'label': 'Weekly'},
      {'id': 'MONTHLY', 'label': 'Monthly'},
      {'id': 'YEARLY_CYCLICAL', 'label': 'Yearly'},
    ];

    final regimes = [
      {'id': 'AUTO', 'label': 'Auto'},
      {'id': '8_HOUR_3_SHIFT', 'label': '3-Shift'},
      {'id': '12_HOUR_2_SHIFT', 'label': '2-Shift'},
    ];

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (modalCtx, setModalState) {
            return SafeArea(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 18),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: AppColors.primary.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: const Icon(Icons.document_scanner_rounded, color: AppColors.primary, size: 20),
                        ),
                        const SizedBox(width: 10),
                        const Expanded(
                          child: Text(
                            'Scan Roster',
                            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16, color: Color(0xFF0F172A)),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close, size: 20, color: Color(0xFF64748B)),
                          visualDensity: VisualDensity.compact,
                          onPressed: () => Navigator.pop(ctx),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),

                    const Text('Period', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF475569))),
                    const SizedBox(height: 6),
                    Row(
                      children: periods.asMap().entries.map((entry) {
                        final idx = entry.key;
                        final p = entry.value;
                        final isSel = selectedPeriod == p['id'];
                        return Expanded(
                          child: Padding(
                            padding: EdgeInsets.only(right: idx < periods.length - 1 ? 6 : 0),
                            child: InkWell(
                              onTap: () => setModalState(() => selectedPeriod = p['id']!),
                              borderRadius: BorderRadius.circular(8),
                              child: Container(
                                padding: const EdgeInsets.symmetric(vertical: 8),
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: isSel ? AppColors.primary : const Color(0xFFF1F5F9),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(
                                  p['label']!,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.bold,
                                    color: isSel ? Colors.white : const Color(0xFF475569),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        );
                      }).toList(),
                    ),
                    const SizedBox(height: 12),

                    const Text('Shifts', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF475569))),
                    const SizedBox(height: 6),
                    Row(
                      children: regimes.asMap().entries.map((entry) {
                        final idx = entry.key;
                        final r = entry.value;
                        final isSel = selectedRegime == r['id'];
                        return Expanded(
                          child: Padding(
                            padding: EdgeInsets.only(right: idx < regimes.length - 1 ? 8 : 0),
                            child: InkWell(
                              onTap: () => setModalState(() => selectedRegime = r['id']!),
                              borderRadius: BorderRadius.circular(8),
                              child: Container(
                                padding: const EdgeInsets.symmetric(vertical: 8),
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: isSel ? AppColors.primary : const Color(0xFFF1F5F9),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(
                                  r['label']!,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.bold,
                                    color: isSel ? Colors.white : const Color(0xFF475569),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        );
                      }).toList(),
                    ),
                    const SizedBox(height: 16),

                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.primary,
                          foregroundColor: Colors.white,
                          elevation: 0,
                          padding: const EdgeInsets.symmetric(vertical: 13),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                        ),
                        icon: const Icon(Icons.add_a_photo_rounded, size: 19),
                        label: const Text('Select Photo', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
                        onPressed: () async {
                          Navigator.pop(ctx);
                          final source = await showModalBottomSheet<ImageSource>(
                            context: context,
                            backgroundColor: Colors.white,
                            shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
                            builder: (srcCtx) => SafeArea(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  ListTile(
                                    leading: const Icon(Icons.camera_alt_rounded, color: AppColors.primary),
                                    title: const Text('Take Photo', style: TextStyle(fontWeight: FontWeight.w600)),
                                    onTap: () => Navigator.pop(srcCtx, ImageSource.camera),
                                  ),
                                  const Divider(height: 1),
                                  ListTile(
                                    leading: const Icon(Icons.photo_library_rounded, color: AppColors.primary),
                                    title: const Text('Upload from Gallery', style: TextStyle(fontWeight: FontWeight.w600)),
                                    onTap: () => Navigator.pop(srcCtx, ImageSource.gallery),
                                  ),
                                ],
                              ),
                            ),
                          );
                          if (source != null && mounted) {
                            await _pickAndScanRoster(source, periodType: selectedPeriod, shiftRegime: selectedRegime);
                          }
                        },
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _pickAndScanRoster(ImageSource source, {String periodType = 'AUTO', String shiftRegime = 'AUTO'}) async {
    try {
      final picked = await SafeImagePicker.pickImage(
        picker: _imagePicker,
        source: source,
        imageQuality: 90,
        delayBeforeLaunch: true,
      );
      if (!mounted) return;
      if (picked == null) {
        setState(() {});
        return;
      }

      final imageBytes = await picked.readAsBytes();
      final fileName = picked.name.isNotEmpty ? picked.name : 'roster.jpg';
      if (!mounted) return;

      // Show Progress Dialog
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          content: Padding(
            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 4),
            child: Row(
              children: [
                const SizedBox(
                  width: 28,
                  height: 28,
                  child: CircularProgressIndicator(strokeWidth: 3, color: AppColors.primary),
                ),
                const SizedBox(width: 16),
                const Expanded(
                  child: Text(
                    'Scanning Duty Roster...',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: Color(0xFF0F172A)),
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      final token = await _getToken();
      final uri = Uri.parse('$baseUrl/roster/scan-chart');
      final request = http.MultipartRequest('POST', uri);
      request.headers['Authorization'] = 'Bearer $token';

      if (_selectedWeeklyGateId != null) {
        request.fields['gateId'] = _selectedWeeklyGateId.toString();
      }
      if (_stationId != null) {
        request.fields['stationId'] = _stationId.toString();
      }
      request.fields['weekStartDate'] = _formatDate(_weeklyStartDate);
      request.fields['periodType'] = periodType;
      request.fields['shiftRegime'] = shiftRegime;
      final ext = fileName.split('.').last.toLowerCase();
      final subType = (ext == 'png') ? 'png' : (ext == 'webp' ? 'webp' : 'jpeg');
      request.files.add(http.MultipartFile.fromBytes(
        'image',
        imageBytes,
        filename: fileName,
        contentType: MediaType('image', subType),
      ));

      final streamedResponse = await request.send();
      final response = await http.Response.fromStream(streamedResponse);

      if (mounted) {
        Navigator.of(context, rootNavigator: true).pop(); // dismiss loading dialog
      }

      if (response.statusCode == 200) {
        final resJson = json.decode(response.body);
        final scanResult = (resJson['data'] as Map<String, dynamic>?) ?? {};

        if (mounted) {
          showDialog(
            context: context,
            barrierDismissible: false,
            builder: (ctx) => RosterAiReviewDialog(
              imageBytes: imageBytes,
              scanResult: scanResult,
              baseUrl: baseUrl,
              getToken: _getToken,
              onApply: (reconciledData, publishNow) {
                _applyReconciledAiRoster(reconciledData, publishNow: publishNow);
              },
            ),
          );
        }
      } else {
        String errMsg = 'Failed to analyze roster chart.';
        try {
          final errJson = json.decode(response.body);
          if (errJson['error'] != null) errMsg = errJson['error'];
        } catch (_) {}

        if (mounted) {
          AppFeedback.showError(context, errMsg);
        }
      }
    } catch (e) {
      if (mounted) {
        try {
          Navigator.of(context, rootNavigator: true).pop();
        } catch (_) {}
        AppFeedback.showError(context, 'Scanning error: $e');
      }
    }
  }

  Future<void> _applyReconciledAiRoster(Map<String, dynamic> reconciledData, {bool publishNow = false}) async {
    final gate = reconciledData['gate'] as Map<String, dynamic>?;
    final matchedGateId = gate?['id'] as int?;
    if (matchedGateId != null && _selectedWeeklyGateId != matchedGateId) {
      _selectedWeeklyGateId = matchedGateId;
    }

    final periodType = (reconciledData['periodType'] ?? 'WEEKLY').toString();
    final weekStartStr = (reconciledData['weekStartDate'] ?? '').toString();
    final days = (reconciledData['days'] as List?) ?? [];
    if (weekStartStr.isNotEmpty && weekStartStr != 'PERMANENT' && days.length <= 10) {
      try {
        _weeklyStartDate = DateTime.parse(weekStartStr);
      } catch (_) {}
    }

    final scannedTimings = (reconciledData['shiftTimings'] as List?) ?? [];
    if (scannedTimings.isNotEmpty) {
      _shifts = scannedTimings;
    }

    final staffRows = (reconciledData['staffRows'] as List?) ?? [];

    // Build full assignments list across every scanned day (Daily / Weekly / Monthly / Cyclical)
    final scannedAssignments = <Map<String, dynamic>>[];
    final scannedTargetDates = <String>[];
    for (final d in days) {
      final dateStr = (d is Map ? (d['date'] ?? '') : '').toString();
      if (dateStr.isNotEmpty && dateStr != 'PERMANENT' && !scannedTargetDates.contains(dateStr)) {
        scannedTargetDates.add(dateStr);
      }
    }

    // Ensure current matrix list exists
    final currentMatrix = List<Map<String, dynamic>>.from(
      ((_weeklyRosterData?['matrix'] as List?) ?? []).map((m) => Map<String, dynamic>.from(m as Map))
    );

    for (final row in staffRows) {
      final matchedUser = row['matchedUser'] as Map<String, dynamic>?;
      if (matchedUser == null) continue;

      final userId = matchedUser['id'] as int;
      final uidStr = userId.toString();
      final schedule = (row['schedule'] as Map<String, dynamic>?) ?? {};

      // 1. Populate _weeklyDraft for weekly matrix preview
      schedule.forEach((day, code) {
        _weeklyDraft['${uidStr}_$day'] = code.toString();
      });

      // 2. Build publishable assignments + UI matrix cells with exact shift times
      final userScheduleMap = <String, dynamic>{};
      for (final d in days) {
        final dayName = (d['dayOfWeek'] ?? '').toString();
        final dateStr = (d['date'] ?? '').toString();
        final code = (dateStr.isNotEmpty && dateStr != 'PERMANENT'
            ? schedule[dateStr]
            : null) ?? schedule[dayName] ?? '-';
        final resolved = _resolveShiftTimingFromCode(code, scannedTimings);
        final isSplit = resolved['isSplitShift'] == 'true';

        scannedAssignments.add({
          'gatemanId': userId,
          'gatemanUserId': userId,
          'date': dateStr.isNotEmpty ? dateStr : 'PERMANENT',
          'dayOfWeek': dayName,
          'shiftCode': code,
          'shiftName': resolved['shiftName'],
          'startTime': resolved['startTime'],
          'endTime': resolved['endTime'],
          'isSplitShift': isSplit,
          'secondaryStart': isSplit ? resolved['secondaryStart'] : null,
          'secondaryEnd': isSplit ? resolved['secondaryEnd'] : null,
        });

        if (dayName.isNotEmpty) {
          userScheduleMap[dayName] = {
            'shiftCode': code,
            'shiftName': resolved['shiftName'],
            'startTime': resolved['startTime'],
            'endTime': resolved['endTime'],
            'isSplitShift': isSplit,
            'secondaryStart': isSplit ? resolved['secondaryStart'] : null,
            'secondaryEnd': isSplit ? resolved['secondaryEnd'] : null,
            'date': dateStr,
            'isOverride': periodType != 'YEARLY_CYCLICAL',
          };
        }
      }

      final existingIdx = currentMatrix.indexWhere((m) => m['userId'] == userId);
      if (existingIdx >= 0) {
        currentMatrix[existingIdx]['schedule'] = {
          ...((currentMatrix[existingIdx]['schedule'] as Map<String, dynamic>?) ?? {}),
          ...userScheduleMap,
        };
      } else {
        currentMatrix.add({
          'userId': userId,
          'fullName': matchedUser['fullName'] ?? row['rawName'] ?? 'Gateman',
          'employeeId': matchedUser['employeeId'] ?? '',
          'designation': matchedUser['designation'] ?? 'Gateman',
          'isRestkeeper': (matchedUser['role'] ?? '').toString().toLowerCase().contains('restkeeper'),
          'pmeStatus': matchedUser['pmeStatus'] ?? 'VALID',
          'rcStatus': matchedUser['rcStatus'] ?? 'VALID',
          'schedule': userScheduleMap,
        });
      }
    }

    if (_weeklyRosterData != null) {
      _weeklyRosterData!['matrix'] = currentMatrix;
      if (weekStartStr.isNotEmpty && weekStartStr != 'PERMANENT') {
        _weeklyRosterData!['weekStartDate'] = _formatDate(_weeklyStartDate);
      }
    }

    setState(() {});

    if (publishNow) {
      _pendingScannedAssignments = null;
      _pendingScannedTargetDates = null;
      final targetGid = matchedGateId ?? _selectedWeeklyGateId;
      if (scannedTimings.isNotEmpty && targetGid != null) {
        final formattedTimings = scannedTimings.asMap().entries.map((e) {
          final t = e.value as Map;
          return {
            'id': 'shift_${e.key + 1}',
            'name': (t['name'] ?? 'Shift ${e.key + 1}').toString(),
            'startTime': (t['startTime'] ?? '06:00').toString(),
            'endTime': (t['endTime'] ?? '14:00').toString(),
          };
        }).toList();
        await _saveShiftConfig('Scanned Shift Schedule', formattedTimings, targetGateId: targetGid);
      }
      final hasConcreteDates = scannedTargetDates.isNotEmpty;
      final publishMode = (periodType == 'YEARLY_CYCLICAL' && !hasConcreteDates) ? 'PERMANENT' : 'SPECIFIC_WEEK';
      _executePublishWeekly(
        mode: publishMode,
        overrideAssignments: scannedAssignments,
        overrideTargetDates: hasConcreteDates ? scannedTargetDates : null,
        overrideGateId: targetGid,
        overrideWeekStartDate: (scannedTargetDates.length <= 10 && weekStartStr.isNotEmpty)
            ? weekStartStr
            : _formatDate(_weeklyStartDate),
      );
    } else {
      if (scannedTargetDates.length > 7) {
        _pendingScannedAssignments = scannedAssignments;
        _pendingScannedTargetDates = scannedTargetDates;
      } else {
        _pendingScannedAssignments = null;
        _pendingScannedTargetDates = null;
      }
      setState(() => _hasUnsavedChanges = true);
      AppFeedback.showSuccess(
        context,
        scannedTargetDates.length > 7
            ? 'Full scanned roster (${scannedTargetDates.length} days) staged. Tap "Publish Roster" to save all dates.'
            : 'Physical roster chart applied to weekly matrix. Tap "Publish Roster" to finalize.',
      );
    }
  }

  String _formatGateLabel(dynamic lcNum, dynamic location) {
    final num = (lcNum ?? 'LC').toString().trim();
    final loc = (location ?? '').toString().trim();
    if (loc.isEmpty) return num;
    final cleanNum = num.toLowerCase().replaceFirst(RegExp(r'^lc[-–—:\s]*'), '');
    final cleanLoc = loc.toLowerCase().replaceFirst(RegExp(r'^lc[-–—:\s]*'), '');
    if (cleanNum == cleanLoc || loc.toLowerCase() == num.toLowerCase()) {
      return num;
    }
    return '$num ($loc)';
  }

  Widget _buildTopSelectionCard() {
    final weekStartDateStr = _weeklyRosterData?['weekStartDate'] ?? _formatDate(_weeklyStartDate);
    final weekEndDateStr = _weeklyRosterData?['weekEndDate'] ?? '';

    return Container(
      margin: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFCBD5E1)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 1. Station row (inside page, never hidden in AppBar)
          InkWell(
            onTap: _stations.length > 1
                ? () async {
                    if (await _confirmDiscardUnsavedChanges()) {
                      _openStationSelectionDialog();
                    }
                  }
                : null,
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  const Icon(Icons.train_outlined, size: 18, color: AppColors.primary),
                  const SizedBox(width: 8),
                  const Text('Station:', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: Color(0xFF475569))),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _stationData != null ? '${_stationData!['name']} (${_stationData!['code']})' : 'Select Station',
                      textAlign: TextAlign.end,
                      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF0F172A)),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (_stations.length > 1) ...[
                    const SizedBox(width: 4),
                    const Icon(Icons.keyboard_arrow_down_rounded, size: 18, color: AppColors.primary),
                  ],
                ],
              ),
            ),
          ),
          const Divider(height: 14),

          // 2. LC Gate row
          Row(
            children: [
              const Icon(Icons.directions_railway, size: 18, color: AppColors.primary),
              const SizedBox(width: 8),
              const Text('LC Gate:', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: Color(0xFF475569))),
              const SizedBox(width: 8),
              if (_gates.isNotEmpty)
                Expanded(
                  child: Builder(builder: (context) {
                    final showAllOption = _selectedPeriod == _RosterPeriod.daily;
                    final currentVal = (showAllOption && _dailyAllGates)
                        ? -1
                        : (_gates.any((g) => g['id'] == _selectedWeeklyGateId)
                            ? _selectedWeeklyGateId!
                            : (_gates[0]['id'] as int));
                    final items = <DropdownMenuItem<int>>[
                      if (showAllOption)
                        const DropdownMenuItem<int>(
                          value: -1,
                          alignment: AlignmentDirectional.centerEnd,
                          child: Text(
                            'All Gates (Station)',
                            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: AppColors.primary),
                          ),
                        ),
                      ..._gates.map<DropdownMenuItem<int>>((g) {
                        return DropdownMenuItem<int>(
                          value: g['id'] as int,
                          alignment: AlignmentDirectional.centerEnd,
                          child: Text(
                            _formatGateLabel(g['lcNumber'], g['locationName']),
                            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: AppColors.primary),
                            overflow: TextOverflow.ellipsis,
                          ),
                        );
                      }),
                    ];
                    return DropdownButton<int>(
                      value: currentVal,
                      isDense: true,
                      isExpanded: true,
                      underline: const SizedBox(),
                      alignment: AlignmentDirectional.centerEnd,
                      items: items,
                      onChanged: (val) async {
                        if (val == null) return;
                        if (!await _confirmDiscardUnsavedChanges()) return;
                        if (val == -1) {
                          setState(() => _dailyAllGates = true);
                          _loadRosterData();
                        } else {
                          setState(() {
                            _dailyAllGates = false;
                            _selectedWeeklyGateId = val;
                          });
                          _loadWeeklyRosterData(gateId: val);
                        }
                      },
                    );
                  }),
                )
              else
                const Expanded(
                  child: Text(
                    'No Gates',
                    textAlign: TextAlign.end,
                    style: TextStyle(fontSize: 12, color: Colors.grey, fontStyle: FontStyle.italic),
                  ),
                ),
            ],
          ),
          const Divider(height: 14),

          // 3. Period Switcher: Daily | Weekly | Monthly | Yearly
          Row(
            children: [
              _buildPeriodChip('Daily', _RosterPeriod.daily),
              const SizedBox(width: 6),
              _buildPeriodChip('Weekly', _RosterPeriod.weekly),
              const SizedBox(width: 6),
              _buildPeriodChip('Monthly', _RosterPeriod.monthly),
              const SizedBox(width: 6),
              _buildPeriodChip('Yearly', _RosterPeriod.yearly),
            ],
          ),
          const SizedBox(height: 8),

          // 4. Date / Week / Month / Yearly Navigator
          if (_selectedPeriod == _RosterPeriod.daily)
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                IconButton(
                  icon: const Icon(Icons.chevron_left_rounded),
                  visualDensity: VisualDensity.compact,
                  onPressed: () {
                    _previousDay();
                    if (!_dailyAllGates) {
                      final sundayOffset = _selectedDate.weekday % 7;
                      _loadWeeklyRosterData(weekStart: _selectedDate.subtract(Duration(days: sundayOffset)));
                    }
                  },
                ),
                InkWell(
                  onTap: () async {
                    await _pickDate();
                    if (!_dailyAllGates) {
                      final sundayOffset = _selectedDate.weekday % 7;
                      _loadWeeklyRosterData(weekStart: _selectedDate.subtract(Duration(days: sundayOffset)));
                    }
                  },
                  child: Row(
                    children: [
                      const Icon(Icons.calendar_today_rounded, size: 15, color: AppColors.primary),
                      const SizedBox(width: 6),
                      Text(
                        _formatDisplayDate(_selectedDate),
                        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5, color: Color(0xFF0F172A)),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.chevron_right_rounded),
                  visualDensity: VisualDensity.compact,
                  onPressed: () {
                    _nextDay();
                    if (!_dailyAllGates) {
                      final sundayOffset = _selectedDate.weekday % 7;
                      _loadWeeklyRosterData(weekStart: _selectedDate.subtract(Duration(days: sundayOffset)));
                    }
                  },
                ),
              ],
            )
          else if (_selectedPeriod == _RosterPeriod.weekly)
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                IconButton(icon: const Icon(Icons.chevron_left_rounded), visualDensity: VisualDensity.compact, onPressed: _previousWeek),
                InkWell(
                  onTap: _pickWeekStartDate,
                  child: Row(
                    children: [
                      const Icon(Icons.calendar_month_outlined, size: 15, color: AppColors.primary),
                      const SizedBox(width: 6),
                      Text(
                        '$weekStartDateStr to $weekEndDateStr',
                        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5, color: Color(0xFF0F172A)),
                      ),
                    ],
                  ),
                ),
                IconButton(icon: const Icon(Icons.chevron_right_rounded), visualDensity: VisualDensity.compact, onPressed: _nextWeek),
              ],
            )
          else if (_selectedPeriod == _RosterPeriod.monthly)
            Column(
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    IconButton(icon: const Icon(Icons.chevron_left_rounded), visualDensity: VisualDensity.compact, onPressed: _previousMonth),
                    Row(
                      children: [
                        const Icon(Icons.date_range_rounded, size: 15, color: AppColors.primary),
                        const SizedBox(width: 6),
                        Text(
                          _formatMonthYear(_weeklyStartDate),
                          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5, color: Color(0xFF0F172A)),
                        ),
                      ],
                    ),
                    IconButton(icon: const Icon(Icons.chevron_right_rounded), visualDensity: VisualDensity.compact, onPressed: _nextMonth),
                  ],
                ),
                _buildMonthWeekChips(),
              ],
            )
          else
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 6),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.all_inclusive_rounded, size: 15, color: AppColors.primary),
                  SizedBox(width: 6),
                  Text(
                    'Master Cycle (Repeats All Year)',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5, color: Color(0xFF0F172A)),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildMonthWeekChips() {
    final firstOfMonth = DateTime(_weeklyStartDate.year, _weeklyStartDate.month, 1);
    final firstSunday = firstOfMonth.subtract(Duration(days: firstOfMonth.weekday % 7));
    final lastOfMonth = DateTime(_weeklyStartDate.year, _weeklyStartDate.month + 1, 0);

    final weekStarts = <DateTime>[];
    var cursor = firstSunday;
    while (!cursor.isAfter(lastOfMonth) && weekStarts.length < 5) {
      weekStarts.add(cursor);
      cursor = cursor.add(const Duration(days: 7));
    }

    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Row(
        children: weekStarts.asMap().entries.map((entry) {
          final idx = entry.key;
          final ws = entry.value;
          final isSel = _formatDate(ws) == _formatDate(_weeklyStartDate);
          return Expanded(
            child: Padding(
              padding: EdgeInsets.only(right: idx < weekStarts.length - 1 ? 6 : 0),
              child: InkWell(
                onTap: () => _loadWeeklyRosterData(weekStart: ws),
                borderRadius: BorderRadius.circular(6),
                child: Container(
                  padding: const EdgeInsets.symmetric(vertical: 5),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: isSel ? AppColors.primary.withValues(alpha: 0.14) : const Color(0xFFF8FAFC),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: isSel ? AppColors.primary : const Color(0xFFE2E8F0)),
                  ),
                  child: Text(
                    'Wk ${idx + 1}',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                      color: isSel ? AppColors.primary : const Color(0xFF64748B),
                    ),
                  ),
                ),
              ),
            ),
          );
        }).toList(),
      ),
    );
  }

  Widget _buildPeriodChip(String label, _RosterPeriod period) {
    final selected = _selectedPeriod == period;
    return Expanded(
      child: InkWell(
        onTap: () => _selectPeriod(period),
        borderRadius: BorderRadius.circular(8),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 7),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected ? AppColors.primary : const Color(0xFFF1F5F9),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.bold,
              color: selected ? Colors.white : const Color(0xFF475569),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCompactActionStrip() {
    if (!_canManageRoster) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
      child: Row(
        children: [
          Expanded(
            child: OutlinedButton.icon(
              onPressed: _openRosterScanPicker,
              style: OutlinedButton.styleFrom(
                backgroundColor: Colors.white,
                foregroundColor: const Color(0xFF0F172A),
                side: const BorderSide(color: Color(0xFFCBD5E1)),
                padding: const EdgeInsets.symmetric(vertical: 10),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
              icon: const Icon(Icons.camera_alt_outlined, size: 17, color: AppColors.primary),
              label: const Text('Scan Roster', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12.5)),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: OutlinedButton.icon(
              onPressed: _openShiftConfigDialog,
              style: OutlinedButton.styleFrom(
                backgroundColor: Colors.white,
                foregroundColor: const Color(0xFF0F172A),
                side: const BorderSide(color: Color(0xFFCBD5E1)),
                padding: const EdgeInsets.symmetric(vertical: 10),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
              icon: const Icon(Icons.tune_rounded, size: 17, color: AppColors.primary),
              label: const Text('Shift Timings', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12.5)),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _openAddGatemanSheet() async {
    if (_selectedWeeklyGateId == null) return;
    final gateId = _selectedWeeklyGateId!;

    int mode = 0; // 0 = Pick Existing, 1 = Add New
    final searchController = TextEditingController();
    final nameController = TextEditingController();
    final mobileController = TextEditingController();
    final emailController = TextEditingController();
    final empIdController = TextEditingController();

    List<dynamic> staffResults = [];
    bool isSearching = true;
    bool isSaving = false;
    bool initialLoaded = false;
    String? modalError;

    Future<void> searchStaff(String query, void Function(void Function()) setModalState) async {
      setModalState(() => isSearching = true);
      try {
        final token = await _getToken();
        final uri = Uri.parse('$baseUrl/roster/staff-search?gateId=$gateId&q=${Uri.encodeQueryComponent(query)}');
        final res = await ApiClient.instance.get(uri.toString(), fallbackToken: token);
        if (res.statusCode == 200) {
          final data = json.decode(res.body);
          setModalState(() {
            staffResults = (data['staff'] as List?) ?? [];
            isSearching = false;
          });
        } else {
          setModalState(() => isSearching = false);
        }
      } catch (_) {
        setModalState(() => isSearching = false);
      }
    }

    Future<void> submitAdd({int? existingUserId, required void Function(void Function()) setModalState, required BuildContext sheetCtx}) async {
      setModalState(() => isSaving = true);
      try {
        final token = await _getToken();
        final body = existingUserId != null
            ? {'gateId': gateId, 'existingUserId': existingUserId}
            : {
                'gateId': gateId,
                'fullName': nameController.text.trim(),
                'mobile': mobileController.text.trim(),
                'email': emailController.text.trim(),
                'employeeId': empIdController.text.trim(),
              };

        final res = await ApiClient.instance.post(
          '$baseUrl/roster/add-gateman',
          headers: const {'Content-Type': 'application/json'},
          body: json.encode(body),
          fallbackToken: token,
        );
        if (res.statusCode == 200) {
          if (sheetCtx.mounted) Navigator.pop(sheetCtx);
          if (mounted) {
            AppFeedback.showSuccess(context, 'Gateman added to roster');
            await _loadWeeklyRosterData(gateId: gateId);
          }
        } else {
          final err = json.decode(res.body)['error'] ?? 'Failed to add gateman';
          setModalState(() {
            isSaving = false;
            modalError = err.toString();
          });
        }
      } catch (e) {
        setModalState(() {
          isSaving = false;
          modalError = 'Error: $e';
        });
      }
    }

    if (!mounted) return;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
      builder: (sheetCtx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            if (!initialLoaded) {
              initialLoaded = true;
              Future.microtask(() => searchStaff('', setModalState));
            }

            final existingMatrixIds = ((_weeklyRosterData?['matrix'] as List?) ?? [])
                .map((m) => m['userId'])
                .toSet();

            return SafeArea(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.82),
                child: Padding(
                  padding: EdgeInsets.only(
                    left: 16,
                    right: 16,
                    top: 16,
                    bottom: MediaQuery.of(ctx).viewInsets.bottom + 16,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Text('Add Gateman', style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.bold, color: Color(0xFF0F172A))),
                          IconButton(icon: const Icon(Icons.close, size: 20), onPressed: () => Navigator.pop(sheetCtx)),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: InkWell(
                              onTap: () => setModalState(() {
                                mode = 0;
                                modalError = null;
                              }),
                              borderRadius: BorderRadius.circular(8),
                              child: Container(
                                padding: const EdgeInsets.symmetric(vertical: 9),
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: mode == 0 ? AppColors.primary : const Color(0xFFF1F5F9),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(
                                  'Select Existing',
                                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: mode == 0 ? Colors.white : const Color(0xFF475569)),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: InkWell(
                              onTap: () => setModalState(() {
                                mode = 1;
                                modalError = null;
                              }),
                              borderRadius: BorderRadius.circular(8),
                              child: Container(
                                padding: const EdgeInsets.symmetric(vertical: 9),
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: mode == 1 ? AppColors.primary : const Color(0xFFF1F5F9),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(
                                  'Add New',
                                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: mode == 1 ? Colors.white : const Color(0xFF475569)),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),

                      if (mode == 0) ...[
                        TextField(
                          controller: searchController,
                          decoration: InputDecoration(
                            hintText: 'Search name, mobile or Emp ID...',
                            prefixIcon: const Icon(Icons.search, size: 19),
                            isDense: true,
                            filled: true,
                            fillColor: const Color(0xFFF1F5F9),
                            border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
                          ),
                          onChanged: (v) => searchStaff(v, setModalState),
                        ),
                        const SizedBox(height: 10),
                        Flexible(
                          child: isSearching
                              ? const Center(child: Padding(padding: EdgeInsets.all(24), child: CircularProgressIndicator()))
                              : staffResults.isEmpty
                                  ? const Center(
                                      child: Padding(
                                        padding: EdgeInsets.all(24),
                                        child: Text('No matching staff found. Use "Add New".', style: TextStyle(color: Color(0xFF64748B), fontSize: 13)),
                                      ),
                                    )
                                  : ListView.separated(
                                      shrinkWrap: true,
                                      itemCount: staffResults.length,
                                      separatorBuilder: (_, __) => const Divider(height: 1),
                                      itemBuilder: (_, idx) {
                                        final u = staffResults[idx];
                                        final uid = u['id'] as int;
                                        final alreadyIn = existingMatrixIds.contains(uid);
                                        final stName = u['station']?['name'] ?? '';
                                        return ListTile(
                                          dense: true,
                                          contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                                          title: Text(u['fullName'] ?? 'Staff', style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5)),
                                          subtitle: Text('${u['employeeId'] ?? ''} • ${u['mobile'] ?? ''}${stName.isNotEmpty ? ' • $stName' : ''}', style: const TextStyle(fontSize: 11.5)),
                                          trailing: alreadyIn
                                              ? const Text('Added', style: TextStyle(fontSize: 11.5, color: Color(0xFF16A34A), fontWeight: FontWeight.bold))
                                              : TextButton(
                                                  onPressed: isSaving ? null : () => submitAdd(existingUserId: uid, setModalState: setModalState, sheetCtx: sheetCtx),
                                                  child: const Text('Add', style: TextStyle(fontWeight: FontWeight.bold)),
                                                ),
                                        );
                                      },
                                    ),
                        ),
                      ] else ...[
                        SingleChildScrollView(
                          child: Column(
                            children: [
                              TextField(
                                controller: nameController,
                                decoration: InputDecoration(
                                  labelText: 'Full Name *',
                                  isDense: true,
                                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                                ),
                              ),
                              const SizedBox(height: 10),
                              TextField(
                                controller: mobileController,
                                keyboardType: TextInputType.phone,
                                decoration: InputDecoration(
                                  labelText: 'Mobile Number (Mobile or Email required)',
                                  isDense: true,
                                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                                ),
                              ),
                              const SizedBox(height: 10),
                              TextField(
                                controller: emailController,
                                keyboardType: TextInputType.emailAddress,
                                decoration: InputDecoration(
                                  labelText: 'Email Address (Mobile or Email required)',
                                  isDense: true,
                                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                                ),
                              ),
                              const SizedBox(height: 6),
                              const Align(
                                alignment: Alignment.centerLeft,
                                child: Text(
                                  'Enter at least a valid 10-digit Mobile Number or Email Address.',
                                  style: TextStyle(fontSize: 11, color: Color(0xFF64748B)),
                                ),
                              ),
                              const SizedBox(height: 10),
                              TextField(
                                controller: empIdController,
                                decoration: InputDecoration(
                                  labelText: 'Employee ID (Optional)',
                                  isDense: true,
                                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                                ),
                              ),
                              if (modalError != null) ...[
                                const SizedBox(height: 10),
                                Container(
                                  width: double.infinity,
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFFEF2F2),
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(color: const Color(0xFFFECACA)),
                                  ),
                                  child: Text(
                                    modalError!,
                                    style: const TextStyle(fontSize: 12, color: Color(0xFFB91C1C), fontWeight: FontWeight.w500),
                                  ),
                                ),
                              ],
                              const SizedBox(height: 14),
                              SizedBox(
                                width: double.infinity,
                                child: ElevatedButton(
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: AppColors.primary,
                                    foregroundColor: Colors.white,
                                    padding: const EdgeInsets.symmetric(vertical: 12),
                                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                  ),
                                  onPressed: isSaving
                                      ? null
                                      : () {
                                          if (nameController.text.trim().length < 2) {
                                            setModalState(() => modalError = 'Enter Gateman full name.');
                                            return;
                                          }
                                          final cleanMob = mobileController.text.replaceAll(RegExp(r'\D'), '');
                                          final cleanEmail = emailController.text.trim();
                                          final emailValid = RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(cleanEmail);
                                          if (cleanMob.isNotEmpty && cleanMob.length != 10) {
                                            setModalState(() => modalError = 'Mobile Number must be 10 digits.');
                                            return;
                                          }
                                          if (cleanEmail.isNotEmpty && !emailValid) {
                                            setModalState(() => modalError = 'Enter a valid Email Address.');
                                            return;
                                          }
                                          if (cleanMob.length != 10 && !emailValid) {
                                            setModalState(() => modalError = 'Provide at least a 10-digit Mobile Number or Email Address.');
                                            return;
                                          }
                                          setModalState(() => modalError = null);
                                          submitAdd(setModalState: setModalState, sheetCtx: sheetCtx);
                                        },
                                  child: Text(isSaving ? 'Adding...' : 'Add Gateman', style: const TextStyle(fontWeight: FontWeight.bold)),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildWeeklyRosterView() {
    if (_isLoadingWeekly) {
      return const Center(child: CircularProgressIndicator());
    }

    final allDays = (_weeklyRosterData?['days'] as List?) ?? [];
    final selectedDateStr = _formatDate(_selectedDate);
    final days = (_selectedPeriod == _RosterPeriod.daily && !_dailyAllGates)
        ? allDays.where((d) => d['date']?.toString() == selectedDateStr).toList()
        : allDays;
    final matrix = (_weeklyRosterData?['matrix'] as List?) ?? [];

    final weekStartDateStr = _weeklyRosterData?['weekStartDate'] ?? _formatDate(_weeklyStartDate);
    final weekEndDateStr = _weeklyRosterData?['weekEndDate'] ?? '';

    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(14, _isDutyStaff ? 14 : 0, 14, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Duty staff (Gateman/Restkeeper) keep a simple read-only Gate + Week selector
          if (_isDutyStaff) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFCBD5E1)),
              ),
              child: Column(
                children: [
                  Row(
                    children: [
                      const Icon(Icons.directions_railway, size: 18, color: AppColors.primary),
                      const SizedBox(width: 8),
                      const Text('LC Gate: ', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF1E293B))),
                      if (_gates.isNotEmpty)
                        Expanded(
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: Builder(builder: (context) {
                              final hasMatch = _gates.any((g) => g['id'] == _selectedWeeklyGateId);
                              final validId = hasMatch ? _selectedWeeklyGateId : (_gates[0]['id'] as int);
                              return DropdownButton<int>(
                                value: validId,
                                isDense: true,
                                isExpanded: true,
                                underline: const SizedBox(),
                                alignment: AlignmentDirectional.centerEnd,
                                items: _gates.map<DropdownMenuItem<int>>((g) {
                                  return DropdownMenuItem<int>(
                                    value: g['id'] as int,
                                    alignment: AlignmentDirectional.centerEnd,
                                    child: Text(
                                      _formatGateLabel(g['lcNumber'], g['locationName']),
                                      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: AppColors.primary),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  );
                                }).toList(),
                                onChanged: (val) {
                                  if (val != null) {
                                    setState(() => _selectedWeeklyGateId = val);
                                    _loadWeeklyRosterData(gateId: val);
                                  }
                                },
                              );
                            }),
                          ),
                        ),
                    ],
                  ),
                  const Divider(height: 14),
                  Row(
                    children: [
                      _buildPeriodChip('Daily', _RosterPeriod.daily),
                      const SizedBox(width: 6),
                      _buildPeriodChip('Weekly', _RosterPeriod.weekly),
                      const SizedBox(width: 6),
                      _buildPeriodChip('Monthly', _RosterPeriod.monthly),
                      const SizedBox(width: 6),
                      _buildPeriodChip('Yearly', _RosterPeriod.yearly),
                    ],
                  ),
                  const SizedBox(height: 6),
                  if (_selectedPeriod == _RosterPeriod.daily)
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        IconButton(
                          icon: const Icon(Icons.chevron_left_rounded),
                          onPressed: () {
                            _previousDay();
                            final sundayOffset = _selectedDate.weekday % 7;
                            _loadWeeklyRosterData(weekStart: _selectedDate.subtract(Duration(days: sundayOffset)));
                          },
                        ),
                        InkWell(
                          onTap: () async {
                            await _pickDate();
                            final sundayOffset = _selectedDate.weekday % 7;
                            _loadWeeklyRosterData(weekStart: _selectedDate.subtract(Duration(days: sundayOffset)));
                          },
                          child: Text(
                            _formatDisplayDate(_selectedDate),
                            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5, color: Color(0xFF0F172A)),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.chevron_right_rounded),
                          onPressed: () {
                            _nextDay();
                            final sundayOffset = _selectedDate.weekday % 7;
                            _loadWeeklyRosterData(weekStart: _selectedDate.subtract(Duration(days: sundayOffset)));
                          },
                        ),
                      ],
                    )
                  else if (_selectedPeriod == _RosterPeriod.weekly)
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        IconButton(icon: const Icon(Icons.chevron_left_rounded), onPressed: _previousWeek),
                        InkWell(
                          onTap: _pickWeekStartDate,
                          child: Text(
                            '$weekStartDateStr to $weekEndDateStr',
                            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5, color: Color(0xFF0F172A)),
                          ),
                        ),
                        IconButton(icon: const Icon(Icons.chevron_right_rounded), onPressed: _nextWeek),
                      ],
                    )
                  else if (_selectedPeriod == _RosterPeriod.monthly)
                    Column(
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            IconButton(icon: const Icon(Icons.chevron_left_rounded), onPressed: _previousMonth),
                            Text(
                              _formatMonthYear(_weeklyStartDate),
                              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5, color: Color(0xFF0F172A)),
                            ),
                            IconButton(icon: const Icon(Icons.chevron_right_rounded), onPressed: _nextMonth),
                          ],
                        ),
                        _buildMonthWeekChips(),
                      ],
                    )
                  else
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 8),
                      child: Text(
                        'Master Cycle (Repeats All Year)',
                        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5, color: Color(0xFF0F172A)),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 12),
          ],

          // Compact 1-line status chip (Published vs Custom Override)
          if (_weeklyRosterData?['hasOverridesThisWeek'] == true && !_isDutyStaff) ...[
            Builder(
              builder: (context) {
                final hasPermanent = _weeklyRosterData?['hasPermanentMaster'] == true;
                return Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: hasPermanent ? const Color(0xFFFFFBEB) : const Color(0xFFF0FDF4),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: hasPermanent ? const Color(0xFFFDE68A) : const Color(0xFFBBF7D0)),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        hasPermanent ? Icons.info_outline : Icons.check_circle_outline,
                        size: 15,
                        color: hasPermanent ? const Color(0xFFB45309) : const Color(0xFF15803D),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          hasPermanent ? 'Custom dates active (Override)' : 'Published Roster',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: hasPermanent ? const Color(0xFF92400E) : const Color(0xFF166534),
                          ),
                        ),
                      ),
                      if (_canManageRoster && hasPermanent)
                        TextButton(
                          onPressed: () => _executePublishWeekly(mode: 'RESET'),
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                            minimumSize: const Size(0, 24),
                            visualDensity: VisualDensity.compact,
                          ),
                          child: const Text('Reset', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold, color: Color(0xFFB45309))),
                        ),
                    ],
                  ),
                );
              },
            ),
            const SizedBox(height: 10),
          ],

          // Roster Matrix Table
          if (matrix.isEmpty)
            Container(
              padding: const EdgeInsets.all(24),
              alignment: Alignment.center,
              child: const Text('No Gatemen or Restkeepers assigned to this LC Gate.'),
            )
          else
            Container(
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFCBD5E1)),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: DataTable(
                    columnSpacing: 14,
                    horizontalMargin: 12,
                    headingRowHeight: 46,
                    dataRowMinHeight: 52,
                    dataRowMaxHeight: 64,
                    headingRowColor: WidgetStateProperty.all(const Color(0xFFF1F5F9)),
                    columns: [
                      const DataColumn(
                        label: Text('Name', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF0F172A))),
                      ),
                      ...days.map((d) {
                        final name = d['dayOfWeek'].toString();
                        final dStr = (d['date'] as String).substring(5); // MM-DD
                        final showDate = _selectedPeriod != _RosterPeriod.yearly;
                        return DataColumn(
                          label: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Text(name, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: Color(0xFF0F172A))),
                              if (showDate)
                                Text(dStr, style: const TextStyle(fontSize: 10, color: Color(0xFF64748B))),
                            ],
                          ),
                        );
                      }),
                    ],
                    rows: matrix.map((staff) {
                      final uid = staff['userId'].toString();
                      final fullName = staff['fullName'] ?? 'Staff';
                      final isRestkeeper = staff['isRestkeeper'] == true;

                      return DataRow(
                        cells: [
                          DataCell(
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(
                                  fullName,
                                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5, color: Color(0xFF0F172A)),
                                ),
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                                      decoration: BoxDecoration(
                                        color: isRestkeeper ? const Color(0xFFFEF3C7) : const Color(0xFFEFF6FF),
                                        borderRadius: BorderRadius.circular(4),
                                      ),
                                      child: Text(
                                        (staff['designation'] != null && staff['designation'].toString().isNotEmpty)
                                            ? staff['designation'].toString()
                                            : ((staff['role'] is Map && staff['role']['name'] != null)
                                                ? staff['role']['name'].toString()
                                                : (isRestkeeper ? 'Restkeeper' : 'Gateman')),
                                        style: TextStyle(
                                          fontSize: 9.5,
                                          fontWeight: FontWeight.bold,
                                          color: isRestkeeper ? const Color(0xFFB45309) : const Color(0xFF1D4ED8),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                          ...days.map((d) {
                            final dayOfWeek = d['dayOfWeek'].toString();
                            final dateStr = d['date'].toString();
                            final code = _weeklyDraft['${uid}_$dayOfWeek'] ?? '-';

                            final colors = _getShiftColors(code);
                            final chipColor = colors['text']!;
                            final bgChipColor = colors['bg']!;

                            final cellData = (staff['schedule'] as Map<String, dynamic>?)?[dayOfWeek];
                            final hasPermanentMaster = _weeklyRosterData?['hasPermanentMaster'] == true;
                            final isOverride = hasPermanentMaster && cellData?['isOverride'] == true;
                            final resolvedTiming = _resolveShiftTimingFromCode(code);
                            final startTime = (cellData?['startTime']?.toString().isNotEmpty == true && cellData?['shiftCode'] == code)
                                ? cellData!['startTime'].toString()
                                : resolvedTiming['startTime']!;
                            final endTime = (cellData?['endTime']?.toString().isNotEmpty == true && cellData?['shiftCode'] == code)
                                ? cellData!['endTime'].toString()
                                : resolvedTiming['endTime']!;
                            final showTiming = code != '-' && code != 'W/R' && code != 'N/R' && !(startTime == '00:00' && endTime == '00:00');

                            return DataCell(
                              InkWell(
                                onTap: _canManageRoster
                                    ? () => _showShiftPickerSheet(staff['userId'], fullName, dayOfWeek, dateStr)
                                    : null,
                                borderRadius: BorderRadius.circular(6),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                                  decoration: BoxDecoration(
                                    color: isOverride ? const Color(0xFFFFFBEB) : bgChipColor,
                                    borderRadius: BorderRadius.circular(6),
                                    border: Border.all(color: isOverride ? const Color(0xFFD97706) : chipColor.withValues(alpha: 0.4), width: isOverride ? 1.5 : 1),
                                  ),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Text(
                                            code,
                                            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 11, color: isOverride ? const Color(0xFFB45309) : chipColor),
                                          ),
                                          if (isOverride) ...[
                                            const SizedBox(width: 3),
                                            Container(
                                              width: 5,
                                              height: 5,
                                              decoration: const BoxDecoration(color: Color(0xFFD97706), shape: BoxShape.circle),
                                            ),
                                          ],
                                        ],
                                      ),
                                      if (showTiming)
                                        Text(
                                          '$startTime-$endTime',
                                          style: TextStyle(
                                            fontSize: 8.5,
                                            fontWeight: FontWeight.w600,
                                            color: isOverride ? const Color(0xFF92400E) : chipColor.withValues(alpha: 0.85),
                                          ),
                                        ),
                                      if (isOverride)
                                        const Text('Override', style: TextStyle(fontSize: 8, color: Color(0xFFD97706), fontWeight: FontWeight.bold))
                                      else if (_canManageRoster && !showTiming)
                                        const Icon(Icons.edit_note, size: 10, color: Color(0xFF94A3B8)),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          }),
                        ],
                      );
                    }).toList(),
                  ),
                ),
              ),
            ),
          if (_canManageRoster && !_isDutyStaff && _selectedWeeklyGateId != null) ...[
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: _openAddGatemanSheet,
                style: OutlinedButton.styleFrom(
                  backgroundColor: Colors.white,
                  foregroundColor: AppColors.primary,
                  side: const BorderSide(color: Color(0xFFCBD5E1)),
                  padding: const EdgeInsets.symmetric(vertical: 11),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
                icon: const Icon(Icons.person_add_alt_1_rounded, size: 18),
                label: const Text('Add Gateman', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
              ),
            ),
          ],
          const SizedBox(height: 80),
        ],
      ),
    );
  }

  Widget _buildWeeklyPublishActionBar() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: Colors.white,
        boxShadow: [
          BoxShadow(color: Colors.black.withValues(alpha: 0.06), blurRadius: 10, offset: const Offset(0, -3)),
        ],
      ),
      child: SafeArea(
        child: Row(
          children: [
            Expanded(
              child: ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF1E3A8A),
                  padding: const EdgeInsets.symmetric(vertical: 13),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
                icon: _isPublishingWeekly
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                    : const Icon(Icons.verified_user_rounded, size: 18, color: Colors.white),
                label: Text(
                  (_isPublishingWeekly || _isPublishing) ? 'Publishing...' : 'Publish Roster',
                  style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Colors.white),
                ),
                onPressed: (_isPublishingWeekly || _isPublishing) ? null : _publishActiveRoster,
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_hasUnsavedChanges && widget.onBack == null && Navigator.canPop(context),
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (!await _confirmDiscardUnsavedChanges()) return;
        if (!mounted) return;
        if (widget.onBack != null) {
          widget.onBack!();
        } else if (Navigator.canPop(context)) {
          Navigator.pop(context);
        }
      },
      child: Scaffold(
        backgroundColor: const Color(0xFFF8FAFC),
        appBar: AppBar(
          leading: IconButton(
            icon: const Icon(Icons.arrow_back, color: Colors.white),
            tooltip: 'Back',
            onPressed: () async {
              if (!await _confirmDiscardUnsavedChanges()) return;
              if (!mounted) return;
              if (widget.onBack != null) {
                widget.onBack!();
              } else if (Navigator.canPop(context)) {
                Navigator.pop(context);
              }
            },
          ),
          title: const Text(
            'Gate Roster',
            style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.bold, color: Colors.white),
          ),
          backgroundColor: const Color(0xFF0D47A1),
          foregroundColor: Colors.white,
          iconTheme: const IconThemeData(color: Colors.white),
          actions: [
            IconButton(
              icon: const Icon(Icons.refresh, color: Colors.white, size: 22),
              tooltip: 'Refresh',
              visualDensity: VisualDensity.compact,
              onPressed: () {
                _loadRosterData();
                if (_isGateman) {
                  _loadMyShifts();
                } else if (!_dailyAllGates) {
                  _loadWeeklyRosterData();
                }
              },
            ),
          ],
          bottom: _isDutyStaff
              ? TabBar(
                  controller: _tabController,
                  indicatorColor: Colors.white,
                  indicatorWeight: 3.0,
                  labelColor: Colors.white,
                  unselectedLabelColor: Colors.white60,
                  labelStyle: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                  unselectedLabelStyle: const TextStyle(fontWeight: FontWeight.w500, fontSize: 13),
                  tabs: [
                    Tab(text: 'My Shifts (${_myShifts.length})'),
                    const Tab(text: 'Gate Roster'),
                  ],
                )
              : null,
        ),
        body: Column(
          children: [
            if (_isZonalOfficer) _buildZonalDivisionSelector(),
            if (_isDutyStaff)
              Expanded(
                child: TabBarView(
                  controller: _tabController,
                  children: [
                    _buildMyShiftsView(),
                    _buildWeeklyRosterView(),
                  ],
                ),
              )
            else ...[
              _buildTopSelectionCard(),
              _buildCompactActionStrip(),
              Expanded(
                child: (_selectedPeriod == _RosterPeriod.daily && _dailyAllGates)
                    ? _buildRosterChartContent()
                    : _buildWeeklyRosterView(),
              ),
            ],
          ],
        ),
        bottomNavigationBar: _canManageRoster && !_isDutyStaff
            ? _buildWeeklyPublishActionBar()
            : null,
      ),
    );
  }

  Widget _buildRosterChartContent() {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }

    if (_errorMessage.isNotEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.error_outline, size: 40, color: Colors.red),
              const SizedBox(height: 12),
              Text(_errorMessage, textAlign: TextAlign.center, style: const TextStyle(fontSize: 13)),
              const SizedBox(height: 16),
              ElevatedButton(onPressed: _loadRosterData, child: const Text('Try Again')),
            ],
          ),
        ),
      );
    }

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [

          // 2. Active Shifts Schedule Header Card
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: const Color(0xFFEFF6FF),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: const Color(0xFFBFDBFE)),
            ),
            child: Row(
              children: [
                const Icon(Icons.schedule_rounded, color: Color(0xFF1D4ED8), size: 18),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '$_shiftConfigName (${_shifts.length} Shifts / Day)',
                    style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: Color(0xFF1E3A8A)),
                  ),
                ),
                if (_canManageRoster) ...[
                  TextButton(
                    style: TextButton.styleFrom(visualDensity: VisualDensity.compact, padding: EdgeInsets.zero),
                    onPressed: _openShiftConfigDialog,
                    child: const Text('Change Timings', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold, color: Color(0xFF1D4ED8))),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 14),

          // 3. Gates List with Shift Allocations
          if (_gates.isEmpty)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 26),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFE2E8F0)),
              ),
              child: Column(
                children: [
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF1F5F9),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(Icons.fence_outlined, size: 36, color: Color(0xFF64748B)),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'No LC Gates under ${_stationData != null ? '${_stationData!['name']} (${_stationData!['code']})' : 'this station'}.',
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Color(0xFF1E293B)),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'This station does not have any Level Crossing Gates registered under it in the database.',
                    style: TextStyle(fontSize: 12, color: Color(0xFF64748B)),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 16),
                  if (_stations.any((s) => (s['_count']?['gates'] ?? 0) > 0)) ...[
                    ElevatedButton.icon(
                      icon: const Icon(Icons.swap_horiz_rounded, size: 18),
                      label: const Text('Switch to Station with Active Gates'),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppColors.primary,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                      ),
                      onPressed: () {
                        final stationWithGates = _stations.firstWhere(
                          (s) => (s['_count']?['gates'] ?? 0) > 0,
                          orElse: () => null,
                        );
                        if (stationWithGates != null) {
                          setState(() {
                            _stationId = stationWithGates['id'];
                            _stationData = stationWithGates;
                            _selectedWeeklyGateId = null;
                            _gates.clear();
                          });
                          _loadRosterData().then((_) {
                            if (_gates.isNotEmpty) {
                              _selectedWeeklyGateId = _gates[0]['id'] as int;
                              _loadWeeklyRosterData();
                            }
                          });
                        } else {
                          _openStationSelectionDialog();
                        }
                      },
                    ),
                  ] else if (_stations.length > 1) ...[
                    OutlinedButton.icon(
                      icon: const Icon(Icons.location_on_outlined, size: 18),
                      label: const Text('Select Another Station'),
                      onPressed: _openStationSelectionDialog,
                    ),
                  ],
                ],
              ),
            )
          else
            ..._gates.map((gate) {
              final gateId = gate['id'] as int;
              final lcNum = gate['lcNumber']?.toString() ?? 'Gate';
              final locName = gate['locationName']?.toString() ?? '';

              return Card(
                elevation: 1,
                margin: const EdgeInsets.only(bottom: 14),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Gate Header
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(6),
                            decoration: BoxDecoration(
                              color: AppColors.primary.withValues(alpha: 0.1),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: const Icon(Icons.traffic_rounded, size: 18, color: AppColors.primary),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Gate ${lcNum.toUpperCase().startsWith('LC-') ? lcNum : 'LC-$lcNum'}',
                                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14.5, color: Color(0xFF0F172A)),
                                ),
                                if (locName.isNotEmpty)
                                  Text(locName, style: TextStyle(fontSize: 11.5, color: Colors.grey.shade600)),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const Divider(height: 20),

                      // Shift Allocations for this Gate
                      ..._shifts.asMap().entries.map((shiftEntry) {
                        final shift = shiftEntry.value;
                        final shiftName = shift['name'].toString();
                        final startTime = shift['startTime'].toString();
                        final endTime = shift['endTime'].toString();
                        final key = '${gateId}_$shiftName';
                        final assignedGatemanId = _selectedAssignments[key];

                        // Find assigned gateman details if any
                        final assignedGm = _gatemen.firstWhere(
                          (gm) => gm['id'] == assignedGatemanId,
                          orElse: () => null,
                        );

                        final isExpired = assignedGm != null &&
                            (assignedGm['pmeStatus'] == 'EXPIRED' || assignedGm['rcStatus'] == 'EXPIRED');

                        return Container(
                          margin: const EdgeInsets.only(bottom: 10),
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: const Color(0xFFF8FAFC),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: isExpired
                                  ? Colors.red.shade300
                                  : (assignedGm != null ? const Color(0xFF93C5FD) : const Color(0xFFE2E8F0)),
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                children: [
                                  Row(
                                    children: [
                                      const Icon(Icons.access_time_rounded, size: 14, color: AppColors.primary),
                                      const SizedBox(width: 4),
                                      Text(
                                        '$shiftName ($startTime - $endTime)',
                                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF1E293B)),
                                      ),
                                    ],
                                  ),
                                  if (assignedGm != null) ...[
                                    Row(
                                      children: [
                                        _buildExamBadge('PME', assignedGm['pmeStatus']),
                                        const SizedBox(width: 4),
                                        _buildExamBadge('RC', assignedGm['rcStatus']),
                                      ],
                                    ),
                                  ],
                                ],
                              ),
                              const SizedBox(height: 8),

                              // Gateman Selector Dropdown
                              DropdownButtonFormField<int?>(
                                initialValue: assignedGatemanId,
                                isExpanded: true,
                                decoration: const InputDecoration(
                                  isDense: true,
                                  border: OutlineInputBorder(),
                                  contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                                ),
                                hint: const Text('Tap to assign Gateman for this shift', style: TextStyle(fontSize: 12, color: Colors.grey)),
                                items: [
                                  const DropdownMenuItem<int?>(
                                    value: null,
                                    child: Text('— Unassigned / Open Slot —', style: TextStyle(fontSize: 12, fontStyle: FontStyle.italic, color: Colors.grey)),
                                  ),
                                  ..._gatemen.where((gm) {
                                    // Bug 2.6 fix: always keep the currently assigned worker in items so DropdownButtonFormField never asserts
                                    if (assignedGatemanId != null && gm['id'] == assignedGatemanId) {
                                      return true;
                                    }
                                    // If gateman has assignedGates, check if they are assigned to this gate
                                    final rawAssignedGates = gm['assignedGates'];
                                    if (rawAssignedGates is List && rawAssignedGates.isNotEmpty) {
                                      final assignedGateIds = rawAssignedGates
                                          .map((ag) => ag is Map ? ag['gateId'] : null)
                                          .whereType<int>()
                                          .toSet();
                                      if (assignedGateIds.isNotEmpty && !assignedGateIds.contains(gateId)) {
                                        // Gateman is assigned to a different LC gate, exclude from this gate's dropdown
                                        return false;
                                      }
                                    }
                                    return true;
                                  }).map((gm) {
                                    final gmId = gm['id'] as int;
                                    final gmName = gm['fullName']?.toString() ?? 'Gateman';
                                    final gmPme = gm['pmeStatus']?.toString() ?? 'NOT_SET';
                                    final gmRc = gm['rcStatus']?.toString() ?? 'NOT_SET';

                                    final isPmeExp = gmPme == 'EXPIRED';
                                    final isRcExp = gmRc == 'EXPIRED';
                                    final isNonCompliant = isPmeExp || isRcExp;

                                    return DropdownMenuItem<int?>(
                                      value: gmId,
                                      child: Row(
                                        children: [
                                          Icon(
                                            isNonCompliant ? Icons.warning_amber_rounded : Icons.check_circle_outline,
                                            size: 14,
                                            color: isNonCompliant ? Colors.red : Colors.green,
                                          ),
                                          const SizedBox(width: 6),
                                          Expanded(
                                            child: Text(
                                              '$gmName${isNonCompliant ? ' (Exam Expired)' : ''}',
                                              style: TextStyle(
                                                fontSize: 12,
                                                fontWeight: FontWeight.w600,
                                                color: isNonCompliant ? Colors.red.shade900 : const Color(0xFF0F172A),
                                              ),
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                        ],
                                      ),
                                    );
                                  }),
                                ],
                                onChanged: _canManageRoster
                                    ? (val) {
                                        setState(() {
                                          _selectedAssignments[key] = val;
                                        });
                                      }
                                    : null,
                              ),

                              if (isExpired) ...[
                                const SizedBox(height: 6),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                  decoration: BoxDecoration(color: Colors.red.shade50, borderRadius: BorderRadius.circular(4)),
                                  child: Row(
                                    children: [
                                      const Icon(Icons.warning_rounded, color: Colors.red, size: 13),
                                      const SizedBox(width: 4),
                                      Expanded(
                                        child: Text(
                                          'Safety Alert: Assigned Gateman has expired PME/RC medical qualification.',
                                          style: TextStyle(fontSize: 10.5, color: Colors.red.shade800, fontWeight: FontWeight.bold),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ],
                          ),
                        );
                      }),
                    ],
                  ),
                ),
              );
            }),
          const SizedBox(height: 70), // clearance for bottom action bar
        ],
      ),
    );
  }

  Widget _buildIncomingSwapCard(Map<String, dynamic> swap) {
    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFFFFBEB),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFFDE68A), width: 1.5),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.04),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: const Color(0xFFF59E0B),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Icon(Icons.swap_horiz_rounded, color: Colors.white, size: 18),
              ),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'Incoming Duty Swap Request',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: Color(0xFF92400E)),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: const Color(0xFFFEF3C7),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: const Color(0xFFFCD34D)),
                ),
                child: const Text(
                  'ACTION REQUIRED',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 10, color: Color(0xFFB45309)),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            '${swap['requester']?['fullName'] ?? 'A co-gateman'} requested you to take over their duty:',
            style: const TextStyle(fontSize: 13, color: Color(0xFF1E293B)),
          ),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: const Color(0xFFF1F5F9)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'Gate: ${swap['gate']?['lcNumber'] ?? 'LC Gate'}',
                      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF0D47A1)),
                    ),
                    Text(
                      swap['date'] ?? '',
                      style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12.5),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  swap['shiftName'] ?? 'Scheduled Shift',
                  style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                ),
                if (swap['reason'] != null && swap['reason'].toString().isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    'Reason: "${swap['reason']}"',
                    style: const TextStyle(fontSize: 12, fontStyle: FontStyle.italic, color: Colors.black54),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: ElevatedButton.icon(
                  icon: const Icon(Icons.check, size: 16),
                  label: const Text('Accept Duty', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF16A34A),
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                    padding: const EdgeInsets.symmetric(vertical: 10),
                  ),
                  onPressed: () => _respondToSwapRequest(swap['id'], 'ACCEPT'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.close, size: 16),
                  label: const Text('Decline', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: const Color(0xFFDC2626),
                    side: const BorderSide(color: Color(0xFFFCA5A5)),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                    padding: const EdgeInsets.symmetric(vertical: 10),
                  ),
                  onPressed: () => _respondToSwapRequest(swap['id'], 'DECLINE'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildMyShiftsView() {
    final pendingIncoming = _swapRequestsIncoming.where((r) => r['status'] == 'PENDING').toList();

    if (_myShifts.isEmpty && pendingIncoming.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.event_available_outlined, size: 48, color: Colors.grey),
              const SizedBox(height: 12),
              const Text('No shifts scheduled', style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
              const SizedBox(height: 6),
              Text(
                'Shifts published by your PWI / CPWI will appear here.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12.5, color: Colors.grey.shade600),
              ),
            ],
          ),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        // 1. Pending incoming swap requests
        if (pendingIncoming.isNotEmpty) ...[
          ...pendingIncoming.map((swap) => _buildIncomingSwapCard(swap)),
          const SizedBox(height: 8),
        ],

        // 2. Scheduled Duties List
        ..._myShifts.map((shift) {
          final isSwappedAway = shift['isSwappedAway'] == true;
          final isSwappedToMe = shift['isSwappedToMe'] == true;
          final pendingSwap = shift['pendingSwap'];

          return Card(
            elevation: 1.5,
            margin: const EdgeInsets.only(bottom: 12),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: isSwappedToMe ? const Color(0xFF16A34A) : AppColors.primary,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          shift['gateNumber'] ?? 'LC Gate',
                          style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold),
                        ),
                      ),
                      Text(
                        shift['date'] ?? '',
                        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF0F172A)),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '${shift['shiftName']} (${shift['startTime']} - ${shift['endTime']})',
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Color(0xFF1E3A8A)),
                  ),
                  if (shift['locationName'] != null && shift['locationName'].toString().isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text('Location: ${shift['locationName']}', style: TextStyle(fontSize: 12, color: Colors.grey.shade700)),
                  ],

                  // Reliever / Swap Status Banner
                  if (isSwappedAway) ...[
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
                          const Icon(Icons.check_circle_outline, color: Color(0xFFB45309), size: 16),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              'Handed over to ${shift['activeGateman']?['fullName'] ?? 'Co-Gateman'}',
                              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF92400E)),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ] else if (isSwappedToMe) ...[
                    const SizedBox(height: 10),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF0FDF4),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: const Color(0xFFBBF7D0)),
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.verified_outlined, color: Color(0xFF15803D), size: 16),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              'Reliever Duty (Covering for ${shift['originalGateman']?['fullName'] ?? 'Co-Gateman'})',
                              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF15803D)),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ] else if (pendingSwap != null) ...[
                    const SizedBox(height: 10),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFFF7ED),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: const Color(0xFFFFEDD5)),
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.hourglass_top_rounded, color: Color(0xFFC2410C), size: 16),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              'Swap Pending: Sent to ${pendingSwap['receiverName']}',
                              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Color(0xFFC2410C)),
                            ),
                          ),
                          GestureDetector(
                            onTap: () => _cancelSwapRequest(pendingSwap['id']),
                            child: const Text(
                              'Cancel',
                              style: TextStyle(fontSize: 12, color: Colors.red, fontWeight: FontWeight.bold, decoration: TextDecoration.underline),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],

                  const Divider(height: 18),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text('Station: ${shift['stationName'] ?? 'Station'}', style: const TextStyle(fontSize: 11.5, color: Colors.grey)),
                      if (!isSwappedAway && pendingSwap == null)
                        OutlinedButton.icon(
                          icon: const Icon(Icons.swap_horiz_rounded, size: 14),
                          label: const Text('Handover Shift', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold)),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: const Color(0xFF0D47A1),
                            side: const BorderSide(color: Color(0xFF90CAF9)),
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                            visualDensity: VisualDensity.compact,
                          ),
                          onPressed: () => _showSwapDialog(shift),
                        )
                      else
                        Text('By: ${shift['assignedBy'] ?? 'Restkeeper'}', style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: Color(0xFF0369A1))),
                    ],
                  ),
                ],
              ),
            ),
          );
        }),
      ],
    );
  }
}
