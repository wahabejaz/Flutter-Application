import 'dart:typed_data';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';

import '../../config/app_policy.dart';
import '../../models/scanned_prescription_model.dart';
import '../../routes/app_routes.dart';
import '../../services/ai_agent_service.dart';
import '../../services/ai_config_service.dart';
import '../../services/ai_service.dart';
import '../../services/notification_service.dart';
import '../../services/reminder_scheduler.dart';
import '../../utils/form_validators.dart';
import '../../widgets/ai_config_dialog.dart';

enum _SheetOutcome { saved, skipped, cancelled }

/// Dual-Mode AI Medicine & Prescription Scanner Screen.
///
/// Supports two agentic workflows:
/// 1. Single Medicine Image: identifies brand, generic formula, common use, and
///    Pakistani retail price estimate in PKR, asks whether to schedule it,
///    interactively collects frequency/times/duration/stock, and schedules it.
/// 2. Multi-Medicine Prescription Image: extracts all listed medicines with
///    their formulas, PKR estimates, total PKR cost, and visible prescription
///    shorthand (OD/BD/TDS/SOS), lets the user choose which medicines to take,
///    walks through confirming schedule details for each, and schedules them all.
class PrescriptionScannerScreen extends StatefulWidget {
  const PrescriptionScannerScreen({super.key});

  @override
  State<PrescriptionScannerScreen> createState() =>
      _PrescriptionScannerScreenState();
}

class _PrescriptionScannerScreenState extends State<PrescriptionScannerScreen> {
  static const List<String> _weekdayLabels = [
    'Mon',
    'Tue',
    'Wed',
    'Thu',
    'Fri',
    'Sat',
    'Sun',
  ];

  final ImagePicker _picker = ImagePicker();
  final AIService _aiService = AIService();

  Uint8List? _imageBytes;
  String _mimeType = 'image/jpeg';
  bool _isAnalyzing = false;
  bool _isSaving = false;
  bool _hasImageTransferConsent = false;
  bool _didModifyScheduleInChat = false;
  String? _errorMessage;
  PrescriptionScanResult? _scanResult;

  bool _needsConfirmation(ScannedMedicineItem medicine) =>
      medicine.name.trim().isEmpty ||
      medicine.dosage.trim().isEmpty ||
      medicine.frequency == 'Unknown' ||
      medicine.durationDays == null ||
      medicine.quantity == null ||
      (medicine.frequency == 'Weekly' && medicine.reminderWeekdays.isEmpty) ||
      (medicine.frequency != 'As Needed' && medicine.reminderTimes.isEmpty);

