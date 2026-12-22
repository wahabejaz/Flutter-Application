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
    final result = await showModalBottomSheet<
      ({_SheetOutcome outcome, _EditedMedicineValues? values})
    >(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => _AgenticScheduleSheet(
        item: item,
        stepIndex: stepIndex,
        totalSteps: totalSteps,
        allowSkip: allowSkip,
        weekdayLabels: _weekdayLabels,
      ),
    );

    if (result != null &&
        result.outcome == _SheetOutcome.saved &&
        result.values != null &&
        mounted) {
      final v = result.values!;
      setState(() {
        item.name = v.name;
        item.dosage = v.dosage;
        item.frequency = v.frequency;
        item.reminderWeekdays = v.reminderWeekdays;
        item.reminderTimes = v.reminderTimes;
        item.durationDays = v.durationDays;
        item.quantity = v.quantity;
        item.notes = v.notes;
        item.estimatedPricePkr = v.estimatedPricePkr;
        item.priceUnitLabel = ScannedMedicineItem.formatPriceLabel(
          item.estimatedPricePkr,
          item.rawPriceUnit,
        );
      });
    }

    return result?.outcome ?? _SheetOutcome.cancelled;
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

class _EditedMedicineValues {
  final String name;
  final String dosage;
  final String frequency;
  final List<int> reminderWeekdays;
  final List<String> reminderTimes;
  final int durationDays;
  final int quantity;
  final String notes;
  final double estimatedPricePkr;

  const _EditedMedicineValues({
    required this.name,
    required this.dosage,
    required this.frequency,
    required this.reminderWeekdays,
    required this.reminderTimes,
    required this.durationDays,
    required this.quantity,
    required this.notes,
    required this.estimatedPricePkr,
  });
}

class _AgenticScheduleSheet extends StatefulWidget {
  final ScannedMedicineItem item;
  final int stepIndex;
  final int totalSteps;
  final bool allowSkip;
  final List<String> weekdayLabels;

  const _AgenticScheduleSheet({
    required this.item,
    required this.stepIndex,
    required this.totalSteps,
    required this.allowSkip,
    required this.weekdayLabels,
  });

  @override
  State<_AgenticScheduleSheet> createState() => _AgenticScheduleSheetState();
}

