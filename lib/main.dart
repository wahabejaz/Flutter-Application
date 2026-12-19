import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:medicine_reminder_app/firebase_options.dart';
import 'package:medicine_reminder_app/routes/app_routes.dart';
import 'package:medicine_reminder_app/routes/route_generator.dart';
import 'package:medicine_reminder_app/services/notification_service.dart';
import 'package:medicine_reminder_app/services/ai_config_service.dart';
import 'package:medicine_reminder_app/services/reminder_scheduler.dart';
import 'package:medicine_reminder_app/services/theme_service.dart';
import 'package:medicine_reminder_app/config/app_theme.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await Firebase.initializeApp(
    options: DefaultFirebaseOptions.currentPlatform,
  );

  // Initialize notification service
  final notificationService = NotificationService();
  await notificationService.initialize();

  // Initialize reminder scheduler and reschedule all notifications
  final reminderScheduler = ReminderScheduler(notificationService: notificationService);

  // Run initialization in background to prevent blocking app startup
  Future.microtask(() async {
    try {
      final user = await FirebaseAuth.instance.authStateChanges().first;
      try {
        await notificationService.cancelAllNotifications();
      } catch (error) {
        debugPrint('Could not clear stale notification requests: $error');
      }
      final uid = user?.uid;
      if (uid == null) return;
      await reminderScheduler.rescheduleAllNotifications(uid: uid);
      await reminderScheduler.cancelExpiredReminders(uid: uid);
      await reminderScheduler.refreshUpcomingSchedules(uid: uid);
      await reminderScheduler.markOverdueSchedulesAsMissed(uid: uid);
    } catch (e) {
      debugPrint('⚠️ Error during background initialization: $e');
    }
  });

  // Initialize theme service.
  final themeService = ThemeService();
  await themeService.initialize();
  await AiConfigService().initialize();

  runApp(
    MultiProvider(
      providers: [
        Provider<NotificationService>.value(value: notificationService),
        ChangeNotifierProvider<ThemeService>(
          create: (_) => themeService,
        ),
      ],
      child: const MyApp(),
    ),
  );
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  // This widget is the root of your application.
  @override
  Widget build(BuildContext context) {
    return Consumer<ThemeService>(
      builder: (context, themeService, child) {
        return MaterialApp(
          title: 'Medicine Reminder',
          debugShowCheckedModeBanner: false,
          initialRoute: AppRoutes.splash,
          onGenerateRoute: RouteGenerator.generateRoute,
          theme: AppTheme.lightTheme,
          darkTheme: AppTheme.darkTheme,
          themeMode: themeService.themeMode,
        );
      },
    );
  }
}
