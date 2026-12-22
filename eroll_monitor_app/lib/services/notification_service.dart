import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';

class NotificationService {
  static const String topic = 'eroll_updates';
  static const String channelId = 'eroll_updates_channel';
  static const String channelName = 'ECI Roll Updates';
  static const String channelDescription =
      'Instant alerts when a new State or UT electoral roll becomes available.';

  static const String _unreadCountKey = 'unread_notification_count';
  static const String _lastSeenEventTsKey = 'last_seen_event_timestamp';

  final FlutterLocalNotificationsPlugin _localNotifications =
      FlutterLocalNotificationsPlugin();

  final ValueNotifier<int> unreadCount = ValueNotifier<int>(0);

  bool _subscribed = false;
  bool get isSubscribed => _subscribed;

  Future<void> initialize({required bool firebaseReady}) async {
    await refreshUnreadFromStorage();

    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    const initSettings = InitializationSettings(android: androidInit);
    await _localNotifications.initialize(settings: initSettings);

    final androidPlugin = _localNotifications
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    if (androidPlugin != null) {
      await androidPlugin.createNotificationChannel(
        const AndroidNotificationChannel(
          channelId,
          channelName,
          description: channelDescription,
          importance: Importance.high,
          showBadge: true,
        ),
      );
      await androidPlugin.requestNotificationsPermission();
    }

    if (!firebaseReady) return;

    final messaging = FirebaseMessaging.instance;
    final settings = await messaging.requestPermission(
      alert: true,
      badge: true,
      sound: true,
    );

    if (settings.authorizationStatus == AuthorizationStatus.authorized ||
        settings.authorizationStatus == AuthorizationStatus.provisional) {
      await messaging.subscribeToTopic(topic);
      _subscribed = true;
      debugPrint('[FCM] Subscribed to topic: $topic');
    }

    await messaging.setForegroundNotificationPresentationOptions(
      alert: true,
      badge: true,
      sound: true,
    );

    FirebaseMessaging.onMessage.listen((RemoteMessage message) async {
      final notification = message.notification;
      if (notification == null) return;

      final nextCount = await incrementUnread();
      await showLocalAlert(
        title: notification.title ?? 'ECI Roll Update',
        body: notification.body ?? '',
        badgeNumber: nextCount,
      );
    });
  }

  /// Called from the background FCM isolate so unread badge increments even when app is closed.
  static Future<void> incrementUnreadFromBackground() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final current = prefs.getInt(_unreadCountKey) ?? 0;
      await prefs.setInt(_unreadCountKey, current + 1);
    } catch (e) {
      debugPrint('[Notifications] Background unread increment failed: $e');
    }
  }

  Future<int> refreshUnreadFromStorage() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final count = prefs.getInt(_unreadCountKey) ?? 0;
    unreadCount.value = count;
    return count;
  }

  Future<int> incrementUnread({int by = 1}) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final next = (prefs.getInt(_unreadCountKey) ?? 0) + by;
    await prefs.setInt(_unreadCountKey, next);
    unreadCount.value = next;
    return next;
  }

  Future<void> syncUnreadWithCloudEvents(List<String> eventTimestamps) async {
    if (eventTimestamps.isEmpty) return;

    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final lastSeenRaw = prefs.getString(_lastSeenEventTsKey);

    // First install: baseline without inflating unread badge for historical events.
    if (lastSeenRaw == null || lastSeenRaw.isEmpty) {
      final sorted = [...eventTimestamps]..sort();
      await prefs.setString(_lastSeenEventTsKey, sorted.last);
      return;
    }

    final lastSeen = DateTime.tryParse(lastSeenRaw);
    if (lastSeen == null) return;

    final unseenCount = eventTimestamps.where((ts) {
      final dt = DateTime.tryParse(ts);
      return dt != null && dt.isAfter(lastSeen);
    }).length;

    if (unseenCount > (prefs.getInt(_unreadCountKey) ?? 0)) {
      await prefs.setInt(_unreadCountKey, unseenCount);
      unreadCount.value = unseenCount;
    }
  }

  Future<void> markAllRead({String? latestEventTimestamp}) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_unreadCountKey, 0);
    if (latestEventTimestamp != null && latestEventTimestamp.isNotEmpty) {
      await prefs.setString(_lastSeenEventTsKey, latestEventTimestamp);
    }
    unreadCount.value = 0;

    try {
      await _localNotifications.cancelAll();
    } catch (_) {
      // Safe fallback if notification cancel is unavailable.
    }
  }

  Future<void> showLocalAlert({
    required String title,
    required String body,
    int? badgeNumber,
  }) async {
    final number = badgeNumber ?? (unreadCount.value > 0 ? unreadCount.value : 1);
    await _localNotifications.show(
      id: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      title: title,
      body: body,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          channelId,
          channelName,
          channelDescription: channelDescription,
          importance: Importance.high,
          priority: Priority.high,
          channelShowBadge: true,
          number: number,
          icon: '@mipmap/ic_launcher',
        ),
      ),
    );
  }
}
