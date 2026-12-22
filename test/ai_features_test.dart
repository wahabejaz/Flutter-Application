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
import 'package:medicine_reminder_app/services/ai_chat_history_service.dart';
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

  test('analyzePrescriptionImage falls back across Gemini models on 404', () async {
    final requestedPaths = <String>[];
    final mockClient = MockClient((request) async {
      requestedPaths.add(request.url.path);
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      expect(
        (body['generationConfig'] as Map<String, dynamic>?)?['responseMimeType'],
        'application/json',
      );
      if (request.url.path.contains('gemini-3.5-flash-lite')) {
        return http.Response(
          jsonEncode({
            'error': {'message': 'Model unavailable for project'},
          }),
          404,
        );
      }
      expect(request.url.path, contains('gemini-3-flash-preview'));
      expect(request.url.path, isNot(contains('gemini-2.5-flash')));
      return http.Response(
        jsonEncode({
          'candidates': [
            {
              'content': {
                'parts': [
                  {
                    'thought': true,
                    'text': 'Internal reasoning with {braces} that must be ignored',
                  },
                  {
                    'text': jsonEncode({
                      'summary': 'Detected from Gemini 3 Flash',
                      'notes': '',
                      'medicines': [
                        {
                          'name': 'Risek',
                          'dosage': '20mg',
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
      openRouterApiKey: '',
      geminiApiKey: 'AIza-test',
      client: mockClient,
    );
    final result = await ai.analyzePrescriptionImage(Uint8List.fromList([1, 2, 3]));
    expect(requestedPaths.any((p) => p.contains('gemini-3.5-flash-lite')), isTrue);
    expect(requestedPaths.any((p) => p.contains('gemini-3-flash-preview')), isTrue);
    expect(result.medicines.single.name, 'Risek');
  });

  test('direct OpenRouter and Gemini errors include sanitized detail without leaking keys', () async {
    final openRouterAi = AIService(
      openRouterApiKey: 'sk-or-secret-value',
      client: MockClient(
        (_) async => http.Response(
          jsonEncode({
            'error': {
              'message': 'Upstream overloaded for sk-or-secret-value',
            },
          }),
          503,
        ),
      ),
    );
    await expectLater(
      openRouterAi.analyzePrescriptionImage(Uint8List.fromList([1, 2, 3])),
      throwsA(
        isA<AIBackendException>()
            .having((e) => e.statusCode, 'status', 503)
            .having((e) => e.message, 'message', contains('Upstream overloaded'))
            .having((e) => e.message, 'message', isNot(contains('sk-or-secret-value'))),
      ),
    );

    final geminiAi = AIService(
      openRouterApiKey: '',
      geminiApiKey: 'AIza-secret-value',
      client: MockClient(
        (_) async => http.Response(
          jsonEncode({
            'error': {
              'message': 'Model not found for AIza-secret-value',
            },
          }),
          404,
        ),
      ),
    );
    await expectLater(
      geminiAi.analyzePrescriptionImage(Uint8List.fromList([1, 2, 3])),
      throwsA(
        isA<AIBackendException>()
            .having((e) => e.statusCode, 'status', 404)
            .having((e) => e.message, 'message', contains('Model not found'))
            .having((e) => e.message, 'message', isNot(contains('AIza-secret-value'))),
      ),
    );
  });

  test('custom Gemini key takes priority over built-in OpenRouter when saved alone', () async {
    SharedPreferences.setMockInitialValues({
      'custom_gemini_api_key': 'AIza-custom-only',
    });
    final config = AiConfigService();
    addTearDown(config.resetCacheForTest);
    await config.initialize();

    expect(config.preferCustomGeminiKey, isTrue);

    final requestedHosts = <String>[];
    final ai = AIService(
      configService: config,
      client: MockClient((request) async {
        requestedHosts.add(request.url.host);
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {
                      'text': jsonEncode({
                        'summary': 'Direct Gemini',
                        'notes': '',
                        'medicines': [
                          {
                            'name': 'Brufen',
                            'dosage': '400mg',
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
      }),
    );
    final result = await ai.analyzePrescriptionImage(Uint8List.fromList([1, 2, 3]));
    expect(requestedHosts, ['generativelanguage.googleapis.com']);
    expect(result.medicines.single.name, 'Brufen');
  });

  test('detectImageMimeType identifies JPEG, PNG, and WebP magic bytes', () {
    expect(
      AIService.detectImageMimeType(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0])),
      'image/jpeg',
    );
    expect(
      AIService.detectImageMimeType(
        Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
      ),
      'image/png',
    );
    expect(
      AIService.detectImageMimeType(
        Uint8List.fromList([
          0x52, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x00,
          0x57, 0x45, 0x42, 0x50,
        ]),
      ),
      'image/webp',
    );
    expect(AIService.detectImageMimeType(Uint8List.fromList([1, 2, 3])), isNull);
  });

  test('agentic chat parses and executes add_medicine, update_stock, and delete_medicine', () async {
    final mockClient = MockClient((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final messages = body['messages'] as List<dynamic>;
      final lastUser = (messages.last as Map<String, dynamic>)['content'] as String;

      if (lastUser.contains('Add Augmentin')) {
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'content':
                      'I have added Augmentin 625mg twice daily.\n'
                      '[ACTION: {"type": "add_medicine", "name": "Augmentin", "dosage": "625mg", "frequency": "Daily", "reminderTimes": ["8am", "8:00 PM"], "durationDays": 7, "stockCount": 14, "notes": "After meal"}]',
                },
              },
            ],
          }),
          200,
        );
      }
      if (lastUser.contains('Update Augmentin stock')) {
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'content':
                      'Updated your Augmentin stock.\n'
                      '[ACTION: {"type": "update_stock", "medicineName": "Augmentin", "stockCount": 28}]',
                },
              },
            ],
          }),
          200,
        );
      }
      return http.Response(
        jsonEncode({
          'choices': [
            {
              'message': {
                'content':
                    'Removed Augmentin from your schedule.\n'
                    '[ACTION: {"type": "delete_medicine", "medicineName": "Augmentin"}]',
              },
            },
          ],
        }),
        200,
      );
    });

    final ai = AIService(openRouterApiKey: 'sk-or-test', client: mockClient);
    final agent = AiAgentService(getDatabase: () async => database);
    final now = DateTime(2026, 12, 22, 10, 0);

    // 1. Add medicine via chat
    var ctx = await agent.loadContext('chat-user', nowOverride: now);
    final addRes = await ai.chatWithAssistant(
      userMessage: 'Add Augmentin 625mg at 8am and 8pm for 7 days',
      appContext: ctx,
    );
    expect(addRes.action, isNotNull);
    expect(addRes.action!.type, 'add_medicine');
    expect(addRes.action!.medicineName, 'Augmentin');
    expect(addRes.action!.reminderTimes, ['08:00', '20:00']);

    final execAdd = await agent.executeAction(
      uid: 'chat-user',
      action: addRes.action!,
      nowOverride: now,
    );
    expect(execAdd.success, isTrue);

    ctx = await agent.loadContext('chat-user', nowOverride: now);
    expect(ctx.medicines.single.name, 'Augmentin');
    expect(ctx.medicines.single.stockCount, 14);
    // 20:00 is after 10:00 today, so 1 pending dose is scheduled for today
    expect(ctx.todayPendingCount, 1);

    // 2. Update stock via chat
    final stockRes = await ai.chatWithAssistant(
      userMessage: 'Update Augmentin stock to 28',
      appContext: ctx,
    );
    expect(stockRes.action?.type, 'update_stock');
    final execStock = await agent.executeAction(
      uid: 'chat-user',
      action: stockRes.action!,
      nowOverride: now,
    );
    expect(execStock.success, isTrue);
    ctx = await agent.loadContext('chat-user', nowOverride: now);
    expect(ctx.medicines.single.stockCount, 28);

    // 3. Delete medicine via chat
    final delRes = await ai.chatWithAssistant(
      userMessage: 'Remove Augmentin',
      appContext: ctx,
    );
    expect(delRes.action?.type, 'delete_medicine');
    final execDel = await agent.executeAction(
      uid: 'chat-user',
      action: delRes.action!,
      nowOverride: now,
    );
    expect(execDel.success, isTrue);
    ctx = await agent.loadContext('chat-user', nowOverride: now);
    expect(ctx.medicines, isEmpty);
  });

  test('offline assistant fallback parses natural add-medicine commands', () async {
    final ai = AIService(backendBaseUrl: '');
    const emptyCtx = AiAppContext(
      medicines: [],
      todayDoses: [],
      taken7Days: 0,
      total7Days: 0,
      streakDays: 0,
    );

    final res = await ai.chatWithAssistant(
      userMessage: 'Add Panadol 500mg daily at 8am and 8pm for 5 days stock 10',
      appContext: emptyCtx,
    );
    expect(res.usedFallback, isTrue);
    expect(res.action, isNotNull);
    expect(res.action!.type, 'add_medicine');
    expect(res.action!.medicineName, 'Panadol');
    expect(res.action!.dosage, '500mg');
    expect(res.action!.reminderTimes, ['08:00', '20:00']);
    expect(res.action!.durationDays, 5);
    expect(res.action!.stockCount, 10);
  });

  test('AiChatHistoryService persists messages per user and clears on reset', () async {
    SharedPreferences.setMockInitialValues({});
    final historyService = AiChatHistoryService();

    await historyService.saveMessages('user-a', const [
      AiChatMessage(role: 'user', text: 'Add Panadol 500mg'),
      AiChatMessage(
        role: 'assistant',
        text: 'Added Panadol to your schedule.',
        actionNote: 'Added Panadol (500mg) — Daily at 09:00',
      ),
    ]);
    await historyService.saveMessages('user-b', const [
      AiChatMessage(role: 'user', text: 'Hello from B'),
    ]);

    final loadedA = await historyService.loadMessages('user-a');
    final loadedB = await historyService.loadMessages('user-b');
    expect(loadedA, hasLength(2));
    expect(loadedA.last.actionNote, contains('Added Panadol'));
    expect(loadedB, hasLength(1));
    expect(loadedB.single.text, 'Hello from B');

    final userDataService = UserDataService(
      cancelMedicineNotifications: (_) async {},
    );
    await userDataService.clearCurrentUserData('user-a');
    expect(await historyService.loadMessages('user-a'), isEmpty);
    expect(await historyService.loadMessages('user-b'), hasLength(1));
  });

  test('scanner extracts formula, documentType, and enriches fallback PKR prices', () async {
    final ai = AIService(
      openRouterApiKey: '',
      geminiApiKey: 'AIza-test',
      client: MockClient((_) async {
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {
                      'text': jsonEncode({
                        'documentType': 'medicine',
                        'summary': 'Panadol blister pack',
                        'notes': '',
                        'medicines': [
                          {
                            'name': 'Panadol',
                            'formula': '',
                            'commonUse': '',
                            'dosage': '500 mg',
                            'frequency': 'Unknown',
                            'reminderTimes': [],
                            'estimatedPricePkr': 0,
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
      }),
    );

    final singleResult = await ai.analyzePrescriptionImage(
      Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]),
    );
    expect(singleResult.isSingleMedicine, isTrue);
    expect(singleResult.medicines.single.formula, contains('Paracetamol'));
    expect(singleResult.medicines.single.commonUse, isNotEmpty);
    expect(singleResult.medicines.single.estimatedPricePkr, greaterThan(0));

    final rxParsed = ai.parsePrescriptionJson('''
      {
        "documentType": "prescription",
        "summary": "2-medicine clinical Rx",
        "medicines": [
          {"name": "Augmentin", "formula": "Amoxicillin + Clavulanic Acid", "dosage": "625mg", "frequency": "BD", "reminderTimes": ["09:00", "21:00"], "durationDays": 5, "estimatedPricePkr": 560, "priceUnit": "per pack"},
          {"name": "Risek", "formula": "Omeprazole 20mg", "dosage": "20mg", "frequency": "OD", "reminderTimes": ["08:00"], "durationDays": 14, "estimatedPricePkr": 390}
        ]
      }
    ''');
    expect(rxParsed.isSingleMedicine, isFalse);
    expect(rxParsed.documentType, 'prescription');
    expect(rxParsed.medicines, hasLength(2));
    expect(rxParsed.medicines[0].frequency, 'Daily');
    expect(rxParsed.medicines[0].formula, 'Amoxicillin + Clavulanic Acid');
    expect(rxParsed.totalEstimatedPkr, 950);
  });

  test('multi-turn Gemini chat sends systemInstruction and executes multiple add_medicine actions', () async {
    late Map<String, dynamic> capturedPayload;
    final ai = AIService(
      openRouterApiKey: '',
      geminiApiKey: 'AQ.test-key',
      client: MockClient((request) async {
        capturedPayload = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {
                      'text':
                          'I have scheduled both Panadol and Risek for you!\n'
                          '[ACTION: {"type":"add_medicine","name":"Panadol","dosage":"500mg","frequency":"Daily","reminderTimes":["08:00","20:00"],"durationDays":5,"stockCount":10}]\n'
                          '[ACTION: {"type":"add_medicine","name":"Risek","dosage":"20mg","frequency":"Daily","reminderTimes":["07:30"],"durationDays":14,"stockCount":14}]',
                    },
                  ],
                },
              },
            ],
          }),
          200,
        );
      }),
    );

    final agent = AiAgentService(getDatabase: () async => database);
    final now = DateTime(2026, 12, 22, 7, 0);
    final ctx = await agent.loadContext('multi-user', nowOverride: now);

    final chatRes = await ai.chatWithAssistant(
      userMessage: 'Twice daily at 8am and 8pm for 5 days, and also add Risek 20mg at 7:30am for 14 days',
      appContext: ctx,
      history: const [
        {'role': 'user', 'content': 'I want to add Panadol 500mg'},
        {'role': 'assistant', 'content': 'How often and at what times would you like to take Panadol?'},
      ],
    );

    // Verify native Gemini systemInstruction and multi-turn contents structure
    expect(capturedPayload['systemInstruction'], isA<Map>());
    final contents = capturedPayload['contents'] as List<dynamic>;
    expect(contents, hasLength(3));
    expect((contents[0] as Map)['role'], 'user');
    expect((contents[1] as Map)['role'], 'model');
    expect((contents[2] as Map)['role'], 'user');

    // Verify both actions parsed cleanly without leaking [ACTION: ...] into reply
    expect(chatRes.reply, 'I have scheduled both Panadol and Risek for you!');
    expect(chatRes.actions, hasLength(2));

    final batchExec = await agent.executeActions(
      uid: 'multi-user',
      actions: chatRes.actions,
      nowOverride: now,
    );
    expect(batchExec.success, isTrue);

    final updatedCtx = await agent.loadContext('multi-user', nowOverride: now);
    expect(updatedCtx.medicines.map((m) => m.name), containsAll(['Panadol', 'Risek']));
    // At 07:00, today's 07:30, 08:00, and 20:00 doses are all scheduled pending
    expect(updatedCtx.todayPendingCount, 3);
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
