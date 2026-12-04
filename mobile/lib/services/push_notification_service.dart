import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../config.dart';

@pragma('vm:entry-point')
Future<void> _firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  try {
    await Firebase.initializeApp();
  } catch (e) {
    debugPrint('Error in FCM background handler: $e');
  }
}

class PushNotificationService {
  static final FirebaseMessaging _fcm = FirebaseMessaging.instance;
  static final FlutterLocalNotificationsPlugin _localNotifications = FlutterLocalNotificationsPlugin();
  static final StreamController<Map<String, dynamic>> _foregroundAlertController =
      StreamController<Map<String, dynamic>>.broadcast();

  static Stream<Map<String, dynamic>> get onForegroundAlert => _foregroundAlertController.stream;

  static const AndroidNotificationChannel _channel = AndroidNotificationChannel(
    'lc_gate_alerts',
    'LC Gate Operational & Duty Alerts',
    description: 'Real-time alerts for barrier open/close, shift rosters, and registration approvals',
    importance: Importance.max,
    playSound: true,
    enableVibration: true,
  );

  static Future<void> initialize() async {
    if (kIsWeb) return;
    try {
      await Firebase.initializeApp();

      // 1. Request permission
      await _fcm.requestPermission(
        alert: true,
        announcement: false,
        badge: true,
        carPlay: false,
        criticalAlert: false,
        provisional: false,
        sound: true,
      );

      FirebaseMessaging.onBackgroundMessage(_firebaseMessagingBackgroundHandler);

      // 2. Local notification channel initialization for Android
      const initializationSettingsAndroid = AndroidInitializationSettings('@mipmap/ic_launcher');
      const initializationSettings = InitializationSettings(android: initializationSettingsAndroid);

      await _localNotifications.initialize(
        initializationSettings,
        onDidReceiveNotificationResponse: (NotificationResponse response) {
          debugPrint('Notification tapped: ${response.payload}');
        },
      );

      await _localNotifications
          .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
          ?.createNotificationChannel(_channel);

      // 3. Foreground notifications listener
      FirebaseMessaging.onMessage.listen((RemoteMessage message) {
        _foregroundAlertController.add(Map<String, dynamic>.from(message.data));
        final notification = message.notification;
        if (notification != null) {
          final gateId = int.tryParse(message.data['gateId'] ?? '') ?? 1001;
          _localNotifications.show(
            gateId,
            notification.title ?? 'LC Platform Alert',
            notification.body ?? '',
            NotificationDetails(
              android: AndroidNotificationDetails(
                _channel.id,
                _channel.name,
                channelDescription: _channel.description,
                icon: '@mipmap/ic_launcher',
                importance: Importance.max,
                priority: Priority.high,
                playSound: true,
                enableVibration: true,
                tag: 'gate_$gateId',
              ),
            ),
            payload: jsonEncode(message.data),
          );
        }
      });

      // 4. Token refresh listener
      _fcm.onTokenRefresh.listen((newToken) {
        debugPrint('FCM Token refreshed: $newToken');
        syncTokenWithBackend(tokenOverride: newToken);
      });

      // 5. Initial token sync
      await syncTokenWithBackend();
    } catch (e) {
      debugPrint('⚠️ [PushNotificationService] Initialization warning: $e');
    }
  }

  static Future<void> syncTokenWithBackend({String? tokenOverride}) async {
    if (kIsWeb) return;
    try {
      final token = tokenOverride ?? await _fcm.getToken();
      if (token == null || token.isEmpty) return;

      final prefs = await SharedPreferences.getInstance();
      final authToken = prefs.getString('token');
      if (authToken == null || authToken.isEmpty) return;

      final res = await http.post(
        Uri.parse('$baseUrl/users/device-token'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $authToken',
        },
        body: jsonEncode({'fcmToken': token}),
      );

      if (res.statusCode == 200) {
        debugPrint('✅ FCM Token synced with backend');
      } else {
        debugPrint('⚠️ Failed syncing FCM token: ${res.statusCode} ${res.body}');
      }
    } catch (e) {
      debugPrint('⚠️ Error syncing FCM token: $e');
    }
  }
}
