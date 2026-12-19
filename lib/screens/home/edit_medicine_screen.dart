import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:provider/provider.dart';
import '../../models/medicine_model.dart';
import '../../services/db/medicine_dao.dart';
import '../../services/reminder_scheduler.dart';
import '../../services/notification_service.dart';
import '../../utils/form_validators.dart';
import '../../config/app_policy.dart';

/// Edit Medicine Screen
/// Allows users to edit an existing medicine with all details pre-filled
class EditMedicineScreen extends StatefulWidget {
  final Medicine medicine;

  const EditMedicineScreen({super.key, required this.medicine});

  @override
  State<EditMedicineScreen> createState() => _EditMedicineScreenState();
}

class _EditMedicineScreenState extends State<EditMedicineScreen> {
  final _formKey = GlobalKey<FormState>();
  final _nameController = TextEditingController();
  final _dosageController = TextEditingController();
  final _stockController = TextEditingController();
  final _notesController = TextEditingController();
  final _nameFocus = FocusNode();
  final _dosageFocus = FocusNode();
  final _stockFocus = FocusNode();
  final _notesFocus = FocusNode();
  final MedicineDAO _medicineDAO = MedicineDAO();

  late String _frequency;
  late DateTime _startDate;
  late DateTime _endDate;
  TimeOfDay _selectedTime = TimeOfDay.now();
  late List<String> _reminderTimes;
  late List<int> _reminderWeekdays;
  late int _selectedIconColor;
  bool _isLoading = false;

  final List<int> _iconColors = [
    0xFF66BB6A, // green
    0xFF42A5F5, // blue
    0xFFEF5350, // red
    0xFFFF8A65, // orange
    0xFF4ECDC4, // primary
  ];

  @override
  void initState() {
    super.initState();
    // Pre-fill all fields with existing medicine data
    _nameController.text = widget.medicine.name;
    _dosageController.text = widget.medicine.dosage;
    _stockController.text = widget.medicine.stockCount.toString();
    _notesController.text = widget.medicine.notes ?? '';
    _frequency = widget.medicine.frequency;
    _startDate = widget.medicine.startDate;
    _endDate = widget.medicine.endDate;
    _reminderTimes = List.from(widget.medicine.reminderTimes);
    _reminderWeekdays = List.from(widget.medicine.reminderWeekdays);
    _selectedIconColor = widget.medicine.iconColor;
  }

  ReminderScheduler get _scheduler {
    final notificationService = Provider.of<NotificationService>(context, listen: false);
    return ReminderScheduler(notificationService: notificationService);
  }

  /// Helper method to compare only date parts (year, month, day) of DateTime objects
  bool _isSameDate(DateTime date1, DateTime date2) {
    return date1.year == date2.year && date1.month == date2.month && date1.day == date2.day;
  }

  /// Check if a reminder time is in the future for today
  bool _isReminderTimeValidForToday(String timeStr) {
    final now = DateTime.now();
    final timeParts = timeStr.split(':');
    final hour = int.parse(timeParts[0]);
    final minute = int.parse(timeParts[1]);
    final reminderDateTime = DateTime(now.year, now.month, now.day, hour, minute);
    return reminderDateTime.isAfter(now);
  }

  @override
  void dispose() {
    _nameController.dispose();
    _dosageController.dispose();
    _stockController.dispose();
    _notesController.dispose();
    _nameFocus.dispose();
    _dosageFocus.dispose();
    _stockFocus.dispose();
    _notesFocus.dispose();
    super.dispose();
  }

  Future<void> _selectDate(BuildContext context, bool isStartDate) async {
    final picked = await showDatePicker(
      context: context,
      initialDate: isStartDate ? _startDate : _endDate,
      firstDate: DateTime.now(),
      lastDate: DateTime.now().add(const Duration(days: 365 * 2)),
    );
    if (picked != null) {
      setState(() {
        if (isStartDate) {
          _startDate = picked;
        } else {
          _endDate = picked;
        }
      });
    }
  }

