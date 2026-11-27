import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'dart:convert';
import 'dart:async';
import '../../config.dart';
import '../../main.dart';
import '../../utils/app_feedback.dart';
import '../../utils/user_utils.dart';
import '../../services/lc_gates_cache_service.dart';

class LCGatesScreen extends StatefulWidget {
  final Map<String, dynamic> user;
  final int? initialGateId;
  final String? initialTab;
  final VoidCallback? onBack;

  const LCGatesScreen({
    super.key,
    required this.user,
    this.initialGateId,
    this.initialTab,
    this.onBack,
  });

  @override
  State<LCGatesScreen> createState() => _LCGatesScreenState();
}

class _LCGatesScreenState extends State<LCGatesScreen> {
  bool _isLoading = true;
  bool _isRefreshing = false;
  bool _isGateDetailRefreshing = false;
  final Set<int> _pingingGateIds = {};
  String _token = '';
  String _userId = 'user';

  // Breadcrumbs: List of {id: int?, name: String, color: String?}
  final List<Map<String, dynamic>> _breadcrumbs = [
    {'id': null, 'name': 'LC Gate', 'color': null}
  ];

  int? get _currentFolderId => _breadcrumbs.last['id'] as int?;

  // View Mode: 'folder' | 'detail'
  String _viewMode = 'folder';

  // Selected Cluster for Full Drilldown
  Map<String, dynamic>? _selectedGate;

  // Drilldown Active Tab: 'about' | 'telemetry'
  String _clusterTab = 'about';