class _AgenticScheduleSheetState extends State<_AgenticScheduleSheet> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _dosageCtrl;
  late final TextEditingController _timesCtrl;
  late final TextEditingController _durationCtrl;
  late final TextEditingController _quantityCtrl;
  late final TextEditingController _notesCtrl;
  late final TextEditingController _priceCtrl;

  late String _frequency;
  late List<String> _times;
  late List<int> _weekdays;
  late int _selectedDuration;
  late bool _userEditedStock;
  String? _sheetError;

  @override
  void initState() {
    super.initState();
    final item = widget.item;
    _nameCtrl = TextEditingController(text: item.name);
    _dosageCtrl = TextEditingController(
      text: item.dosage.isEmpty ? '1 tablet' : item.dosage,
    );
    _frequency = const {
      'Daily',
      'Weekly',
      'Monthly',
      'As Needed',
    }.contains(item.frequency)
        ? item.frequency
        : 'Daily';
    _times = item.reminderTimes.isNotEmpty
        ? List<String>.from(item.reminderTimes)
        : (_frequency == 'As Needed' ? <String>[] : <String>['09:00']);
    _timesCtrl = TextEditingController(text: _times.join(', '));
    _weekdays = item.reminderWeekdays.isNotEmpty
        ? List<int>.from(item.reminderWeekdays)
        : <int>[DateTime.now().weekday];
    _selectedDuration = item.durationDays ?? 7;
    _durationCtrl = TextEditingController(text: _selectedDuration.toString());
    _userEditedStock = item.quantity != null;
    final initialStock =
        item.quantity ?? _computeSuggestedStock(_frequency, _times, _selectedDuration);
    _quantityCtrl = TextEditingController(text: initialStock.toString());
    _notesCtrl = TextEditingController(text: item.notes);
    _priceCtrl = TextEditingController(
      text: item.estimatedPricePkr.toStringAsFixed(0),
    );
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _dosageCtrl.dispose();
    _timesCtrl.dispose();
    _durationCtrl.dispose();
    _quantityCtrl.dispose();
    _notesCtrl.dispose();
    _priceCtrl.dispose();
    super.dispose();
  }

  int _computeSuggestedStock(String freq, List<String> tList, int days) {
    if (freq == 'As Needed') return 10;
    final dosesPerCycle = tList.isEmpty ? 1 : tList.length;
    final raw = switch (freq) {
      'Weekly' => ((days / 7).ceil() * _weekdays.length * dosesPerCycle),
      'Monthly' => ((days / 30).ceil() * dosesPerCycle),
      _ => days * dosesPerCycle,
    };
    return raw.clamp(1, 500);
  }

  String _activePresetKey() {
    if (_frequency == 'As Needed') return 'as_needed';
    if (_frequency == 'Weekly') return 'weekly';
    if (_frequency == 'Monthly') return 'monthly';
    if (_times.length == 2) return 'twice';
    if (_times.length >= 3) return 'thrice';
    return 'once';
  }

  void _syncStockIfAuto() {
    if (!_userEditedStock) {
      final d = int.tryParse(_durationCtrl.text.trim()) ?? _selectedDuration;
      final parsedT =
          AiAgentService.parseFlexibleTimes(_timesCtrl.text.trim()) ?? _times;
      _quantityCtrl.text = _computeSuggestedStock(_frequency, parsedT, d).toString();
    }
  }

  void _applyFrequencyPreset(String preset) {
    setState(() {
      switch (preset) {
        case 'once':
          _frequency = 'Daily';
          _times = ['09:00'];
        case 'twice':
          _frequency = 'Daily';
          _times = ['09:00', '21:00'];
        case 'thrice':
          _frequency = 'Daily';
          _times = ['08:00', '14:00', '20:00'];
        case 'weekly':
          _frequency = 'Weekly';
          if (_times.isEmpty) _times = ['09:00'];
          if (_weekdays.isEmpty) _weekdays.add(DateTime.now().weekday);
        case 'monthly':
          _frequency = 'Monthly';
          if (_times.isEmpty) _times = ['09:00'];
        case 'as_needed':
          _frequency = 'As Needed';
          _times = [];
      }
      _timesCtrl.text = _times.join(', ');
      _sheetError = null;
      _syncStockIfAuto();
    });
  }

  Future<void> _pickAdditionalTime() async {
    final picked = await showTimePicker(
      context: context,
      initialTime: const TimeOfDay(hour: 9, minute: 0),
    );
    if (picked == null || !mounted) return;
    final formatted =
        '${picked.hour.toString().padLeft(2, '0')}:${picked.minute.toString().padLeft(2, '0')}';
    setState(() {
      final current =
          AiAgentService.parseFlexibleTimes(_timesCtrl.text.trim()) ??
          List<String>.from(_times);
      if (!current.contains(formatted) &&
          current.length < AppPolicy.maxReminderTimes) {
        current.add(formatted);
        current.sort();
      }
      _times = current;
      _timesCtrl.text = _times.join(', ');
      _sheetError = null;
      _syncStockIfAuto();
    });
  }

  void _submit() {
    final parsedDuration = int.tryParse(_durationCtrl.text.trim());
    final parsedQuantity = int.tryParse(_quantityCtrl.text.trim());
    final parsedPrice = double.tryParse(_priceCtrl.text.trim());
    final enteredTimes = _timesCtrl.text.trim();
    final parsedTimes = _frequency == 'As Needed' && enteredTimes.isEmpty
        ? <String>[]
        : (AiAgentService.parseFlexibleTimes(enteredTimes) ??
              AppValidators.parseReminderTimes(enteredTimes));

    String? error;
    if (_nameCtrl.text.trim().isEmpty) {
      error = 'Enter the medicine name.';
    } else if (_dosageCtrl.text.trim().isEmpty) {
      error = 'Enter the dosage (e.g. 500mg or 1 tablet).';
    } else if (_frequency == 'Weekly' && _weekdays.isEmpty) {
      error = 'Select at least one day of the week.';
    } else if (parsedTimes == null ||
        (_frequency != 'As Needed' && parsedTimes.isEmpty) ||
        parsedTimes.length > AppPolicy.maxReminderTimes) {
      error = 'Enter valid reminder times (e.g. 09:00, 21:00 or 8am, 8pm).';
    } else if (parsedDuration == null ||
        parsedDuration < 1 ||
        parsedDuration > 365) {
      error = 'Enter duration between 1 and 365 days.';
    } else if (parsedQuantity == null ||
        parsedQuantity < 0 ||
        parsedQuantity > 500) {
      error = 'Enter stock quantity between 0 and 500.';
    } else if (parsedPrice == null || parsedPrice < 0) {
      error = 'Enter a valid PKR price (0 or more).';
    }

    if (error != null) {
      setState(() => _sheetError = error);
      return;
    }

    Navigator.pop(
      context,
      (
        outcome: _SheetOutcome.saved,
        values: _EditedMedicineValues(
          name: _nameCtrl.text.trim(),
          dosage: _dosageCtrl.text.trim(),
          frequency: _frequency,
          reminderWeekdays: _frequency == 'Weekly'
              ? List<int>.from(_weekdays)
              : const <int>[],
          reminderTimes: parsedTimes ?? const <String>[],
          durationDays: parsedDuration!,
          quantity: parsedQuantity!,
          notes: _notesCtrl.text.trim(),
          estimatedPricePkr: parsedPrice!,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final currentPreset = _activePresetKey();
    final item = widget.item;

    return Padding(
      padding: EdgeInsets.only(
        left: 20,
        right: 20,
        bottom: MediaQuery.of(context).viewInsets.bottom + 16,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.smart_toy_outlined, color: colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    widget.totalSteps > 1
                        ? 'Medicine ${widget.stepIndex + 1} of ${widget.totalSteps}: ${item.name.isEmpty ? "Confirm Medicine" : item.name}'
                        : 'Schedule ${item.name.isEmpty ? "Medicine" : item.name}',
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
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
                  color: colorScheme.secondaryContainer.withValues(alpha: 0.65),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  [
                    if (item.formula.isNotEmpty) 'Formula: ${item.formula}',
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
            Row(
              children: [
                Expanded(
                  flex: 3,
                  child: TextField(
                    controller: _nameCtrl,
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
                    controller: _dosageCtrl,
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
            Text(
              '1. How often will you take it?',
              style: Theme.of(context).textTheme.labelLarge,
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
                    onSelected: (_) => _applyFrequencyPreset(entry.$1),
                  ),
              ],
            ),
            if (_frequency == 'Weekly') ...[
              const SizedBox(height: 12),
              Text(
                'Which days of the week?',
                style: Theme.of(context).textTheme.labelLarge,
              ),
              const SizedBox(height: 4),
              Wrap(
                spacing: 4,
                children: widget.weekdayLabels.indexed.map((entry) {
                  final weekday = entry.$1 + 1;
                  return FilterChip(
                    label: Text(entry.$2),
                    selected: _weekdays.contains(weekday),
                    onSelected: (selected) {
                      setState(() {
                        if (selected) {
                          _weekdays.add(weekday);
                        } else {
                          _weekdays.remove(weekday);
                        }
                        _weekdays.sort();
                        _syncStockIfAuto();
                      });
                    },
                  );
                }).toList(),
              ),
            ],
            if (_frequency != 'As Needed') ...[
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    '2. Reminder time(s)',
                    style: Theme.of(context).textTheme.labelLarge,
                  ),
                  TextButton.icon(
                    onPressed: _pickAdditionalTime,
                    icon: const Icon(Icons.access_time, size: 16),
                    label: const Text('Pick time'),
                  ),
                ],
              ),
              TextField(
                controller: _timesCtrl,
                onChanged: (val) {
                  final parsed = AiAgentService.parseFlexibleTimes(val);
                  if (parsed != null && parsed.isNotEmpty) {
                    setState(() {
                      _times = parsed;
                      _syncStockIfAuto();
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
              _frequency == 'As Needed'
                  ? '2. Duration & starting stock'
                  : '3. For how many days & starting stock?',
              style: Theme.of(context).textTheme.labelLarge,
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final d in const [3, 5, 7, 14, 30])
                  ChoiceChip(
                    label: Text('$d days'),
                    selected: int.tryParse(_durationCtrl.text.trim()) == d,
                    onSelected: (_) {
                      setState(() {
                        _selectedDuration = d;
                        _durationCtrl.text = d.toString();
                        _syncStockIfAuto();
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
                    controller: _durationCtrl,
                    keyboardType: TextInputType.number,
                    onChanged: (_) => setState(_syncStockIfAuto),
                    decoration: const InputDecoration(
                      labelText: 'Duration (days)',
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: TextField(
                    controller: _quantityCtrl,
                    keyboardType: TextInputType.number,
                    onChanged: (_) => _userEditedStock = true,
                    decoration: const InputDecoration(
                      labelText: 'Stock (tablets/doses)',
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: TextField(
                    controller: _priceCtrl,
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
              controller: _notesCtrl,
              decoration: const InputDecoration(
                labelText: 'Instructions / Notes (optional)',
                isDense: true,
              ),
            ),
            if (_sheetError != null) ...[
              const SizedBox(height: 10),
              Text(
                _sheetError!,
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
                  onPressed: () => Navigator.pop(
                    context,
                    (outcome: _SheetOutcome.cancelled, values: null),
                  ),
                  child: const Text('Cancel'),
                ),
                if (widget.allowSkip)
                  TextButton(
                    onPressed: () => Navigator.pop(
                      context,
                      (outcome: _SheetOutcome.skipped, values: null),
                    ),
                    child: const Text('Skip medicine'),
                  ),
                const Spacer(),
                FilledButton.icon(
                  onPressed: _submit,
                  icon: Icon(
                    widget.stepIndex < widget.totalSteps - 1
                        ? Icons.arrow_forward
                        : Icons.check_circle_outline,
                  ),
                  label: Text(
                    widget.stepIndex < widget.totalSteps - 1
                        ? 'Next (${widget.stepIndex + 2}/${widget.totalSteps})'
                        : (widget.totalSteps > 1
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
  }
}
