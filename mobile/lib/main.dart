import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import 'dart:convert';
import 'config.dart';
import 'screens/login_screen.dart';
import 'screens/dashboard_screen.dart';
import 'services/api_client.dart';
import 'services/home_cache_service.dart';
import 'services/lc_gates_cache_service.dart';
import 'services/reports_cache_service.dart';
import 'services/push_notification_service.dart';
import 'utils/app_feedback.dart';
import 'utils/user_utils.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initDynamicConfig();
  await PushNotificationService.initialize();
  runApp(const MyApp());
}

class AppColors {
  static const primary = Color(0xFF0B3C7A);
  static const secondary = Color(0xFF0E9AA7);
  static const accent = Color(0xFFF5A623);
  static const success = Color(0xFF2E9E5B);
  static const danger = Color(0xFFD64545);
  static const surface = Color(0xFFF4F6F9);
  static const background = Colors.white;
  static const textMain = Color(0xFF1E293B);
  static const textMuted = Color(0xFF64748B);
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'LC Platform',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: AppColors.primary, primary: AppColors.primary, secondary: AppColors.secondary),
        scaffoldBackgroundColor: AppColors.background,
        useMaterial3: true,
        inputDecorationTheme: InputDecorationTheme(
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
          contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        ),
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ElevatedButton.styleFrom(
            backgroundColor: AppColors.primary,
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            padding: const EdgeInsets.symmetric(vertical: 16),
          )
        )
      ),
      // Keep bottom edge above Android 3-button / gesture system navigation bar
      // on Android 15+ edge-to-edge mode without altering top AppBar insets.
      builder: (context, child) {
        return AnnotatedRegion<SystemUiOverlayStyle>(
          value: const SystemUiOverlayStyle(
            statusBarColor: Colors.transparent,
            statusBarIconBrightness: Brightness.dark,
            systemNavigationBarColor: Colors.white,
            systemNavigationBarIconBrightness: Brightness.dark,
            systemNavigationBarContrastEnforced: true,
          ),
          child: ColoredBox(
            color: Colors.white,
            child: SafeArea(
              top: false,
              left: false,
              right: false,
              bottom: true,
              child: child ?? const SizedBox.shrink(),
            ),
          ),
        );
      },
      home: const AuthWrapper(),
    );
  }
}

class AuthWrapper extends StatefulWidget {
  const AuthWrapper({super.key});
  @override
  State<AuthWrapper> createState() => _AuthWrapperState();
}

class _AuthWrapperState extends State<AuthWrapper> {
  bool isLoading = true;
  bool isAuthenticated = false;
  Map<String, dynamic>? user;
  Map<String, dynamic>? _cachedBranding;

  @override
  void initState() {
    super.initState();
    ApiClient.instance.onSessionExpired = _forceLogoutFromExpiredSession;
    _checkAuth();
  }

  @override
  void dispose() {
    if (ApiClient.instance.onSessionExpired == _forceLogoutFromExpiredSession) {
      ApiClient.instance.onSessionExpired = null;
    }
    super.dispose();
  }

  Future<void> _forceLogoutFromExpiredSession() async {
    final prefs = await SharedPreferences.getInstance();
    await _clearAuthAndCaches(prefs);
    if (!mounted) return;
    setState(() {
      isAuthenticated = false;
      user = null;
      isLoading = false;
    });
    AppFeedback.showWarning(context, 'Your session has expired. Please log in again.');
  }

