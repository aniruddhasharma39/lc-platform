import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../config.dart';

/// Shared authenticated HTTP client providing:
/// - Lazy Firestore config re-sync when cold launch started offline
/// - Single-flight access-token refresh (`/auth/refresh`) on 401
/// - Automatic 1-time retry of the failed request with the new token
/// - Global session-expired callback when refresh fails
class ApiClient {
  ApiClient._();
  static final ApiClient instance = ApiClient._();

  Future<void> Function()? onSessionExpired;

  @visibleForTesting
  String? baseUrlOverride;

  String get _effectiveBaseUrl => baseUrlOverride ?? baseUrl;

  Future<bool>? _refreshInFlight;
  bool _handlingExpiration = false;

  void resetSessionExpiryGuard() {
    _handlingExpiration = false;
  }

  Uri _resolveUri(String pathOrUrl, {Map<String, String>? queryParameters}) {
    final full = pathOrUrl.startsWith('http://') || pathOrUrl.startsWith('https://')
        ? pathOrUrl
        : '$_effectiveBaseUrl${pathOrUrl.startsWith('/') ? '' : '/'}$pathOrUrl';
    final uri = Uri.parse(full);
    if (queryParameters == null || queryParameters.isEmpty) return uri;
    return uri.replace(queryParameters: {
      ...uri.queryParameters,
      ...queryParameters,
    });
  }

  /// Refreshes the JWT access token using `refreshToken` in SharedPreferences.
  /// Concurrent 401 callers share the same in-flight refresh call so rotating
  /// refresh tokens do not race or revoke each other.
  Future<bool> refreshAccessToken() {
    if (_refreshInFlight != null) return _refreshInFlight!;
    _refreshInFlight = _performRefresh().whenComplete(() {
      _refreshInFlight = null;
    });
    return _refreshInFlight!;
  }

