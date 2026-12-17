import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:medicine_reminder_app/models/medicine_model.dart';
import 'package:medicine_reminder_app/models/schedule_model.dart';
import 'package:medicine_reminder_app/services/ai_agent_service.dart';
import 'package:medicine_reminder_app/services/ai_config_service.dart';
import 'package:medicine_reminder_app/services/ai_service.dart';
import 'package:medicine_reminder_app/services/db/sqlite_service.dart';
import 'package:medicine_reminder_app/services/user_data_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory databaseDirectory;
  late Database database;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    databaseDirectory = await Directory.systemTemp.createTemp('ai_features_test_');
    const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
      if (call.method == 'getApplicationDocumentsDirectory') {
        return databaseDirectory.path;
      }
      return null;
    });
  });

  setUp(() async {
    database = await SQLiteService().database;
    await database.delete('history');
    await database.delete('schedules');
    await database.delete('medicines');
  });

  tearDownAll(() async {
    await database.close();
    if (await databaseDirectory.exists()) {
      await databaseDirectory.delete(recursive: true);
    }
  });

  group('AIService Prescription JSON & PKR Estimator', () {
    test('parses fenced JSON and computes PKR totals', () {
      final ai = AIService(openRouterApiKey: '', geminiApiKey: '');
      const rawResponse = '''
```json
{
  "summary": "Antibiotic and fever treatment for 7 days.",
  "notes": "Take after meals",
  "medicines": [
    {
      "name": "Augmentin 625mg",
      "dosage": "1 tablet",
      "frequency": "Daily",
      "reminderTimes": ["8:00", "20:00"],
      "durationDays": 7,
      "quantity": 14,
      "notes": "After meal",
      "estimatedPricePkr": 450,
      "priceUnitLabel": "per pack in Pakistan"
    },
    {
      "name": "Panadol 500mg",
      "dosage": "1 tablet",
      "frequency": "As Needed",
      "reminderTimes": [],
      "durationDays": 5,
      "quantity": 10,
      "estimatedPricePkr": 0,
      "priceUnitLabel": "per strip"
    }
  ]
}
```
''';

      final result = ai.parsePrescriptionJson(rawResponse);
      expect(result.medicines.length, 2);
      expect(result.medicines[0].name, 'Augmentin 625mg');
      expect(result.medicines[0].reminderTimes, ['08:00', '20:00']);
      expect(result.medicines[0].estimatedPricePkr, 450);

      // Panadol had 0 in JSON, so fallback PKR estimator fills it (35 PKR)
      expect(result.medicines[1].estimatedPricePkr, 35);
      expect(result.totalEstimatedPkr, 485);

      result.medicines[0].selected = false;
      expect(result.selectedEstimatedPkr, 35);
    });
  });

  group('AiAgentService SQLite context & actions', () {
    test('loads today schedule, low stock, and marks pending dose taken', () async {
      final now = DateTime(2026, 12, 7, 10, 0);
      final medId = await database.insert(
        'medicines',
        Medicine(
          uid: 'user-1',
          name: 'Panadol',
          dosage: '500mg',
          frequency: 'Daily',
          frequencyUnit: '2',
          startDate: now,
          endDate: now.add(const Duration(days: 7)),
          reminderTimes: const ['08:00', '20:00'],
          iconColor: 0xFF4ECDC4,
          stockCount: 4,
          createdAt: now,
          updatedAt: now,
        ).toMap(),
      );

      await database.insert(
        'schedules',
        Schedule(
          medicineId: medId,
          scheduledDate: now,
          scheduledTime: '08:00',
          status: 'taken',
          takenAt: now,
          createdAt: now,
        ).toMap(),
      );
      await database.insert(
        'schedules',
        Schedule(
          medicineId: medId,
          scheduledDate: now,
          scheduledTime: '20:00',
          status: 'pending',
          createdAt: now,
        ).toMap(),
      );

      final agent = AiAgentService(getDatabase: () async => database);
      final ctx = await agent.loadContext('user-1', nowOverride: now);

      expect(ctx.medicines.length, 1);
      expect(ctx.todayTakenCount, 1);
      expect(ctx.todayPendingCount, 1);
      expect(ctx.lowStockMedicines.length, 1);
      expect(ctx.toPromptContext(), contains('Panadol'));

      final actionResult = await agent.markPendingDoseAsTaken(
        uid: 'user-1',
        medicineName: 'Panadol',
        nowOverride: now,
      );
      expect(actionResult.success, isTrue);

      final updatedCtx = await agent.loadContext('user-1', nowOverride: now);
      expect(updatedCtx.todayTakenCount, 2);
      expect(updatedCtx.todayPendingCount, 0);
      expect(updatedCtx.medicines.first.stockCount, 3);
    });
  });

  group('AIService Agent Chat', () {
    test('parses [ACTION] tag from OpenRouter response', () async {
      final mockClient = MockClient((request) async {
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'content':
                      'Sure, I will mark your evening Panadol dose as taken.\n[ACTION: {"type": "mark_dose_taken", "scheduleId": 42, "medicineName": "Panadol"}]',
                },
              },
            ],
          }),
          200,
        );
      });

      final ai = AIService(
        openRouterApiKey: 'test-key',
        client: mockClient,
      );

      const ctx = AiAppContext(
        medicines: [],
        todayDoses: [
          TodayDoseInfo(
            scheduleId: 42,
            medicineId: 1,
            medicineName: 'Panadol',
            dosage: '500mg',
            scheduledTime: '20:00',
            status: 'pending',
          ),
        ],
        taken7Days: 1,
        total7Days: 2,
        streakDays: 0,
      );

      final res = await ai.chatWithAssistant(
        userMessage: 'Mark my Panadol as taken',
        appContext: ctx,
      );

      expect(res.reply, 'Sure, I will mark your evening Panadol dose as taken.');
      expect(res.action, isNotNull);
      expect(res.action!.type, 'mark_dose_taken');
      expect(res.action!.scheduleId, 42);
      expect(res.action!.medicineName, 'Panadol');
    });

    test('offline fallback answers schedule status without API key', () async {
      final ai = AIService(openRouterApiKey: '');
      const ctx = AiAppContext(
        medicines: [],
        todayDoses: [
          TodayDoseInfo(
            scheduleId: 1,
            medicineId: 1,
            medicineName: 'Metformin',
            dosage: '500mg',
            scheduledTime: '08:00',
            status: 'taken',
          ),
          TodayDoseInfo(
            scheduleId: 2,
            medicineId: 1,
            medicineName: 'Metformin',
            dosage: '500mg',
            scheduledTime: '20:00',
            status: 'pending',
          ),
        ],
        taken7Days: 1,
        total7Days: 2,
        streakDays: 1,
      );

      final res = await ai.chatWithAssistant(
        userMessage: 'Am I on schedule today?',
        appContext: ctx,
      );

      expect(res.usedFallback, isTrue);
      expect(res.reply, contains('on schedule'));
      expect(res.reply, contains('Metformin'));
    });
  });

  group('AiConfigService persistent API keys', () {
    test('persists custom keys across initialize and clears back to default', () async {
      SharedPreferences.setMockInitialValues({});
      final config = AiConfigService();
      config.resetCacheForTest();
      await config.initialize();

      expect(config.hasCustomOpenRouterKey, isFalse);
      expect(config.hasCustomGeminiKey, isFalse);

      await config.saveKeys(
        openRouterKey: '  sk-or-custom-123  ',
        geminiKey: 'AIza-custom-456',
      );
      expect(config.openRouterApiKey, 'sk-or-custom-123');
      expect(config.geminiApiKey, 'AIza-custom-456');

      // Simulate fresh app restart reading from SharedPreferences
      config.resetCacheForTest();
      await config.initialize();
      expect(config.openRouterApiKey, 'sk-or-custom-123');
      expect(config.geminiApiKey, 'AIza-custom-456');

      // Clearing restores null/built-in fallback
      await config.saveKeys(openRouterKey: '', geminiKey: '');
      expect(config.hasCustomOpenRouterKey, isFalse);
      expect(config.hasCustomGeminiKey, isFalse);
    });
  });

  group('UserDataService 1-month demo seeder', () {
    test('seeds 4 medicines and 37 days of schedules readable by AiAgentService', () async {
      final service = UserDataService(
        cancelAllNotifications: () async {},
      );
      final now = DateTime(2026, 12, 17, 10, 0);
      final summary = await service.seedOneMonthDemoData(
        'demo-user',
        nowOverride: now,
      );

      expect(summary.medicinesCount, 4);
      // 7 daily doses across 4 medicines * 37 days (-29..+7) = 259 schedules
      expect(summary.schedulesCount, 259);

      final agent = AiAgentService(getDatabase: () async => database);
      final ctx = await agent.loadContext('demo-user', nowOverride: now);

      expect(ctx.medicines.length, 4);
      expect(ctx.todayTakenCount, 4);
      expect(ctx.todayPendingCount, 3);
      expect(ctx.lowStockMedicines.length, 2);
      expect(ctx.streakDays, greaterThanOrEqualTo(4));
    });
  });
}