  Future<void> _checkAuth() async {
    final prefs = await SharedPreferences.getInstance();
    final token = prefs.getString('token');
    final userStr = prefs.getString('user');
    final brandingStr = prefs.getString('cached_branding');

    if (brandingStr != null && brandingStr.isNotEmpty) {
      try {
        final decoded = json.decode(brandingStr);
        if (decoded is Map<String, dynamic>) {
          _cachedBranding = decoded;
          final logoUrl = _cachedBranding!['logoUrl'] ?? _cachedBranding!['wallpaperUrl'];
          if (logoUrl != null && logoUrl.toString().trim().isNotEmpty) {
            precacheImage(NetworkImage(logoUrl.toString()), context).catchError((_) {});
          }
        }
      } catch (_) {}
    }
    
    if (token != null && userStr != null) {
      try {
        var res = await http.get(
          Uri.parse('$baseUrl/auth/me'),
          headers: {'Authorization': 'Bearer $token'},
        ).timeout(const Duration(seconds: 8));

        if (res.statusCode == 401) {
          final refreshed = await ApiClient.instance.refreshAccessToken();
          if (refreshed) {
            final newToken = prefs.getString('token') ?? '';
            if (newToken.isNotEmpty) {
              res = await http.get(
                Uri.parse('$baseUrl/auth/me'),
                headers: {'Authorization': 'Bearer $newToken'},
              ).timeout(const Duration(seconds: 8));
            }
          }
        }

        if (res.statusCode == 200) {
          ApiClient.instance.resetSessionExpiryGuard();
          final serverUser = json.decode(res.body);
          final resolvedUser = serverUser is Map<String, dynamic>
              ? serverUser
              : Map<String, dynamic>.from(json.decode(userStr) as Map);
          await prefs.setString('user', json.encode(resolvedUser));
          await persistUserSessionPrefs(prefs, resolvedUser);
          if (mounted) {
            setState(() {
              isAuthenticated = true;
              user = resolvedUser;
            });
          }
        } else if (res.statusCode == 401) {
          // Access and refresh tokens are both expired or revoked
          await _clearAuthAndCaches(prefs);
          if (mounted) {
            setState(() {
              isAuthenticated = false;
              user = null;
            });
            AppFeedback.showWarning(context, 'Your session has expired. Please log in again.');
          }
        } else {
          // Temporary server error, keep cached session
          final cachedUser = Map<String, dynamic>.from(json.decode(userStr) as Map);
          await persistUserSessionPrefs(prefs, cachedUser);
          if (mounted) {
            setState(() {
              isAuthenticated = true;
              user = cachedUser;
            });
          }
        }
      } catch (_) {
        // Network offline or timeout, continue with cached session
        final cachedUser = Map<String, dynamic>.from(json.decode(userStr) as Map);
        await persistUserSessionPrefs(prefs, cachedUser);
        if (mounted) {
          setState(() {
            isAuthenticated = true;
            user = cachedUser;
          });
        }
      }
    }
    if (mounted) {
      setState(() {
        isLoading = false;
      });
    }
  }

  Future<void> _clearAuthAndCaches(SharedPreferences prefs) async {
    await prefs.remove('token');
    await prefs.remove('refreshToken');
    await prefs.remove('user');
    await clearUserSessionPrefs(prefs);
    for (final k in prefs.getKeys().toList()) {
      if (k.startsWith('home_dashboard_cache_')) {
        await prefs.remove(k);
      }
    }
    await HomeCacheService.instance.clearAllUserCaches();
    await LCGatesCacheService.instance.clearAllUserCaches();
    await ReportsCacheService.instance.clearAllUserCaches();
  }

  @override
  Widget build(BuildContext context) {
    if (isLoading) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    
    if (isAuthenticated && user != null) {
      return DashboardScreen(user: user!, onLogout: () async {
        final prefs = await SharedPreferences.getInstance();
        final refreshToken = prefs.getString('refreshToken');
        final token = prefs.getString('token');
        if (token != null && token.isNotEmpty) {
          try {
            await http.post(
              Uri.parse('$baseUrl/auth/logout'),
              headers: {
                'Content-Type': 'application/json',
                'Authorization': 'Bearer $token',
              },
              body: json.encode({
                if (refreshToken != null && refreshToken.isNotEmpty) 'refreshToken': refreshToken,
              }),
            ).timeout(const Duration(seconds: 4));
          } catch (_) {}
        }
        await _clearAuthAndCaches(prefs);
        if (!mounted) return;
        setState(() {
          isAuthenticated = false;
          user = null;
        });
        AppFeedback.showInfo(this.context, 'You have been logged out successfully.');
      });
    }

    return LoginScreen(
      initialBranding: _cachedBranding,
      onLogin: (u, t) async {
        final prefs = await SharedPreferences.getInstance();
        ApiClient.instance.resetSessionExpiryGuard();
        await prefs.setString('token', t);
        await prefs.setString('user', json.encode(u));
        await persistUserSessionPrefs(prefs, Map<String, dynamic>.from(u));
        await PushNotificationService.syncTokenWithBackend();
        if (!mounted) return;
        setState(() {
          isAuthenticated = true;
          user = u;
        });
        final name = u['fullName'] ?? u['name'] ?? 'User';
        AppFeedback.showSuccess(this.context, 'Welcome back, $name!');
      },
    );
  }
}