  Future<bool> _performRefresh() async {
    try {
      await syncDynamicConfigIfNeeded();
      final prefs = await SharedPreferences.getInstance();
      final refreshToken = prefs.getString('refreshToken');
      if (refreshToken == null || refreshToken.isEmpty) return false;

      final res = await http
          .post(
            Uri.parse('$_effectiveBaseUrl/auth/refresh'),
            headers: {'Content-Type': 'application/json'},
            body: json.encode({'refreshToken': refreshToken}),
          )
          .timeout(const Duration(seconds: 6));

      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (data is Map && data['token'] != null) {
          await prefs.setString('token', data['token'].toString());
          if (data['refreshToken'] != null) {
            await prefs.setString('refreshToken', data['refreshToken'].toString());
          }
          _handlingExpiration = false;
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  Future<void> handleSessionExpired() async {
    if (_handlingExpiration) return;
    _handlingExpiration = true;
    try {
      await onSessionExpired?.call();
    } catch (_) {
      _handlingExpiration = false;
    }
  }

  Future<String> _readToken([String? fallbackToken]) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString('token');
      if (saved != null && saved.isNotEmpty) return saved;
    } catch (_) {}
    return fallbackToken ?? '';
  }

  /// Executes [requestFn] with the latest Bearer token, automatically refreshing
  /// and retrying once if the backend responds with 401 Unauthorized.
  Future<http.Response> runWithAuth(
    Future<http.Response> Function(Map<String, String> headers) requestFn, {
    Map<String, String>? extraHeaders,
    String? fallbackToken,
    bool retryOn401 = true,
  }) async {
    await syncDynamicConfigIfNeeded();
    final initialToken = await _readToken(fallbackToken);
    final headers = <String, String>{
      if (initialToken.isNotEmpty) 'Authorization': 'Bearer $initialToken',
      ...?extraHeaders,
    };

    var res = await requestFn(headers);
    if (res.statusCode == 401 && retryOn401) {
      final refreshed = await refreshAccessToken();
      if (refreshed) {
        final freshToken = await _readToken(fallbackToken);
        final retryHeaders = <String, String>{
          if (freshToken.isNotEmpty) 'Authorization': 'Bearer $freshToken',
          ...?extraHeaders,
        };
        res = await requestFn(retryHeaders);
        if (res.statusCode == 401) {
          await handleSessionExpired();
        }
      } else {
        await handleSessionExpired();
      }
    }
    return res;
  }

  /// Sends a MultipartRequest with automatic 401 refresh and single retry.
  /// Callers must pass a factory [buildRequest] because http.MultipartRequest
  /// streams are single-use and cannot be re-sent once finalized.
  Future<http.Response> sendMultipartWithAuth(
    Future<http.MultipartRequest> Function() buildRequest, {
    String? fallbackToken,
    Duration timeout = const Duration(seconds: 30),
    bool retryOn401 = true,
  }) async {
    await syncDynamicConfigIfNeeded();

    Future<http.Response> attempt() async {
      final req = await buildRequest();
      final tok = await _readToken(fallbackToken);
      if (tok.isNotEmpty) {
        req.headers['Authorization'] = 'Bearer $tok';
      }
      final streamed = await req.send().timeout(timeout);
      return http.Response.fromStream(streamed);
    }

    var res = await attempt();
    if (res.statusCode == 401 && retryOn401) {
      final refreshed = await refreshAccessToken();
      if (refreshed) {
        res = await attempt();
        if (res.statusCode == 401) {
          await handleSessionExpired();
        }
      } else {
        await handleSessionExpired();
      }
    }
    return res;
  }

  Future<http.Response> get(
    String pathOrUrl, {
    Map<String, String>? headers,
    Map<String, String>? queryParameters,
    String? fallbackToken,
    Duration? timeout,
    bool retryOn401 = true,
  }) {
    final uri = _resolveUri(pathOrUrl, queryParameters: queryParameters);
    return runWithAuth(
      (authHeaders) {
        final fut = http.get(uri, headers: authHeaders);
        return timeout != null ? fut.timeout(timeout) : fut;
      },
      extraHeaders: headers,
      fallbackToken: fallbackToken,
      retryOn401: retryOn401,
    );
  }

  Future<http.Response> post(
    String pathOrUrl, {
    Map<String, String>? headers,
    Object? body,
    String? fallbackToken,
    Duration? timeout,
    bool retryOn401 = true,
  }) {
    final uri = _resolveUri(pathOrUrl);
    return runWithAuth(
      (authHeaders) {
        final fut = http.post(uri, headers: authHeaders, body: body);
        return timeout != null ? fut.timeout(timeout) : fut;
      },
      extraHeaders: headers,
      fallbackToken: fallbackToken,
      retryOn401: retryOn401,
    );
  }

  Future<http.Response> put(
    String pathOrUrl, {
    Map<String, String>? headers,
    Object? body,
    String? fallbackToken,
    Duration? timeout,
    bool retryOn401 = true,
  }) {
    final uri = _resolveUri(pathOrUrl);
    return runWithAuth(
      (authHeaders) {
        final fut = http.put(uri, headers: authHeaders, body: body);
        return timeout != null ? fut.timeout(timeout) : fut;
      },
      extraHeaders: headers,
      fallbackToken: fallbackToken,
      retryOn401: retryOn401,
    );
  }

  Future<http.Response> patch(
    String pathOrUrl, {
    Map<String, String>? headers,
    Object? body,
    String? fallbackToken,
    Duration? timeout,
    bool retryOn401 = true,
  }) {
    final uri = _resolveUri(pathOrUrl);
    return runWithAuth(
      (authHeaders) {
        final fut = http.patch(uri, headers: authHeaders, body: body);
        return timeout != null ? fut.timeout(timeout) : fut;
      },
      extraHeaders: headers,
      fallbackToken: fallbackToken,
      retryOn401: retryOn401,
    );
  }

  Future<http.Response> delete(
    String pathOrUrl, {
    Map<String, String>? headers,
    Object? body,
    String? fallbackToken,
    Duration? timeout,
    bool retryOn401 = true,
  }) {
    final uri = _resolveUri(pathOrUrl);
    return runWithAuth(
      (authHeaders) {
        final fut = http.delete(uri, headers: authHeaders, body: body);
        return timeout != null ? fut.timeout(timeout) : fut;
      },
      extraHeaders: headers,
      fallbackToken: fallbackToken,
      retryOn401: retryOn401,
    );
  }
}