  Future<void> _selectTime(BuildContext context) async {
    final scaffoldMessenger = ScaffoldMessenger.of(context);
    final picked = await showTimePicker(
      context: context,
      initialTime: _selectedTime,
    );
    if (picked != null && mounted) {
      final timeStr = '${picked.hour.toString().padLeft(2, '0')}:${picked.minute.toString().padLeft(2, '0')}';

      // Check for duplicate times
      if (_reminderTimes.contains(timeStr)) {
        scaffoldMessenger.showSnackBar(
          const SnackBar(content: Text('This reminder time is already added')),
        );
        return;
      }
      if (_reminderTimes.length >= AppPolicy.maxReminderTimes) {
        scaffoldMessenger.showSnackBar(
          const SnackBar(content: Text('You can add up to 12 reminder times.')),
        );
        return;
      }

      // Check if time is valid for today
      if (_isSameDate(_startDate, DateTime.now()) && !_isReminderTimeValidForToday(timeStr)) {
        scaffoldMessenger.showSnackBar(
          const SnackBar(content: Text('Selected time has already passed. Please choose a future time.')),
        );
        return;
      }

      setState(() {
        _selectedTime = picked;
        _reminderTimes.add(timeStr);
        _reminderTimes.sort();
      });
      // Unfocus all fields after time selection
      FocusManager.instance.primaryFocus?.unfocus();
    }
  }

  void _removeTime(String time) {
    setState(() {
      _reminderTimes.remove(time);
      // Ensure list remains sorted after removal
      _reminderTimes.sort();
    });
  }

