import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import '../main.dart';

class RosterAiReviewDialog extends StatefulWidget {
  final Uint8List? imageBytes;
  final Map<String, dynamic> scanResult;
  final Function(Map<String, dynamic> reconciledData, bool publishNow) onApply;
  final String? baseUrl;
  final Future<String?> Function()? getToken;

  const RosterAiReviewDialog({
    super.key,
    required this.imageBytes,
    required this.scanResult,
    required this.onApply,
    this.baseUrl,
    this.getToken,
  });

  @override
  State<RosterAiReviewDialog> createState() => _RosterAiReviewDialogState();
}

class _RosterAiReviewDialogState extends State<RosterAiReviewDialog> {
  bool _showImagePreview = false;
  late Map<String, dynamic> _gate;
  late String _weekStartDate;
  late String _weekEndDate;
  late List<dynamic> _shiftTimings;
  late List<Map<String, dynamic>> _staffRows;
  late List<dynamic> _candidateGatemen;
  late List<dynamic> _days;
  late String _periodType;
  late String _shiftRegime;

  final List<String> _daysOfWeek = [
    'Sunday',
    'Monday',
    'Tuesday',
    'Wednesday',
    'Thursday',
    'Friday',
    'Saturday'
  ];

  @override
  void initState() {
    super.initState();
    _gate = Map<String, dynamic>.from(widget.scanResult['gate'] ?? {});
    _weekStartDate = widget.scanResult['weekStartDate'] ?? '';
    _weekEndDate = widget.scanResult['weekEndDate'] ?? '';
    _shiftTimings = List<dynamic>.from(widget.scanResult['shiftTimings'] ?? []);
    _candidateGatemen = List<dynamic>.from(widget.scanResult['candidateGatemen'] ?? []);
    _days = List<dynamic>.from(widget.scanResult['days'] ?? []);
    _periodType = (widget.scanResult['periodType'] ?? 'WEEKLY').toString();
    _shiftRegime = (widget.scanResult['shiftRegime'] ?? '8_HOUR_3_SHIFT').toString();

    final rawRows = (widget.scanResult['staffRows'] as List?) ?? [];
    _staffRows = rawRows.map((r) {
      final copy = Map<String, dynamic>.from(r as Map);
      copy['schedule'] = Map<String, String>.from((r['schedule'] as Map?) ?? {});
      if (r['matchedUser'] != null) {
        copy['matchedUser'] = Map<String, dynamic>.from(r['matchedUser'] as Map);
      }
      return copy;
    }).toList();
  }

  Map<String, Color> _getShiftColors(String code) {
    if (code.contains('+')) {
      return {'text': const Color(0xFF4338CA), 'bg': const Color(0xFFEEF2FF)};
    }
    if (code == 'W/R') {
      return {'text': const Color(0xFFB45309), 'bg': const Color(0xFFFEF3C7)};
    } else if (code == 'N/R') {
      return {'text': const Color(0xFFC2410C), 'bg': const Color(0xFFFFEDD5)};
    } else if (code == '-') {
      return {'text': const Color(0xFF64748B), 'bg': const Color(0xFFF1F5F9)};
    }

    if (code.startsWith('06') || code.startsWith('07') || code.startsWith('08')) {
      return {'text': const Color(0xFF15803D), 'bg': const Color(0xFFDCFCE7)}; // Green (Day/Morning)
    } else if (code.startsWith('14') || code.startsWith('12') || code.startsWith('16')) {
      return {'text': const Color(0xFFB45309), 'bg': const Color(0xFFFEF3C7)}; // Amber (Evening)
    } else if (code.startsWith('22') || code.startsWith('20') || code.startsWith('00')) {
      return {'text': const Color(0xFF4338CA), 'bg': const Color(0xFFEEF2FF)}; // Indigo (Night)
    }

    return {'text': const Color(0xFF0369A1), 'bg': const Color(0xFFE0F2FE)}; // Blue fallback
  }

