import 'package:eroll_monitor_app/main.dart';
import 'package:eroll_monitor_app/services/eroll_repository.dart';
import 'package:eroll_monitor_app/services/notification_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('App loads snapshot counts and filters cleanly', (tester) async {
    await tester.pumpWidget(
      ErollMonitorApp(
        repository: const ErollRepository(firebaseReady: false),
        notificationService: NotificationService(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('ECI Roll Monitor'), findsOneWidget);
    expect(find.text('36'), findsOneWidget);
    expect(find.text('25'), findsOneWidget);
    expect(find.text('11'), findsOneWidget);
  });
}