  Future<void> _updateMedicine() async {
    if (!_formKey.currentState!.validate()) return;
    if (_frequency != 'As Needed' && _reminderTimes.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please add at least one reminder time')),
      );
      return;
    }
    if (_frequency == 'Weekly' && _reminderWeekdays.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Choose at least one weekday')),
      );
      return;
    }

    // Validate end date is not before start date
    if (_endDate.isBefore(_startDate)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('End date cannot be before start date')),
      );
      return;
    }

    // Validate date and time for same-day medicines
    final now = DateTime.now();
    if (_frequency != 'As Needed' &&
      _isSameDate(_startDate, now) &&
      _isSameDate(_endDate, now)) {
      // For same-day medicines, check if any reminder time has already passed
      for (final timeStr in _reminderTimes) {
        if (!_isReminderTimeValidForToday(timeStr)) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Selected time has already passed. Please choose a future time.')),
          );
          return;
        }
      }
    }

    setState(() => _isLoading = true);

    try {
      final currentUser = FirebaseAuth.instance.currentUser;
      if (currentUser == null) {
        throw Exception('User not authenticated');
      }

      // Map frequency to frequencyUnit
      String frequencyUnit;
      switch (_frequency) {
        case 'Daily':
          frequencyUnit = '1';
          break;
        case 'Weekly':
          frequencyUnit = '7';
          break;
        case 'Monthly':
          frequencyUnit = '30';
          break;
        case 'As Needed':
          frequencyUnit = '0';
          break;
        default:
          frequencyUnit = '1';
      }

      // Create updated medicine object
      final updatedMedicine = Medicine(
        id: widget.medicine.id,
        uid: currentUser.uid,
        name: _nameController.text.trim(),
        dosage: _dosageController.text.trim(),
        frequency: _frequency,
        frequencyUnit: frequencyUnit,
        startDate: _startDate,
        endDate: _endDate,
        reminderTimes:
          _frequency == 'As Needed' ? const [] : _reminderTimes,
        reminderWeekdays:
          _frequency == 'Weekly' ? _reminderWeekdays : const [],
        notes: _notesController.text.trim().isEmpty ? null : _notesController.text.trim(),
        iconColor: _selectedIconColor,
        stockCount: int.tryParse(_stockController.text.trim()) ?? 0,
        createdAt: widget.medicine.createdAt,
        updatedAt: DateTime.now(),
      );

      // Update medicine in database
      final updated = await _medicineDAO.updateMedicine(
        updatedMedicine,
        uid: currentUser.uid,
      );
      if (updated != 1) {
        throw StateError('Medicine is no longer available to this account.');
      }

      // Cancel existing notifications and schedule new ones
      await _scheduler.cancelMedicineReminders(widget.medicine.id!, uid: currentUser.uid);
      await _scheduler.scheduleMedicineReminders(updatedMedicine, uid: currentUser.uid);

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Medicine updated successfully')),
        );
        Navigator.of(context).pop(true); // Return true to indicate success
      }
    } catch (e) {
      if (mounted) {
        final message = e is ReminderSchedulingException
            ? 'Medicine updated, but reminders could not be scheduled: ${e.cause}'
            : 'Failed to update medicine: $e';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(message)),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  Widget _buildSectionTitle(String title) {
    return Text(
      title,
      style: const TextStyle(
        fontSize: 16,
        fontWeight: FontWeight.w600,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Edit Medicine'),
        actions: [
          TextButton(
            onPressed: _isLoading ? null : _updateMedicine,
            child: _isLoading
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(
                    'Save',
                    style: TextStyle(
                      color: colorScheme.primary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
          ),
        ],
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Form(
                key: _formKey,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Medication Name
                    _buildSectionTitle('Medication Name'),
                    const SizedBox(height: 8),
                    TextFormField(
                      controller: _nameController,
                      focusNode: _nameFocus,
                      decoration: InputDecoration(
                        hintText: 'Enter medication name',
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        filled: true,
                        fillColor: colorScheme.surfaceContainerLowest,
                      ),
                      validator: (value) => AppValidators.requiredText(value, label: 'Medication name'),
                    ),
                    const SizedBox(height: 24),

                    // Dosage
                    _buildSectionTitle('Dosage'),
                    const SizedBox(height: 8),
                    TextFormField(
                      controller: _dosageController,
                      focusNode: _dosageFocus,
                      decoration: InputDecoration(
                        hintText: 'e.g., 500mg, 1 tablet',
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        filled: true,
                        fillColor: colorScheme.surfaceContainerLowest,
                      ),
                      validator: (value) => AppValidators.requiredText(value, label: 'Dosage'),
                    ),
                    const SizedBox(height: 24),

                    // Stock Count
                    _buildSectionTitle('Initial Stock Count'),
                    const SizedBox(height: 8),
                    TextFormField(
                      controller: _stockController,
                      focusNode: _stockFocus,
                      keyboardType: TextInputType.number,
                      decoration: InputDecoration(
                        hintText: 'e.g., 30',
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        filled: true,
                        fillColor: colorScheme.surfaceContainerLowest,
                      ),
                      validator: AppValidators.stockCount,
                    ),
                    const SizedBox(height: 24),

                    // Frequency
                    _buildSectionTitle('Frequency'),
                    const SizedBox(height: 8),
                    DropdownButtonFormField<String>(
                      initialValue: _frequency,
                      decoration: InputDecoration(
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        filled: true,
                        fillColor: colorScheme.surfaceContainerLowest,
                      ),
                      items: ['Daily', 'Weekly', 'Monthly', 'As Needed']
                          .map((freq) => DropdownMenuItem(
                                value: freq,
                                child: Text(freq),
                              ))
                          .toList(),
                      onChanged: (value) {
                        if (value == null) return;
                        setState(() {
                          _frequency = value;
                          if (value == 'Weekly' && _reminderWeekdays.isEmpty) {
                            _reminderWeekdays.add(_startDate.weekday);
                          }
                        });
                      },
                    ),
                    const SizedBox(height: 24),
                    if (_frequency == 'Weekly') ...[
                      _buildSectionTitle('Reminder Days'),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        children: const [
                          'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun',
                        ].asMap().entries.map((entry) {
                          final weekday = entry.key + 1;
                          return FilterChip(
                            label: Text(entry.value),
                            selected: _reminderWeekdays.contains(weekday),
                            onSelected: (selected) {
                              setState(() {
                                if (selected) {
                                  _reminderWeekdays.add(weekday);
                                } else {
                                  _reminderWeekdays.remove(weekday);
                                }
                                _reminderWeekdays.sort();
                              });
                            },
                          );
                        }).toList(),
                      ),
                      const SizedBox(height: 24),
                    ],

                    // Date Range
                    _buildSectionTitle('Date Range'),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: InkWell(
                            onTap: () => _selectDate(context, true),
                            child: Container(
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                border: Border.all(color: colorScheme.outlineVariant),
                                borderRadius: BorderRadius.circular(12),
                                color: colorScheme.surfaceContainerLow,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'Start Date',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: colorScheme.onSurfaceVariant,
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    DateFormat('MMM dd, yyyy').format(_startDate),
                                    style: const TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: InkWell(
                            onTap: () => _selectDate(context, false),
                            child: Container(
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                border: Border.all(color: colorScheme.outlineVariant),
                                borderRadius: BorderRadius.circular(12),
                                color: colorScheme.surfaceContainerLow,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'End Date',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: colorScheme.onSurfaceVariant,
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    DateFormat('MMM dd, yyyy').format(_endDate),
                                    style: const TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 24),

                    if (_frequency != 'As Needed') ...[
                      // Reminder Times
                      _buildSectionTitle('Reminder Times'),
                      const SizedBox(height: 8),
                      Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  'Add reminder times',
                                  style: TextStyle(
                                    color: colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                              IconButton(
                                onPressed: () => _selectTime(context),
                                icon: const Icon(Icons.add),
                                color: colorScheme.primary,
                              ),
                            ],
                          ),
                          if (_reminderTimes.isNotEmpty) ...[
                            const SizedBox(height: 12),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: _reminderTimes.map((time) {
                                return Chip(
                                  label: Text(time),
                                  onDeleted: () => _removeTime(time),
                                  deleteIcon: const Icon(Icons.close, size: 18),
                                );
                              }).toList(),
                            ),
                          ],
                        ],
                      ),
                      ),
                      const SizedBox(height: 24),
                    ],

                    // Notes
                    _buildSectionTitle('Notes'),
                    const SizedBox(height: 8),
                    TextFormField(
                      controller: _notesController,
                      focusNode: _notesFocus,
                      maxLines: 4,
                      decoration: InputDecoration(
                        hintText: 'Add any additional notes...',
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        filled: true,
                        fillColor: colorScheme.surfaceContainerLowest,
                      ),
                    ),
                    const SizedBox(height: 24),

                    // Select Icon
                    _buildSectionTitle('Select Icon'),
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceAround,
                        children: _iconColors.map((color) {
                          final isSelected = color == _selectedIconColor;
                          final iconForeground =
                              ThemeData.estimateBrightnessForColor(Color(color)) ==
                                      Brightness.dark
                                  ? Colors.white
                                  : Colors.black87;
                          return GestureDetector(
                            onTap: () {
                              setState(() => _selectedIconColor = color);
                            },
                            child: Container(
                              width: 40,
                              height: 40,
                              decoration: BoxDecoration(
                                color: Color(color),
                                shape: BoxShape.circle,
                                border: isSelected
                                    ? Border.all(color: colorScheme.primary, width: 3)
                                    : null,
                              ),
                              child: isSelected
                                  ? Icon(
                                      Icons.check,
                                      color: iconForeground,
                                      size: 20,
                                    )
                                  : null,
                            ),
                          );
                        }).toList(),
                      ),
                    ),
                    const SizedBox(height: 32),
                  ],
                ),
              ),
            ),
    );
  }
}

