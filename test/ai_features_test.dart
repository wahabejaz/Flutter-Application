import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:medicine_reminder_app/models/medicine_model.dart';
import 'package:medicine_reminder_app/models/schedule_model.dart';
import 'package:medicine_reminder_app/models/scanned_prescription_model.dart';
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
      final ai = AIService(backendBaseUrl: 'https://proxy.example.test');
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

      expect(result.medicines[0].priceUnitLabel, contains('Unverified'));
      expect(result.medicines[1].estimatedPricePkr, 0);
      expect(result.medicines[1].priceUnitLabel, 'No verified price source');
      expect(result.totalEstimatedPkr, 450);

      result.medicines[0].selected = false;
      expect(result.selectedEstimatedPkr, 0);
    });

    test('does not invent reminder times or prices for invalid model output', () {
      final ai = AIService(backendBaseUrl: 'https://proxy.example.test');
      final result = ai.parsePrescriptionJson('''
        {"medicines":[{"name":"Test medicine","dosage":"1 tablet",
        "frequency":"Daily","reminderTimes":["25:80"],"estimatedPricePkr":0}]}
      ''');

      expect(result.medicines.single.reminderTimes, isEmpty);
      expect(result.medicines.single.estimatedPricePkr, 0);
      expect(result.medicines.single.priceUnitLabel, 'No verified price source');
    });

    test('does not invent frequency, duration, quantity, or reminder times', () {
      final ai = AIService(backendBaseUrl: 'https://proxy.example.test');
      final result = ai.parsePrescriptionJson('''
        {"medicines":[{"name":"Test medicine","dosage":"1 tablet"}]}
      ''');
      final medicine = result.medicines.single;

      expect(medicine.frequency, 'Unknown');
      expect(medicine.reminderTimes, isEmpty);
      expect(medicine.reminderWeekdays, isEmpty);
      expect(medicine.durationDays, isNull);
      expect(medicine.quantity, isNull);
    });

    test('missing backend URL provides a run/build configuration hint', () async {
      final ai = AIService(backendBaseUrl: '');

      await expectLater(
        ai.analyzePrescriptionImage(Uint8List.fromList([1])),
        throwsA(
          isA<AIBackendException>().having(
            (error) => error.message,
            'message',
            contains('--dart-define=AI_BACKEND_URL'),
          ),
        ),
      );
    });

    test('rejects oversized prescription images before making a request', () async {
      final ai = AIService(backendBaseUrl: '');

      await expectLater(
        ai.analyzePrescriptionImage(
          Uint8List(AIService.maxPrescriptionImageBytes + 1),
        ),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('AiAgentService SQLite context & actions', () {
    test('refuses to save scanned medicine without confirmed duration and stock', () async {
      final item = ScannedMedicineItem(
        name: 'Test medicine',
        dosage: '1 tablet',
        frequency: 'Daily',
        reminderTimes: const ['09:00'],
      );
      final agent = AiAgentService(getDatabase: () async => database);

      await expectLater(
        agent.saveScannedMedicines(uid: 'user-1', items: [item]),
        throwsA(isA<FormatException>()),
      );
      expect(
        await database.query(
          'medicines',
          where: 'uid = ?',
          whereArgs: ['user-1'],
        ),
        isEmpty,
      );
    });

    test('refuses to save a weekly scanned medicine without confirmed weekdays', () async {
      final item = ScannedMedicineItem(
        name: 'Weekly medicine',
        dosage: '1 tablet',
        frequency: 'Weekly',
        reminderTimes: const ['09:00'],
        durationDays: 14,
        quantity: 2,
      );
      final agent = AiAgentService(getDatabase: () async => database);

      await expectLater(
        agent.saveScannedMedicines(uid: 'user-1', items: [item]),
        throwsA(isA<FormatException>()),
      );
    });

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
    test('sends authenticated request to backend and parses assistant action', () async {
      final mockClient = MockClient((request) async {
        expect(request.url.path, '/api/ai/assistant');
        expect(request.headers['authorization'], 'Bearer test-token');
        final requestBody = jsonDecode(request.body) as Map<String, dynamic>;
        expect(requestBody['user_message'], 'Mark my Panadol as taken');
        expect(requestBody['context'], isA<String>());
        return http.Response(
          jsonEncode({
            'reply': 'Sure, I will mark your evening Panadol dose as taken.\n[ACTION: {"type": "mark_dose_taken", "scheduleId": 42, "medicineName": "Panadol"}]',
          }),
          200,
        );
      });

      final ai = AIService(
        backendBaseUrl: 'https://proxy.example.test',
        idTokenProvider: () async => 'test-token',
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
      final ai = AIService(backendBaseUrl: '');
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

  test('AiConfigService loads, saves, and clears custom AI configuration', () async {
    SharedPreferences.setMockInitialValues({
      'custom_openrouter_api_key': 'sk-or-test-key',
      'custom_gemini_api_key': 'AIza-test-key',
      'custom_ai_backend_url': 'https://proxy.example.test',
    });
    final config = AiConfigService();
    addTearDown(config.resetCacheForTest);

    await config.initialize();
    expect(config.openRouterApiKey, 'sk-or-test-key');
    expect(config.geminiApiKey, 'AIza-test-key');
    expect(config.effectiveBackendUrl, 'https://proxy.example.test');
    expect(config.isBackendConfigured, isTrue);
    expect(config.isAiConfigured, isTrue);

    await config.saveConfiguration(
      backendUrl: '',
      openRouterKey: 'sk-or-updated',
      geminiKey: '',
    );
    expect(config.effectiveBackendUrl, isEmpty);
    expect(config.isBackendConfigured, isFalse);
    expect(config.openRouterApiKey, 'sk-or-updated');
    expect(config.geminiApiKey, isNull);
    expect(config.hasDirectProviderKey, isTrue);

    await config.clearCustomConfiguration();
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.containsKey('custom_openrouter_api_key'), isFalse);
    expect(preferences.containsKey('custom_gemini_api_key'), isFalse);
    expect(preferences.containsKey('custom_ai_backend_url'), isFalse);
    expect(config.openRouterApiKey, isNull);
    expect(config.geminiApiKey, isNull);
    expect(config.effectiveBackendUrl, isEmpty);
  });

  test('analyzePrescriptionImage works directly with OpenRouter key', () async {
    final mockClient = MockClient((request) async {
      expect(request.url.host, 'openrouter.ai');
      expect(request.url.path, '/api/v1/chat/completions');
      expect(request.headers['authorization'], 'Bearer sk-or-test');
      return http.Response(
        jsonEncode({
          'choices': [
            {
              'message': {
                'content': jsonEncode({
                  'summary': 'Panadol strip',
                  'notes': '',
                  'medicines': [
                    {
                      'name': 'Panadol 500mg',
                      'dosage': '500mg',
                      'frequency': 'Unknown',
                      'reminderTimes': [],
                      'reminderWeekdays': [],
                      'durationDays': null,
                      'quantity': null,
                      'notes': 'Paracetamol tablets',
                      'estimatedPricePkr': 0,
                    },
                  ],
                }),
              },
            },
          ],
        }),
        200,
      );
    });

    final ai = AIService(
      openRouterApiKey: 'sk-or-test',
      client: mockClient,
    );
    final result = await ai.analyzePrescriptionImage(Uint8List.fromList([1, 2, 3]));
    expect(result.medicines, hasLength(1));
    expect(result.medicines.single.name, 'Panadol 500mg');
    expect(result.medicines.single.dosage, '500mg');
    expect(result.medicines.single.frequency, 'Unknown');
  });

  test('analyzePrescriptionImage falls back to Gemini Vision when OpenRouter fails', () async {
    final requestedHosts = <String>[];
    final mockClient = MockClient((request) async {
      requestedHosts.add(request.url.host);
      if (request.url.host == 'openrouter.ai') {
        return http.Response('{"error": {"message": "down"}}', 503);
      }
      expect(request.url.host, 'generativelanguage.googleapis.com');
      expect(request.headers['x-goog-api-key'], 'AIza-test');
      return http.Response(
        jsonEncode({
          'candidates': [
            {
              'content': {
                'parts': [
                  {
                    'text': jsonEncode({
                      'summary': 'Detected from packaging',
                      'notes': '',
                      'medicines': [
                        {
                          'name': 'Panadol',
                          'dosage': '500mg',
                          'frequency': 'Unknown',
                          'reminderTimes': [],
                          'durationDays': null,
                          'quantity': null,
                        },
                      ],
                    }),
                  },
                ],
              },
            },
          ],
        }),
        200,
      );
    });

    final ai = AIService(
      openRouterApiKey: 'sk-or-test',
      geminiApiKey: 'AIza-test',
      client: mockClient,
    );
    final result = await ai.analyzePrescriptionImage(Uint8List.fromList([1, 2, 3]));
    expect(requestedHosts, contains('openrouter.ai'));
    expect(requestedHosts, contains('generativelanguage.googleapis.com'));
    expect(result.medicines.single.name, 'Panadol');
  });

  test('chatWithAssistant works directly with OpenRouter key and parses action', () async {
    final mockClient = MockClient((request) async {
      expect(request.url.host, 'openrouter.ai');
      expect(request.headers['authorization'], 'Bearer sk-or-test');
      return http.Response(
        jsonEncode({
          'choices': [
            {
              'message': {
                'content': 'Marking Panadol taken now.\n[ACTION: {"type": "mark_dose_taken", "scheduleId": 7, "medicineName": "Panadol"}]',
              },
            },
          ],
        }),
        200,
      );
    });

    final ai = AIService(
      openRouterApiKey: 'sk-or-test',
      client: mockClient,
    );
    const ctx = AiAppContext(
      medicines: [],
      todayDoses: [
        TodayDoseInfo(
          scheduleId: 7,
          medicineId: 1,
          medicineName: 'Panadol',
          dosage: '500mg',
          scheduledTime: '20:00',
          status: 'pending',
        ),
      ],
      taken7Days: 0,
      total7Days: 1,
      streakDays: 0,
    );
    final response = await ai.chatWithAssistant(
      userMessage: 'I took my Panadol',
      appContext: ctx,
    );
    expect(response.usedFallback, isFalse);
    expect(response.reply, 'Marking Panadol taken now.');
    expect(response.action?.type, 'mark_dose_taken');
    expect(response.action?.scheduleId, 7);
    expect(response.action?.medicineName, 'Panadol');
  });

  test('backend provider errors are reported without exposing response bodies', () async {
    final ai = AIService(
      backendBaseUrl: 'https://proxy.example.test',
      idTokenProvider: () async => 'test-token',
      client: MockClient((request) async => http.Response(
        jsonEncode({'detail': 'AI request limit reached.'}),
        429,
      )),
    );

    await expectLater(
      ai.generateMedicineExplanation(
        name: 'Unknown medicine',
        dosage: '1 tablet',
        frequency: 'daily',
      ),
      throwsA(isA<AIBackendException>().having((error) => error.statusCode, 'status', 429)),
    );
  });

  group('UserDataService 1-month demo seeder', () {
    test('seeds 4 medicines and 37 days of schedules readable by AiAgentService', () async {
      final service = UserDataService(
        cancelMedicineNotifications: (_) async {},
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
