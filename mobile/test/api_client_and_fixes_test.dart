import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mobile/screens/cluster/gate_detail_screen.dart';
import 'package:mobile/services/api_client.dart';

class _SpecResponse {
  final int statusCode;
  final String body;
  final Map<String, String> headers = const {};
  _SpecResponse(this.statusCode, this.body);
}

class _SimpleHeaders implements HttpHeaders {
  final Map<String, List<String>> _map = {};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _map[name.toLowerCase()] = [value.toString()];
  }

  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {
    _map.putIfAbsent(name.toLowerCase(), () => []).add(value.toString());
  }

  @override
  String? value(String name) => _map[name.toLowerCase()]?.firstOrNull;

  @override
  void forEach(void Function(String name, List<String> values) action) {
    _map.forEach(action);
  }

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
        _bytes = Uint8List.fromList(utf8.encode(spec.body)) {
    spec.headers.forEach((k, v) => _headers.set(k, v));
  }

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
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      Stream<List<int>>.fromIterable([_bytes]).listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _SimpleHttpRequest implements HttpClientRequest {
  final String _method;
  final Uri _uri;
  final Future<_SpecResponse> Function(String method, Uri uri, HttpHeaders headers, String body) _handler;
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
    final spec = await _handler(_method, _uri, _headers, utf8.decode(_chunks));
    return _SimpleHttpResponse(spec);
  }

  @override
  Future<HttpClientResponse> get done => close();

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _SimpleHttpClient implements HttpClient {
  final Future<_SpecResponse> Function(String method, Uri uri, HttpHeaders headers, String body) _handler;
  _SimpleHttpClient(this._handler);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _SimpleHttpRequest(method, url, _handler);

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ApiClient 401 refresh & retry', () {
    tearDown(() {
      ApiClient.instance.onSessionExpired = null;
      ApiClient.instance.baseUrlOverride = null;
      ApiClient.instance.resetSessionExpiryGuard();
    });

    test('single-flight refreshes once and retries parallel 401 requests', () async {
      SharedPreferences.setMockInitialValues({
        'token': 'expired-access-token',
        'refreshToken': 'valid-refresh-token',
      });

      int refreshCalls = 0;
      int expiredCallbacks = 0;
      ApiClient.instance.onSessionExpired = () async {
        expiredCallbacks++;
      };
      ApiClient.instance.baseUrlOverride = 'https://mock.local/api/v1';

      final client = _SimpleHttpClient((method, uri, headers, body) async {
        if (uri.path == '/api/v1/auth/refresh') {
          refreshCalls++;
          final payload = json.decode(body);
          if (payload['refreshToken'] == 'valid-refresh-token') {
            return _SpecResponse(
              200,
              json.encode({
                'token': 'fresh-access-token',
                'refreshToken': 'rotated-refresh-token',
              }),
            );
          }
          return _SpecResponse(401, '{"error":"invalid refresh token"}');
        }

        final auth = headers.value('authorization');
        if (auth == 'Bearer fresh-access-token') {
          return _SpecResponse(200, json.encode({'ok': true, 'path': uri.path}));
        }
        return _SpecResponse(401, '{"error":"jwt expired"}');
      });

      await HttpOverrides.runZoned(
        () async {
          final results = await Future.wait([
            ApiClient.instance.get('/notifications'),
            ApiClient.instance.get('/roles'),
            ApiClient.instance.get('/modules'),
          ]);

          expect(refreshCalls, 1);
          expect(expiredCallbacks, 0);
          expect(results.every((r) => r.statusCode == 200), isTrue);

          final prefs = await SharedPreferences.getInstance();
          expect(prefs.getString('token'), 'fresh-access-token');
          expect(prefs.getString('refreshToken'), 'rotated-refresh-token');
        },
        createHttpClient: (_) => client,
      );
    });

    test('triggers onSessionExpired once when refresh fails', () async {
      SharedPreferences.setMockInitialValues({
        'token': 'expired-access-token',
        'refreshToken': 'revoked-refresh-token',
      });

      int expiredCallbacks = 0;
      ApiClient.instance.onSessionExpired = () async {
        expiredCallbacks++;
      };
      ApiClient.instance.baseUrlOverride = 'https://mock.local/api/v1';

      final client = _SimpleHttpClient((method, uri, headers, body) async {
        return _SpecResponse(401, '{"error":"Unauthorized"}');
      });

      await HttpOverrides.runZoned(
        () async {
          final results = await Future.wait([
            ApiClient.instance.get('/a'),
            ApiClient.instance.get('/b'),
          ]);
          expect(results.every((r) => r.statusCode == 401), isTrue);
          expect(expiredCallbacks, 1);
        },
        createHttpClient: (_) => client,
      );
    });
  });

  group('GateDetailScreen Edit Gate preserves custom stations', () {
    testWidgets('editing gate without touching station preserves custom station code and name', (tester) async {
      SharedPreferences.setMockInitialValues({'token': 'dev-token', 'userId': '1'});
      ApiClient.instance.baseUrlOverride = 'https://mock.local/api/v1';
      addTearDown(() => ApiClient.instance.baseUrlOverride = null);

      Map<String, dynamic>? savedPutBody;
      final customGate = <String, dynamic>{
        'id': 901,
        'lcNumber': 'LC-901',
        'name': 'Gate 901',
        'locationName': 'Old Location',
        'zone': 'Central Railway',
        'division': 'Mumbai CST',
        'station': {
          'id': 555,
          'code': 'CUST1',
          'name': 'Custom Halt Station',
        },
        'masters': [],
      };

      final client = _SimpleHttpClient((method, uri, headers, body) async {
        if (method == 'PUT' && uri.path.endsWith('/lcgate/901')) {
          savedPutBody = json.decode(body) as Map<String, dynamic>;
          return _SpecResponse(200, json.encode({
            ...customGate,
            ...savedPutBody!,
            'station': customGate['station'],
          }));
        }
        return _SpecResponse(200, json.encode(customGate));
      });

      await HttpOverrides.runZoned(
        () async {
          await tester.pumpWidget(
            MaterialApp(
              home: GateDetailScreen(
                token: 'dev-token',
                gate: customGate,
              ),
            ),
          );
          await tester.pumpAndSettle();

          await tester.tap(find.byTooltip('Edit LC Gate'));
          await tester.pumpAndSettle();

          expect(find.text('Custom Halt Station (CUST1)'), findsOneWidget);

          await tester.tap(find.text('Save Changes'));
          await tester.pumpAndSettle();

          expect(savedPutBody, isNotNull);
          expect(savedPutBody!['stationCode'], 'CUST1');
          expect(savedPutBody!['stationName'], 'Custom Halt Station');
          expect(savedPutBody!.containsKey('stationId'), isFalse);
        },
        createHttpClient: (_) => client,
      );
    });
  });
}