  String getFullImageUrl(String? url) {
    if (url == null || url.isEmpty) return '';
    String resolved = url;
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      final base = baseUrl;
      final host = base.endsWith('/api/v1')
          ? base.substring(0, base.length - '/api/v1'.length)
          : base;
      resolved = '$host$url';
    }
    final separator = resolved.contains('?') ? '&' : '?';
    return '$resolved${separator}_t=${DateTime.now().millisecondsSinceEpoch}';
  }

  Color parseHexColor(dynamic hexStr, {Color fallback = AppColors.primary}) {
    if (hexStr == null) return fallback;
    final s = hexStr.toString().replaceAll('#', '').trim();
    if (s.length == 6) {
      final val = int.tryParse('FF$s', radix: 16);
      if (val != null) return Color(val);
    } else if (s.length == 8) {
      final val = int.tryParse(s, radix: 16);
      if (val != null) return Color(val);
    }
    return fallback;
  }

  // Search Filter
  final _searchCtrl = TextEditingController();
  String _searchQuery = '';

  // Telemetry & Inspector State
  Map<String, dynamic>? _gateTelemetry;
  bool _loadingTelemetry = false;
  WebSocketChannel? _telemetryWsChannel;
  StreamSubscription? _telemetryWsSub;
  Timer? _wsReconnectTimer;

  // Manage expandable/collapsible state for multiple devices
  int? _expandedMasterIndex = 0;
  int? _expandedSlaveId;
  int? _selectedMasterFilterId;

  // Data
  List<dynamic> _scopeGroups = [];
  List<dynamic> _gates = [];
  Timer? _statusSyncTimer;

  @override
  void initState() {
    super.initState();
    _loadTokenAndFetch();
    _startPeriodicStatusSync();
  }

  @override
  void dispose() {
    _statusSyncTimer?.cancel();
    _statusSyncTimer = null;
    _disconnectTelemetryWs();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _startPeriodicStatusSync() {
    _statusSyncTimer?.cancel();
    // 45-second periodic device status synchronization timer while directory is active
    _statusSyncTimer = Timer.periodic(const Duration(seconds: 45), (_) {
      _syncStatusSilently();
    });
  }

  Future<void> _syncStatusSilently() async {
    if (!mounted || _token.isEmpty) return;
    try {
      final statuses = await LCGatesCacheService.instance.syncStatusSummary(token: _token, forceReload: true);
      if (mounted && statuses.isNotEmpty) {
        setState(() {
          _applyDynamicStatuses(statuses);
        });
      }
    } catch (e) {
      debugPrint('[LCGates] Silent status sync error: $e');
    }
  }

  Future<void> _loadTokenAndFetch() async {
    final prefs = await SharedPreferences.getInstance();
    final token = prefs.getString('token') ?? '';
    final userId = resolveCurrentUserId(user: widget.user, prefs: prefs);
    if (!mounted) return;
    setState(() {
      _token = token;
      _userId = userId;
    });

    // 1. Instant Cache-First Synchronous / Disk Read: ZERO SPINNER on revisit!
    final cached = LCGatesCacheService.instance.getMemoryCachedDirectory(userId) ??
        await LCGatesCacheService.instance.getCachedDirectory(userId);

    if (cached != null && cached.gates.isNotEmpty) {
      if (mounted) {
        setState(() {
          _gates = List.from(cached.gates);
          _scopeGroups = List.from(cached.scopeGroups);
          _isLoading = false;
          _checkInitialGateSelection();
        });
      }
    }

    // 2. Silent Background Revalidation (SWR) with safe HTTP 304 handling and TTL
    await _fetchData(isManual: false);
  }

  void _checkInitialGateSelection() {
    if (widget.initialGateId != null && _selectedGate == null) {
      final found = _gates.firstWhere(
        (g) => g is Map && g['id'] == widget.initialGateId,
        orElse: () => null,
      );
      if (found != null) {
        _selectedGate = Map<String, dynamic>.from(found);
        _viewMode = 'detail';
        _clusterTab = widget.initialTab ?? 'about';
        _refreshSelectedGate(widget.initialGateId!);
      }
    }
  }

  void _applyDynamicStatuses(Map<int, GateStatusItem> statuses) {
    for (int i = 0; i < _gates.length; i++) {
      final g = _gates[i];
      if (g is Map && g.containsKey('id')) {
        final statusItem = statuses[g['id']];
        if (statusItem != null) {
          _gates[i] = <String, dynamic>{
            ...Map<String, dynamic>.from(g),
            if (statusItem.isConfigured != null) 'isConfigured': statusItem.isConfigured,
            if (statusItem.currentStatus != null) ...{
              'currentStatus': statusItem.currentStatus,
              'status': statusItem.currentStatus,
            },
            'isOnline': statusItem.isOnline,
            'deviceStatus': statusItem.deviceStatus,
            'lastSeenAt': statusItem.lastSeenAt,
            'hasMaster': statusItem.hasMaster,
            'mastersCount': statusItem.mastersCount,
            'onlineMastersCount': statusItem.onlineMastersCount,
            'hardwareMastersCount': statusItem.hardwareMastersCount,
          };
        }
      }
    }
  }

  Widget _buildConnectivityBadge({
    required String? deviceStatus,
    required bool isOnline,
    int? onlineMastersCount,
    int? hardwareMastersCount,
    double horizontalPadding = 7,
    double verticalPadding = 3.5,
    double fontSize = 10,
  }) {
    final bool isPartial = deviceStatus == 'PARTIAL' &&
        hardwareMastersCount != null &&
        hardwareMastersCount > 1 &&
        onlineMastersCount != null;
    final bool showOnline = !isPartial && (deviceStatus == 'ONLINE' || isOnline);

    final Color bgColor = isPartial
        ? const Color(0xFFFFFBEB)
        : (showOnline ? const Color(0xFFECFDF5) : const Color(0xFFFEF2F2));
    final Color borderColor = isPartial
        ? const Color(0xFFFDE68A)
        : (showOnline ? const Color(0xFFA7F3D0) : const Color(0xFFFECACA));
    final Color dotColor = isPartial
        ? const Color(0xFFD97706)
        : (showOnline ? const Color(0xFF10B981) : const Color(0xFFEF4444));
    final Color textColor = isPartial
        ? const Color(0xFF92400E)
        : (showOnline ? const Color(0xFF047857) : const Color(0xFFB91C1C));
    final String label = isPartial
        ? '$onlineMastersCount/$hardwareMastersCount ONLINE'
        : (showOnline ? 'ONLINE' : 'OFFLINE');

    return Container(
      padding: EdgeInsets.symmetric(horizontal: horizontalPadding, vertical: verticalPadding),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: borderColor),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(shape: BoxShape.circle, color: dotColor),
          ),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(
              fontSize: fontSize,
              fontWeight: FontWeight.w800,
              letterSpacing: 0.3,
              color: textColor,
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _fetchData({bool isManual = false}) async {
    if (isManual) {
      setState(() => _isRefreshing = true);
    } else if (_gates.isEmpty) {
      setState(() => _isLoading = true);
    }

    try {
      // 1. Parallel Directory SWR Sync (ETag / 304 handled)
      final syncResult = await LCGatesCacheService.instance.syncDirectory(
        userId: _userId,
        token: _token,
        forceReload: isManual,
      );

      if (mounted && syncResult.data != null) {
        setState(() {
          _gates = List.from(syncResult.data!.gates);
          _scopeGroups = List.from(syncResult.data!.scopeGroups);
          _isLoading = false;
          _isRefreshing = false;
          _checkInitialGateSelection();
        });
      } else if (mounted) {
        setState(() {
        });
      }

      // 2. Independent Dynamic Device Status Synchronization
      final statuses = await LCGatesCacheService.instance.syncStatusSummary(
        token: _token,
        forceReload: isManual,
      );
      if (mounted && statuses.isNotEmpty) {
        setState(() {
          _applyDynamicStatuses(statuses);
        });
      }

      if (_selectedGate != null) {
        final currentId = _selectedGate!['id'];
        final idNum = currentId is int ? currentId : int.tryParse(currentId?.toString() ?? '') ?? 0;
        if (idNum > 0) {
          _refreshSelectedGate(idNum);
        }
      }

      if (mounted && isManual) {
        AppFeedback.showSuccess(context, 'LC Gates directory refreshed.');
      }
    } catch (e) {
      debugPrint('[LCGates] Data fetch error: $e');
      if (mounted && isManual) {
        AppFeedback.showError(context, 'Failed to refresh directory: $e');
      }
    } finally {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _isRefreshing = false;
        });
      }
    }
  }

  // Current Folders Filtered
  List<dynamic> get _currentFolders {
    final curId = _currentFolderId;
    var result = _scopeGroups.where((g) {
      if (g is! Map) return false;
      if (curId == null) {
        return g['parentId'] == null || g['parent'] == null;
      }
      return g['parentId'] == curId;
    }).toList();

    if (_searchQuery.trim().isNotEmpty) {
      final q = _searchQuery.toLowerCase().trim();
      result = result.where((g) {
        final name = (g['name'] ?? '').toString().toLowerCase();
        final desc = (g['description'] ?? '').toString().toLowerCase();
        return name.contains(q) || desc.contains(q);
      }).toList();
    }
    return result;
  }

  // Current Clusters Filtered
  List<dynamic> get _currentClusters {
    final curId = _currentFolderId;
    var result = _gates.where((g) {
      if (g is! Map) return false;
      final sgs = g['scopeGroups'] as List?;
      if (curId == null) {
        return sgs == null || sgs.isEmpty;
      }
      if (sgs == null) return false;
      return sgs.any((item) {
        final gid = item['scopeGroupId'] ?? item['scopeGroup']?['id'];
        return gid == curId;
      });
    }).toList();

    if (_searchQuery.trim().isNotEmpty) {
      final q = _searchQuery.toLowerCase().trim();
      result = result.where((g) {
        final lc = (g['lcNumber'] ?? '').toString().toLowerCase();
        final name = (g['name'] ?? '').toString().toLowerCase();
        final loc = (g['locationName'] ?? '').toString().toLowerCase();
        final zone = (g['zone'] ?? '').toString().toLowerCase();
        final div = (g['division'] ?? '').toString().toLowerCase();
        return lc.contains(q) || name.contains(q) || loc.contains(q) || zone.contains(q) || div.contains(q);
      }).toList();
    }
    return result;
  }

  // Helper to extract uploaded evidence photo matching component type
  Map<String, dynamic>? _findDeviceEvidence(
    Map<String, dynamic> master,
    String category, [
    int? childDeviceId,
    String? childType,
    Map<String, dynamic>? gate,
  ]) {
    // 1. If looking for a child device's evidence
    if (childDeviceId != null) {
      final children = (master['childDevices'] as List?) ?? [];
      for (final c in children) {
        if (c is Map && c['id']?.toString() == childDeviceId.toString()) {
          final cEvs = (c['evidences'] as List?) ?? [];
          if (cEvs.isNotEmpty && cEvs.first is Map) {
            return Map<String, dynamic>.from(cEvs.first as Map);
          }
        }
      }
      final mEvs = (master['evidences'] as List?) ?? [];
      for (final e in mEvs) {
        if (e is Map) {
          final ev = Map<String, dynamic>.from(e);
          final evChildId = ev['childDeviceId'];
          if (evChildId != null && evChildId.toString() == childDeviceId.toString()) {
            return ev;
          }
        }
      }
      return null;
    }

    // 2. Otherwise matching master-level evidence (SIM_CARD, MASTER, POWER_SOURCE, etc.)
    final mEvs = (master['evidences'] as List?) ?? [];
    for (final e in mEvs) {
      if (e is Map) {
        final ev = Map<String, dynamic>.from(e);
        final evCat = (ev['category'] ?? '').toString();
        final evChildId = ev['childDeviceId'];
        if (evChildId == null && evCat == category) {
          return ev;
        }
      }
    }

    // 3. Fallback for SIM_CARD: check deviceRegistries on master or gate
    if (category == 'SIM_CARD') {
      final mRegs = (master['deviceRegistries'] as List?) ?? [];
      for (final r in mRegs) {
        if (r is Map && r['simPhotoUrl'] != null && r['simPhotoUrl'].toString().isNotEmpty) {
          return {
            'imageUrl': r['simPhotoUrl'],
            'category': 'SIM_CARD',
            'createdAt': r['updatedAt'] ?? r['createdAt'],
            'source': 'DEVICE_REGISTRY',
          };
        }
      }
      if (gate != null) {
        final gRegs = (gate['deviceRegistries'] as List?) ?? [];
        for (final r in gRegs) {
          if (r is Map && r['simPhotoUrl'] != null && r['simPhotoUrl'].toString().isNotEmpty) {
            return {
              'imageUrl': r['simPhotoUrl'],
              'category': 'SIM_CARD',
              'createdAt': r['updatedAt'] ?? r['createdAt'],
              'source': 'DEVICE_REGISTRY',
            };
          }
        }
      }
    }
    return null;
  }

  // Read operational gate status strictly from DB authoritative Thing barrierState (no fallbacks to events/device.status/CLOSED)
  String _getGateStatus(Map<String, dynamic> gate) {
    final bool isConfigured = gate['isConfigured'] == true;
    final rawStatus = (gate['currentStatus'] ?? gate['status'] ?? '').toString().toUpperCase();
    if (rawStatus == 'OPEN' || rawStatus == 'CLOSED' || rawStatus == 'NO_TELEMETRY' || rawStatus == 'UNCONFIGURED') {
      return rawStatus;
    }

    final masters = gate['masters'] as List?;
    final int rawMastersCount = (gate['mastersCount'] as int?) ?? (masters?.length ?? 0);
    final bool hasMaster = (gate['hasMaster'] as bool?) ?? (rawMastersCount > 0);
    final devs = gate['deviceRegistries'] as List?;
    final bool hasHardware = (devs != null && devs.any((d) => d is Map && d['masterId'] != null)) ||
        (masters != null && masters.any((m) => m is Map && ((m['deviceRegistries'] as List?)?.isNotEmpty == true || m['deviceRegistry'] != null)));

    if (!isConfigured && (!hasMaster || !hasHardware)) {
      return 'UNCONFIGURED';
    }

    // Aggregate strictly from linked DeviceRegistry.barrierState
    final linked = <Map<String, dynamic>>[];
    if (masters != null) {
      for (final m in masters) {
        if (m is Map) {
          final drList = m['deviceRegistries'] as List?;
          final dr = (drList != null && drList.isNotEmpty) ? drList.first : m['deviceRegistry'];
          if (dr is Map) linked.add(Map<String, dynamic>.from(dr));
        }
      }
    }
    if (linked.isEmpty && devs != null) {
      for (final d in devs) {
        if (d is Map && d['masterId'] != null) linked.add(Map<String, dynamic>.from(d));
      }
    }
    if (linked.isEmpty) return 'UNCONFIGURED';
    if (linked.any((d) => d['barrierState']?.toString().toUpperCase() == 'OPEN')) return 'OPEN';
    if (linked.any((d) => d['barrierState']?.toString().toUpperCase() == 'CLOSED')) return 'CLOSED';
    return 'NO_TELEMETRY';
  }

  // Jump Breadcrumb
  void _jumpBreadcrumb(int index) {
    setState(() {
      _breadcrumbs.removeRange(index + 1, _breadcrumbs.length);
      _viewMode = 'folder';
      _selectedGate = null;
    });
  }

  // Open Folder
  void _openFolder(Map<String, dynamic> group) {
    setState(() {
      _breadcrumbs.add({
        'id': group['id'],
        'name': group['name'] ?? 'Scope Group',
        'color': group['color'],
      });
    });
  }

  // Open Drilldown
  void _openClusterDetail(Map<String, dynamic> gate, String tab) {
    setState(() {
      _selectedGate = gate;
      _clusterTab = tab;
      _viewMode = 'detail';
      _expandedMasterIndex = 0;
      _expandedSlaveId = null;
      _selectedMasterFilterId = null;
    });
    final gateId = gate['id'];
    final idNum = gateId is int ? gateId : int.tryParse(gateId?.toString() ?? '') ?? 0;
    if (idNum > 0) {
      _refreshSelectedGate(idNum);
    }
    if (tab == 'telemetry') {
      if (idNum > 0) {
        _connectTelemetryWs(idNum);
      }
    } else {
      _disconnectTelemetryWs();
    }
  }

  // Evidence Photo Full View Dialog (Read-Only)
  void _showEvidenceDialog({
    required Map<String, dynamic> gate,
    required Map<String, dynamic> evidence,
    String? itemTitle,
    int? masterSeq,
    int? deviceSeq,
  }) {
    showDialog(
      context: context,
      builder: (ctx) {
        final imgUrl = getFullImageUrl(evidence['imageUrl']?.toString());
        final lat = evidence['latitude'];
        final lng = evidence['longitude'];
        final createdAt = evidence['createdAt']?.toString();

        return Dialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          backgroundColor: Colors.white,
          clipBehavior: Clip.antiAlias,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                  decoration: const BoxDecoration(
                    color: Color(0xFFF8FAFC),
                    border: Border(bottom: BorderSide(color: Color(0xFFE2E8F0))),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.camera_alt_outlined, color: AppColors.primary, size: 20),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          itemTitle ?? 'Installation Evidence Photo',
                          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close, size: 20, color: Color(0xFF64748B)),
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(),
                        onPressed: () => Navigator.pop(ctx),
                      ),
                    ],
                  ),
                ),
                Container(
                  color: const Color(0xFF0F172A),
                  constraints: const BoxConstraints(maxHeight: 340),
                  child: imgUrl.isNotEmpty
                      ? InteractiveViewer(
                          child: Image.network(
                            imgUrl,
                            fit: BoxFit.contain,
                            loadingBuilder: (context, child, progress) {
                              if (progress == null) return child;
                              return const Center(
                                child: Padding(
                                  padding: EdgeInsets.all(40),
                                  child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                                ),
                              );
                            },
                            errorBuilder: (context, error, stackTrace) => const Padding(
                              padding: EdgeInsets.all(40),
                              child: Center(
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(Icons.broken_image_outlined, color: Colors.white70, size: 40),
                                    SizedBox(height: 8),
                                    Text('Unable to load photo', style: TextStyle(color: Colors.white70, fontSize: 12)),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        )
                      : const Padding(
                          padding: EdgeInsets.all(40),
                          child: Center(
                            child: Text('No photo URL specified', style: TextStyle(color: Colors.white70)),
                          ),
                        ),
                ),
                Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            'Gate: ${gate['lcNumber'] ?? 'LC-GATE'}',
                            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF0F172A)),
                          ),
                          Text(
                            'Master Unit ${masterSeq ?? 1}${deviceSeq != null ? ' • Sensor $deviceSeq' : ''}',
                            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: AppColors.primary),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      if (lat != null && lng != null) ...[
                        Row(
                          children: [
                            const Icon(Icons.location_on, size: 14, color: Color(0xFFEF4444)),
                            const SizedBox(width: 4),
                            Text(
                              'GPS Coordinates: ${(lat as num).toStringAsFixed(5)}, ${(lng as num).toStringAsFixed(5)}',
                              style: const TextStyle(fontSize: 12, color: Color(0xFF475569), fontWeight: FontWeight.w600),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                      ],
                      if (createdAt != null) ...[
                        Row(
                          children: [
                            const Icon(Icons.access_time, size: 14, color: Color(0xFF64748B)),
                            const SizedBox(width: 4),
                            Text(
                              'Captured: ${_formatDateTime(createdAt)}',
                              style: const TextStyle(fontSize: 11, color: Color(0xFF64748B)),
                            ),
                          ],
                        ),
                      ],
                      const SizedBox(height: 12),
                      ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.primary,
                          minimumSize: const Size.fromHeight(38),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                        ),
                        onPressed: () => Navigator.pop(ctx),
                        child: const Text('Close Viewer', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  // Telemetry WebSocket Connection
  Future<void> _connectTelemetryWs(int gateId) async {
    _disconnectTelemetryWs();
    _fetchGateTelemetry(gateId, silent: false);

    try {
      String token = _token;
      if (token.isEmpty) {
        final prefs = await SharedPreferences.getInstance();
        token = prefs.getString('token') ?? '';
        if (mounted && token.isNotEmpty) {
          _token = token;
        }
      }
      if (!mounted) return;
      if (token.isEmpty) return;

      final wsUrlStr = baseUrl
          .replaceFirst('http://', 'ws://')
          .replaceFirst('https://', 'wss://')
          .replaceFirst('/api/v1', '/ws/telemetry?gateId=$gateId&token=${Uri.encodeComponent(token)}');

      final uri = Uri.parse(wsUrlStr);
      _telemetryWsChannel = WebSocketChannel.connect(uri);
      _telemetryWsChannel?.ready.catchError((_) {});

      _telemetryWsSub = _telemetryWsChannel!.stream.listen(
        (message) {
          // Bug 1.4 fix: unwrap WebSocket envelope { type, gateId, data }
          // before assigning to _gateTelemetry
          try {
            final msg = json.decode(message.toString());
            if (msg is Map<String, dynamic> && mounted) {
              final type = msg['type']?.toString();
              if ((type == 'telemetry_init' || type == 'telemetry_update') &&
                  msg['data'] is Map<String, dynamic>) {
                setState(() {
                  _gateTelemetry = Map<String, dynamic>.from(
                      msg['data'] as Map<String, dynamic>);
                });
              }
            }
          } catch (_) {}
        },
        onDone: () {
          _scheduleWsReconnect(gateId);
        },
        onError: (err) {
          _scheduleWsReconnect(gateId);
        },
      );

    } catch (_) {
      _scheduleWsReconnect(gateId);
    }
  }

  void _disconnectTelemetryWs() {
    _wsReconnectTimer?.cancel();
    _wsReconnectTimer = null;
    _telemetryWsSub?.cancel();
    _telemetryWsSub = null;
    try {
      _telemetryWsChannel?.sink.close();
    } catch (_) {}
    _telemetryWsChannel = null;
  }

  void _scheduleWsReconnect(int gateId) {
    _wsReconnectTimer?.cancel();
    if (_viewMode == 'detail' && _clusterTab == 'telemetry' && _selectedGate != null) {
      _wsReconnectTimer = Timer(const Duration(seconds: 4), () {
        if (mounted && _viewMode == 'detail' && _clusterTab == 'telemetry') {
          _connectTelemetryWs(gateId);
        }
      });
    }
  }

  Future<void> _fetchGateTelemetry(int gateId, {bool silent = false}) async {
    if (gateId <= 0) return;
    if (!silent) {
      setState(() => _loadingTelemetry = true);
    }
    try {
      final res = await http.get(
        Uri.parse('$baseUrl/lcgate/$gateId/telemetry'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $_token',
        },
      );
      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (mounted && data is Map<String, dynamic>) {
          setState(() {
            _gateTelemetry = data;
            _loadingTelemetry = false;
          });
        }
      } else {
        if (mounted) setState(() => _loadingTelemetry = false);
      }
    } catch (_) {
      if (mounted) setState(() => _loadingTelemetry = false);
    }
  }

  // Parse any timestamp format reliably
  DateTime? _parseTimestamp(dynamic val) {
    if (val == null) return null;
    if (val is DateTime) return val.toLocal();
    if (val is int) return DateTime.fromMillisecondsSinceEpoch(val).toLocal();
    final s = val.toString().trim();
    final intVal = int.tryParse(s);
    if (intVal != null && s.length >= 10) {
      if (s.length == 10) return DateTime.fromMillisecondsSinceEpoch(intVal * 1000).toLocal();
      return DateTime.fromMillisecondsSinceEpoch(intVal).toLocal();
    }
    try {
      return DateTime.parse(s).toLocal();
    } catch (_) {
      return null;
    }
  }

  String _formatDateTime(dynamic dtStr) {
    final dt = _parseTimestamp(dtStr);
    if (dt == null) return '—';
    final h = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
    final m = dt.minute.toString().padLeft(2, '0');
    final s = dt.second.toString().padLeft(2, '0');
    final ampm = dt.hour >= 12 ? 'PM' : 'AM';
    final mo = dt.month.toString().padLeft(2, '0');
    final day = dt.day.toString().padLeft(2, '0');
    final yr = dt.year;
    return '$h:$m:$s $ampm • $mo/$day/$yr';
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: _viewMode == 'folder' && _breadcrumbs.length <= 1 && widget.onBack == null,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_viewMode == 'detail') {
          _disconnectTelemetryWs();
          setState(() {
            _viewMode = 'folder';
            _selectedGate = null;
          });
        } else if (_breadcrumbs.length > 1) {
          _jumpBreadcrumb(_breadcrumbs.length - 2);
        } else if (widget.onBack != null) {
          widget.onBack!();
        }
      },
      child: Scaffold(
        backgroundColor: const Color(0xFFF8FAFC),
        body: (_isLoading && _gates.isEmpty)
            ? const Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(color: AppColors.primary),
                    SizedBox(height: 16),
                    Text('Loading LC Gates directory...', style: TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF1E293B))),
                  ],
                ),
              )
            : RefreshIndicator(
                onRefresh: () => _fetchData(isManual: true),
                color: AppColors.primary,
                child: SingleChildScrollView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 24),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // 1. Navigation Toolbar (Breadcrumb + Search + Refresh)
                      _buildNavigationToolbar(),
                      const SizedBox(height: 14),

                      // 2. Main Views (Detail drilldown or Minimalist Directory)
                      if (_viewMode == 'detail' && _selectedGate != null)
                        _buildDetailView()
                      else
                        _buildDirectoryView(),
                    ],
                  ),
                ),
              ),
      ),
    );
  }

  // ==========================================================
  // NAVIGATION & TOOLBAR (Minimalist Breadcrumbs & Integrated Search)
  // ==========================================================
  Widget _buildNavigationToolbar() {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFE2E8F0)),
        boxShadow: const [
          BoxShadow(color: Color(0x06000000), offset: Offset(0, 1), blurRadius: 2),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Breadcrumbs Bar
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (int i = 0; i < _breadcrumbs.length; i++) ...[
                  InkWell(
                    onTap: () => _jumpBreadcrumb(i),
                    borderRadius: BorderRadius.circular(6),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: (i == _breadcrumbs.length - 1 && _viewMode != 'detail')
                            ? const Color(0xFFEFF6FF)
                            : const Color(0xFFF1F5F9),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: (i == _breadcrumbs.length - 1 && _viewMode != 'detail')
                              ? const Color(0xFFBFDBFE)
                              : Colors.transparent,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (i == 0) ...[
                            const Icon(Icons.home_outlined, size: 13, color: AppColors.primary),
                            const SizedBox(width: 5),
                          ],
                          Text(
                            _breadcrumbs[i]['name'] ?? 'Folder',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              color: (i == _breadcrumbs.length - 1 && _viewMode != 'detail')
                                  ? const Color(0xFF1D4ED8)
                                  : const Color(0xFF0F172A),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (i < _breadcrumbs.length - 1 || _viewMode == 'detail')
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 4),
                      child: Text('/', style: TextStyle(color: Color(0xFF94A3B8), fontSize: 13)),
                    ),
                ],
                if (_viewMode == 'detail' && _selectedGate != null)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: const Color(0xFFEFF6FF),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: const Color(0xFFBFDBFE)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.meeting_room_outlined, size: 13, color: Color(0xFF1D4ED8)),
                        const SizedBox(width: 5),
                        Text(
                          _selectedGate!['lcNumber'] ?? 'Gate',
                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF1D4ED8)),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          if (_viewMode != 'detail') ...[
            const SizedBox(height: 10),

            // Search Field with Integrated Refresh Button (Only shown in directory list view)
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _searchCtrl,
                    onChanged: (val) => setState(() => _searchQuery = val),
                    style: const TextStyle(fontSize: 13),
                    decoration: InputDecoration(
                      hintText: 'Search gates...',
                      hintStyle: TextStyle(color: Colors.grey.shade400, fontSize: 13),
                      prefixIcon: const Icon(Icons.search, size: 18, color: Color(0xFF64748B)),
                      suffixIcon: _searchQuery.isNotEmpty
                          ? IconButton(
                              icon: const Icon(Icons.clear, size: 16),
                              onPressed: () {
                                _searchCtrl.clear();
                                setState(() => _searchQuery = '');
                              },
                            )
                          : null,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      isDense: true,
                      filled: true,
                      fillColor: const Color(0xFFF8FAFC),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: Color(0xFFE2E8F0))),
                      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: Color(0xFFE2E8F0))),
                      focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: AppColors.primary)),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton(
                  style: IconButton.styleFrom(
                    backgroundColor: const Color(0xFFF1F5F9),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                    padding: const EdgeInsets.all(9),
                  ),
                  icon: _isRefreshing
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.primary))
                      : const Icon(Icons.refresh, size: 18, color: Color(0xFF475569)),
                  tooltip: 'Refresh directory',
                  onPressed: _isRefreshing ? null : () => _fetchData(isManual: true),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  // ==========================================================
  // DIRECTORY VIEW: MINIMALIST GOOGLE DRIVE FOLDERS + CLUSTERS
  // ==========================================================
  Widget _buildDirectoryView() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. Scope / Region Cards (Minimalistic, no internal jargon headings)
        if (_currentFolders.isNotEmpty) ...[
          ListView.separated(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: _currentFolders.length,
            separatorBuilder: (context, index) => const SizedBox(height: 8),
            itemBuilder: (context, index) {
              final raw = _currentFolders[index];
              if (raw is! Map) return const SizedBox.shrink();
              final folder = Map<String, dynamic>.from(raw);
              return _buildScopeGroupCard(folder);
            },
          ),
          const SizedBox(height: 14),
        ],

        // 2. Clusters Section (Render only if clusters exist or inside a scope group)
        if (_currentClusters.isNotEmpty || _currentFolderId != null) ...[
          Padding(
            padding: const EdgeInsets.only(left: 2, bottom: 8),
            child: Row(
              children: [
                const Icon(Icons.meeting_room_outlined, size: 16, color: AppColors.primary),
                const SizedBox(width: 6),
                Text(
                  _currentFolderId == null
                      ? 'Gates'
                      : 'Gates in ${_breadcrumbs.last['name']}',
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: Color(0xFF0F172A)),
                ),
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(
                    color: const Color(0xFFE2E8F0),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    '${_currentClusters.length}',
                    style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Color(0xFF334155)),
                  ),
                ),
              ],
            ),
          ),
          if (_currentClusters.isEmpty)
            _buildEmptyCard(
              icon: Icons.meeting_room_outlined,
              title: 'No Gates Found',
              message: 'No gates are currently configured in this section.',
            )
          else
            ListView.separated(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: _currentClusters.length,
              separatorBuilder: (context, index) => const SizedBox(height: 12),
              itemBuilder: (context, index) {
                final raw = _currentClusters[index];
                if (raw is! Map) return const SizedBox.shrink();
                final gate = Map<String, dynamic>.from(raw);
                return _buildClusterCard(gate);
              },
            ),
        ],
      ],
    );
  }

  // Scope Group Card (Larger, spacious card without folder icons)
  Widget _buildScopeGroupCard(Map<String, dynamic> folder) {
    final groupColor = parseHexColor(folder['color'], fallback: AppColors.primary);
    final groupName = folder['name']?.toString() ?? 'Scope Group';

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () => _openFolder(folder),
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: const Color(0xFFE2E8F0)),
            boxShadow: const [
              BoxShadow(color: Color(0x05000000), offset: Offset(0, 1), blurRadius: 3),
            ],
          ),
          child: Row(
            children: [
              // Left Accent Color Bar
              Container(
                width: 4,
                height: 38,
                decoration: BoxDecoration(
                  color: groupColor,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Text(
                  groupName,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFF0F172A),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: const Color(0xFFF1F5F9),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'Explore',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                        color: Color(0xFF475569),
                      ),
                    ),
                    SizedBox(width: 4),
                    Icon(Icons.arrow_forward_ios, size: 10, color: Color(0xFF64748B)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showConnectionResultDialog({
    required BuildContext context,
    required String lcNumber,
    required bool isOnline,
    required String currentStatus,
    required String verifiedTime,
  }) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        contentPadding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  isOnline ? Icons.check_circle_rounded : Icons.cancel_rounded,
                  color: isOnline ? const Color(0xFF10B981) : const Color(0xFFEF4444),
                  size: 22,
                ),
                const SizedBox(width: 8),
                Text(
                  lcNumber,
                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16, color: Color(0xFF0F172A)),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFE2E8F0)),
              ),
              child: Column(
                children: [
                  // 1. Device is Online / Offline
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text('Connection:', style: TextStyle(fontSize: 13, color: Color(0xFF64748B))),
                      Row(
                        children: [
                          Container(
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: isOnline ? const Color(0xFF10B981) : const Color(0xFFEF4444),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            isOnline ? 'Device is Online' : 'Device is Offline',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.bold,
                              color: isOnline ? const Color(0xFF047857) : const Color(0xFFB91C1C),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                  if (currentStatus.isNotEmpty) ...[
                    const Divider(height: 18, color: Color(0xFFE2E8F0)),
                    // 2. Current Status: OPEN / CLOSED
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('Current Status:', style: TextStyle(fontSize: 13, color: Color(0xFF64748B))),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: currentStatus.toUpperCase() == 'OPEN' ? const Color(0xFFFEF2F2) : const Color(0xFFECFDF5),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: currentStatus.toUpperCase() == 'OPEN' ? const Color(0xFFFECACA) : const Color(0xFFA7F3D0),
                            ),
                          ),
                          child: Text(
                            currentStatus.toUpperCase(),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              color: currentStatus.toUpperCase() == 'OPEN' ? const Color(0xFFDC2626) : const Color(0xFF059669),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                  if (verifiedTime.isNotEmpty) ...[
                    const Divider(height: 18, color: Color(0xFFE2E8F0)),
                    // 3. Verified at: Time
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('Verified at:', style: TextStyle(fontSize: 13, color: Color(0xFF64748B))),
                        Text(
                          verifiedTime,
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFF1E293B),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.primary,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  padding: const EdgeInsets.symmetric(vertical: 10),
                ),
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('OK', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // Direct Hardware Connection Check
  Future<void> _pingGateDevice(Map gate) async {
    final gateId = gate['id'] is int ? gate['id'] as int : int.tryParse(gate['id']?.toString() ?? '') ?? 0;
    if (gateId == 0 || _pingingGateIds.contains(gateId)) return;
    final lcNumber = gate['lcNumber'] ?? 'LC Gate';

    setState(() => _pingingGateIds.add(gateId));
    try {
      final res = await http.post(
        Uri.parse('$baseUrl/lcgate/$gateId/health-check'),
        headers: {
          'Authorization': 'Bearer $_token',
          'Content-Type': 'application/json',
        },
      ).timeout(const Duration(seconds: 10));

      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (mounted) {
          final isOnline = data['isOnline'] == true;
          final currentStatus = (data['currentStatus'] ?? (gate['status'] ?? '')).toString();
          final dt = DateTime.tryParse(data['verifiedAt'] ?? '')?.toUtc().add(const Duration(hours: 5, minutes: 30)) ??
              DateTime.now().toUtc().add(const Duration(hours: 5, minutes: 30));
          final hourStr = dt.hour.toString().padLeft(2, '0');
          final minStr = dt.minute.toString().padLeft(2, '0');
          final verifiedTime = '$hourStr:$minStr IST';

          _showConnectionResultDialog(
            context: context,
            lcNumber: lcNumber,
            isOnline: isOnline,
            currentStatus: currentStatus,
            verifiedTime: verifiedTime,
          );

          _fetchGateTelemetry(gateId);
          _refreshSelectedGate(gateId);
        }
      } else {
        if (mounted) {
          final dt = DateTime.now().toUtc().add(const Duration(hours: 5, minutes: 30));
          final hourStr = dt.hour.toString().padLeft(2, '0');
          final minStr = dt.minute.toString().padLeft(2, '0');
          _showConnectionResultDialog(
            context: context,
            lcNumber: lcNumber,
            isOnline: false,
            currentStatus: (gate['status'] ?? '').toString(),
            verifiedTime: '$hourStr:$minStr IST',
          );
        }
      }
    } catch (e) {
      if (mounted) {
        final dt = DateTime.now().toUtc().add(const Duration(hours: 5, minutes: 30));
        final hourStr = dt.hour.toString().padLeft(2, '0');
        final minStr = dt.minute.toString().padLeft(2, '0');
        _showConnectionResultDialog(
          context: context,
          lcNumber: lcNumber,
          isOnline: false,
          currentStatus: '',
          verifiedTime: '$hourStr:$minStr IST',
        );
      }
    } finally {
      if (mounted) setState(() => _pingingGateIds.remove(gateId));
    }
  }

    // Modernized Cluster Card with Primary Gate Status Focus (No Coordinates)
  Widget _buildClusterCard(Map<String, dynamic> gate) {
    final masters = gate['masters'] as List?;
    final int rawMastersCount = (gate['mastersCount'] as int?) ?? (masters?.length ?? 0);
    final bool hasMaster = (gate['hasMaster'] as bool?) ?? (rawMastersCount > 0);
    final masterCount = rawMastersCount;
    int slaveCount = 0;
    bool isSolar = false;
    if (masters != null) {
      for (final m in masters) {
        if (m is Map) {
          if (m['powerSource'] == 'SOLAR') isSolar = true;
          final children = m['childDevices'] as List?;
          if (children != null) slaveCount += children.length;
        }
      }
    }
    final deviceRegistries = (gate['deviceRegistries'] as List?) ?? [];
    final bool hasHardware = hasMaster && (
      deviceRegistries.any((d) => d is Map && d['masterId'] != null) ||
      (masters != null && masters.any((m) => m is Map && (
        (m['deviceRegistries'] as List?)?.isNotEmpty == true ||
        (m['awsThingName'] != null && m['awsThingName'].toString().isNotEmpty) ||
        (m['serialNumber'] != null && !m['serialNumber'].toString().contains('(Virtual Master)') && m['isVirtual'] == false)
      )))
    );

    final gateStatus = _getGateStatus(gate);
    final isGateOpen = gateStatus == 'OPEN';
    final isGateClosed = gateStatus == 'CLOSED';
    final isNoTelemetry = gateStatus == 'NO_TELEMETRY';
    final isUnconfigured = !hasMaster || !hasHardware || gateStatus == 'UNCONFIGURED';

    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFE2E8F0)),
        boxShadow: const [
          BoxShadow(color: Color(0x06000000), offset: Offset(0, 1), blurRadius: 3),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Top Row: Gate Title + Status / Power Pills
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Text(
                        gate['lcNumber'] ?? 'LC Gate',
                        style: const TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w800,
                          color: Color(0xFF0F172A),
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (hasHardware) ...[
                          _buildConnectivityBadge(
                            deviceStatus: gate['deviceStatus']?.toString(),
                            isOnline: gate['isOnline'] == true,
                            onlineMastersCount: gate['onlineMastersCount'] as int?,
                            hardwareMastersCount: gate['hardwareMastersCount'] as int?,
                          ),
                          const SizedBox(width: 6),
                        ],
                        if (hasMaster)
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                            decoration: BoxDecoration(
                              color: isSolar ? const Color(0xFFFEF3C7) : const Color(0xFFDBEAFE),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  isSolar ? Icons.wb_sunny_outlined : Icons.bolt,
                                  size: 11,
                                  color: isSolar ? const Color(0xFFD97706) : const Color(0xFF2563EB),
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  isSolar ? 'Solar' : 'Direct',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                    color: isSolar ? const Color(0xFFD97706) : const Color(0xFF2563EB),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
                if (gate['name'] != null && gate['name'] != gate['lcNumber'] && gate['name'] != gate['locationName']) ...[
                  const SizedBox(height: 2),
                  Text(
                    gate['name'],
                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Color(0xFF64748B)),
                  ),
                ],
                const SizedBox(height: 3),

                // Zone, Division & Station (Clean, NO GPS Coordinates)
                Builder(
                  builder: (context) {
                    final stName = gate['station'] != null
                        ? (gate['station']['name'] ?? gate['station']['code'])
                        : gate['stationName'];
                    return Row(
                      children: [
                        const Icon(Icons.train_outlined, size: 12, color: Color(0xFF64748B)),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            '${gate['zone'] ?? '—'} • ${gate['division'] ?? '—'}${stName != null ? " • $stName" : ""}',
                            style: const TextStyle(fontSize: 12, color: Color(0xFF64748B)),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 8),

                // PRIMARY GATE STATUS: Strictly UNCONFIGURED, WAITING FOR STATUS, OPEN, or CLOSED
                if (isUnconfigured || isNoTelemetry)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF1F5F9),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: const Color(0xFFCBD5E1)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 7,
                          height: 7,
                          decoration: const BoxDecoration(
                            color: Color(0xFF64748B),
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          isUnconfigured ? 'UNCONFIGURED' : 'WAITING FOR STATUS',
                          style: const TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w800,
                            color: Color(0xFF475569),
                            letterSpacing: 0.5,
                          ),
                        ),
                      ],
                    ),
                  )
                else
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: isGateOpen ? const Color(0xFFFEE2E2) : const Color(0xFFDCFCE7),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: isGateOpen ? const Color(0xFFFCA5A5) : const Color(0xFF86EFAC)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            color: isGateOpen ? const Color(0xFFB91C1C) : const Color(0xFF15803D),
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          isGateOpen ? 'OPENED' : (isGateClosed ? 'CLOSE' : gateStatus),
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w800,
                            color: isGateOpen ? const Color(0xFFB91C1C) : const Color(0xFF15803D),
                            letterSpacing: 0.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                const SizedBox(height: 8),

                // Secondary Details: Device Summary in a single minimal line
                Row(
                  children: [
                    const Icon(Icons.developer_board_outlined, size: 12, color: Color(0xFF64748B)),
                    const SizedBox(width: 4),
                    Text(
                      '$masterCount Master Unit${masterCount == 1 ? "" : "s"} • $slaveCount Slave Sensor${slaveCount == 1 ? "" : "s"}',
                      style: const TextStyle(fontSize: 11, color: Color(0xFF64748B), fontWeight: FontWeight.w500),
                    ),
                  ],
                ),
              ],
            ),
          ),

          // Action Buttons Footer
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: const BoxDecoration(
              color: Color(0xFFF8FAFC),
              border: Border(top: BorderSide(color: Color(0xFFE2E8F0))),
              borderRadius: BorderRadius.only(
                bottomLeft: Radius.circular(12),
                bottomRight: Radius.circular(12),
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      side: const BorderSide(color: Color(0xFFCBD5E1)),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                    ),
                    icon: const Icon(Icons.info_outline, size: 14, color: Color(0xFF0F172A)),
                    label: const Text('About / View', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Color(0xFF0F172A))),
                    onPressed: () => _openClusterDetail(gate, 'about'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.primary,
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                    ),
                    icon: const Icon(Icons.history_rounded, size: 14, color: Colors.white),
                    label: const Text('Gate Records', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Colors.white)),
                    onPressed: () => _openClusterDetail(gate, 'telemetry'),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ==========================================================
  // CLUSTER DRILLDOWN (DETAIL VIEW)ER DRILLDOWN (DETAIL VIEW)
  // ==========================================================
  Widget _buildDetailView() {
    final gate = _selectedGate!;
    final masters = gate['masters'] as List?;
    final isSolar = masters?.any((m) => m is Map && m['powerSource'] == 'SOLAR') ?? false;
    final lat = gate['latitude'];
    final lng = gate['longitude'];
    final scopeGroups = gate['scopeGroups'] as List?;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Back Button & Header Quick Actions
        Wrap(
          spacing: 8,
          runSpacing: 6,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            TextButton.icon(
              style: TextButton.styleFrom(padding: EdgeInsets.zero, visualDensity: VisualDensity.compact),
              onPressed: () {
                _disconnectTelemetryWs();
                setState(() {
                  _viewMode = 'folder';
                  _selectedGate = null;
                });
              },
              icon: const Icon(Icons.arrow_back, size: 16),
              label: const Text('Back', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                InkWell(
                  onTap: _isGateDetailRefreshing
                      ? null
                      : () {
                          final gId = gate['id'];
                          final idNum = gId is int ? gId : int.tryParse(gId?.toString() ?? '') ?? 0;
                          if (idNum > 0) {
                            _refreshSelectedGate(idNum, showToast: true);
                          }
                        },
                  borderRadius: BorderRadius.circular(6),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF1F5F9),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: const Color(0xFFCBD5E1)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _isGateDetailRefreshing
                            ? const SizedBox(
                                width: 11,
                                height: 11,
                                child: CircularProgressIndicator(strokeWidth: 1.5, color: Color(0xFF475569)),
                              )
                            : const Icon(Icons.refresh, size: 12, color: Color(0xFF475569)),
                        const SizedBox(width: 4),
                        const Text('Refresh', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Color(0xFF475569))),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                if (masters != null && masters.isNotEmpty) ...[
                  Builder(
                    builder: (context) {
                      final gId = gate['id'];
                      final idNum = gId is int ? gId : int.tryParse(gId?.toString() ?? '') ?? 0;
                      final isPinging = idNum > 0 && _pingingGateIds.contains(idNum);
                      return InkWell(
                        onTap: isPinging ? null : () => _pingGateDevice(gate),
                        borderRadius: BorderRadius.circular(6),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          decoration: BoxDecoration(
                            color: const Color(0xFFEFF6FF),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(color: const Color(0xFFBFDBFE)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              isPinging
                                  ? const SizedBox(
                                      width: 11,
                                      height: 11,
                                      child: CircularProgressIndicator(strokeWidth: 1.5, color: Color(0xFF1D4ED8)),
                                    )
                                  : const Icon(Icons.wifi_tethering, size: 12, color: Color(0xFF1D4ED8)),
                              const SizedBox(width: 4),
                              Text(
                                isPinging ? 'Checking...' : 'Check Connection',
                                style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Color(0xFF1D4ED8)),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: isSolar ? const Color(0xFFFEF3C7) : const Color(0xFFDBEAFE),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          isSolar ? Icons.wb_sunny_outlined : Icons.bolt,
                          size: 11,
                          color: isSolar ? const Color(0xFFD97706) : const Color(0xFF2563EB),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          isSolar ? 'Solar Powered' : 'Direct AC',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                            color: isSolar ? const Color(0xFFD97706) : const Color(0xFF2563EB),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ],
        ),
        const SizedBox(height: 10),

        // Detail Header Card
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: const Color(0xFFE2E8F0)),
            boxShadow: const [
              BoxShadow(color: Color(0x06000000), offset: Offset(0, 1), blurRadius: 2),
            ],
          ),
          child: Builder(
            builder: (context) {
              final lcNum = (gate['lcNumber'] ?? 'LC Gate').toString().trim();
              final locName = (gate['locationName'] ?? gate['name'] ?? '').toString().trim();
              final stName = gate['station'] != null
                  ? '${gate['station']['name']} (${gate['station']['code']})'
                  : (gate['stationName']?.toString().trim() ?? '');
              final zoneStr = (gate['zone'] ?? '—').toString().trim();
              final divStr = (gate['division'] ?? '—').toString().trim();
              final latNum = lat is num ? lat : num.tryParse(lat?.toString() ?? '');
              final lngNum = lng is num ? lng : num.tryParse(lng?.toString() ?? '');

              Widget metaChip(IconData icon, String label, String value) {
                return Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF8FAFC),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: const Color(0xFFE2E8F0)),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(icon, size: 13, color: const Color(0xFF64748B)),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          '$label: $value',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFF334155),
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              }

              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    lcNum,
                    style: const TextStyle(
                      fontSize: 19,
                      fontWeight: FontWeight.w800,
                      color: Color(0xFF0F172A),
                    ),
                  ),
                  if (locName.isNotEmpty && locName != lcNum) ...[
                    const SizedBox(height: 3),
                    Text(
                      locName,
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF475569),
                      ),
                    ),
                  ],
                  const Divider(height: 18, color: Color(0xFFF1F5F9)),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      metaChip(Icons.public_outlined, 'Zone', zoneStr.isNotEmpty ? zoneStr : '—'),
                      metaChip(Icons.account_tree_outlined, 'Division', divStr.isNotEmpty ? divStr : '—'),
                      if (stName.isNotEmpty) metaChip(Icons.train_outlined, 'Station', stName),
                    ],
                  ),
                  const SizedBox(height: 10),
                  if (latNum != null && lngNum != null)
                    InkWell(
                      onTap: () {
                        Clipboard.setData(ClipboardData(text: '$latNum, $lngNum'));
                        AppFeedback.showSuccess(context, 'Coordinates copied: $latNum, $lngNum');
                      },
                      borderRadius: BorderRadius.circular(8),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF0F9FF),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: const Color(0xFFBAE6FD)),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.location_on, size: 14, color: Color(0xFFEF4444)),
                            const SizedBox(width: 6),
                            Text(
                              'GPS: ${latNum.toStringAsFixed(5)}, ${lngNum.toStringAsFixed(5)}',
                              style: const TextStyle(
                                fontSize: 12,
                                color: Color(0xFF0284C7),
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(width: 6),
                            const Icon(Icons.copy, size: 12, color: Color(0xFF0284C7)),
                          ],
                        ),
                      ),
                    )
                  else
                    const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.location_off_outlined, size: 13, color: Color(0xFF94A3B8)),
                        SizedBox(width: 5),
                        Text(
                          'GPS: Not Specified',
                          style: TextStyle(fontSize: 12, color: Color(0xFF94A3B8), fontWeight: FontWeight.w500),
                        ),
                      ],
                    ),

                  // Scope Group badges
                  if (scopeGroups != null && scopeGroups.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: scopeGroups.map((sg) {
                        final sgName = sg['scopeGroup']?['name'] ?? 'Assigned Scope Group';
                        return Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: const Color(0xFFEFF6FF),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(color: const Color(0xFFBFDBFE)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(Icons.layers_outlined, size: 11, color: Color(0xFF1D4ED8)),
                              const SizedBox(width: 4),
                              Text(sgName, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Color(0xFF1D4ED8))),
                            ],
                          ),
                        );
                      }).toList(),
                    ),
                  ],
                ],
              );
            },
          ),
        ),
        const SizedBox(height: 14),

        // Detail Tabs Switcher: About Cluster vs Live Telemetry & Inspect
        Container(
          decoration: BoxDecoration(
            color: const Color(0xFFE2E8F0),
            borderRadius: BorderRadius.circular(8),
          ),
          padding: const EdgeInsets.all(3),
          child: Row(
            children: [
              Expanded(
                child: InkWell(
                  onTap: () {
                    _disconnectTelemetryWs();
                    setState(() => _clusterTab = 'about');
                  },
                  borderRadius: BorderRadius.circular(6),
                  child: Container(
                    padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: _clusterTab == 'about' ? Colors.white : Colors.transparent,
                      borderRadius: BorderRadius.circular(6),
                      boxShadow: _clusterTab == 'about'
                          ? const [BoxShadow(color: Color(0x0A000000), offset: Offset(0, 1), blurRadius: 2)]
                          : null,
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.info_outline, size: 14, color: _clusterTab == 'about' ? AppColors.primary : const Color(0xFF64748B)),
                        const SizedBox(width: 5),
                        Flexible(
                          child: Text(
                            'About LC Gate',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              color: _clusterTab == 'about' ? AppColors.primary : const Color(0xFF64748B),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              Expanded(
                child: InkWell(
                  onTap: () {
                    setState(() => _clusterTab = 'telemetry');
                    final gateId = gate['id'];
                    final idNum = gateId is int ? gateId : int.tryParse(gateId?.toString() ?? '') ?? 0;
                    if (idNum > 0) {
                      _connectTelemetryWs(idNum);
                    }
                  },
                  borderRadius: BorderRadius.circular(6),
                  child: Container(
                    padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: _clusterTab == 'telemetry' ? Colors.white : Colors.transparent,
                      borderRadius: BorderRadius.circular(6),
                      boxShadow: _clusterTab == 'telemetry'
                          ? const [BoxShadow(color: Color(0x0A000000), offset: Offset(0, 1), blurRadius: 2)]
                          : null,
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.history_rounded, size: 14, color: _clusterTab == 'telemetry' ? AppColors.primary : const Color(0xFF64748B)),
                        const SizedBox(width: 5),
                        Flexible(
                          child: Text(
                            'Operational Records',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              color: _clusterTab == 'telemetry' ? AppColors.primary : const Color(0xFF64748B),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),

        // Tab Content
        if (_clusterTab == 'about')
          _buildAboutTab(gate, isSolar, lat, lng)
        else
          _buildOperationalHistoryTab(gate),
      ],
    );
  }

  // ==========================================================
  // TAB 1: ABOUT CLUSTER & DEVICE-WISE HARDWARE EVIDENCE CONSOLE
  // ==========================================================
  Widget _buildAboutTab(Map<String, dynamic> gate, bool isSolar, dynamic lat, dynamic lng) {
    final masters = (gate['masters'] as List?) ?? [];
    int slaveCount = 0;
    for (final m in masters) {
      if (m is Map) {
        final children = m['childDevices'] as List?;
        if (children != null) slaveCount += children.length;
      }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. Geographical Location Card (Clean & Compact)
        _buildSectionCard(
          title: 'Geographical Location',
          icon: Icons.location_on_outlined,
          iconColor: const Color(0xFFEF4444),
          children: [
            _buildFieldRow('LC Gate Number', gate['lcNumber'] ?? 'N/A'),
            _buildFieldRow('Railway Zone', gate['zone'] ?? '—'),
            _buildFieldRow('Railway Division', gate['division'] ?? '—'),
            _buildFieldRow('Location / Station', gate['name'] ?? gate['locationName'] ?? 'N/A'),
            _buildFieldRow(
              'GPS Geotag',
              lat != null && lng != null ? '${(lat as num).toStringAsFixed(5)}, ${(lng as num).toStringAsFixed(5)}' : 'Not Specified',
            ),
          ],
        ),
        const SizedBox(height: 14),

        // 2. Hardware Configuration Card (Compact)
        _buildSectionCard(
          title: 'Hardware Configuration',
          icon: Icons.memory,
          iconColor: AppColors.primary,
          children: [
            _buildFieldRow('Primary Power', masters.isNotEmpty ? (isSolar ? 'Solar Powered' : 'Direct AC Mains') : 'Not Configured'),
            _buildFieldRow('Configured Masters', '${masters.length} Gateway Unit(s)'),
            _buildFieldRow('Connected Slave Sensors', '$slaveCount Device(s)'),
            _buildFieldRow('System Status', masters.isNotEmpty ? 'Configured (Active)' : 'Unconfigured (No Master)'),
          ],
        ),
        const SizedBox(height: 18),

        // 3. Unified Configured Hardware & Installation Evidence Console
        const Padding(
          padding: EdgeInsets.only(left: 2, bottom: 6),
          child: Text(
            'Configured Hardware & Installation Evidence',
            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: Color(0xFF0F172A)),
          ),
        ),
        const SizedBox(height: 8),

        if (masters.isEmpty)
          _buildEmptyCard(
            icon: Icons.memory,
            title: 'No Master Devices Configured',
            message: 'This LC Gate currently does not have master hardware units configured.',
          )
        else
          ListView.separated(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: masters.length,
            separatorBuilder: (context, index) => const SizedBox(height: 12),
            itemBuilder: (context, mIdx) {
              final rawMaster = masters[mIdx];
              if (rawMaster is! Map) return const SizedBox.shrink();
              final master = Map<String, dynamic>.from(rawMaster);
              final childDevices = (master['childDevices'] as List?) ?? [];
              final isMasterExpanded = _expandedMasterIndex == mIdx;
              final masterSerial = (master['serialNumber'] ?? '').toString();
              final masterDevices = (master['deviceRegistries'] as List?) ?? [];
              final gateDevices = (gate['deviceRegistries'] as List?) ?? [];
              final matchingGateDev = gateDevices.firstWhere(
                (d) => d is Map && (
                  (d['masterId'] != null && d['masterId'] == master['id']) ||
                  (d['thingName'] != null && d['thingName'] == master['serialNumber']) ||
                  (d['thingName'] != null && master['awsThingName'] != null && d['thingName'] == master['awsThingName'])
                ),
                orElse: () => null,
              );
              final hasHardware = masterDevices.isNotEmpty || matchingGateDev != null || (master['awsThingName'] != null && master['isVirtual'] == false);
              final isVirtual = masterSerial.contains('(Virtual Master)') || !hasHardware;

              // Extract component-wise evidence photos uploaded during setup
              final masterEv = _findDeviceEvidence(master, 'MASTER');
              final simEv = _findDeviceEvidence(master, 'SIM_CARD', null, null, gate);
              final powerEv = _findDeviceEvidence(master, 'POWER_SOURCE');

              return Container(
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: const Color(0xFFE2E8F0)),
                  boxShadow: const [
                    BoxShadow(color: Color(0x06000000), offset: Offset(0, 1), blurRadius: 2),
                  ],
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Master Header Accordion Bar (Expandable/Collapsible once at a time)
                    InkWell(
                      onTap: () {
                        setState(() {
                          _expandedMasterIndex = isMasterExpanded ? null : mIdx;
                        });
                      },
                      borderRadius: BorderRadius.circular(12),
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Row(
                          children: [
                            Container(
                              width: 36,
                              height: 36,
                              decoration: BoxDecoration(
                                color: const Color(0xFFE0F2FE),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: const Icon(Icons.memory, color: Color(0xFF0369A1), size: 20),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          'Master Unit ${master['masterSequence']}: ${masterSerial.replaceAll(RegExp(r'^#+'), '')}',
                                          style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                        decoration: BoxDecoration(
                                          color: isVirtual ? const Color(0xFFFEF3C7) : const Color(0xFFDCFCE7),
                                          borderRadius: BorderRadius.circular(10),
                                          border: Border.all(
                                            color: isVirtual ? const Color(0xFFFDE68A) : const Color(0xFF86EFAC),
                                          ),
                                        ),
                                        child: Text(
                                          isVirtual ? 'VIRTUAL' : 'LINKED',
                                          style: TextStyle(
                                            fontSize: 9.5,
                                            fontWeight: FontWeight.bold,
                                            color: isVirtual ? const Color(0xFFD97706) : const Color(0xFF15803D),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  Text(
                                    master['powerSource'] == 'SOLAR' ? 'Solar Powered' : 'Direct AC Power',
                                    style: const TextStyle(fontSize: 11, color: Color(0xFF64748B)),
                                  ),
                                ],
                              ),
                            ),
                            Icon(
                              isMasterExpanded ? Icons.expand_less : Icons.expand_more,
                              color: const Color(0xFF64748B),
                            ),
                          ],
                        ),
                      ),
                    ),

                    if (isMasterExpanded) ...[
                      const Divider(height: 1, color: Color(0xFFF1F5F9)),
                      Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            // Component 1: Master Unit & Its Uploaded Evidence Photo
                            _buildDeviceEvidenceCard(
                              title: 'Master Unit',
                              subtitle: 'Serial: ${master['serialNumber']}',
                              icon: Icons.memory,
                              iconColor: const Color(0xFF0284C7),
                              evidence: masterEv,
                              gate: gate,
                              masterSeq: master['masterSequence'],
                              emptyLabel: 'No installation photo uploaded for Master unit.',
                            ),
                            const SizedBox(height: 10),

                            // Component 1.5: Installed SIM Card Evidence Photo
                            _buildDeviceEvidenceCard(
                              title: 'Installed SIM Card',
                              subtitle: 'Cellular SIM & ICCID Proof',
                              icon: Icons.sim_card_outlined,
                              iconColor: const Color(0xFF0D9488),
                              evidence: simEv,
                              gate: gate,
                              masterSeq: master['masterSequence'],
                              emptyLabel: 'No installation photo uploaded for SIM card.',
                            ),
                            const SizedBox(height: 10),

                            // Component 2: Power Source & Its Uploaded Evidence Photo
                            _buildDeviceEvidenceCard(
                              title: master['powerSource'] == 'SOLAR' ? 'Solar Power Source' : 'Direct AC Power Source',
                              subtitle: master['powerSource'] == 'SOLAR' ? 'Solar Panels & Battery System' : 'Direct Grid AC Power Supply',
                              icon: master['powerSource'] == 'SOLAR' ? Icons.wb_sunny_outlined : Icons.bolt,
                              iconColor: master['powerSource'] == 'SOLAR' ? const Color(0xFFD97706) : const Color(0xFF2563EB),
                              evidence: powerEv,
                              gate: gate,
                              masterSeq: master['masterSequence'],
                              emptyLabel: 'No installation photo uploaded for Power source.',
                            ),
                            const SizedBox(height: 12),

                            // Component 3: Connected Slave Devices & Their Uploaded Evidence Photos
                            Container(
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: const Color(0xFFF8FAFC),
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(color: const Color(0xFFE2E8F0)),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      const Icon(Icons.power_outlined, size: 14, color: Color(0xFF0284C7)),
                                      const SizedBox(width: 4),
                                      Text(
                                        'Connected Slave Devices (${childDevices.length})',
                                        style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold, color: Color(0xFF475569)),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 8),

                                  if (childDevices.isEmpty)
                                    const Padding(
                                      padding: EdgeInsets.symmetric(vertical: 4),
                                      child: Text('No slave devices configured for this master.', style: TextStyle(fontSize: 11, color: Color(0xFF94A3B8))),
                                    )
                                  else
                                    ListView.separated(
                                      shrinkWrap: true,
                                      physics: const NeverScrollableScrollPhysics(),
                                      itemCount: childDevices.length,
                                      separatorBuilder: (context, index) => const SizedBox(height: 8),
                                      itemBuilder: (context, cIdx) {
                                        final rawChild = childDevices[cIdx];
                                        if (rawChild is! Map) return const SizedBox.shrink();
                                        final child = Map<String, dynamic>.from(rawChild);
                                        final childId = child['id'] is int ? child['id'] as int : int.tryParse(child['id']?.toString() ?? '');
                                        final childEv = _findDeviceEvidence(master, child['type']?.toString() ?? '', childId, null, gate);
                                        final isSlaveExpanded = _expandedSlaveId == child['id'];

                                        final cType = child['type']?.toString() ?? 'LIMIT_SWITCH';
                                        final cSerial = child['serialNumber']?.toString() ?? 'Slave Device';
                                        String slaveName;
                                        String slaveLetter;
                                        switch (cType) {
                                          case 'LIMIT_SWITCH':
                                            slaveName = 'Limit Switch';
                                            slaveLetter = 'A';
                                            break;
                                          case 'HALL_EFFECT':
                                            slaveName = 'Hall Effect Sensor';
                                            slaveLetter = 'B';
                                            break;
                                          case 'TILT_SENSOR':
                                            slaveName = 'Tilt Sensor';
                                            slaveLetter = 'C';
                                            break;
                                          case 'DEVICE_1':
                                            slaveName = 'Limit Switch & Hall Effect';
                                            slaveLetter = 'A';
                                            break;
                                          case 'DEVICE_2':
                                            slaveName = 'Tilt Sensor';
                                            slaveLetter = 'B';
                                            break;
                                          default:
                                            slaveName = cType.replaceAll('_', ' ');
                                            slaveLetter = 'A';
                                        }
                                        final cleanSlaveSerial = cSerial.replaceAll(RegExp(r'^#+'), '');
                                        final slaveTitle = '$slaveName ($cleanSlaveSerial)';

                                        return Container(
                                          decoration: BoxDecoration(
                                            color: Colors.white,
                                            borderRadius: BorderRadius.circular(6),
                                            border: Border.all(color: const Color(0xFFE2E8F0)),
                                          ),
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.stretch,
                                            children: [
                                              // Slave Accordion Row
                                              InkWell(
                                                onTap: () {
                                                  setState(() {
                                                    _expandedSlaveId = isSlaveExpanded ? null : child['id'];
                                                  });
                                                },
                                                borderRadius: BorderRadius.circular(6),
                                                child: Padding(
                                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                                                  child: Row(
                                                    children: [
                                                      Expanded(
                                                        child: Column(
                                                          crossAxisAlignment: CrossAxisAlignment.start,
                                                          children: [
                                                            Row(
                                                              children: [
                                                                Expanded(
                                                                  child: Text(
                                                                    slaveName,
                                                                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
                                                                    overflow: TextOverflow.ellipsis,
                                                                  ),
                                                                ),
                                                                Container(
                                                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                                                                  decoration: BoxDecoration(
                                                                    color: const Color(0xFFEFF6FF),
                                                                    borderRadius: BorderRadius.circular(4),
                                                                    border: Border.all(color: const Color(0xFFBFDBFE)),
                                                                  ),
                                                                  child: Text(
                                                                    'TYPE $slaveLetter',
                                                                    style: const TextStyle(fontSize: 9, fontWeight: FontWeight.bold, color: Color(0xFF2563EB)),
                                                                  ),
                                                                ),
                                                              ],
                                                            ),
                                                            const SizedBox(height: 2),
                                                            Text(
                                                              'Serial: $cleanSlaveSerial',
                                                              style: const TextStyle(fontSize: 10.5, color: Color(0xFF64748B)),
                                                            ),
                                                          ],
                                                        ),
                                                      ),
                                                      const SizedBox(width: 8),
                                                      Icon(
                                                        isSlaveExpanded ? Icons.expand_less : Icons.expand_more,
                                                        size: 18,
                                                        color: const Color(0xFF64748B),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              ),

                                              // Slave Photo Details when Expanded
                                              if (isSlaveExpanded) ...[
                                                const Divider(height: 1, color: Color(0xFFF1F5F9)),
                                                Padding(
                                                  padding: const EdgeInsets.all(8),
                                                  child: _buildPhotoThumbnailRow(
                                                    evidence: childEv,
                                                    gate: gate,
                                                    itemTitle: slaveTitle,
                                                    masterSeq: master['masterSequence'],
                                                    deviceSeq: child['deviceSequence'],
                                                    emptyMessage: 'No installation photo uploaded for $slaveName ($cSerial).',
                                                  ),
                                                ),
                                              ],
                                            ],
                                          ),
                                        );
                                      },
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              );
            },
          ),
      ],
    );
  }

  // Component Evidence Card Builder (View Only)
  Widget _buildDeviceEvidenceCard({
    required String title,
    required String subtitle,
    required IconData icon,
    required Color iconColor,
    required Map<String, dynamic>? evidence,
    required Map<String, dynamic> gate,
    required int? masterSeq,
    required String emptyLabel,
  }) {
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 14, color: iconColor),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(subtitle, style: const TextStyle(fontSize: 10, color: Color(0xFF64748B))),
          const SizedBox(height: 8),
          _buildPhotoThumbnailRow(
            evidence: evidence,
            gate: gate,
            itemTitle: title,
            masterSeq: masterSeq,
            emptyMessage: emptyLabel,
          ),
        ],
      ),
    );
  }

  // Photo Thumbnail Row with High Quality Full Photo Modal (View Only)
  Widget _buildPhotoThumbnailRow({
    required Map<String, dynamic>? evidence,
    required Map<String, dynamic> gate,
    required String itemTitle,
    int? masterSeq,
    int? deviceSeq,
    required String emptyMessage,
  }) {
    if (evidence == null) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: const Color(0xFFE2E8F0)),
        ),
        child: Row(
          children: [
            const Icon(Icons.photo_camera_back_outlined, size: 16, color: Color(0xFF94A3B8)),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                emptyMessage,
                style: const TextStyle(fontSize: 11, color: Color(0xFF64748B)),
              ),
            ),
          ],
        ),
      );
    }

    final imgUrl = getFullImageUrl(evidence['imageUrl']?.toString());
    final lat = evidence['latitude'];
    final lng = evidence['longitude'];

    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Row(
        children: [
          InkWell(
            onTap: () => _showEvidenceDialog(
              gate: gate,
              evidence: evidence,
              itemTitle: itemTitle,
              masterSeq: masterSeq,
              deviceSeq: deviceSeq,
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: SizedBox(
                width: 48,
                height: 48,
                child: Image.network(
                  imgUrl,
                  fit: BoxFit.cover,
                  errorBuilder: (context, error, stackTrace) => Container(
                    color: Colors.grey.shade200,
                    child: const Icon(Icons.broken_image, color: Colors.grey, size: 18),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  lat != null && lng != null
                      ? 'GPS: ${(lat as num).toStringAsFixed(4)}, ${(lng as num).toStringAsFixed(4)}'
                      : 'Site Photo Attached',
                  style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
                ),
                Text(
                  evidence['createdAt'] != null
                      ? 'Recorded: ${_formatDateTime(evidence['createdAt'])}'
                      : 'Uploaded at setup • Tap to zoom',
                  style: const TextStyle(fontSize: 9.5, color: Color(0xFF64748B)),
                ),
              ],
            ),
          ),
          OutlinedButton(
            style: OutlinedButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
            ),
            onPressed: () => _showEvidenceDialog(
              gate: gate,
              evidence: evidence,
              itemTitle: itemTitle,
              masterSeq: masterSeq,
              deviceSeq: deviceSeq,
            ),
            child: const Text('View Photo', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  // ==========================================================
  // TAB 2: MINIMALISTIC OPERATIONAL HISTORY & OPEN/CLOSE LOGS
  // ==========================================================
  Widget _buildOperationalHistoryTab(Map<String, dynamic> gate) {
    final gateId = gate['id'] is int ? gate['id'] as int : int.tryParse(gate['id']?.toString() ?? '') ?? 0;
    final masters = (gate['masters'] as List?) ?? [];
    final int rawMastersCount = (gate['mastersCount'] as int?) ?? masters.length;
    final bool hasMaster = (gate['hasMaster'] as bool?) ?? ((_gateTelemetry?['hasMaster'] as bool?) ?? (rawMastersCount > 0));
    final devs = (gate['deviceRegistries'] as List?) ?? [];
    final bool hasHardware = hasMaster && (
      devs.any((d) => d is Map && d['masterId'] != null) ||
      masters.any((m) => m is Map && (
        (m['deviceRegistries'] as List?)?.isNotEmpty == true ||
        (m['awsThingName'] != null && m['awsThingName'].toString().isNotEmpty) ||
        (m['serialNumber'] != null && !m['serialNumber'].toString().contains('(Virtual Master)') && m['isVirtual'] == false)
      ))
    );

    final currentStatus = _gateTelemetry?['currentStatus']?.toString().toUpperCase() ?? '';
    final gateOperationalStatus = _getGateStatus(gate);
    final resolvedTabStatus = (currentStatus == 'OPEN' || currentStatus == 'CLOSED' || currentStatus == 'NO_TELEMETRY' || currentStatus == 'UNCONFIGURED')
        ? currentStatus
        : gateOperationalStatus;
    final isUnconfigured = !hasMaster || !hasHardware || resolvedTabStatus == 'UNCONFIGURED';
    final isNoTelemetry = !isUnconfigured && resolvedTabStatus == 'NO_TELEMETRY';
    final isOpen = !isUnconfigured && !isNoTelemetry && resolvedTabStatus == 'OPEN';

    final isDeviceOnline = hasHardware && (_gateTelemetry?['isDeviceOnline'] == true ||
        _gateTelemetry?['deviceStatus'] == 'ONLINE' ||
        gate['deviceStatus'] == 'ONLINE' ||
        gate['isOnline'] == true);

    final masterSummaries = (_gateTelemetry?['masterSummaries'] as List?) ?? const [];
    final masterStripItems = masterSummaries.isNotEmpty ? masterSummaries : masters;
    final bool isMultiMaster = masterStripItems.length > 1;
    final allOperationalCycles = (_gateTelemetry?['operationalCycles'] as List?) ??
        (gate['events'] as List?) ??
        [];
    final operationalCycles = (isMultiMaster && _selectedMasterFilterId != null)
        ? allOperationalCycles.where((c) {
            if (c is! Map) return false;
            final rawId = c['masterId'];
            return rawId != null && int.tryParse(rawId.toString()) == _selectedMasterFilterId;
          }).toList()
        : allOperationalCycles;

    final lcNumber = (gate['lcNumber'] != null && gate['lcNumber'].toString().trim().isNotEmpty)
        ? gate['lcNumber'].toString().replaceAll(RegExp(r'^#+'), '')
        : ((gate['masterSerialNumber'] != null && gate['masterSerialNumber'] != 'Unassigned')
            ? gate['masterSerialNumber'].toString().replaceAll(RegExp(r'^#+'), '')
            : 'LC-GATE');
    final locationName = gate['name'] ?? gate['locationName'] ?? '';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. Clean Operational Status Header Bar (No technical telemetry jargon)
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: const Color(0xFFE2E8F0)),
            boxShadow: const [
              BoxShadow(color: Color(0x06000000), offset: Offset(0, 1), blurRadius: 2),
            ],
          ),
          child: Row(
            children: [
              // Prominent Gate Status Pill
              Expanded(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
                  decoration: BoxDecoration(
                    color: (isUnconfigured || isNoTelemetry)
                        ? const Color(0xFFF1F5F9)
                        : (isOpen ? const Color(0xFFFEE2E2) : const Color(0xFFDCFCE7)),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: (isUnconfigured || isNoTelemetry)
                          ? const Color(0xFFCBD5E1)
                          : (isOpen ? const Color(0xFFFCA5A5) : const Color(0xFF86EFAC)),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          color: (isUnconfigured || isNoTelemetry)
                              ? const Color(0xFF64748B)
                              : (isOpen ? const Color(0xFFB91C1C) : const Color(0xFF15803D)),
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 7),
                      Flexible(
                        child: Text(
                          isUnconfigured
                              ? 'GATE: UNCONFIGURED'
                              : isNoTelemetry
                                  ? 'GATE: WAITING FOR STATUS'
                                  : (isOpen ? 'GATE: OPEN' : 'GATE: CLOSED'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w800,
                            color: (isUnconfigured || isNoTelemetry)
                                ? const Color(0xFF475569)
                                : (isOpen ? const Color(0xFFB91C1C) : const Color(0xFF15803D)),
                            letterSpacing: 0.4,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (hasHardware) ...[
                const SizedBox(width: 8),
                _buildConnectivityBadge(
                  deviceStatus: (_gateTelemetry?['deviceStatus'] ?? gate['deviceStatus'])?.toString(),
                  isOnline: isDeviceOnline,
                  onlineMastersCount: (_gateTelemetry?['onlineMastersCount'] ?? gate['onlineMastersCount']) as int?,
                  hardwareMastersCount: (_gateTelemetry?['hardwareMastersCount'] ?? gate['hardwareMastersCount']) as int?,
                  horizontalPadding: 10,
                  verticalPadding: 9,
                  fontSize: 11,
                ),
              ],
              const SizedBox(width: 4),

              // Refresh Button
              IconButton(
                onPressed: _loadingTelemetry ? null : () => _fetchGateTelemetry(gateId),
                tooltip: 'Refresh Operations',
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                padding: const EdgeInsets.all(6),
                icon: _loadingTelemetry
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFF0284C7)))
                    : const Icon(Icons.refresh_rounded, size: 20, color: Color(0xFF0284C7)),
              ),
            ],
          ),
        ),
        if (isMultiMaster) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: const Color(0xFFF8FAFC),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: const Color(0xFFE2E8F0)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'MASTER UNITS (${masterStripItems.length})',
                      style: const TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFF475569),
                        letterSpacing: 0.4,
                      ),
                    ),
                    Text(
                      'Tap unit to filter logs',
                      style: TextStyle(fontSize: 10.5, color: Colors.grey.shade600),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    ChoiceChip(
                      label: Text(
                        'All (${allOperationalCycles.length})',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          color: _selectedMasterFilterId == null ? Colors.white : const Color(0xFF334155),
                        ),
                      ),
                      selected: _selectedMasterFilterId == null,
                      selectedColor: AppColors.primary,
                      backgroundColor: Colors.white,
                      side: BorderSide(
                        color: _selectedMasterFilterId == null ? AppColors.primary : const Color(0xFFCBD5E1),
                      ),
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) => setState(() => _selectedMasterFilterId = null),
                    ),
                    ...masterStripItems.asMap().entries.map((entry) {
                      final idx = entry.key;
                      final item = entry.value is Map ? entry.value as Map : <String, dynamic>{};
                      final rawId = item['masterId'] ?? item['id'];
                      final mId = rawId != null ? int.tryParse(rawId.toString()) : null;
                      final seq = item['masterSequence'] ?? (idx + 1);
                      final serial = (item['serialNumber'] ?? 'Master $seq')
                          .toString()
                          .replaceAll(RegExp(r'^#+'), '');
                      final mRegistries = item['deviceRegistries'] as List?;
                      final mHasHw = item['hasHardware'] == true ||
                          item['thingName'] != null ||
                          (mRegistries != null && mRegistries.isNotEmpty);
                      final mOnline = item['isDeviceOnline'] == true || item['deviceStatus'] == 'ONLINE';
                      final mState = (item['currentStatus'] ?? '').toString().toUpperCase();
                      final isSelected = mId != null && _selectedMasterFilterId == mId;
                      final dotColor = !mHasHw
                          ? const Color(0xFF94A3B8)
                          : (mOnline ? const Color(0xFF10B981) : const Color(0xFFEF4444));
                      return ChoiceChip(
                        selected: isSelected,
                        selectedColor: AppColors.primary,
                        backgroundColor: Colors.white,
                        side: BorderSide(
                          color: isSelected ? AppColors.primary : const Color(0xFFCBD5E1),
                        ),
                        visualDensity: VisualDensity.compact,
                        label: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 7,
                              height: 7,
                              decoration: BoxDecoration(
                                color: isSelected ? Colors.white : dotColor,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 5),
                            Text(
                              'M$seq ($serial)',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700,
                                color: isSelected ? Colors.white : const Color(0xFF1E293B),
                              ),
                            ),
                            if (mHasHw && (mState == 'OPEN' || mState == 'CLOSED')) ...[
                              const SizedBox(width: 5),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                decoration: BoxDecoration(
                                  color: isSelected
                                      ? Colors.white.withValues(alpha: 0.2)
                                      : (mState == 'OPEN' ? const Color(0xFFFEE2E2) : const Color(0xFFDCFCE7)),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  mState,
                                  style: TextStyle(
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w800,
                                    color: isSelected
                                        ? Colors.white
                                        : (mState == 'OPEN' ? const Color(0xFFB91C1C) : const Color(0xFF15803D)),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        onSelected: mId == null
                            ? null
                            : (_) => setState(() {
                                  _selectedMasterFilterId = isSelected ? null : mId;
                                }),
                      );
                    }),
                  ],
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 14),

        // 2. Operational History Records Header
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            const Expanded(
              child: Text(
                'Opening & Closing Records',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
              ),
            ),
            const SizedBox(width: 8),
            if (operationalCycles.isNotEmpty)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: const Color(0xFFF1F5F9),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: const Color(0xFFCBD5E1)),
                ),
                child: Text(
                  '${operationalCycles.length} records',
                  style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Color(0xFF334155)),
                ),
              ),
          ],
        ),
        const SizedBox(height: 12),

        // 3. Operational Records List or Empty State
        if (_loadingTelemetry && operationalCycles.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 40),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (operationalCycles.isEmpty)
          _buildEmptyCard(
            icon: Icons.history_toggle_off_rounded,
            title: 'No Operational Records Yet',
            message: 'Gate opening and closing cycles are logged automatically upon boom barrier operation.',
          )
        else
          ListView.separated(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: operationalCycles.length,
            separatorBuilder: (context, index) => const SizedBox(height: 10),
            itemBuilder: (context, index) {
              final raw = operationalCycles[index];
              if (raw is! Map) return const SizedBox.shrink();
              final cycle = Map<String, dynamic>.from(raw);

              final cycleStatus = (cycle['status']?.toString().toUpperCase()) ?? (cycle['closedAt'] == null ? 'OPEN' : '—');
              final isCycleOpen = cycleStatus == 'OPEN' || cycle['closedAt'] == null;

              DateTime? openedAt;
              if (cycle['openedAt'] != null) {
                openedAt = DateTime.tryParse(cycle['openedAt'].toString())?.toLocal();
              }
              DateTime? closedAt;
              if (cycle['closedAt'] != null) {
                closedAt = DateTime.tryParse(cycle['closedAt'].toString())?.toLocal();
              }

              final openedAtStr = _formatLogTime(openedAt);
              final closedAtStr = isCycleOpen ? 'In Progress' : _formatLogTime(closedAt);
              final durationStr = cycle['formattedDuration']?.toString() ??
                  (cycle['durationSeconds'] != null ? '${cycle['durationSeconds']}s' : '—');
              final trainNumber = cycle['trainNumber']?.toString();
              final rawOp = cycle['openedBy']?.toString() ?? cycle['closedBy']?.toString();
              final operatorName = (rawOp != null &&
                      rawOp.trim().isNotEmpty &&
                      !rawOp.contains('AWS IoT') &&
                      !rawOp.toLowerCase().contains('automated'))
                  ? rawOp.trim()
                  : null;

              return Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFE2E8F0)),
                  boxShadow: const [
                    BoxShadow(color: Color(0x04000000), offset: Offset(0, 1), blurRadius: 2),
                  ],
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Header: LC Number & Status Badge
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Expanded(
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Flexible(
                                child: Text(
                                  lcNumber,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w800,
                                    fontSize: 14.5,
                                    color: AppColors.primary,
                                  ),
                                ),
                              ),
                              if (isMultiMaster &&
                                  (raw['masterSerial'] ?? raw['thingName']) != null &&
                                  (raw['masterSerial'] ?? raw['thingName']).toString().trim().isNotEmpty) ...[
                                const SizedBox(width: 6),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFE0E7FF),
                                    borderRadius: BorderRadius.circular(4),
                                    border: Border.all(color: const Color(0xFFC7D2FE)),
                                  ),
                                  child: Text(
                                    (raw['masterSerial'] ?? raw['thingName']).toString().replaceAll(RegExp(r'^#+'), ''),
                                    style: const TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w700,
                                      color: Color(0xFF3730A3),
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                          decoration: BoxDecoration(
                            color: isCycleOpen ? const Color(0xFFFEE2E2) : const Color(0xFFDCFCE7),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: isCycleOpen ? const Color(0xFFFCA5A5) : const Color(0xFF86EFAC),
                            ),
                          ),
                          child: Text(
                            isCycleOpen ? 'OPEN' : cycleStatus,
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.bold,
                              color: isCycleOpen ? const Color(0xFFB91C1C) : const Color(0xFF15803D),
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (locationName.isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Text(
                        locationName,
                        style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
                      ),
                    ],
                    const SizedBox(height: 8),

                    // Timestamps & Duration Row
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'Opened: $openedAtStr',
                          style: const TextStyle(fontSize: 11.5, fontFamily: 'monospace', color: Color(0xFF334155)),
                        ),
                        Text(
                          'Closed: $closedAtStr',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontFamily: 'monospace',
                            color: isCycleOpen ? const Color(0xFFDC2626) : const Color(0xFF334155),
                            fontWeight: isCycleOpen ? FontWeight.bold : FontWeight.normal,
                          ),
                        ),
                        Text(
                          durationStr,
                          style: const TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.bold,
                            color: Color(0xFF0F172A),
                          ),
                        ),
                      ],
                    ),

                    if ((trainNumber != null && trainNumber.isNotEmpty) || (operatorName != null && operatorName.isNotEmpty)) ...[
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          if (trainNumber != null && trainNumber.isNotEmpty) ...[
                            const Icon(Icons.train, size: 12, color: Color(0xFF64748B)),
                            const SizedBox(width: 4),
                            Expanded(
                              child: Text(
                                trainNumber,
                                style: const TextStyle(fontSize: 10.5, color: Color(0xFF64748B), fontStyle: FontStyle.italic),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                          if (operatorName != null && operatorName.isNotEmpty) ...[
                            const SizedBox(width: 8),
                            const Icon(Icons.person_outline, size: 12, color: Color(0xFF64748B)),
                            const SizedBox(width: 3),
                            Text(
                              operatorName,
                              style: const TextStyle(fontSize: 10, color: Color(0xFF64748B)),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ],
                ),
              );
            },
          ),
      ],
    );
  }

  String _formatLogTime(DateTime? dt) {
    if (dt == null) return '—';
    final now = DateTime.now();
    final isToday = dt.year == now.year && dt.month == now.month && dt.day == now.day;
    final timeStr = '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}:${dt.second.toString().padLeft(2, '0')}';
    if (isToday) return timeStr;
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    return '${dt.day.toString().padLeft(2, '0')} ${months[dt.month - 1]} $timeStr';
  }

  // Section Card Builder
  Widget _buildSectionCard({
    required String title,
    required IconData icon,
    required Color iconColor,
    required List<Widget> children,
  }) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFE2E8F0)),
        boxShadow: const [
          BoxShadow(color: Color(0x06000000), offset: Offset(0, 1), blurRadius: 2),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 16, color: iconColor),
              const SizedBox(width: 6),
              Text(title, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: Color(0xFF0F172A))),
            ],
          ),
          const SizedBox(height: 12),
          ...children,
        ],
      ),
    );
  }

  Widget _buildFieldRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: const TextStyle(fontSize: 11, color: Color(0xFF64748B))),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              value,
              textAlign: TextAlign.end,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Color(0xFF0F172A)),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyCard({
    required IconData icon,
    required String title,
    required String message,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 16),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 30, color: const Color(0xFF94A3B8)),
          const SizedBox(height: 8),
          Text(title, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: Color(0xFF1E293B))),
          const SizedBox(height: 4),
          Text(
            message,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 11, color: Color(0xFF64748B), height: 1.3),
          ),
        ],
      ),
    );
  }

  Future<void> _refreshSelectedGate(int gateId, {bool showToast = false}) async {
    try {
      if (showToast && mounted) {
        setState(() => _isGateDetailRefreshing = true);
      }
      final res = await http.get(
        Uri.parse('$baseUrl/lcgate/$gateId?_t=${DateTime.now().millisecondsSinceEpoch}'),
        headers: {
          'Authorization': 'Bearer $_token',
          'Cache-Control': 'no-cache',
          'Pragma': 'no-cache',
        },
      );
      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        final gateData = data is Map ? (data['cluster'] ?? data) : null;
        if (gateData is Map && mounted) {
          setState(() {
            _selectedGate = {
              ...(_selectedGate ?? const <String, dynamic>{}),
              ...Map<String, dynamic>.from(gateData),
            };
            _isGateDetailRefreshing = false;
          });
          if (showToast) {
            AppFeedback.showSuccess(context, 'Gate hardware & evidence refreshed');
          }
        }
      } else {
        if (mounted) setState(() => _isGateDetailRefreshing = false);
      }
    } catch (_) {
      if (mounted) setState(() => _isGateDetailRefreshing = false);
    }
  }

}
