import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:firebase_auth/firebase_auth.dart';
import '../../services/db/sqlite_service.dart';
import '../../utils/date_time_helpers.dart';

/// History Screen
/// Shows medicine intake history with filters (Taken, Missed, All)
class HistoryScreen extends StatefulWidget {
  final bool embedded;

  const HistoryScreen({super.key, this.embedded = false});

  @override
  State<HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends State<HistoryScreen> with WidgetsBindingObserver {
  final SQLiteService _dbService = SQLiteService();

  String _selectedFilter = 'Taken'; // 'Taken', 'Missed', 'All'
  final Map<String, List<Map<String, dynamic>>> _groupedHistory = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadHistory();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.resumed) {
      // Refresh history data when app comes back to foreground
      _loadHistory();
    }
  }

  Future<void> _loadHistory() async {
    final currentUser = FirebaseAuth.instance.currentUser;
    if (currentUser == null) return;

    final db = await _dbService.database;
    
    String whereClause = 'WHERE m.uid = ?';
    List<dynamic> whereArgs = [currentUser.uid];
    
    if (_selectedFilter != 'All') {
      whereClause += ' AND h.status = ?';
      whereArgs.add(_selectedFilter.toLowerCase());
    }

    final history = await db.rawQuery('''
      SELECT h.*, m.name, m.dosage, m.iconColor
      FROM history h
      INNER JOIN medicines m ON h.medicineId = m.id
      $whereClause
      ORDER BY h.scheduledDate DESC, h.scheduledTime DESC
    ''', whereArgs);

    // Group by date
    final Map<String, List<Map<String, dynamic>>> grouped = {};
    for (var entry in history) {
      final dateStr = entry['scheduledDate'] as String;
      final date = DateTime.parse(dateStr);
      final dateKey = DateFormat('d MMM yyyy').format(date);
      
      if (!grouped.containsKey(dateKey)) {
        grouped[dateKey] = [];
      }
      grouped[dateKey]!.add(entry);
    }

    setState(() {
      _groupedHistory.clear();
      _groupedHistory.addAll(grouped);
    });
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: widget.embedded ? null : AppBar(title: const Text('History Log')),
      body: Column(
        children: [
          // Filter Buttons
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: colorScheme.surfaceContainerHighest,
              borderRadius: const BorderRadius.only(
                bottomLeft: Radius.circular(20),
                bottomRight: Radius.circular(20),
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  child: _buildFilterButton(context, 'Taken'),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _buildFilterButton(context, 'Missed'),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _buildFilterButton(context, 'All'),
                ),
              ],
            ),
          ),
          // History List
          Expanded(
            child: _groupedHistory.isEmpty
                ? Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.history,
                          size: 48,
                          color: colorScheme.onSurfaceVariant,
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'No history found',
                          style: TextStyle(
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.all(16),
                    itemCount: _groupedHistory.length,
                    itemBuilder: (context, index) {
                      final dateKey = _groupedHistory.keys.elementAt(index);
                      final entries = _groupedHistory[dateKey]!;
                      
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: Text(
                              dateKey,
                              style: const TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          ...entries.map((entry) => _buildHistoryCard(context, entry)),
                          const SizedBox(height: 24),
                        ],
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildFilterButton(BuildContext context, String label) {
    final colorScheme = Theme.of(context).colorScheme;
    final isSelected = _selectedFilter == label;
    final activeColor = switch (label) {
      'Taken' => colorScheme.tertiary,
      'Missed' => colorScheme.error,
      _ => colorScheme.primary,
    };
    final activeForeground = switch (label) {
      'Taken' => colorScheme.onTertiary,
      'Missed' => colorScheme.onError,
      _ => colorScheme.onPrimary,
    };
    return ElevatedButton(
      onPressed: () {
        setState(() {
          _selectedFilter = label;
        });
        _loadHistory();
      },
      style: ElevatedButton.styleFrom(
        backgroundColor: isSelected ? activeColor : colorScheme.surfaceContainerLow,
        foregroundColor: isSelected ? activeForeground : colorScheme.onSurfaceVariant,
        padding: const EdgeInsets.symmetric(vertical: 12),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
        ),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }

  Widget _buildHistoryCard(BuildContext context, Map<String, dynamic> entry) {
    final colorScheme = Theme.of(context).colorScheme;
    final medicineName = entry['name'] as String;
    final dosage = entry['dosage'] as String;
    final time = entry['scheduledTime'] as String;
    final status = entry['status'] as String;
    final isTaken = status == 'taken';
    final statusColor = isTaken ? colorScheme.tertiary : colorScheme.error;
    final statusForeground = isTaken ? colorScheme.onTertiary : colorScheme.onError;

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.05),
            blurRadius: 4,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        children: [
          Container(
            width: 4,
            height: 60,
            decoration: BoxDecoration(
              color: statusColor,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  medicineName,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  dosage,
                  style: TextStyle(
                    fontSize: 14,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          Row(
            children: [
              Icon(
                Icons.access_time,
                size: 18,
                color: statusColor,
              ),
              const SizedBox(width: 4),
              Text(
                DateTimeHelpers.formatTime12Hour(time),
                style: TextStyle(
                  fontSize: 14,
                  color: statusColor,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
          const SizedBox(width: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            decoration: BoxDecoration(
              color: statusColor,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              isTaken ? 'Taken' : 'Missed',
              style: TextStyle(
                color: statusForeground,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
