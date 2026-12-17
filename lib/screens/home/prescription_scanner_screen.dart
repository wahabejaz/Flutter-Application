import 'dart:typed_data';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';

import '../../models/scanned_prescription_model.dart';
import '../../services/ai_agent_service.dart';
import '../../services/ai_service.dart';
import '../../services/notification_service.dart';
import '../../services/reminder_scheduler.dart';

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
      if (file == null) return;

      final bytes = await file.readAsBytes();
      final lower = file.path.toLowerCase();
      final mime = lower.endsWith('.png') ? 'image/png' : 'image/jpeg';

      setState(() {
        _imageBytes = bytes;
        _mimeType = mime;
        _scanResult = null;
        _errorMessage = null;
      });
    } catch (e) {
      if (mounted) {
        setState(() => _errorMessage = 'Could not load image: $e');
      }
    }
  }

  Future<void> _analyzePrescription() async {
    if (_imageBytes == null || _isAnalyzing) return;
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
          _errorMessage = 'No medicines were detected in this image. Try a clearer photo.';
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isAnalyzing = false;
        _errorMessage = e.toString().replaceFirst('Exception: ', '');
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

    setState(() => _isSaving = true);
    try {
      final notificationService = Provider.of<NotificationService>(context, listen: false);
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
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to save medicines: $e')),
      );
    }
  }

  Future<void> _editMedicineItem(ScannedMedicineItem item) async {
    final nameCtrl = TextEditingController(text: item.name);
    final dosageCtrl = TextEditingController(text: item.dosage);
    final timesCtrl = TextEditingController(text: item.reminderTimes.join(', '));
    final priceCtrl = TextEditingController(
      text: item.estimatedPricePkr.toStringAsFixed(0),
    );

    final updated = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Edit Scanned Medicine'),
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
              TextField(
                controller: timesCtrl,
                decoration: const InputDecoration(
                  labelText: 'Reminder Times (HH:mm, comma-separated)',
                ),
              ),
              TextField(
                controller: priceCtrl,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: 'Estimated Price (PKR)'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Save'),
          ),
        ],
      ),
    );

    if (updated == true && mounted) {
      setState(() {
        item.name = nameCtrl.text.trim().isEmpty ? item.name : nameCtrl.text.trim();
        item.dosage = dosageCtrl.text.trim().isEmpty ? item.dosage : dosageCtrl.text.trim();
        final parsedTimes = timesCtrl.text
            .split(',')
            .map((t) => t.trim())
            .where((t) => RegExp(r'^\d{1,2}:\d{2}$').hasMatch(t))
            .map((t) {
              final p = t.split(':');
              return '${p[0].padLeft(2, '0')}:${p[1].padLeft(2, '0')}';
            })
            .toList();
        if (parsedTimes.isNotEmpty) item.reminderTimes = parsedTimes;
        item.estimatedPricePkr =
            double.tryParse(priceCtrl.text.trim()) ?? item.estimatedPricePkr;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final result = _scanResult;

    return Scaffold(
      appBar: AppBar(
        title: const Text('AI Prescription Scanner'),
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
                child: Text(
                  _errorMessage!,
                  style: TextStyle(color: colorScheme.onErrorContainer),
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
                          style: Theme.of(context).textTheme.titleMedium?.copyWith(
                                color: colorScheme.onPrimaryContainer,
                              ),
                        ),
                        Text(
                          'Rs. ${result.selectedEstimatedPkr.toStringAsFixed(0)}',
                          style: Theme.of(context).textTheme.headlineSmall?.copyWith(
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
                            color: colorScheme.onPrimaryContainer.withValues(alpha: 0.8),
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
                  onChanged: (val) => setState(() => item.selected = val ?? true),
                  title: Row(
                    children: [
                      Expanded(
                        child: Text(
                          item.name,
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
                        Text('${item.dosage} • ${item.frequency} (${item.durationDays} days)'),
                        Text(
                          'Times: ${item.reminderTimes.isEmpty ? "As needed" : item.reminderTimes.join(", ")} • Qty: ${item.quantity}',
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
                    icon: const Icon(Icons.edit_outlined),
                    tooltip: 'Edit',
                    onPressed: () => _editMedicineItem(item),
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
                _isSaving ? 'Adding to Schedule...' : 'Add Selected to Schedule',
              ),
            ),
            const SizedBox(height: 24),
          ],
        ],
      ),
    );
  }
}
