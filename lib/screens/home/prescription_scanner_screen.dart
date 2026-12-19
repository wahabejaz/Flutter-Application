import 'dart:typed_data';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';

import '../../config/app_policy.dart';
import '../../models/scanned_prescription_model.dart';
import '../../services/ai_agent_service.dart';
import '../../services/ai_config_service.dart';
import '../../services/ai_service.dart';
import '../../services/notification_service.dart';
import '../../services/reminder_scheduler.dart';
import '../../utils/form_validators.dart';
import '../../widgets/ai_config_dialog.dart';

/// AI Prescription Scanner Screen.
///
/// Lets the user capture or upload a prescription image, extracts medicines,
/// dosages, and reminder times using AI Vision, estimates Pakistani market
/// prices in PKR, and lets the user add selected medicines to their schedule.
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
  String? _errorMessage;
  PrescriptionScanResult? _scanResult;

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
      final mime = switch (lower) {
        _ when lower.endsWith('.png') => 'image/png',
        _ when lower.endsWith('.jpg') || lower.endsWith('.jpeg') =>
          'image/jpeg',
        _ when lower.endsWith('.webp') => 'image/webp',
        _ => null,
      };
      if (mime == null) {
        setState(() {
          _imageBytes = null;
          _scanResult = null;
          _errorMessage = 'Choose a JPEG, PNG, or WebP prescription image.';
        });
        return;
      }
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

      setState(() {
        _imageBytes = bytes;
        _mimeType = mime;
        _scanResult = null;
        _errorMessage = null;
      });
    } catch (e) {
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
    final consent = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Send prescription image to AI?'),
        content: const Text(
          'The selected image will be sent to the configured AI service for text extraction. It may contain personal health information. Review the extracted medicines against the original prescription before using them.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Send image'),
          ),
        ],
      ),
    );
    if (consent != true || !mounted) return;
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
              'No medicines were detected in this image. Try a clearer photo.';
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isAnalyzing = false;
        _errorMessage = e is FormatException
            ? 'The AI response could not be read. Try a clearer prescription image.'
            : e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  Future<void> _addSelectedToSchedule() async {
    final result = _scanResult;
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (result == null || uid == null || _isSaving) return;

    final selectedCount = result.medicines.where((m) => m.selected).length;
    if (selectedCount == 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Select at least one medicine to add.')),
      );
      return;
    }

    final selectedItems = result.medicines.where(
      (medicine) => medicine.selected,
    );
    final hasUnconfirmedDetails = selectedItems.any(
      (medicine) =>
          medicine.name.trim().isEmpty ||
          medicine.dosage.trim().isEmpty ||
          medicine.frequency == 'Unknown' ||
          medicine.durationDays == null ||
          medicine.quantity == null ||
          (medicine.frequency == 'Weekly' &&
              medicine.reminderWeekdays.isEmpty) ||
          (medicine.frequency != 'As Needed' && medicine.reminderTimes.isEmpty),
    );
    if (hasUnconfirmedDetails) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Edit each selected medicine and confirm its missing details first.',
          ),
        ),
      );
      return;
    }

    final selectedNames = result.medicines
        .where((medicine) => medicine.selected)
        .map((medicine) => medicine.name)
        .join(', ');
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Confirm medicines'),
        content: Text(
          'Add $selectedCount selected medicine(s) to your schedule: $selectedNames? Verify every name, dosage, frequency, time, duration, and quantity against the original prescription. AI output is not medical advice.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Review again'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Add medicines'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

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
        items: result.medicines,
      );

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Added $saved medicine(s) to your schedule!')),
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

  Future<void> _editMedicineItem(ScannedMedicineItem item) async {
    final nameCtrl = TextEditingController(text: item.name);
    final dosageCtrl = TextEditingController(text: item.dosage);
    final timesCtrl = TextEditingController(
      text: item.reminderTimes.join(', '),
    );
    final durationCtrl = TextEditingController(
      text: item.durationDays?.toString() ?? '',
    );
    final quantityCtrl = TextEditingController(
      text: item.quantity?.toString() ?? '',
    );
    final notesCtrl = TextEditingController(text: item.notes);
    final priceCtrl = TextEditingController(
      text: item.estimatedPricePkr.toStringAsFixed(0),
    );
    String? frequency =
        const {
          'Daily',
          'Weekly',
          'Monthly',
          'As Needed',
        }.contains(item.frequency)
        ? item.frequency
        : null;
    final weekdays = List<int>.from(item.reminderWeekdays);

    final updated = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: const Text('Review Scanned Medicine'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: 'Medicine Name'),
                ),
                TextField(
                  controller: dosageCtrl,
                  decoration: const InputDecoration(labelText: 'Dosage'),
                ),
                DropdownButtonFormField<String>(
                  initialValue: frequency,
                  decoration: const InputDecoration(labelText: 'Frequency'),
                  items: const [
                    DropdownMenuItem(value: 'Daily', child: Text('Daily')),
                    DropdownMenuItem(value: 'Weekly', child: Text('Weekly')),
                    DropdownMenuItem(value: 'Monthly', child: Text('Monthly')),
                    DropdownMenuItem(
                      value: 'As Needed',
                      child: Text('As Needed'),
                    ),
                  ],
                  onChanged: (value) => setDialogState(() => frequency = value),
                ),
                if (frequency == 'Weekly') ...[
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      'Reminder Days',
                      style: Theme.of(dialogContext).textTheme.labelLarge,
                    ),
                  ),
                  Wrap(
                    spacing: 4,
                    children: _weekdayLabels.indexed.map((entry) {
                      final weekday = entry.$1 + 1;
                      return FilterChip(
                        label: Text(entry.$2),
                        selected: weekdays.contains(weekday),
                        onSelected: (selected) {
                          setDialogState(() {
                            if (selected) {
                              weekdays.add(weekday);
                            } else {
                              weekdays.remove(weekday);
                            }
                            weekdays.sort();
                          });
                        },
                      );
                    }).toList(),
                  ),
                ],
                TextField(
                  controller: timesCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Reminder Times (HH:mm, comma-separated)',
                    helperText: 'Leave blank only for As Needed medicines.',
                  ),
                ),
                TextField(
                  controller: durationCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'Duration (days)',
                  ),
                ),
                TextField(
                  controller: quantityCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'Starting quantity in stock',
                  ),
                ),
                TextField(
                  controller: notesCtrl,
                  decoration: const InputDecoration(labelText: 'Notes'),
                ),
                TextField(
                  controller: priceCtrl,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: const InputDecoration(
                    labelText: 'Estimated Price (PKR)',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () {
                final parsedDuration = int.tryParse(durationCtrl.text.trim());
                final parsedQuantity = int.tryParse(quantityCtrl.text.trim());
                final parsedPrice = double.tryParse(priceCtrl.text.trim());
                final enteredTimes = timesCtrl.text.trim();
                final parsedTimes =
                    frequency == 'As Needed' && enteredTimes.isEmpty
                    ? <String>[]
                    : AppValidators.parseReminderTimes(enteredTimes);
                final validTimes =
                    parsedTimes != null &&
                    (frequency == 'As Needed' ||
                        (parsedTimes.isNotEmpty &&
                            parsedTimes.length <= AppPolicy.maxReminderTimes));

                if (nameCtrl.text.trim().isEmpty ||
                    dosageCtrl.text.trim().isEmpty ||
                    frequency == null ||
                    (frequency == 'Weekly' && weekdays.isEmpty) ||
                    parsedDuration == null ||
                    parsedDuration < 1 ||
                    parsedDuration > 365 ||
                    parsedQuantity == null ||
                    parsedQuantity < 0 ||
                    parsedQuantity > 500 ||
                    parsedPrice == null ||
                    parsedPrice < 0 ||
                    !validTimes) {
                  ScaffoldMessenger.of(ctx).showSnackBar(
                    const SnackBar(
                      content: Text(
                        'Confirm the name, dosage, frequency, duration, quantity, price, and valid schedule.',
                      ),
                    ),
                  );
                  return;
                }
                Navigator.pop(dialogContext, true);
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );

    if (updated == true && mounted) {
      setState(() {
        item.name = nameCtrl.text.trim();
        item.dosage = dosageCtrl.text.trim();
        item.frequency = frequency!;
        item.reminderWeekdays = frequency == 'Weekly'
            ? List<int>.from(weekdays)
            : [];
        final parsedTimes = AppValidators.parseReminderTimes(timesCtrl.text);
        item.reminderTimes =
            frequency == 'As Needed' && timesCtrl.text.trim().isEmpty
            ? []
            : parsedTimes!;
        item.durationDays = int.parse(durationCtrl.text.trim());
        item.quantity = int.parse(quantityCtrl.text.trim());
        item.notes = notesCtrl.text.trim();
        item.estimatedPricePkr = double.parse(priceCtrl.text.trim());
      });
    }
    nameCtrl.dispose();
    dosageCtrl.dispose();
    timesCtrl.dispose();
    durationCtrl.dispose();
    quantityCtrl.dispose();
    notesCtrl.dispose();
    priceCtrl.dispose();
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

    return Scaffold(
      appBar: AppBar(
        title: const Text('AI Prescription Scanner'),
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
                    'Scan or Upload Prescription',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'AI will extract medicines, dosages, schedules, and estimate Pakistani market prices in PKR.',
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
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.auto_awesome),
                      label: Text(
                        _isAnalyzing
                            ? 'Analyzing Prescription...'
                            : 'Analyze Prescription',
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
                          style: Theme.of(context).textTheme.titleMedium
                              ?.copyWith(color: colorScheme.onPrimaryContainer),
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
                      'Prices are approximate Pakistani retail estimates. Verify with a licensed pharmacy.',
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: colorScheme.onPrimaryContainer.withValues(
                          alpha: 0.8,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),

            const SizedBox(height: 12),
            Text(
              'Detected Medicines (${result.medicines.length})',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),

            // Extracted medicines list
            for (final item in result.medicines)
              Card(
                margin: const EdgeInsets.only(bottom: 10),
                child: CheckboxListTile(
                  value: item.selected,
                  onChanged: _isSaving
                      ? null
                      : (val) =>
                            setState(() => item.selected = val ?? true),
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
                          'Rs. ${item.estimatedPricePkr.toStringAsFixed(0)}',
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
                    padding: const EdgeInsets.only(top: 4),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${item.dosage.isEmpty ? "Dosage needs confirmation" : item.dosage} • '
                          '${item.frequency == "Unknown" ? "Frequency needs confirmation" : item.frequency}'
                          '${item.frequency == "Weekly" ? " (${item.reminderWeekdays.isEmpty ? "days need confirmation" : item.reminderWeekdays.map((day) => _weekdayLabels[day - 1]).join(", ")})" : ""} • '
                          '${item.durationDays == null ? "Duration needs confirmation" : "${item.durationDays} days"}',
                        ),
                        Text(
                          'Times: ${item.reminderTimes.isEmpty ? (item.frequency == "As Needed" ? "As needed" : "Needs confirmation") : item.reminderTimes.join(", ")} • '
                          'Qty: ${item.quantity ?? "Needs confirmation"}',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        Text(
                          item.priceUnitLabel,
                          style: Theme.of(context).textTheme.labelSmall
                              ?.copyWith(color: colorScheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  secondary: IconButton(
                    icon: const Icon(Icons.edit_outlined),
                    tooltip: 'Edit',
                    onPressed: _isSaving ? null : () => _editMedicineItem(item),
                  ),
                ),
              ),

            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _isSaving ? null : _addSelectedToSchedule,
              icon: _isSaving
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.calendar_today),
              label: Text(
                _isSaving
                    ? 'Adding to Schedule...'
                    : 'Add Selected to Schedule',
              ),
            ),
            const SizedBox(height: 24),
          ],
        ],
      ),
    );
  }
}
