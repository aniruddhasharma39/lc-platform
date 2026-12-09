import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator_platform_interface/geolocator_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:mobile/screens/attendance/shift_attendance_screen.dart';
import 'package:mobile/screens/attendance/supervisor_attendance_screen.dart';
import 'package:mobile/services/offline_attendance_service.dart';

class _SpecResponse {
  final int statusCode;
  final String body;
  _SpecResponse(this.statusCode, this.body);
}

class _SimpleHeaders implements HttpHeaders {
  final Map<String, List<String>> _map = {};
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) => _map[name.toLowerCase()] = [value.toString()];
  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) => _map.putIfAbsent(name.toLowerCase(), () => []).add(value.toString());
  @override
  String? value(String name) => _map[name.toLowerCase()]?.firstOrNull;
  @override
  void forEach(void Function(String name, List<String> values) action) => _map.forEach(action);
  @override
  ContentType? contentType;
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _SimpleHttpResponse extends Stream<List<int>> implements HttpClientResponse {
  final int _status;
  final Uint8List _bytes;
  final _headers = _SimpleHeaders();

  _SimpleHttpResponse(_SpecResponse spec)
      : _status = spec.statusCode,
        _bytes = Uint8List.fromList(utf8.encode(spec.body));

  @override
  int get statusCode => _status;
  @override
  bool get isRedirect => false;
  @override
  bool get persistentConnection => false;
  @override
  List<RedirectInfo> get redirects => const [];
  @override
  String get reasonPhrase => '';
  @override
  int get contentLength => _bytes.length;
  @override
  HttpHeaders get headers => _headers;
  @override
  HttpClientResponseCompressionState get compressionState => HttpClientResponseCompressionState.notCompressed;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      Stream<List<int>>.fromIterable([_bytes]).listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _SimpleHttpRequest implements HttpClientRequest {
  final String _method;
  final Uri _uri;
  final Future<_SpecResponse> Function(String method, Uri uri, String body) _handler;
  final _headers = _SimpleHeaders();
  final _chunks = <int>[];

  _SimpleHttpRequest(this._method, this._uri, this._handler);

  @override
  HttpHeaders get headers => _headers;
  @override
  Uri get uri => _uri;
  @override
  String get method => _method;
  @override
  Encoding encoding = utf8;
  @override
  void add(List<int> data) => _chunks.addAll(data);
  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final c in stream) {
      _chunks.addAll(c);
    }
  }

  @override
  Future<HttpClientResponse> close() async {
    final spec = await _handler(_method, _uri, utf8.decode(_chunks, allowMalformed: true));
    return _SimpleHttpResponse(spec);
  }

  @override
  Future<HttpClientResponse> get done => close();
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _SimpleHttpClient implements HttpClient {
  final Future<_SpecResponse> Function(String method, Uri uri, String body) _handler;
  _SimpleHttpClient(this._handler);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async => _SimpleHttpRequest(method, url, _handler);
  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('GET', url);
  @override
  Future<HttpClientRequest> postUrl(Uri url) => openUrl('POST', url);
  @override
  Future<HttpClientRequest> putUrl(Uri url) => openUrl('PUT', url);
  @override
  void close({bool force = false}) {}
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _MockGeolocator extends GeolocatorPlatform {
  final double lat;
  final double lon;
  final bool mocked;

  _MockGeolocator({this.lat = 25.6000, this.lon = 85.1400, this.mocked = false});

  @override
  Future<bool> isLocationServiceEnabled() async => true;
  @override
  Future<LocationPermission> checkPermission() async => LocationPermission.always;
  @override
  Future<LocationPermission> requestPermission() async => LocationPermission.always;
  @override
  Future<Position> getCurrentPosition({LocationSettings? locationSettings}) async => Position(
        latitude: lat,
        longitude: lon,
        timestamp: DateTime.now(),
        accuracy: 5.0,
        altitude: 0,
        altitudeAccuracy: 0,
        heading: 0,
        headingAccuracy: 0,
        speed: 0,
        speedAccuracy: 0,
        isMocked: mocked,
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('lc_offline_test_');
    SharedPreferences.setMockInitialValues({'token': 'tok-123', 'user': json.encode({'id': 101})});
    await OfflineAttendanceService.instance.resetForTest(
      factory: databaseFactoryFfi,
      dbPath: '${tempDir.path}${Platform.pathSeparator}test.db',
      photoDir: Directory('${tempDir.path}${Platform.pathSeparator}photos'),
    );
    GeolocatorPlatform.instance = _MockGeolocator();
  });

  tearDown(() async {
    await OfflineAttendanceService.instance.resetForTest();
    try {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    } catch (_) {}
  });

  test('OfflineAttendanceService: SQLite persistence, wait-for-reliever retry, auto-delete on sync, and rejection alert', () async {
    final svc = OfflineAttendanceService.instance;
    final photoBytes = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4]);

    // 1. Enqueue offline CHECK_IN
    final punch = await svc.enqueuePunch(
      userId: 101,
      type: 'CHECK_IN',
      gateId: 30,
      gateName: 'LC-30',
      latitude: 25.60,
      longitude: 85.14,
      accuracyMeters: 6.0,
      isMockedLocation: false,
      photoBytes: photoBytes,
    );
    expect(await svc.getPendingCount(101), 1);
    expect(File(punch.photoPath).existsSync(), isTrue);

    // 2. Network down -> punch & photo remain intact in local DB
    await HttpOverrides.runZoned(
      () async {
        final sum = await svc.syncPendingPunches(userId: 101, fallbackToken: 'tok');
        expect(sum.hadNetworkError, isTrue);
        expect(sum.remainingPendingCount, 1);
        expect(File(punch.photoPath).existsSync(), isTrue);
      },
      createHttpClient: (_) => _SimpleHttpClient((_, __, ___) async {
        throw const SocketException('Offline');
      }),
    );

    // 3. Server asks to wait for reliever (retryable: true) -> punch stays & retryCount increments
    await HttpOverrides.runZoned(
      () async {
        final sum = await svc.syncPendingPunches(userId: 101, fallbackToken: 'tok');
        expect(sum.waitingCount, 1);
        expect(sum.remainingPendingCount, 1);
        final rows = await svc.getPendingPunches(101);
        expect(rows.first.retryCount, 1);
        expect(File(punch.photoPath).existsSync(), isTrue);
      },
      createHttpClient: (_) => _SimpleHttpClient((_, uri, __) async {
        if (uri.path.contains('sync-offline')) {
          return _SpecResponse(
            200,
            json.encode({
              'success': true,
              'results': [
                {'success': false, 'retryable': true, 'error': 'WAITING_RELIEVER_SYNC', 'message': 'Waiting for reliever'},
              ],
            }),
          );
        }
        return _SpecResponse(200, '{}');
      }),
    );

    // 4. Server accepts upload -> local DB row + photo file immediately deleted
    await HttpOverrides.runZoned(
      () async {
        final sum = await svc.syncPendingPunches(userId: 101, fallbackToken: 'tok');
        expect(sum.syncedCount, 1);
        expect(sum.remainingPendingCount, 0);
        expect(await svc.getPendingCount(101), 0);
        expect(File(punch.photoPath).existsSync(), isFalse);
      },
      createHttpClient: (_) => _SimpleHttpClient((_, uri, __) async {
        if (uri.path.contains('sync-offline')) {
          return _SpecResponse(
            200,
            json.encode({
              'success': true,
              'results': [
                {'success': true, 'retryable': false, 'attendanceId': 999},
              ],
            }),
          );
        }
        return _SpecResponse(200, '{}');
      }),
    );

    // 5. Server rejects punch permanently -> deleted from queue + recorded in sync_rejections
    final badPunch = await svc.enqueuePunch(
      userId: 101,
      type: 'CHECK_OUT',
      gateId: 30,
      gateName: 'LC-30',
      latitude: 25.60,
      longitude: 85.14,
      isMockedLocation: false,
      photoBytes: photoBytes,
      relieverDescription: 'Handed over to Deepesh',
    );
    await HttpOverrides.runZoned(
      () async {
        final sum = await svc.syncPendingPunches(userId: 101, fallbackToken: 'tok');
        expect(sum.rejectedCount, 1);
        expect(sum.remainingPendingCount, 0);
        expect(File(badPunch.photoPath).existsSync(), isFalse);
        final rejections = await svc.getRejections(101);
        expect(rejections.length, 1);
        expect(rejections.first.errorCode, 'FACE_NOT_MATCHED');
      },
      createHttpClient: (_) => _SimpleHttpClient((_, uri, __) async {
        if (uri.path.contains('sync-offline')) {
          return _SpecResponse(
            200,
            json.encode({
              'success': true,
              'results': [
                {'success': false, 'retryable': false, 'error': 'FACE_NOT_MATCHED', 'message': 'Face did not match profile'},
              ],
            }),
          );
        }
        return _SpecResponse(200, '{}');
      }),
    );
  });

  Future<void> settleAsync(WidgetTester tester) async {
    for (int i = 0; i < 6; i++) {
      await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 80)));
      await tester.pump(const Duration(milliseconds: 400));
    }
  }

  testWidgets('ShiftAttendanceScreen: No Gate Assigned blocks attendance & hides manual fallback', (tester) async {
    await HttpOverrides.runZoned(
      () async {
        await tester.pumpWidget(
          const MaterialApp(
            home: ShiftAttendanceScreen(
              user: {'id': 101, 'fullName': 'Station Master'},
              token: 'tok-123',
            ),
          ),
        );
        await settleAsync(tester);

        expect(find.text('No LC Gate Assigned'), findsOneWidget);
        expect(find.textContaining('Submit Manual Attendance Request'), findsNothing);
        expect(find.textContaining('Mark Gate Check-In'), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
      },
      createHttpClient: (_) => _SimpleHttpClient((_, uri, __) async {
        if (uri.path.contains('/attendance/active-duty')) {
          return _SpecResponse(
            200,
            json.encode({
              'success': true,
              'noGateAssigned': true,
              'gateAssignmentError': 'No LC Gate assigned to your account.',
              'dutyStatus': 'NO_GATE_ASSIGNED',
              'allowedRadius': 150,
              'assignedGates': [],
              'todaySessions': [],
            }),
          );
        }
        return _SpecResponse(200, '{}');
      }),
    );
  });

  testWidgets('ShiftAttendanceScreen: Roster-free Check-In + Today Sessions + Zero Manual Fallback', (tester) async {
    await HttpOverrides.runZoned(
      () async {
        await tester.pumpWidget(
          const MaterialApp(
            home: ShiftAttendanceScreen(
              user: {'id': 101, 'fullName': 'Sanjay Patel'},
              token: 'tok-123',
            ),
          ),
        );
        await settleAsync(tester);

        expect(find.text('Ready for Check-In'), findsOneWidget);
        expect(find.text('150m Gate Geofence Verified'), findsOneWidget);
        expect(find.text('Mark Gate Check-In (Biometric Scan)'), findsOneWidget);
        expect(find.text("Today's Duty Sessions"), findsOneWidget);
        expect(find.textContaining('Submit Manual Attendance Request'), findsNothing);
        expect(find.textContaining('Remote Gate Edge Case Options'), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
      },
      createHttpClient: (_) => _SimpleHttpClient((_, uri, __) async {
        if (uri.path.contains('/attendance/active-duty')) {
          return _SpecResponse(
            200,
            json.encode({
              'success': true,
              'noGateAssigned': false,
              'user': {'id': 101, 'fullName': 'Sanjay Patel', 'isFaceEnrolled': true},
              'roster': null,
              'allowedRadius': 150,
              'dutyStatus': 'PENDING_CHECK_IN',
              'targetLocation': {'type': 'GATE', 'id': 30, 'name': 'LC-30 (Karad)', 'latitude': 25.6000, 'longitude': 85.1400},
              'assignedGates': [{'id': 30, 'name': 'LC-30 (Karad)'}],
              'todaySessions': [
                {
                  'status': 'COMPLETED',
                  'durationMinutes': 125,
                  'checkIn': {'timestamp': DateTime.now().subtract(const Duration(hours: 4)).toIso8601String()},
                  'checkOut': {'timestamp': DateTime.now().subtract(const Duration(hours: 2)).toIso8601String(), 'relieverDescription': 'Handed over to Deepesh'},
                },
              ],
            }),
          );
        }
        return _SpecResponse(200, '{}');
      }),
    );
  });

  testWidgets('ShiftAttendanceScreen: Handover Lock while alone, then Green Tick ✓ + Confirmation Dialog when Reliever Checks In', (tester) async {
    bool relieverCheckedIn = false;

    await HttpOverrides.runZoned(
      () async {
        await tester.pumpWidget(
          const MaterialApp(
            home: ShiftAttendanceScreen(
              user: {'id': 101, 'fullName': 'Sanjay Patel'},
              token: 'tok-123',
            ),
          ),
        );
        await settleAsync(tester);

        // While alone at gate -> locked
        expect(find.text('Check-Out Locked (Wait for Reliever)'), findsOneWidget);
        expect(find.textContaining('Handover Lock:'), findsOneWidget);

        // Now reliever Deepesh checks in on his phone -> refresh screen
        relieverCheckedIn = true;
        await tester.tap(find.byTooltip('Refresh Status & GPS'));
        await settleAsync(tester);

        expect(find.textContaining('✓ Deepesh Singh is checked in & present'), findsOneWidget);
        expect(find.text('Check-Out Verified ✓ (Handover Present)'), findsOneWidget);

        // Tapping Check-Out opens mandatory Confirmation Dialog
        await tester.tap(find.text('Check-Out Verified ✓ (Handover Present)'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Confirm Gate Handover'), findsOneWidget);
        expect(find.text('Confirm & Scan Face'), findsOneWidget);

        await tester.tap(find.text('Cancel'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pumpWidget(const SizedBox.shrink());
      },
      createHttpClient: (_) => _SimpleHttpClient((_, uri, __) async {
        if (uri.path.contains('/attendance/active-duty')) {
          return _SpecResponse(
            200,
            json.encode({
              'success': true,
              'noGateAssigned': false,
              'user': {'id': 101, 'fullName': 'Sanjay Patel', 'isFaceEnrolled': true},
              'allowedRadius': 150,
              'dutyStatus': 'ON_DUTY',
              'checkIn': {'timestamp': DateTime.now().toIso8601String(), 'similarityScore': 99.1},
              'targetLocation': {'type': 'GATE', 'id': 30, 'name': 'LC-30', 'latitude': 25.6000, 'longitude': 85.1400},
              'assignedGates': [{'id': 30, 'name': 'LC-30'}],
              'todaySessions': [],
              'handoverContext': {
                'gateId': 30,
                'gateName': 'LC-30',
                'isRelieverCheckedIn': relieverCheckedIn,
                'reliever': relieverCheckedIn ? {'id': 102, 'fullName': 'Deepesh Singh', 'employeeId': 'EMP-2'} : null,
                'relieverCheckInTime': relieverCheckedIn ? DateTime.now().toIso8601String() : null,
                'gateStaffMembers': [{'id': 102, 'fullName': 'Deepesh Singh', 'employeeId': 'EMP-2'}],
              },
            }),
          );
        }
        return _SpecResponse(200, '{}');
      }),
    );
  });

  testWidgets('ShiftAttendanceScreen: Offline Check-Out Description Dialog & Rejection Notice Card', (tester) async {
    await tester.runAsync(() async {
      // Seed cached ON_DUTY state + 1 failed sync rejection in SQLite inside real async zone
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'cached_attendance_duty_101',
        json.encode({
          'success': true,
          'noGateAssigned': false,
          'user': {'id': 101, 'fullName': 'Sanjay Patel', 'isFaceEnrolled': true},
          'allowedRadius': 150,
          'dutyStatus': 'ON_DUTY',
          'checkIn': {'timestamp': DateTime.now().toIso8601String()},
          'targetLocation': {'type': 'GATE', 'id': 30, 'name': 'LC-30', 'latitude': 25.6000, 'longitude': 85.1400},
          'assignedGates': [{'id': 30, 'name': 'LC-30'}],
          'todaySessions': [],
          'handoverContext': {
            'gateId': 30,
            'gateName': 'LC-30',
            'isRelieverCheckedIn': false,
            'gateStaffMembers': [{'id': 102, 'fullName': 'Deepesh Singh', 'employeeId': 'EMP-2'}],
          },
        }),
      );

      final p = await OfflineAttendanceService.instance.enqueuePunch(
        userId: 101,
        type: 'CHECK_IN',
        gateId: 30,
        gateName: 'LC-30',
        latitude: 25.60,
        longitude: 85.14,
        isMockedLocation: false,
        photoBytes: Uint8List.fromList([1, 2, 3]),
      );
      await HttpOverrides.runZoned(
        () => OfflineAttendanceService.instance.syncPendingPunches(userId: 101, fallbackToken: 'tok'),
        createHttpClient: (_) => _SimpleHttpClient((_, __, ___) async => _SpecResponse(
              200,
              json.encode({
                'success': true,
                'results': [
                  {'success': false, 'retryable': false, 'error': 'FACE_NOT_MATCHED', 'message': 'Wrong face captured'},
                ],
              }),
            )),
      );
      expect(p.type, 'CHECK_IN');
    });

    // Now render ShiftAttendanceScreen while network is completely offline
    await HttpOverrides.runZoned(
      () async {
        await tester.pumpWidget(
          const MaterialApp(
            home: ShiftAttendanceScreen(
              user: {'id': 101, 'fullName': 'Sanjay Patel'},
              token: 'tok-123',
            ),
          ),
        );
        await settleAsync(tester);

        expect(find.text('Offline Attendance Rejected by Cloud'), findsOneWidget);
        expect(find.textContaining('Wrong face captured'), findsOneWidget);
        expect(find.text('Check-Out Offline (With Handover Note)'), findsOneWidget);

        // Tap Offline Check-Out -> dialog validates description & checkbox
        await tester.tap(find.text('Check-Out Offline (With Handover Note)'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Offline Handover Check-Out'), findsOneWidget);

        await tester.tap(find.text('Scan Face & Queue Check-Out'));
        await tester.pump();
        expect(find.text('Enter reliever description (min 4 characters).'), findsOneWidget);

        await tester.tap(find.text('Cancel'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pumpWidget(const SizedBox.shrink());
      },
      createHttpClient: (_) => _SimpleHttpClient((_, __, ___) async {
        throw const SocketException('No Internet');
      }),
    );
  });

  testWidgets('SupervisorAttendanceScreen: Zero manual approval cards + Emergency End Duty dialog & API submit', (tester) async {
    Map<String, dynamic>? postedForceBody;

    await HttpOverrides.runZoned(
      () async {
        await tester.pumpWidget(
          const MaterialApp(
            home: SupervisorAttendanceScreen(
              user: {'id': 50, 'role': 'PWI', 'designation': 'SSE/P.WAY'},
              token: 'sup-tok',
            ),
          ),
        );
        await settleAsync(tester);

        expect(find.text('Gates (1)'), findsOneWidget);
        expect(find.text('Face Requests (1)'), findsOneWidget);
        expect(find.textContaining('One-Tap Approve'), findsNothing);
        expect(find.text('End Duty'), findsOneWidget);

        // Trigger Emergency End Duty dialog
        await tester.tap(find.text('End Duty'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Emergency End Duty'), findsOneWidget);

        await tester.enterText(find.byType(TextField), 'Phone battery dead');
        await tester.tap(find.text('Force End Duty'));
        await settleAsync(tester);

        expect(postedForceBody, isNotNull);
        expect(postedForceBody!['userId'], 101);
        expect(postedForceBody!['gateId'], 30);
        expect(postedForceBody!['reason'], 'Phone battery dead');

        // Verify Face Requests tab renders face re-enrollment only
        await tester.tap(find.text('Face Requests (1)'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Approve & Unlock Face'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
      },
      createHttpClient: (_) => _SimpleHttpClient((method, uri, body) async {
        if (uri.path.contains('/attendance/station-matrix')) {
          return _SpecResponse(
            200,
            json.encode({
              'success': true,
              'today': '2026-12-05',
              'stationId': 1,
              'stations': [{'id': 1, 'name': 'Karad', 'code': 'KRD'}],
              'gateCount': 1,
              'matrix': [
                {
                  'gateId': 30,
                  'lcNumber': 'LC-30',
                  'locationName': 'Karad Crossing',
                  'onDutyCount': 1,
                  'currentStatus': 'ON_DUTY',
                  'onDutyStaff': [
                    {'userId': 101, 'fullName': 'Sanjay Patel', 'employeeId': 'EMP-1', 'elapsedMinutes': 750, 'similarityScore': 99.0},
                  ],
                },
              ],
            }),
          );
        }
        if (uri.path.contains('/attendance/pending-reenrollments')) {
          return _SpecResponse(
            200,
            json.encode({
              'success': true,
              'count': 1,
              'requests': [
                {
                  'id': 9,
                  'reason': 'Camera lens updated',
                  'createdAt': '2026-12-05T10:00:00Z',
                  'user': {'fullName': 'Deepesh Singh', 'employeeId': 'EMP-2', 'designation': 'Gateman', 'assignedGates': []},
                },
              ],
            }),
          );
        }
        if (method == 'POST' && uri.path.contains('/attendance/supervisor-force-checkout')) {
          postedForceBody = json.decode(body) as Map<String, dynamic>;
          return _SpecResponse(200, json.encode({'success': true}));
        }
        return _SpecResponse(404, '{}');
      }),
    );
  });
}