  Future<void> _pickImage(ImageSource source) async {
    try {
      final file = await _picker.pickImage(
        source: source,
        maxWidth: 1600,
        imageQuality: 85,
      );
      if (file == null || !mounted) return;

      final fileName = file.name.isNotEmpty ? file.name : file.path;
      final lower = fileName.toLowerCase();
      final extMime = switch (lower) {
        _ when lower.endsWith('.png') => 'image/png',
        _ when lower.endsWith('.jpg') || lower.endsWith('.jpeg') =>
          'image/jpeg',
        _ when lower.endsWith('.webp') => 'image/webp',
        _ => null,
      };
      final fileLength = await file.length();
      if (!mounted) return;
      if (fileLength > AIService.maxPrescriptionImageBytes) {
        setState(() {
          _imageBytes = null;
          _scanResult = null;
          _errorMessage = 'Choose an image smaller than 6 MB.';
        });
        return;
      }
      final bytes = await file.readAsBytes();
      if (!mounted) return;
      if (bytes.isEmpty) {
        setState(() {
          _imageBytes = null;
          _scanResult = null;
          _errorMessage = 'The selected image is empty. Choose another image.';
        });
        return;
      }
      final mime = AIService.detectImageMimeType(bytes) ?? extMime;
      if (mime == null) {
        setState(() {
          _imageBytes = null;
          _scanResult = null;
          _errorMessage = 'Choose a JPEG, PNG, or WebP image.';
        });
        return;
      }

      setState(() {
        _imageBytes = bytes;
        _mimeType = mime;
        _scanResult = null;
        _errorMessage = null;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _imageBytes = null;
          _scanResult = null;
          _errorMessage =
              'Could not load the image. Check permissions and try again.';
        });
      }
    }
  }

  Future<void> _analyzePrescription() async {
    if (_imageBytes == null || _isAnalyzing) return;
    if (!_aiService.isAiConfigured) {
      setState(() {
        _errorMessage = AiConfigService.backendConfigurationHint;
      });
      return;
    }

    if (!_hasImageTransferConsent) {
      final consent = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Send image to AI Scanner?'),
          content: const Text(
            'The selected medicine or prescription photo will be sent to the configured AI service to identify formulas, estimated PKR prices, and dosage instructions. Verify extracted details against the original packaging or prescription before use.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('Analyze image'),
            ),
          ],
        ),
      );
      if (consent != true || !mounted) return;
      _hasImageTransferConsent = true;
    }

    setState(() {
      _isAnalyzing = true;
      _errorMessage = null;
    });

    try {
      final result = await _aiService.analyzePrescriptionImage(
        _imageBytes!,
        mimeType: _mimeType,
      );
      if (!mounted) return;
      setState(() {
        _scanResult = result;
        _isAnalyzing = false;
        if (result.medicines.isEmpty) {
          _errorMessage =
              'No medicines were detected in this image. Try a clearer photo of the medicine label or prescription.';
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isAnalyzing = false;
        _errorMessage = e is FormatException
            ? 'The AI response could not be read. Try a clearer photo.'
            : e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  /// Launches the interactive step-by-step agentic setup flow across all
  /// currently selected medicines (1 medicine for single-medicine scans, or
  /// 1..N medicines for prescriptions) and schedules them via [AiAgentService].
  Future<void> _startGuidedAgenticSchedule() async {
    final result = _scanResult;
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (result == null || uid == null || _isSaving) return;

    final candidates = result.medicines.where((m) => m.selected).toList();
    if (candidates.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Select at least one medicine to schedule.')),
      );
      return;
    }

    for (var i = 0; i < candidates.length; i++) {
      final item = candidates[i];
      final outcome = await _showAgenticScheduleSheet(
        item,
        stepIndex: i,
        totalSteps: candidates.length,
        allowSkip: candidates.length > 1,
      );
      if (!mounted) return;
      if (outcome == _SheetOutcome.cancelled) {
        return;
      }
      if (outcome == _SheetOutcome.skipped) {
        setState(() => item.selected = false);
      }
    }

    final readyToSave = result.medicines
        .where((m) => m.selected && !_needsConfirmation(m))
        .toList();
    if (readyToSave.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('No medicines were confirmed for scheduling.'),
        ),
      );
      return;
    }

    setState(() => _isSaving = true);
    try {
      final notificationService = Provider.of<NotificationService>(
        context,
        listen: false,
      );
      final agentService = AiAgentService(
        scheduler: ReminderScheduler(notificationService: notificationService),
      );
      final saved = await agentService.saveScannedMedicines(
        uid: uid,
        items: readyToSave,
      );

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Scheduled $saved medicine(s) and set your reminders!',
          ),
        ),
      );
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _isSaving = false);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Failed to save medicines: $e')));
    }
  }

  Future<void> _continueInAiChat() async {
    final result = _scanResult;
    if (result == null || result.medicines.isEmpty) return;

    final selected = result.medicines.where((m) => m.selected).toList();
    final targetList = selected.isNotEmpty ? selected : result.medicines;

    final summaryLines = targetList.map((m) {
      final formulaPart = m.formula.isNotEmpty ? ', Formula: ${m.formula}' : '';
      final pricePart = m.estimatedPricePkr > 0
          ? ', Est. Rs. ${m.estimatedPricePkr.toStringAsFixed(0)}'
          : '';
      final schedPart = m.frequency != 'Unknown'
          ? ', ${m.frequency}${m.reminderTimes.isNotEmpty ? " at ${m.reminderTimes.join("/")}" : ""}${m.durationDays != null ? " for ${m.durationDays} days" : ""}'
          : '';
      return '${m.name} (${m.dosage.isEmpty ? "standard dose" : m.dosage}$formulaPart$pricePart$schedPart)';
    }).join('; ');

    final prompt = targetList.length == 1
        ? 'I just scanned $summaryLines. Tell me briefly about it and help me add it to my schedule.'
        : 'I just scanned a prescription with ${targetList.length} medicines: $summaryLines. Help me add them to my schedule.';

    final modified = await Navigator.pushNamed(
      context,
      AppRoutes.aiAssistant,
      arguments: prompt,
    );
    if (modified == true && mounted) {
      _didModifyScheduleInChat = true;
      Navigator.of(context).pop(true);
    }
  }

  /// Interactive guided modal bottom sheet asking the user for frequency,
  /// reminder times / weekdays, duration, and starting stock for [item].
  Future<_SheetOutcome> _showAgenticScheduleSheet(
    ScannedMedicineItem item, {
    required int stepIndex,
    required int totalSteps,
    required bool allowSkip,
  }) async {
    final nameCtrl = TextEditingController(text: item.name);
    final dosageCtrl = TextEditingController(
      text: item.dosage.isEmpty ? '1 tablet' : item.dosage,
    );

    String frequency = const {
      'Daily',
      'Weekly',
      'Monthly',
      'As Needed',
    }.contains(item.frequency)
        ? item.frequency
        : 'Daily';

    List<String> times = item.reminderTimes.isNotEmpty
        ? List<String>.from(item.reminderTimes)
        : (frequency == 'As Needed' ? <String>[] : <String>['09:00']);

    final timesCtrl = TextEditingController(text: times.join(', '));
    final weekdays = item.reminderWeekdays.isNotEmpty
        ? List<int>.from(item.reminderWeekdays)
        : <int>[DateTime.now().weekday];

    int selectedDuration = item.durationDays ?? 7;
    final durationCtrl = TextEditingController(
      text: selectedDuration.toString(),
    );

    int computeSuggestedStock(String freq, List<String> tList, int days) {
      if (freq == 'As Needed') return 10;
      final dosesPerCycle = tList.isEmpty ? 1 : tList.length;
      final raw = switch (freq) {
        'Weekly' => ((days / 7).ceil() * weekdays.length * dosesPerCycle),
        'Monthly' => ((days / 30).ceil() * dosesPerCycle),
        _ => days * dosesPerCycle,
      };
      return raw.clamp(1, 500);
    }

    var userEditedStock = item.quantity != null;
    final initialStock =
        item.quantity ?? computeSuggestedStock(frequency, times, selectedDuration);
    final quantityCtrl = TextEditingController(text: initialStock.toString());
    final notesCtrl = TextEditingController(text: item.notes);
    final priceCtrl = TextEditingController(
      text: item.estimatedPricePkr.toStringAsFixed(0),
    );

    String? sheetError;
    List<String> resolvedTimes = List<String>.from(times);

    String activePresetKey() {
      if (frequency == 'As Needed') return 'as_needed';
      if (frequency == 'Weekly') return 'weekly';
      if (frequency == 'Monthly') return 'monthly';
      if (times.length == 2) return 'twice';
      if (times.length >= 3) return 'thrice';
      return 'once';
    }

    final outcome = await showModalBottomSheet<_SheetOutcome>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final colorScheme = Theme.of(ctx).colorScheme;
          final currentPreset = activePresetKey();

          void syncStockIfAuto() {
            if (!userEditedStock) {
              final d = int.tryParse(durationCtrl.text.trim()) ?? selectedDuration;
              final parsedT =
                  AiAgentService.parseFlexibleTimes(timesCtrl.text.trim()) ??
                  times;
              quantityCtrl.text = computeSuggestedStock(
                frequency,
                parsedT,
                d,
              ).toString();
            }
          }

          void applyFrequencyPreset(String preset) {
            setSheetState(() {
              switch (preset) {
                case 'once':
                  frequency = 'Daily';
                  times = ['09:00'];
                case 'twice':
                  frequency = 'Daily';
                  times = ['09:00', '21:00'];
                case 'thrice':
                  frequency = 'Daily';
                  times = ['08:00', '14:00', '20:00'];
                case 'weekly':
                  frequency = 'Weekly';
                  if (times.isEmpty) times = ['09:00'];
                  if (weekdays.isEmpty) weekdays.add(DateTime.now().weekday);
                case 'monthly':
                  frequency = 'Monthly';
                  if (times.isEmpty) times = ['09:00'];
                case 'as_needed':
                  frequency = 'As Needed';
                  times = [];
              }
              timesCtrl.text = times.join(', ');
              sheetError = null;
              syncStockIfAuto();
            });
          }

          Future<void> pickAdditionalTime() async {
            final picked = await showTimePicker(
              context: ctx,
              initialTime: const TimeOfDay(hour: 9, minute: 0),
            );
            if (picked == null) return;
            final formatted =
                '${picked.hour.toString().padLeft(2, '0')}:${picked.minute.toString().padLeft(2, '0')}';
            setSheetState(() {
              final current =
                  AiAgentService.parseFlexibleTimes(timesCtrl.text.trim()) ??
                  List<String>.from(times);
              if (!current.contains(formatted) &&
                  current.length < AppPolicy.maxReminderTimes) {
                current.add(formatted);
                current.sort();
              }
              times = current;
              timesCtrl.text = times.join(', ');
              sheetError = null;
              syncStockIfAuto();
            });
          }

          return Padding(
            padding: EdgeInsets.only(
              left: 20,
              right: 20,
              bottom: MediaQuery.of(ctx).viewInsets.bottom + 16,
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.smart_toy_outlined,
                        color: colorScheme.primary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          totalSteps > 1
                              ? 'Medicine ${stepIndex + 1} of $totalSteps: ${item.name.isEmpty ? "Confirm Medicine" : item.name}'
                              : 'Schedule ${item.name.isEmpty ? "Medicine" : item.name}',
                          style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (item.formula.isNotEmpty || item.estimatedPricePkr > 0) ...[
                    const SizedBox(height: 8),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: colorScheme.secondaryContainer.withValues(
                          alpha: 0.65,
                        ),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        [
                          if (item.formula.isNotEmpty)
                            'Formula: ${item.formula}',
                          if (item.estimatedPricePkr > 0)
                            'Est. Rs. ${item.estimatedPricePkr.toStringAsFixed(0)}',
                        ].join('  •  '),
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: colorScheme.onSecondaryContainer,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 14),

                  // 1. Name & Dosage row
                  Row(
                    children: [
                      Expanded(
                        flex: 3,
                        child: TextField(
                          controller: nameCtrl,
                          decoration: const InputDecoration(
                            labelText: 'Medicine Name',
                            isDense: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        flex: 2,
                        child: TextField(
                          controller: dosageCtrl,
                          decoration: const InputDecoration(
                            labelText: 'Dosage',
                            hintText: '500mg / 1 tab',
                            isDense: true,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),

                  // 2. Frequency quick-select
                  Text(
                    '1. How often will you take it?',
                    style: Theme.of(ctx).textTheme.labelLarge,
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final entry in const [
                        ('once', 'Once Daily'),
                        ('twice', 'Twice Daily'),
                        ('thrice', '3x Daily'),
                        ('weekly', 'Weekly'),
                        ('monthly', 'Monthly'),
                        ('as_needed', 'As Needed'),
                      ])
                        ChoiceChip(
                          label: Text(entry.$2),
                          selected: currentPreset == entry.$1,
                          onSelected: (_) => applyFrequencyPreset(entry.$1),
                        ),
                    ],
                  ),

                  if (frequency == 'Weekly') ...[
                    const SizedBox(height: 12),
                    Text(
                      'Which days of the week?',
                      style: Theme.of(ctx).textTheme.labelLarge,
                    ),
                    const SizedBox(height: 4),
                    Wrap(
                      spacing: 4,
                      children: _weekdayLabels.indexed.map((entry) {
                        final weekday = entry.$1 + 1;
                        return FilterChip(
                          label: Text(entry.$2),
                          selected: weekdays.contains(weekday),
                          onSelected: (selected) {
                            setSheetState(() {
                              if (selected) {
                                weekdays.add(weekday);
                              } else {
                                weekdays.remove(weekday);
                              }
                              weekdays.sort();
                              syncStockIfAuto();
                            });
                          },
                        );
                      }).toList(),
                    ),
                  ],

                  if (frequency != 'As Needed') ...[
                    const SizedBox(height: 12),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          '2. Reminder time(s)',
                          style: Theme.of(ctx).textTheme.labelLarge,
                        ),
                        TextButton.icon(
                          onPressed: pickAdditionalTime,
                          icon: const Icon(Icons.access_time, size: 16),
                          label: const Text('Pick time'),
                        ),
                      ],
                    ),
                    TextField(
                      controller: timesCtrl,
                      onChanged: (val) {
                        final parsed = AiAgentService.parseFlexibleTimes(val);
                        if (parsed != null && parsed.isNotEmpty) {
                          setSheetState(() {
                            times = parsed;
                            syncStockIfAuto();
                          });
                        }
                      },
                      decoration: const InputDecoration(
                        hintText: 'e.g. 09:00, 21:00 or 8am, 8pm',
                        isDense: true,
                      ),
                    ),
                  ],

                  const SizedBox(height: 14),
                  Text(
                    frequency == 'As Needed'
                        ? '2. Duration & starting stock'
                        : '3. For how many days & starting stock?',
                    style: Theme.of(ctx).textTheme.labelLarge,
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final d in const [3, 5, 7, 14, 30])
                        ChoiceChip(
                          label: Text('$d days'),
                          selected:
                              int.tryParse(durationCtrl.text.trim()) == d,
                          onSelected: (_) {
                            setSheetState(() {
                              selectedDuration = d;
                              durationCtrl.text = d.toString();
                              syncStockIfAuto();
                            });
                          },
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: durationCtrl,
                          keyboardType: TextInputType.number,
                          onChanged: (_) => setSheetState(syncStockIfAuto),
                          decoration: const InputDecoration(
                            labelText: 'Duration (days)',
                            isDense: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TextField(
                          controller: quantityCtrl,
                          keyboardType: TextInputType.number,
                          onChanged: (_) => userEditedStock = true,
                          decoration: const InputDecoration(
                            labelText: 'Stock (tablets/doses)',
                            isDense: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TextField(
                          controller: priceCtrl,
                          keyboardType: const TextInputType.numberWithOptions(
                            decimal: true,
                          ),
                          decoration: const InputDecoration(
                            labelText: 'Est. PKR',
                            isDense: true,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: notesCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Instructions / Notes (optional)',
                      isDense: true,
                    ),
                  ),

                  if (sheetError != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      sheetError!,
                      style: TextStyle(
                        color: colorScheme.error,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],

                  const SizedBox(height: 16),
                  Row(
                    children: [
                      TextButton(
                        onPressed: () =>
                            Navigator.pop(ctx, _SheetOutcome.cancelled),
                        child: const Text('Cancel'),
                      ),
                      if (allowSkip)
                        TextButton(
                          onPressed: () =>
                              Navigator.pop(ctx, _SheetOutcome.skipped),
                          child: const Text('Skip medicine'),
                        ),
                      const Spacer(),
                      FilledButton.icon(
                        onPressed: () {
                          final parsedDuration = int.tryParse(
                            durationCtrl.text.trim(),
                          );
                          final parsedQuantity = int.tryParse(
                            quantityCtrl.text.trim(),
                          );
                          final parsedPrice = double.tryParse(
                            priceCtrl.text.trim(),
                          );
                          final enteredTimes = timesCtrl.text.trim();
                          final parsedTimes =
                              frequency == 'As Needed' && enteredTimes.isEmpty
                              ? <String>[]
                              : (AiAgentService.parseFlexibleTimes(
                                      enteredTimes,
                                    ) ??
                                    AppValidators.parseReminderTimes(
                                      enteredTimes,
                                    ));

                          String? error;
                          if (nameCtrl.text.trim().isEmpty) {
                            error = 'Enter the medicine name.';
                          } else if (dosageCtrl.text.trim().isEmpty) {
                            error =
                                'Enter the dosage (e.g. 500mg or 1 tablet).';
                          } else if (frequency == 'Weekly' &&
                              weekdays.isEmpty) {
                            error = 'Select at least one day of the week.';
                          } else if (parsedTimes == null ||
                              (frequency != 'As Needed' &&
                                  parsedTimes.isEmpty) ||
                              parsedTimes.length > AppPolicy.maxReminderTimes) {
                            error =
                                'Enter valid reminder times (e.g. 09:00, 21:00 or 8am, 8pm).';
                          } else if (parsedDuration == null ||
                              parsedDuration < 1 ||
                              parsedDuration > 365) {
                            error = 'Enter duration between 1 and 365 days.';
                          } else if (parsedQuantity == null ||
                              parsedQuantity < 0 ||
                              parsedQuantity > 500) {
                            error =
                                'Enter stock quantity between 0 and 500.';
                          } else if (parsedPrice == null || parsedPrice < 0) {
                            error = 'Enter a valid PKR price (0 or more).';
                          }

                          if (error != null) {
                            setSheetState(() => sheetError = error);
                            return;
                          }
                          resolvedTimes = parsedTimes ?? const <String>[];
                          Navigator.pop(ctx, _SheetOutcome.saved);
                        },
                        icon: Icon(
                          stepIndex < totalSteps - 1
                              ? Icons.arrow_forward
                              : Icons.check_circle_outline,
                        ),
                        label: Text(
                          stepIndex < totalSteps - 1
                              ? 'Next (${stepIndex + 2}/$totalSteps)'
                              : (totalSteps > 1
                                    ? 'Add All to Schedule'
                                    : 'Add to Schedule'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );

    if (outcome == _SheetOutcome.saved && mounted) {
      setState(() {
        item.name = nameCtrl.text.trim();
        item.dosage = dosageCtrl.text.trim();
        item.frequency = frequency;
        item.reminderWeekdays = frequency == 'Weekly'
            ? List<int>.from(weekdays)
            : [];
        item.reminderTimes = resolvedTimes;
        item.durationDays = int.parse(durationCtrl.text.trim());
        item.quantity = int.parse(quantityCtrl.text.trim());
        item.notes = notesCtrl.text.trim();
        item.estimatedPricePkr = double.parse(priceCtrl.text.trim());
        item.priceUnitLabel = ScannedMedicineItem.formatPriceLabel(
          item.estimatedPricePkr,
          item.rawPriceUnit,
        );
      });
    }

    nameCtrl.dispose();
    dosageCtrl.dispose();
    timesCtrl.dispose();
    durationCtrl.dispose();
    quantityCtrl.dispose();
    notesCtrl.dispose();
    priceCtrl.dispose();
    return outcome ?? _SheetOutcome.cancelled;
  }

  Future<void> _editSingleCard(ScannedMedicineItem item) async {
    await _showAgenticScheduleSheet(
      item,
      stepIndex: 0,
      totalSteps: 1,
      allowSkip: false,
    );
  }

  Future<void> _openAiConfig() async {
    final updated = await showAiConfigDialog(context);
    if (updated && mounted) {
      setState(() => _errorMessage = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final result = _scanResult;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          Navigator.of(context).pop(_didModifyScheduleInChat);
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('AI Medicine & Rx Scanner'),
          actions: [
            IconButton(
              icon: const Icon(Icons.key_outlined),
              tooltip: 'Configure AI',
              onPressed: _openAiConfig,
            ),
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            // Camera / Gallery picker card
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      'Scan Medicine or Prescription',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'Upload a single medicine box/strip or a full prescription — AI fetches generic formulas, Pakistani market prices (PKR), and guides you to schedule reminders.',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: _isAnalyzing
                                ? null
                                : () => _pickImage(ImageSource.camera),
                            icon: const Icon(Icons.camera_alt_outlined),
                            label: const Text('Camera'),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: _isAnalyzing
                                ? null
                                : () => _pickImage(ImageSource.gallery),
                            icon: const Icon(Icons.photo_library_outlined),
                            label: const Text('Gallery'),
                          ),
                        ),
                      ],
                    ),
                    if (_imageBytes != null) ...[
                      const SizedBox(height: 14),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: Image.memory(
                          _imageBytes!,
                          height: 200,
                          fit: BoxFit.cover,
                        ),
                      ),
                      const SizedBox(height: 12),
                      FilledButton.icon(
                        onPressed: _isAnalyzing ? null : _analyzePrescription,
                        icon: _isAnalyzing
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.auto_awesome),
                        label: Text(
                          _isAnalyzing
                              ? 'Analyzing with AI...'
                              : 'Analyze Image',
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),

            if (_errorMessage != null) ...[
              const SizedBox(height: 12),
              Card(
                color: colorScheme.errorContainer,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _errorMessage!,
                        style: TextStyle(color: colorScheme.onErrorContainer),
                      ),
                      const SizedBox(height: 8),
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton.icon(
                          onPressed: _openAiConfig,
                          style: TextButton.styleFrom(
                            foregroundColor: colorScheme.onErrorContainer,
                          ),
                          icon: const Icon(Icons.key_outlined),
                          label: const Text('Configure AI'),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],

            if (result != null && result.medicines.isNotEmpty) ...[
              const SizedBox(height: 16),
              if (result.isSingleMedicine)
                _buildSingleMedicineView(context, result)
              else
                _buildPrescriptionView(context, result),
              const SizedBox(height: 24),
            ],
          ],
        ),
      ),
    );
  }

  /// View 1: Single Medicine Image Result + Agentic "Add to Schedule?" Prompt.
  Widget _buildSingleMedicineView(
    BuildContext context,
    PrescriptionScanResult result,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final item = result.medicines.single;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Mode badge
        Align(
          alignment: Alignment.centerLeft,
          child: Chip(
            avatar: Icon(
              Icons.medication_outlined,
              size: 18,
              color: colorScheme.primary,
            ),
            label: const Text('Medicine Identified'),
          ),
        ),
        const SizedBox(height: 8),

        // Medicine details card (Brand, Formula, Use, PKR Price)
        Card(
          elevation: 1,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.name.isEmpty ? 'Identified Medicine' : item.name,
                            style: Theme.of(context).textTheme.titleLarge
                                ?.copyWith(fontWeight: FontWeight.bold),
                          ),
                          if (item.dosage.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              'Strength / Dosage: ${item.dosage}',
                              style: Theme.of(context).textTheme.bodyMedium
                                  ?.copyWith(
                                    color: colorScheme.onSurfaceVariant,
                                  ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: colorScheme.primaryContainer,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        item.estimatedPricePkr > 0
                            ? 'Rs. ${item.estimatedPricePkr.toStringAsFixed(0)}'
                            : 'PKR N/A',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 16,
                          color: colorScheme.onPrimaryContainer,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),

                // Formula box
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: colorScheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Active Formula / Generic Composition',
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: colorScheme.primary,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        item.formula.isEmpty
                            ? 'Not readable on label — verify on packaging'
                            : item.formula,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),

                if (item.commonUse.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.info_outline,
                        size: 18,
                        color: colorScheme.primary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Common Use: ${item.commonUse}',
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                      ),
                    ],
                  ),
                ],

                if (result.summary.isNotEmpty || item.notes.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    item.notes.isNotEmpty ? item.notes : result.summary,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],

                const SizedBox(height: 10),
                Text(
                  item.priceUnitLabel,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),

        const SizedBox(height: 14),

        // Agentic "Add to schedule?" card
        Card(
          color: colorScheme.secondaryContainer,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.smart_toy_outlined,
                      color: colorScheme.onSecondaryContainer,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Add ${item.name.isEmpty ? "this medicine" : item.name} to your schedule?',
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.bold,
                          color: colorScheme.onSecondaryContainer,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  'Tap below to choose how often you take it (daily, twice daily, weekly, or as needed), set your reminder times, and schedule notifications automatically.',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSecondaryContainer,
                  ),
                ),
                const SizedBox(height: 14),
                FilledButton.icon(
                  onPressed: _isSaving
                      ? null
                      : () {
                          item.selected = true;
                          _startGuidedAgenticSchedule();
                        },
                  icon: _isSaving
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.add_alarm),
                  label: Text(
                    _isSaving
                        ? 'Scheduling...'
                        : 'Yes, Set Frequency & Add to Schedule',
                  ),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: _isSaving ? null : _continueInAiChat,
                  icon: const Icon(Icons.chat_bubble_outline, size: 18),
                  label: const Text('Ask Questions or Schedule in AI Chat'),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// View 2: Multi-Medicine Prescription Result + Batch Agentic Stepper.
  Widget _buildPrescriptionView(
    BuildContext context,
    PrescriptionScanResult result,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final selectedCount = result.medicines.where((m) => m.selected).length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Mode badge
        Align(
          alignment: Alignment.centerLeft,
          child: Chip(
            avatar: Icon(
              Icons.receipt_long_outlined,
              size: 18,
              color: colorScheme.primary,
            ),
            label: Text(
              'Prescription Detected (${result.medicines.length} Medicines)',
            ),
          ),
        ),
        const SizedBox(height: 8),

        // Total PKR estimate card
        Card(
          color: colorScheme.primaryContainer,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'Estimated Total (PKR)',
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        color: colorScheme.onPrimaryContainer,
                      ),
                    ),
                    Text(
                      'Rs. ${result.selectedEstimatedPkr.toStringAsFixed(0)}',
                      style: Theme.of(context).textTheme.headlineSmall
                          ?.copyWith(
                            fontWeight: FontWeight.bold,
                            color: colorScheme.onPrimaryContainer,
                          ),
                    ),
                  ],
                ),
                if (result.summary.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(
                    result.summary,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: colorScheme.onPrimaryContainer,
                    ),
                  ),
                ],
                const SizedBox(height: 6),
                Text(
                  'Prices are approximate Pakistani retail estimates. Verify every medicine and price with a licensed pharmacist.',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: colorScheme.onPrimaryContainer.withValues(
                      alpha: 0.85,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),

        const SizedBox(height: 12),
        Text(
          'Prescription Medicines (${result.medicines.length})',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 8),

        for (final item in result.medicines)
          Card(
            margin: const EdgeInsets.only(bottom: 10),
            child: CheckboxListTile(
              value: item.selected,
              onChanged: _isSaving
                  ? null
                  : (val) => setState(() => item.selected = val ?? true),
              title: Row(
                children: [
                  Expanded(
                    child: Text(
                      item.name.isEmpty
                          ? 'Medicine name needs confirmation'
                          : item.name,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: colorScheme.secondaryContainer,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      item.estimatedPricePkr > 0
                          ? 'Rs. ${item.estimatedPricePkr.toStringAsFixed(0)}'
                          : 'PKR N/A',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: colorScheme.onSecondaryContainer,
                      ),
                    ),
                  ),
                ],
              ),
              subtitle: Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (item.formula.isNotEmpty)
                      Text(
                        'Formula: ${item.formula}',
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          color: colorScheme.primary,
                          fontSize: 12.5,
                        ),
                      ),
                    if (item.commonUse.isNotEmpty)
                      Text(
                        'Use: ${item.commonUse}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    const SizedBox(height: 2),
                    Text(
                      '${item.dosage.isEmpty ? "Dosage to confirm" : item.dosage} • '
                      '${item.frequency == "Unknown" ? "Frequency asked next" : item.frequency}'
                      '${item.frequency == "Weekly" && item.reminderWeekdays.isNotEmpty ? " (${item.reminderWeekdays.map((d) => _weekdayLabels[d - 1]).join(", ")})" : ""}'
                      '${item.durationDays != null ? " • ${item.durationDays} days" : ""}',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    if (item.reminderTimes.isNotEmpty || item.quantity != null)
                      Text(
                        [
                          if (item.reminderTimes.isNotEmpty)
                            'Times: ${item.reminderTimes.join(", ")}',
                          if (item.quantity != null) 'Stock: ${item.quantity}',
                        ].join(' • '),
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    Text(
                      item.priceUnitLabel,
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              secondary: IconButton(
                icon: const Icon(Icons.tune_outlined),
                tooltip: 'Configure schedule',
                onPressed: _isSaving ? null : () => _editSingleCard(item),
              ),
            ),
          ),

        const SizedBox(height: 10),
        Card(
          color: colorScheme.secondaryContainer,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.smart_toy_outlined,
                      color: colorScheme.onSecondaryContainer,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Add selected medicines to your schedule?',
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.bold,
                          color: colorScheme.onSecondaryContainer,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  'AI will step through each selected medicine ($selectedCount/${result.medicines.length}) to confirm frequency, reminder times, and duration, then schedule all reminders.',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSecondaryContainer,
                  ),
                ),
                const SizedBox(height: 12),
                FilledButton.icon(
                  onPressed: _isSaving || selectedCount == 0
                      ? null
                      : _startGuidedAgenticSchedule,
                  icon: _isSaving
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.playlist_add_check),
                  label: Text(
                    _isSaving
                        ? 'Adding to Schedule...'
                        : 'Configure & Schedule Selected ($selectedCount)',
                  ),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: _isSaving ? null : _continueInAiChat,
                  icon: const Icon(Icons.chat_bubble_outline, size: 18),
                  label: const Text('Discuss or Schedule via AI Chat'),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