  void _showCodePicker(int rowIndex, String day) {
    // Bug 1.5 fix: also read from dayOfWeek key when day is a date string, so current code shows correctly
    final currentCode = _staffRows[rowIndex]['schedule'][day] ?? '-';

    final options = <Map<String, String>>[];
    for (final st in _shiftTimings) {
      final code = (st['code'] ?? '').toString();
      final name = (st['name'] ?? 'Shift').toString();
      final start = (st['startTime'] ?? '').toString();
      final end = (st['endTime'] ?? '').toString();
      options.add({
        'code': code,
        'label': '$name ($start - $end)',
        'type': 'SHIFT',
      });
    }

    // Always ensure standard options exist
    if (_shiftRegime == '12_HOUR_2_SHIFT') {
      if (!options.any((o) => o['code'] == '08-20')) {
        options.add({'code': '08-20', 'label': 'Day Shift (08:00 - 20:00)', 'type': 'SHIFT'});
      }
      if (!options.any((o) => o['code'] == '20-08')) {
        options.add({'code': '20-08', 'label': 'Night Shift (20:00 - 08:00)', 'type': 'SHIFT'});
      }
    } else {
      if (!options.any((o) => o['code'] == '06-14')) {
        options.add({'code': '06-14', 'label': 'Morning Shift (06:00 - 14:00)', 'type': 'SHIFT'});
      }
      if (!options.any((o) => o['code'] == '14-22')) {
        options.add({'code': '14-22', 'label': 'Evening Shift (14:00 - 22:00)', 'type': 'SHIFT'});
      }
      if (!options.any((o) => o['code'] == '22-06')) {
        options.add({'code': '22-06', 'label': 'Night Shift (22:00 - 06:00)', 'type': 'SHIFT'});
      }
    }

    if (options.any((o) => o['code'] == '00-07' || o['code'] == '19-24') ||
        _staffRows.any((r) => ((r['schedule'] as Map?)?.values ?? []).any((v) => v.toString().contains('+')))) {
      if (!options.any((o) => o['code'] == '00-07 + 19-24')) {
        options.add({'code': '00-07 + 19-24', 'label': 'Split Shift (00:00-07:00 & 19:00-24:00)', 'type': 'SHIFT'});
      }
      if (!options.any((o) => o['code'] == '00-07 + N/R')) {
        options.add({'code': '00-07 + N/R', 'label': 'Night + Rest (00:00-07:00 + N/R)', 'type': 'SHIFT'});
      }
    }

    options.add({'code': 'W/R', 'label': 'Weekly Rest (W/R)', 'type': 'REST'});
    options.add({'code': 'N/R', 'label': 'Night Rest (N/R)', 'type': 'REST'});
    options.add({'code': '-', 'label': 'Off / Not Assigned (-)', 'type': 'OFF'});

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'Select Shift for $day',
                      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15, color: Color(0xFF0F172A)),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, size: 20),
                      onPressed: () => Navigator.pop(ctx),
                      visualDensity: VisualDensity.compact,
                    ),
                  ],
                ),
                const Divider(),
                ...options.map((opt) {
                  final isSelected = opt['code'] == currentCode;
                  final colors = _getShiftColors(opt['code']!);
                  return ListTile(
                    dense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
                    leading: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: colors['bg'],
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: colors['text']!.withValues(alpha: 0.4)),
                      ),
                      child: Text(
                        opt['code']!,
                        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: colors['text']),
                      ),
                    ),
                    title: Text(
                      opt['label']!,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
                        color: isSelected ? AppColors.primary : const Color(0xFF1E293B),
                      ),
                    ),
                    trailing: isSelected ? const Icon(Icons.check_circle, color: AppColors.primary, size: 20) : null,
                    onTap: () {
                      setState(() {
                        // Bug 1.5 fix: write to primaryKey (date or dayOfWeek) so edits are preserved
                        _staffRows[rowIndex]['schedule'][day] = opt['code']!;
                      });
                      Navigator.pop(ctx);
                    },
                  );
                }),
              ],
            ),
          ),
        );
      },
    );
  }

  void _onReassignUser(int rowIndex, int newUserId) {
    final cand = _candidateGatemen.firstWhere((c) => c['id'] == newUserId, orElse: () => null);
    if (cand != null) {
      setState(() {
        _staffRows[rowIndex]['matchedUser'] = {
          'id': cand['id'],
          'fullName': cand['fullName'],
          'employeeId': cand['employeeId'],
          'designation': cand['designation'],
          'role': cand['role'],
          'pmeStatus': cand['pmeStatus'],
          'rcStatus': cand['rcStatus'],
        };
        _staffRows[rowIndex]['matchConfidence'] = 1.0;
        _staffRows[rowIndex]['isManualMatch'] = true;
      });
    }
  }

  String _resolveChipTimeLabel(String code) {
    if (code == 'W/R' || code == 'N/R' || code == '-') return '';
    if (code.contains('+')) {
      final parts = code.split('+').map((p) => p.trim()).where((p) => p.isNotEmpty).toList();
      if (parts.length >= 2) {
        final t1 = _resolveChipTimeLabel(parts[0]);
        final t2 = (parts[1] == 'N/R' || parts[1] == 'W/R') ? parts[1] : _resolveChipTimeLabel(parts[1]);
        if (t1.isNotEmpty && t2.isNotEmpty) return '$t1 & $t2';
        if (t1.isNotEmpty) return t1;
      }
    }
    for (final st in _shiftTimings) {
      if ((st['code'] ?? '').toString() == code) {
        final s = (st['startTime'] ?? '').toString();
        final e = (st['endTime'] ?? '').toString();
        if (s.isNotEmpty && e.isNotEmpty) return '$s-$e';
      }
    }
    const defaults = {
      '06-14': '06:00-14:00',
      '14-22': '14:00-22:00',
      '22-06': '22:00-06:00',
      '08-20': '08:00-20:00',
      '20-08': '20:00-08:00',
      '07-19': '07:00-19:00',
      '19-24': '19:00-24:00',
      '00-07': '00:00-07:00',
      '09-17': '09:00-17:00',
    };
    if (defaults.containsKey(code)) return defaults[code]!;
    final m = RegExp(r'^(\d{1,2})(?::(\d{2}))?-(\d{1,2})(?::(\d{2}))?$').firstMatch(code);
    if (m != null) {
      final s = '${m.group(1)!.padLeft(2, '0')}:${m.group(2) ?? '00'}';
      final e = '${m.group(3)!.padLeft(2, '0')}:${m.group(4) ?? '00'}';
      return '$s-$e';
    }
    return '';
  }

  void _handleApply({required bool publishNow}) {
    final unmatched = _staffRows.where((r) => r['matchedUser'] == null).toList();
    if (publishNow && unmatched.isNotEmpty) {
      final names = unmatched.map((r) => r['rawName'] ?? 'Staff').join(', ');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Please assign or + Add Gateman for: $names (or remove the row).'),
          backgroundColor: const Color(0xFFB45309),
        ),
      );
      return;
    }

    final reconciledResult = {
      ...widget.scanResult,
      'gate': _gate,
      'weekStartDate': _weekStartDate,
      'weekEndDate': _weekEndDate,
      'days': _days,
      'shiftTimings': _shiftTimings,
      'periodType': _periodType,
      'shiftRegime': _shiftRegime,
      'candidateGatemen': _candidateGatemen,
      'staffRows': _staffRows,
    };
    widget.onApply(reconciledResult, publishNow);
    Navigator.of(context).pop();
  }

  String _cleanSheetStaffName(String raw) {
    return raw
        .replaceFirst(RegExp(r'^[A-Za-z]\s*[-–—:.]\s*'), '')
        .replaceFirst(RegExp(r'^\d+\s*[.)\-:]\s*'), '')
        .trim();
  }

  Future<void> _openInlineAddGatemanSheet(int rowIndex) async {
    final gateId = _gate['id'] as int?;
    final baseUrl = widget.baseUrl;
    final getToken = widget.getToken;
    if (gateId == null || baseUrl == null || getToken == null) return;

    final rawName = (_staffRows[rowIndex]['rawName'] ?? '').toString();
    int mode = 0; // 0 = Add New, 1 = Pick Existing
    final nameController = TextEditingController(text: _cleanSheetStaffName(rawName));
    final mobileController = TextEditingController();
    final empIdController = TextEditingController(
      text: (_staffRows[rowIndex]['rawEmployeeId'] ?? '').toString(),
    );
    final searchController = TextEditingController();

    List<dynamic> staffResults = [];
    bool isSearching = false;
    bool isSaving = false;
    bool initialLoaded = false;
    String? modalError;

    Future<void> searchStaff(String query, void Function(void Function()) setModalState) async {
      setModalState(() => isSearching = true);
      try {
        final token = await getToken();
        final uri = Uri.parse('$baseUrl/roster/staff-search?gateId=$gateId&q=${Uri.encodeQueryComponent(query)}');
        final res = await http.get(uri, headers: {'Authorization': 'Bearer $token'});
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

    Future<void> submitAdd({
      int? existingUserId,
      required void Function(void Function()) setModalState,
      required BuildContext sheetCtx,
    }) async {
      setModalState(() {
        isSaving = true;
        modalError = null;
      });
      try {
        final token = await getToken();
        final body = existingUserId != null
            ? {'gateId': gateId, 'existingUserId': existingUserId}
            : {
                'gateId': gateId,
                'fullName': nameController.text.trim(),
                'mobile': mobileController.text.trim(),
                'employeeId': empIdController.text.trim(),
              };

        final res = await http.post(
          Uri.parse('$baseUrl/roster/add-gateman'),
          headers: {'Authorization': 'Bearer $token', 'Content-Type': 'application/json'},
          body: json.encode(body),
        );

        if (res.statusCode == 200) {
          final data = json.decode(res.body);
          final u = (data['user'] as Map?) ?? {};
          final newUserId = u['id'] as int?;
          if (newUserId != null && mounted) {
            setState(() {
              final exists = _candidateGatemen.any((c) => c['id'] == newUserId);
              if (!exists) {
                _candidateGatemen.add({
                  'id': newUserId,
                  'fullName': u['fullName'] ?? nameController.text.trim(),
                  'employeeId': u['employeeId'] ?? empIdController.text.trim(),
                  'designation': 'Gateman',
                  'role': 'Gateman',
                  'pmeStatus': 'NOT_SET',
                  'rcStatus': 'NOT_SET',
                  'isGateAssigned': true,
                });
              }
            });
            _onReassignUser(rowIndex, newUserId);
          }
          if (sheetCtx.mounted) Navigator.pop(sheetCtx);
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

    await showModalBottomSheet(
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
            return Padding(
              padding: EdgeInsets.only(
                left: 16,
                right: 16,
                top: 16,
                bottom: MediaQuery.of(ctx).viewInsets.bottom + 16,
              ),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Expanded(
                          child: Text(
                            'Add / Link Gateman',
                            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close, size: 20),
                          onPressed: () => Navigator.pop(sheetCtx),
                        ),
                      ],
                    ),
                    Text(
                      'For sheet row: $rawName',
                      style: const TextStyle(fontSize: 12, color: Color(0xFF64748B)),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: ChoiceChip(
                            label: const Center(child: Text('Add New Gateman')),
                            selected: mode == 0,
                            onSelected: (_) => setModalState(() {
                              mode = 0;
                              modalError = null;
                            }),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: ChoiceChip(
                            label: const Center(child: Text('Pick Existing')),
                            selected: mode == 1,
                            onSelected: (_) => setModalState(() {
                              mode = 1;
                              modalError = null;
                            }),
                          ),
                        ),
                      ],
                    ),
                    if (modalError != null) ...[
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFEF2F2),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: const Color(0xFFFECACA)),
                        ),
                        child: Text(modalError!, style: const TextStyle(fontSize: 12, color: Color(0xFFB91C1C))),
                      ),
                    ],
                    const SizedBox(height: 12),
                    if (mode == 0) ...[
                      TextField(
                        controller: nameController,
                        decoration: const InputDecoration(
                          labelText: 'Full Name *',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                      const SizedBox(height: 10),
                      TextField(
                        controller: mobileController,
                        keyboardType: TextInputType.phone,
                        decoration: const InputDecoration(
                          labelText: 'Mobile Number (10 digits) *',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                      const SizedBox(height: 10),
                      TextField(
                        controller: empIdController,
                        decoration: const InputDecoration(
                          labelText: 'Employee ID (Optional)',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                      const SizedBox(height: 14),
                      SizedBox(
                        width: double.infinity,
                        child: ElevatedButton(
                          onPressed: isSaving
                              ? null
                              : () {
                                  if (nameController.text.trim().isEmpty) {
                                    setModalState(() => modalError = 'Full Name is required');
                                    return;
                                  }
                                  final digits = mobileController.text.replaceAll(RegExp(r'\D'), '');
                                  if (digits.length < 10) {
                                    setModalState(() => modalError = 'Valid 10-digit Mobile Number is required');
                                    return;
                                  }
                                  submitAdd(setModalState: setModalState, sheetCtx: sheetCtx);
                                },
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF0F172A),
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 12),
                          ),
                          child: Text(isSaving ? 'Adding...' : 'Add & Assign to Row'),
                        ),
                      ),
                    ] else ...[
                      TextField(
                        controller: searchController,
                        decoration: const InputDecoration(
                          labelText: 'Search staff by name / mobile / ID',
                          prefixIcon: Icon(Icons.search, size: 18),
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                        onChanged: (q) => searchStaff(q, setModalState),
                      ),
                      const SizedBox(height: 10),
                      if (isSearching)
                        const Center(child: Padding(padding: EdgeInsets.all(16), child: CircularProgressIndicator()))
                      else if (staffResults.isEmpty)
                        const Padding(
                          padding: EdgeInsets.all(12),
                          child: Text('No matching staff found.', style: TextStyle(fontSize: 12, color: Color(0xFF64748B))),
                        )
                      else
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxHeight: 220),
                          child: ListView.builder(
                            shrinkWrap: true,
                            itemCount: staffResults.length,
                            itemBuilder: (_, idx) {
                              final st = staffResults[idx] as Map<String, dynamic>;
                              return ListTile(
                                dense: true,
                                title: Text('${st['fullName'] ?? 'Staff'}', style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                                subtitle: Text('${st['designation'] ?? 'Gateman'} • ${st['mobile'] ?? ''}', style: const TextStyle(fontSize: 11)),
                                trailing: ElevatedButton(
                                  onPressed: isSaving
                                      ? null
                                      : () => submitAdd(
                                            existingUserId: st['id'] as int?,
                                            setModalState: setModalState,
                                            sheetCtx: sheetCtx,
                                          ),
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: const Color(0xFF10B981),
                                    foregroundColor: Colors.white,
                                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                  ),
                                  child: const Text('Assign', style: TextStyle(fontSize: 11.5)),
                                ),
                              );
                            },
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final lcNumber = _gate['lcNumber'] ?? 'LC Gate';
    final location = _gate['locationName'] ?? '';
    final stationName = _gate['stationName'] ?? '';

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 20),
      backgroundColor: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.88,
          maxWidth: 600,
        ),
        child: Column(
          children: [
            // 1. Dialog Header
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              decoration: const BoxDecoration(
                color: Color(0xFF0F172A),
                borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
              ),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: const Color(0xFF10B981).withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.auto_awesome, color: Color(0xFF10B981), size: 20),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Text(
                              'AI Roster Review',
                              style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 16),
                            ),
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                color: const Color(0xFF10B981),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: const Text('Smart Scan', style: TextStyle(color: Colors.white, fontSize: 9.5, fontWeight: FontWeight.w800)),
                            ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'Verified from PWI / CPWI Physical Chart',
                          style: TextStyle(color: Colors.white.withValues(alpha: 0.75), fontSize: 11.5),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, color: Colors.white70, size: 22),
                    onPressed: () => Navigator.of(context).pop(),
                    visualDensity: VisualDensity.compact,
                  ),
                ],
              ),
            ),

            // 2. Scrollable Body
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Matched Gate & Week Info Card
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: const Color(0xFFE2E8F0)),
                      ),
                      child: Column(
                        children: [
                          Row(
                            children: [
                              const Icon(Icons.location_on_rounded, size: 18, color: AppColors.primary),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  '$lcNumber - ${location.isNotEmpty ? location : stationName}',
                                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5, color: Color(0xFF0F172A)),
                                ),
                              ),
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFFEFF6FF),
                                      borderRadius: BorderRadius.circular(4),
                                      border: Border.all(color: const Color(0xFFBFDBFE)),
                                    ),
                                    child: Text(
                                      _periodType == 'DAILY' ? 'Daily' :
                                      _periodType == 'MONTHLY' ? 'Monthly' :
                                      _periodType == 'YEARLY_CYCLICAL' ? 'Cyclical' : 'Weekly',
                                      style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Color(0xFF1D4ED8)),
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFFF0FDF4),
                                      borderRadius: BorderRadius.circular(4),
                                      border: Border.all(color: const Color(0xFFBBF7D0)),
                                    ),
                                    child: Text(
                                      _shiftRegime == '12_HOUR_2_SHIFT' ? '12hr Shift' : '8hr Shift',
                                      style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Color(0xFF15803D)),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                          const Divider(height: 14),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Row(
                                children: [
                                  const Icon(Icons.calendar_today_outlined, size: 14, color: Color(0xFF64748B)),
                                  const SizedBox(width: 5),
                                  Text(
                                    _periodType == 'DAILY' ? 'Day: $_weekStartDate' :
                                    _periodType == 'MONTHLY' ? 'Month: $_weekStartDate to $_weekEndDate (${_days.length} Days)' :
                                    _periodType == 'YEARLY_CYCLICAL' ? 'Yearly Master Cycle (Permanent)' :
                                    'Week: $_weekStartDate to $_weekEndDate',
                                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Color(0xFF334155)),
                                  ),
                                ],
                              ),
                              if (widget.imageBytes != null)
                                InkWell(
                                  onTap: () => setState(() => _showImagePreview = !_showImagePreview),
                                  child: Row(
                                    children: [
                                      Icon(_showImagePreview ? Icons.visibility_off_outlined : Icons.visibility_outlined, size: 14, color: AppColors.primary),
                                      const SizedBox(width: 4),
                                      Text(
                                        _showImagePreview ? 'Hide Photo' : 'View Photo',
                                        style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold, color: AppColors.primary),
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),

                    // Expandable Photo Preview
                    if (_showImagePreview && widget.imageBytes != null) ...[
                      const SizedBox(height: 10),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(10),
                        child: Container(
                          constraints: const BoxConstraints(maxHeight: 220),
                          width: double.infinity,
                          decoration: BoxDecoration(
                            border: Border.all(color: const Color(0xFFCBD5E1)),
                          ),
                          child: Image.memory(
                            widget.imageBytes!,
                            fit: BoxFit.contain,
                          ),
                        ),
                      ),
                    ],

                    const SizedBox(height: 14),

                    // Detected Shift Timings Bar
                    if (_shiftTimings.isNotEmpty) ...[
                      const Text(
                        'Detected Shift Timings:',
                        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: Color(0xFF475569)),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: _shiftTimings.map((st) {
                          final code = st['code'] ?? '';
                          final name = st['name'] ?? '';
                          final start = st['startTime'] ?? '';
                          final end = st['endTime'] ?? '';
                          final colors = _getShiftColors(code);
                          return Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                            decoration: BoxDecoration(
                              color: colors['bg'],
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(color: colors['text']!.withValues(alpha: 0.3)),
                            ),
                            child: Text(
                              '$name ($start-$end) [$code]',
                              style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.bold, color: colors['text']),
                            ),
                          );
                        }).toList(),
                      ),
                      const SizedBox(height: 14),
                    ],

                    // Staff Reconciliation Cards
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'Staff Assignments (${_staffRows.length}):',
                          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF0F172A)),
                        ),
                        const Text(
                          'Tap any day chip to edit shift',
                          style: TextStyle(fontSize: 10.5, color: Color(0xFF64748B), fontStyle: FontStyle.italic),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),

                    ..._staffRows.asMap().entries.map((entry) {
                      final rowIndex = entry.key;
                      final row = entry.value;
                      final rawName = (row['rawName'] ?? 'Gateman').toString();
                      final staffCode = (row['staffCode'] ?? '').toString().trim();
                      final rawDesig = (row['rawDesignation'] ?? '').toString();
                      final matchedUser = row['matchedUser'];
                      final isUnmatched = matchedUser == null;
                      final isManualMatch = row['isManualMatch'] == true;
                      final confidence = (row['matchConfidence'] ?? 0.0) as num;
                      final clampedConfidence = confidence > 1.0 ? 1.0 : confidence;
                      final isHighConfidence = !isUnmatched && !isManualMatch && clampedConfidence >= 0.85;

                      final schedule = (row['schedule'] as Map<String, String>?) ?? {};

                      return Container(
                        margin: const EdgeInsets.only(bottom: 12),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: isUnmatched
                                ? const Color(0xFFFCA5A5)
                                : (isHighConfidence || isManualMatch ? const Color(0xFFE2E8F0) : const Color(0xFFFDE68A)),
                            width: isUnmatched || (!isHighConfidence && !isManualMatch) ? 1.5 : 1,
                          ),
                          boxShadow: [
                            BoxShadow(color: Colors.black.withValues(alpha: 0.03), blurRadius: 4, offset: const Offset(0, 2)),
                          ],
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            // Staff Card Header
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                              decoration: BoxDecoration(
                                color: isUnmatched
                                    ? const Color(0xFFFEF2F2)
                                    : (isHighConfidence || isManualMatch ? const Color(0xFFF8FAFC) : const Color(0xFFFFFBEB)),
                                borderRadius: const BorderRadius.vertical(top: Radius.circular(9)),
                              ),
                              child: Row(
                                children: [
                                  CircleAvatar(
                                    radius: 13,
                                    backgroundColor: isUnmatched
                                        ? const Color(0xFFDC2626)
                                        : (isHighConfidence || isManualMatch ? const Color(0xFF0284C7) : const Color(0xFFD97706)),
                                    child: Text(
                                      staffCode.isNotEmpty
                                          ? staffCode.toUpperCase()
                                          : (rawName.isNotEmpty ? rawName[0].toUpperCase() : 'G'),
                                      style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 11),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          'Sheet: ${staffCode.isNotEmpty ? "$staffCode · " : ""}$rawName ${rawDesig.isNotEmpty ? "($rawDesig)" : ""}',
                                          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: Color(0xFF0F172A)),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ],
                                    ),
                                  ),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: isUnmatched
                                          ? const Color(0xFFFEE2E2)
                                          : (isManualMatch
                                              ? const Color(0xFFE0F2FE)
                                              : (isHighConfidence ? const Color(0xFFDCFCE7) : const Color(0xFFFEF3C7))),
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Text(
                                      isUnmatched
                                          ? 'Unmatched'
                                          : (isManualMatch
                                              ? 'Manual'
                                              : (isHighConfidence ? '${(clampedConfidence * 100).round()}% Match' : 'Review Match')),
                                      style: TextStyle(
                                        fontSize: 9.5,
                                        fontWeight: FontWeight.bold,
                                        color: isUnmatched
                                            ? const Color(0xFFB91C1C)
                                            : (isManualMatch
                                                ? const Color(0xFF0369A1)
                                                : (isHighConfidence ? const Color(0xFF15803D) : const Color(0xFFB45309))),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  IconButton(
                                    icon: const Icon(Icons.close_rounded, size: 18, color: Color(0xFF94A3B8)),
                                    tooltip: 'Remove Row',
                                    onPressed: () {
                                      setState(() {
                                        _staffRows.removeAt(rowIndex);
                                      });
                                    },
                                    visualDensity: VisualDensity.compact,
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
                                  ),
                                ],
                              ),
                            ),

                            // Mapped User Selector
                            Builder(
                              builder: (context) {
                                final currentMatchedId = matchedUser?['id'] as int?;
                                final isMatchedValid = currentMatchedId != null &&
                                    _candidateGatemen.any((c) => c['id'] == currentMatchedId);
                                final dropdownValue = isMatchedValid ? currentMatchedId : null;

                                return Padding(
                                  padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
                                  child: Row(
                                    children: [
                                      const Text('Assign to: ', style: TextStyle(fontSize: 11.5, color: Color(0xFF64748B))),
                                      const SizedBox(width: 4),
                                      Expanded(
                                        child: DropdownButton<int>(
                                          value: dropdownValue,
                                          isDense: true,
                                          isExpanded: true,
                                          underline: const SizedBox(),
                                          hint: const Text('Select active Gateman', style: TextStyle(fontSize: 12, color: Colors.red)),
                                          items: _candidateGatemen.map<DropdownMenuItem<int>>((c) {
                                            final candId = c['id'] as int;
                                            final name = c['fullName'] ?? 'Unknown';
                                            final empId = c['employeeId'] ?? '';
                                            final desig = c['designation'] ?? c['role'] ?? 'Gateman';
                                            final isGateAssigned = c['isGateAssigned'] == true;

                                            String? assignedOtherLabel;
                                            for (var i = 0; i < _staffRows.length; i++) {
                                              if (i == rowIndex) continue;
                                              if (_staffRows[i]['matchedUser']?['id'] == candId) {
                                                final sc = (_staffRows[i]['staffCode'] ?? '').toString().trim();
                                                assignedOtherLabel = sc.isNotEmpty
                                                    ? 'Assigned ($sc)'
                                                    : 'Assigned (#${i + 1})';
                                                break;
                                              }
                                            }
                                            final isAlreadyUsed = assignedOtherLabel != null;

                                            return DropdownMenuItem<int>(
                                              value: candId,
                                              enabled: !isAlreadyUsed,
                                              child: Row(
                                                children: [
                                                  Expanded(
                                                    child: Text(
                                                      '$name ($desig${empId.isNotEmpty ? " • $empId" : ""})',
                                                      style: TextStyle(
                                                        fontSize: 12,
                                                        fontWeight: FontWeight.w600,
                                                        color: isAlreadyUsed
                                                            ? const Color(0xFF94A3B8)
                                                            : const Color(0xFF0F172A),
                                                      ),
                                                      overflow: TextOverflow.ellipsis,
                                                    ),
                                                  ),
                                                  Container(
                                                    margin: const EdgeInsets.only(left: 4),
                                                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                                                    decoration: BoxDecoration(
                                                      color: isAlreadyUsed
                                                          ? const Color(0xFFF1F5F9)
                                                          : (isGateAssigned ? const Color(0xFFDCFCE7) : const Color(0xFFFEF3C7)),
                                                      borderRadius: BorderRadius.circular(4),
                                                    ),
                                                    child: Text(
                                                      isAlreadyUsed
                                                          ? assignedOtherLabel
                                                          : (isGateAssigned ? 'Gate Staff' : 'Relief'),
                                                      style: TextStyle(
                                                        fontSize: 9.5,
                                                        fontWeight: FontWeight.bold,
                                                        color: isAlreadyUsed
                                                            ? const Color(0xFF64748B)
                                                            : (isGateAssigned ? const Color(0xFF15803D) : const Color(0xFFB45309)),
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            );
                                          }).toList(),
                                          onChanged: (val) {
                                            if (val != null) _onReassignUser(rowIndex, val);
                                          },
                                        ),
                                      ),
                                      if (widget.baseUrl != null && widget.getToken != null && _gate['id'] != null) ...[
                                        const SizedBox(width: 6),
                                        TextButton.icon(
                                          onPressed: () => _openInlineAddGatemanSheet(rowIndex),
                                          style: TextButton.styleFrom(
                                            foregroundColor: isUnmatched ? const Color(0xFFB91C1C) : const Color(0xFF0369A1),
                                            backgroundColor: isUnmatched ? const Color(0xFFFEE2E2) : const Color(0xFFE0F2FE),
                                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                            minimumSize: Size.zero,
                                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                                          ),
                                          icon: const Icon(Icons.person_add_alt_1, size: 13),
                                          label: const Text('+ Add', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.bold)),
                                        ),
                                      ],
                                    ],
                                  ),
                                );
                              },
                            ),

                            // Multi-Period Shift Chips (Daily, Weekly, Monthly, Cyclical)
                            Padding(
                              padding: const EdgeInsets.fromLTRB(8, 4, 8, 10),
                              child: SingleChildScrollView(
                                scrollDirection: Axis.horizontal,
                                child: Row(
                                  children: (_days.isNotEmpty
                                          ? _days
                                          : _daysOfWeek.map((d) => {'dayOfWeek': d, 'dayLabel': d.substring(0, 3)}).toList())
                                      .map((dObj) {
                                    final dayKey = (dObj is Map) ? (dObj['dayOfWeek'] ?? dObj['date'] ?? '').toString() : dObj.toString();
                                    final dateKey = (dObj is Map && dObj['date'] != null) ? dObj['date'].toString() : '';
                                    final dayLabel = (dObj is Map && dObj['dayLabel'] != null)
                                        ? dObj['dayLabel'].toString()
                                        : (dayKey.length >= 3 ? dayKey.substring(0, 3) : dayKey);

                                    // Bug 1.5 fix: prefer concrete date key over day-of-week key
                                    // so MONTHLY and YEARLY views read/edit the correct slot
                                    final primaryKey = (dateKey.isNotEmpty && dateKey != 'PERMANENT') ? dateKey : dayKey;
                                    final code = schedule[primaryKey] ?? schedule[dayKey] ?? '-';
                                    final colors = _getShiftColors(code);

                                    return Padding(
                                      padding: const EdgeInsets.symmetric(horizontal: 3),
                                      child: InkWell(
                                        onTap: () => _showCodePicker(rowIndex, primaryKey),
                                        borderRadius: BorderRadius.circular(6),
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
                                          decoration: BoxDecoration(
                                            color: colors['bg'],
                                            borderRadius: BorderRadius.circular(6),
                                            border: Border.all(color: colors['text']!.withValues(alpha: 0.35)),
                                          ),
                                          child: Column(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Text(
                                                dayLabel,
                                                style: const TextStyle(fontSize: 9.5, fontWeight: FontWeight.bold, color: Color(0xFF475569)),
                                              ),
                                              const SizedBox(height: 2),
                                              Text(
                                                code,
                                                style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: colors['text']),
                                              ),
                                              if (_resolveChipTimeLabel(code).isNotEmpty) ...[
                                                const SizedBox(height: 1),
                                                Text(
                                                  _resolveChipTimeLabel(code),
                                                  style: TextStyle(fontSize: 8.5, fontWeight: FontWeight.w500, color: colors['text']!.withValues(alpha: 0.85)),
                                                ),
                                              ],
                                            ],
                                          ),
                                        ),
                                      ),
                                    );
                                  }).toList(),
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    }),

                    if (_candidateGatemen.isNotEmpty && _staffRows.length < _candidateGatemen.length)
                      Padding(
                        padding: const EdgeInsets.only(top: 4, bottom: 12),
                        child: Center(
                          child: OutlinedButton.icon(
                            onPressed: () {
                              final usedIds = _staffRows.map((r) => r['matchedUser']?['id']).toSet();
                              final unused = _candidateGatemen.firstWhere(
                                (c) => !usedIds.contains(c['id']),
                                orElse: () => _candidateGatemen.first,
                              );
                              setState(() {
                                final slotPool = _shiftTimings
                                    .map((s) => (s['code'] ?? '').toString())
                                    .where((c) => c.isNotEmpty)
                                    .toList();
                                if (slotPool.isEmpty) {
                                  slotPool.addAll(_shiftRegime == '12_HOUR_2_SHIFT'
                                      ? ['08-20', '20-08']
                                      : ['06-14', '14-22', '22-06']);
                                }
                                final defaultCode = slotPool[_staffRows.length % slotPool.length];
                                final defaultSched = <String, String>{};
                                if (_days.isNotEmpty) {
                                  for (final dObj in _days) {
                                    if (dObj is Map) {
                                      final dow = (dObj['dayOfWeek'] ?? '').toString();
                                      final dt = (dObj['date'] ?? '').toString();
                                      if (dow.isNotEmpty) defaultSched[dow] = defaultCode;
                                      if (dt.isNotEmpty && dt != 'PERMANENT') defaultSched[dt] = defaultCode;
                                    }
                                  }
                                } else {
                                  for (final d in _daysOfWeek) {
                                    defaultSched[d] = defaultCode;
                                  }
                                }
                                _staffRows.add({
                                  'rawName': unused['fullName'],
                                  'rawDesignation': unused['designation'],
                                  'rawEmployeeId': unused['employeeId'],
                                  'matchedUser': {
                                    'id': unused['id'],
                                    'fullName': unused['fullName'],
                                    'employeeId': unused['employeeId'],
                                    'designation': unused['designation'],
                                    'role': unused['role'],
                                    'pmeStatus': unused['pmeStatus'],
                                    'rcStatus': unused['rcStatus'],
                                  },
                                  'matchConfidence': 1.0,
                                  'schedule': defaultSched,
                                });
                              });
                            },
                            style: OutlinedButton.styleFrom(
                              foregroundColor: AppColors.primary,
                              side: const BorderSide(color: Color(0xFFCBD5E1)),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                            ),
                            icon: const Icon(Icons.person_add_alt_1_outlined, size: 16),
                            label: const Text('Add Gatekeeper Row', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),

            // 3. Dialog Actions Footer
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: const Color(0xFFF8FAFC),
                borderRadius: const BorderRadius.vertical(bottom: Radius.circular(16)),
                border: Border(top: BorderSide(color: Colors.grey.shade200)),
              ),
              child: Row(
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    style: TextButton.styleFrom(foregroundColor: const Color(0xFF64748B)),
                    child: const Text('Discard', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                  ),
                  const Spacer(),
                  OutlinedButton.icon(
                    onPressed: () => _handleApply(publishNow: false),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.primary,
                      side: const BorderSide(color: AppColors.primary),
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                    ),
                    icon: const Icon(Icons.table_chart_outlined, size: 16),
                    label: const Text('Apply to Chart', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5)),
                  ),
                  const SizedBox(width: 8),
                  ElevatedButton.icon(
                    onPressed: () => _handleApply(publishNow: true),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF10B981),
                      foregroundColor: Colors.white,
                      elevation: 0,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                    ),
                    icon: const Icon(Icons.send_rounded, size: 16),
                    label: const Text('Apply & Publish', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5)),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
