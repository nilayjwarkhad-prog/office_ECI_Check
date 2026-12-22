import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';

import 'screens/home_screen.dart';
import 'services/eroll_repository.dart';
import 'services/notification_service.dart';

@pragma('vm:entry-point')
Future<void> _firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  try {
    await Firebase.initializeApp();
  } catch (_) {
    // Ignore when Firebase config is not present yet.
  }
  await NotificationService.incrementUnreadFromBackground();
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  bool firebaseReady = false;
  try {
    await Firebase.initializeApp();
    firebaseReady = true;
    FirebaseMessaging.onBackgroundMessage(_firebaseMessagingBackgroundHandler);
  } catch (e) {
    debugPrint('[Firebase] Not configured yet — running with local snapshot: $e');
  }

  final notificationService = NotificationService();
  try {
    await notificationService.initialize(firebaseReady: firebaseReady);
  } catch (e) {
    debugPrint('[Notifications] Init warning: $e');
  }

  final repository = ErollRepository(firebaseReady: firebaseReady);
  runApp(
    ErollMonitorApp(
      repository: repository,
      notificationService: notificationService,
    ),
  );
}

class ErollMonitorApp extends StatelessWidget {
  final ErollRepository repository;
  final NotificationService notificationService;

  const ErollMonitorApp({
    super.key,
    required this.repository,
    required this.notificationService,
  });

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ECI Roll Monitor',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF1A237E)),
        useMaterial3: true,
      ),
      home: HomeScreen(
        repository: repository,
        notificationService: notificationService,
      ),
    );
  }
}
