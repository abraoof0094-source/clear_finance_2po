import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:isar/isar.dart';
import 'package:shared_preferences/shared_preferences.dart'; // Only for legacy migration
import '../models/category_model.dart';
import '../models/transaction_model.dart';
import '../models/forecast_item.dart';
import '../models/recurring_pattern.dart';
import '../services/database_service.dart';
import '../data/default_categories.dart';
import '../utils/financial_math.dart';

class SystemNotification {
  final String id;
  final DateTime timestamp;
  final String title;
  final String message;
  final bool isRead;

  SystemNotification({
    required this.id,
    required this.timestamp,
    required this.title,
    required this.message,
    this.isRead = false,
  });

  SystemNotification copyWith({bool? isRead}) => SystemNotification(
    id: id,
    timestamp: timestamp,
    title: title,
    message: message,
    isRead: isRead ?? this.isRead,
  );
}

class FinanceProvider extends ChangeNotifier {
  // ─── STATE ───
  List<CategoryModel> _categories = [];
  List<TransactionModel> _transactions = [];
  List<ForecastItem> _forecastItems = [];

  /// How much each goal/loan transaction really moved its balance
  /// (transaction id → amount), so that deleting or editing it undoes exactly
  /// that. Kept in SharedPreferences.
  static const String _appliedAmountsKey = 'forecast_applied_amounts';
  Map<int, double> _appliedAmounts = {};

  bool _isLoading = true;

  // Home banner message for recurring match
  String? _lastRecurringMatchMessage;

  // 🔔 NEW: In‑app system notifications (not persisted yet)
  final List<SystemNotification> _notifications = [];

  // ─── GETTERS ───
  List<CategoryModel> get categories => _categories;
  List<TransactionModel> get transactions => _transactions;
  List<ForecastItem> get forecastItems => _forecastItems;
  Map<int, double> get appliedAmounts => Map.unmodifiable(_appliedAmounts);
  bool get isLoading => _isLoading;

  String? get lastRecurringMatchMessage => _lastRecurringMatchMessage;

  List<SystemNotification> get notifications =>
      List.unmodifiable(_notifications);

  int get unreadNotificationCount =>
      _notifications.where((n) => !n.isRead).length;

  // Helper to get pinned categories directly from the list
  List<CategoryModel> get pinnedCategories =>
      _categories.where((c) => c.isPinned).toList();

  // ─── DATABASE ACCESS ───
  Isar get _isar => DatabaseService().syncDb;

  // Setter for banner message
  void setRecurringMatchMessage(String? message) {
    _lastRecurringMatchMessage = message;
    notifyListeners();
  }

  // 🔔 NEW: Notification helpers
  void addSystemNotification({
    required String title,
    required String message,
  }) {
    final n = SystemNotification(
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      timestamp: DateTime.now(),
      title: title,
      message: message,
    );
    _notifications.insert(0, n);
    // Keep only recent 30
    if (_notifications.length > 30) {
      _notifications.removeRange(30, _notifications.length);
    }
    notifyListeners();
  }

  void markNotificationRead(String id) {
    final idx = _notifications.indexWhere((n) => n.id == id);
    if (idx != -1) {
      _notifications[idx] = _notifications[idx].copyWith(isRead: true);
      notifyListeners();
    }
  }

  void markAllNotificationsRead() {
    for (var i = 0; i < _notifications.length; i++) {
      _notifications[i] = _notifications[i].copyWith(isRead: true);
    }
    notifyListeners();
  }

  void clearNotifications() {
    _notifications.clear();
    notifyListeners();
  }

  // ─── INITIALIZATION ───
  Future<void> loadData() async {
    _isLoading = true;
    notifyListeners();

    try {
      // 1. Load Categories
      _categories =
      await _isar.categoryModels.where().sortBySortOrder().findAll();

      // 2. Load Transactions (Sort by date desc)
      _transactions =
      await _isar.transactionModels.where().sortByDateDesc().findAll();

      // 3. Load Forecast Items
      _forecastItems = await _isar.forecastItems.where().findAll();

      // REVISED SEEDING LOGIC
      bool isEmptyIsar = _categories.isEmpty && _transactions.isEmpty;

      if (isEmptyIsar) {
        // Try to migrate legacy data first
        await _migrateFromSharedPreferences();

        // Reload to check if migration actually added anything
        _categories =
        await _isar.categoryModels.where().sortBySortOrder().findAll();
        _transactions =
        await _isar.transactionModels.where().sortByDateDesc().findAll();
        _forecastItems = await _isar.forecastItems.where().findAll();
      }

      // If STILL empty (no Isar data, no legacy data found), seed defaults
      if (_categories.isEmpty) {
        await _addDefaultCategories();
      }

      await _loadAppliedAmounts();
      await _repairInvestmentLiabilities();

      // CHECK RECURRING TRANSACTIONS
      await processRecurringTransactions();
    } catch (e) {
      debugPrint("Error loading Isar data: $e");
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  // ─── RECURRING LOGIC ───

  Future<void> processRecurringTransactions() async {
    final now = DateTime.now();
    // Find all active patterns where nextDueDate is in the past
    final patterns = await _isar.recurringPatterns
        .filter()
        .isActiveEqualTo(true)
        .and()
        .nextDueDateLessThan(now)
        .findAll();

    if (patterns.isEmpty) return;

    final created = <TransactionModel>[];
    int nextId = newTransactionId();

    await _isar.writeTxn(() async {
      for (var pattern in patterns) {
        // Catch up on every period missed since the app was last opened
        while (pattern.nextDueDate.isBefore(now)) {
          // 1. Create the Transaction
          if (pattern.autoLog) {
            final newTx = TransactionModel(
              id: nextId++,
              amount: pattern.amount,
              type: _typeForBucket(pattern.categoryBucket),
              date: pattern.nextDueDate,
              categoryName: pattern.name,
              categoryIcon: pattern.emoji,
              categoryBucket: pattern.categoryBucket,
              categoryId: pattern.categoryId,
              note: 'Auto-recurring: ${pattern.name}',
              recurringRuleId: pattern.id, // LINK GENERATED TX TO RULE
            );

            await _isar.transactionModels.put(newTx);
            created.add(newTx);
          }

          // 2. Advance the Next Due Date
          pattern.nextDueDate = calculateNextDate(
            pattern.nextDueDate,
            pattern.frequency,
            preferredDay: pattern.startDate.day,
          );
        }
        await _isar.recurringPatterns.put(pattern);
      }
    });

    for (final tx in created) {
      _transactions.insert(0, tx);
      if (_isForecastRelated(tx)) {
        await _applyTransactionEffect(tx);
      }

      // 🔔 log notification per auto-logged transaction
      addSystemNotification(
        title: 'Auto‑logged subscription',
        message:
        '${tx.categoryName} (₹${tx.amount.toStringAsFixed(0)}) was logged for '
            '${tx.date.day}/${tx.date.month}/${tx.date.year}.',
      );
    }

    if (created.isNotEmpty) {
      _transactions.sort((a, b) => b.date.compareTo(a.date));
      debugPrint("🤖 Auto-logged ${created.length} recurring transactions.");
    }

    notifyListeners();
  }

  /// A transaction id that is not used yet.
  int newTransactionId() {
    final int highest = _transactions.fold(0, (m, t) => max(m, t.id));
    return max(DateTime.now().millisecondsSinceEpoch, highest + 1);
  }

  TransactionType _typeForBucket(CategoryBucket bucket) {
    switch (bucket) {
      case CategoryBucket.income:
        return TransactionType.income;
      case CategoryBucket.invest:
        return TransactionType.investment;
      default:
        return TransactionType.expense;
    }
  }

  /// Helper to calculate the next occurrence date.
  ///
  /// [preferredDay] is the day the rule started on, so that a bill due on the
  /// 31st returns to the 31st after a shorter month.
  DateTime calculateNextDate(
      DateTime current,
      RecurrenceFrequency freq, {
        int? preferredDay,
      }) {
    switch (freq) {
      case RecurrenceFrequency.daily:
        return DateTime(current.year, current.month, current.day + 1);
      case RecurrenceFrequency.weekly:
        return DateTime(current.year, current.month, current.day + 7);
      case RecurrenceFrequency.monthly:
        return FinancialMath.addMonthsSafe(current, 1,
            preferredDay: preferredDay);
      case RecurrenceFrequency.yearly:
        return FinancialMath.addMonthsSafe(current, 12,
            preferredDay: preferredDay);
    }
  }

  /// Adds a new recurring rule to the database
  Future<void> addRecurringPattern(RecurringPattern pattern) async {
    await _isar.writeTxn(() async {
      await _isar.recurringPatterns.put(pattern);
    });

    // 🔔 notification for created rule
    addSystemNotification(
      title: 'Subscription created',
      message:
      '${pattern.name} (₹${pattern.amount.toStringAsFixed(0)}/mo) was added.',
    );

    // Check immediately if it triggers for today
    await processRecurringTransactions();
    notifyListeners();
  }

  // Deletes a recurring rule
  Future<void> deleteRecurringPattern(int id) async {
    await _isar.writeTxn(() async {
      await _isar.recurringPatterns.delete(id);
    });
    notifyListeners();
  }

  // ─── PINNED LOGIC ───
  Future<void> togglePin(int categoryId) async {
    final index = _categories.indexWhere((c) => c.id == categoryId);
    if (index != -1) {
      final cat = _categories[index];
      final updatedCat = cat.copyWith(isPinned: !cat.isPinned);
      await updateCategory(updatedCat);
    }
  }

  bool isPinned(int categoryId) {
    return _categories.any((c) => c.id == categoryId && c.isPinned);
  }

  // ─── TRANSACTIONS ───

  Future<void> addTransaction(TransactionModel tx) async {
    await _isar.writeTxn(() async {
      await _isar.transactionModels.put(tx);
    });
    _transactions.insert(0, tx); // Maintain desc order

    // Smart Forecast Logic
    if (_isForecastRelated(tx)) {
      await _applyTransactionEffect(tx);
    }

    notifyListeners();
  }

  Future<void> updateTransaction(TransactionModel tx) async {
    final oldTxIndex = _transactions.indexWhere((t) => t.id == tx.id);
    TransactionModel? oldTx;
    if (oldTxIndex != -1) oldTx = _transactions[oldTxIndex];

    // putById replaces the record with this id. A plain put would try to
    // insert a second one and fail on the unique index.
    // Saved first, so that a failed save leaves the balances alone.
    await _isar.writeTxn(() async {
      await _isar.transactionModels.putById(tx);
    });

    // Revert old effect
    if (oldTx != null && _isForecastRelated(oldTx)) {
      await _revertTransactionEffect(oldTx);
    }

    if (oldTxIndex != -1) {
      _transactions[oldTxIndex] = tx;
      _transactions.sort((a, b) => b.date.compareTo(a.date));
    }

    // Apply new effect
    if (_isForecastRelated(tx)) {
      await _applyTransactionEffect(tx);
    }

    notifyListeners();
  }

  Future<void> deleteTransaction(int id) async {
    final index = _transactions.indexWhere((t) => t.id == id);
    if (index != -1) {
      final tx = _transactions[index];

      if (_isForecastRelated(tx)) {
        await _revertTransactionEffect(tx);
      }

      await _isar.writeTxn(() async {
        await _isar.transactionModels.filter().idEqualTo(id).deleteAll();
      });
      _transactions.removeAt(index);
      notifyListeners();
    }
  }

  // ─── CATEGORIES ───

  Future<void> addCategory(CategoryModel cat) async {
    await _isar.writeTxn(() async {
      await _isar.categoryModels.put(cat);
    });
    _categories.add(cat);
    _categories.sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
    notifyListeners();
  }

  Future<void> updateCategory(CategoryModel cat) async {
    await _isar.writeTxn(() async {
      await _isar.categoryModels.putById(cat);
    });
    final index = _categories.indexWhere((c) => c.id == cat.id);
    if (index != -1) {
      _categories[index] = cat;
      // Sync names if needed
      await _syncForecastItemNames(cat);
      notifyListeners();
    }
  }

  Future<void> deleteCategory(int id) async {
    await _isar.writeTxn(() async {
      await _isar.categoryModels.filter().idEqualTo(id).deleteAll();
    });
    _categories.removeWhere((c) => c.id == id);
    _forecastItems.removeWhere((f) => f.categoryId == id);
    notifyListeners();
  }

  Future<void> updateCategoryOrder(List<CategoryModel> newOrder) async {
    _categories = newOrder;
    notifyListeners();

    await _isar.writeTxn(() async {
      for (int i = 0; i < newOrder.length; i++) {
        final cat = newOrder[i].copyWith(sortOrder: i);
        await _isar.categoryModels.putById(cat);
      }
    });
  }

  Future<void> _syncForecastItemNames(CategoryModel cat) async {
    final itemsToUpdate =
    _forecastItems.where((f) => f.categoryId == cat.id).toList();
    if (itemsToUpdate.isEmpty) return;

    await _isar.writeTxn(() async {
      for (var item in itemsToUpdate) {
        final updated = item.copyWith(name: cat.name, icon: cat.icon);
        await _isar.forecastItems.put(updated);
        final idx = _forecastItems.indexOf(item);
        if (idx != -1) _forecastItems[idx] = updated;
      }
    });
  }

  // ─── FORECAST ───

  Future<void> addForecastItem(ForecastItem item) async {
    // Check if category exists or needs creation
    ForecastItem itemToSave = item;
    if (item.categoryId == null) {
      itemToSave = await _ensureCategoryForForecastItem(item);
    }

    await _isar.writeTxn(() async {
      await _isar.forecastItems.put(itemToSave);
    });
    _forecastItems.add(itemToSave);
    notifyListeners();
  }

  Future<void> updateForecastItem(ForecastItem item) async {
    await _isar.writeTxn(() async {
      await _isar.forecastItems.putById(item);
    });
    final index = _forecastItems.indexWhere((i) => i.id == item.id);
    if (index != -1) {
      _forecastItems[index] = item;

      // Reverse Sync: Update Category if name changed
      if (item.categoryId != null) {
        final catIndex =
        _categories.indexWhere((c) => c.id == item.categoryId);
        if (catIndex != -1) {
          final cat = _categories[catIndex];
          if (cat.name != item.name || cat.icon != item.icon) {
            final updatedCat =
            cat.copyWith(name: item.name, icon: item.icon);
            await updateCategory(updatedCat);
          }
        }
      }
      notifyListeners();
    }
  }

  Future<void> deleteForecastItem(String id) async {
    await _isar.writeTxn(() async {
      await _isar.forecastItems.filter().idEqualTo(id).deleteAll();
    });
    _forecastItems.removeWhere((i) => i.id == id);
    notifyListeners();
  }

  // ─── LOGIC HELPERS ───

  bool _isForecastRelated(TransactionModel tx) {
    return tx.categoryBucket == CategoryBucket.goal ||
        tx.categoryBucket == CategoryBucket.invest ||
        tx.categoryBucket == CategoryBucket.liability;
  }

  Future<void> _applyTransactionEffect(TransactionModel tx) async {
    await _applyToForecast(tx);
  }

  Future<void> _revertTransactionEffect(TransactionModel tx) async {
    await _revertFromForecast(tx);
  }

  ForecastItem? _forecastItemFor(TransactionModel tx) {
    if (tx.categoryId == null) return null;
    final index =
    _forecastItems.indexWhere((f) => f.categoryId == tx.categoryId);
    return index == -1 ? null : _forecastItems[index];
  }

  Future<void> _applyToForecast(TransactionModel tx) async {
    final item = _forecastItemFor(tx);

    if (item == null) {
      // A payment on a debt with no plan says nothing about what is still
      // owed, so only goals and investments get a plan of their own.
      if (tx.categoryBucket == CategoryBucket.liability) return;

      final catIndex = _categories.indexWhere((c) => c.id == tx.categoryId);
      if (catIndex == -1) return;
      final cat = _categories[catIndex];

      await _recordApplied(tx.id, tx.amount);
      await addForecastItem(ForecastItem(
        id: DateTime.now().microsecondsSinceEpoch.toString(),
        name: cat.name,
        icon: cat.icon,
        type: ForecastType.goalTarget,
        currentOutstanding: tx.amount,
        targetAmount: tx.amount,
        colorValue: _pickNextForecastColor().value,
        categoryId: cat.id,
      ));
      return;
    }

    if (item.isLiability) {
      double change = tx.amount;
      if (item.type != ForecastType.debtSimple) {
        change = FinancialMath.principalPortion(
          outstanding: item.currentOutstanding,
          annualRatePercent: item.interestRate,
          payment: tx.amount,
          priorPayments: _getPriorPaymentsThisMonth(item.categoryId!, tx),
        );
      }
      change = min(change, item.currentOutstanding);
      await _recordApplied(tx.id, change);
      await updateForecastItem(item.copyWith(
          currentOutstanding: item.currentOutstanding - change));
    } else {
      await _recordApplied(tx.id, tx.amount);
      await updateForecastItem(item.copyWith(
          currentOutstanding: item.currentOutstanding + tx.amount));
    }
  }

  Future<void> _revertFromForecast(TransactionModel tx) async {
    final item = _forecastItemFor(tx);
    double? change = _appliedAmounts[tx.id];
    if (change != null) {
      _appliedAmounts.remove(tx.id);
      await _saveAppliedAmounts();
    }
    if (item == null) return;

    if (change == null) {
      // Saved by an older version of the app, which kept no record.
      // Auto-logged ones never changed the balance, so there is nothing to undo.
      if ((tx.note ?? '').startsWith('Auto-recurring:')) return;

      change = tx.amount;
      if (item.isLiability && item.type != ForecastType.debtSimple) {
        change = FinancialMath.estimateAppliedPrincipal(
          outstandingAfter: item.currentOutstanding,
          annualRatePercent: item.interestRate,
          payment: tx.amount,
          priorPayments: _getPriorPaymentsThisMonth(item.categoryId!, tx,
              onlyEarlier: true),
        );
      }
    }

    final double newBalance = item.isLiability
        ? item.currentOutstanding + change
        : max(0.0, item.currentOutstanding - change);
    await updateForecastItem(item.copyWith(currentOutstanding: newBalance));
  }

  Future<void> _loadAppliedAmounts() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_appliedAmountsKey);
    if (raw == null) {
      _appliedAmounts = {};
      return;
    }
    final Map<String, dynamic> decoded = json.decode(raw);
    _appliedAmounts = decoded
        .map((id, amount) => MapEntry(int.parse(id), (amount as num).toDouble()));
  }

  Future<void> _saveAppliedAmounts() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _appliedAmountsKey,
      json.encode(_appliedAmounts.map((id, amount) => MapEntry('$id', amount))),
    );
  }

  Future<void> _recordApplied(int txId, double amount) async {
    _appliedAmounts[txId] = amount;
    await _saveAppliedAmounts();
  }

  /// Older versions turned the first PPF/FD/SIP deposit into a debt.
  /// Turns those back into savings that hold the total deposited.
  Future<void> _repairInvestmentLiabilities() async {
    final investIds = _categories
        .where((c) => c.bucket == CategoryBucket.invest)
        .map((c) => c.id)
        .toSet();
    final wrong = _forecastItems
        .where((f) => f.isLiability && investIds.contains(f.categoryId))
        .toList();
    if (wrong.isEmpty) return;

    for (final item in wrong) {
      final deposits =
      _transactions.where((t) => t.categoryId == item.categoryId).toList();
      final double total = deposits.fold(0.0, (sum, t) => sum + t.amount);
      for (final t in deposits) {
        _appliedAmounts[t.id] = t.amount;
      }

      final fixed = item.copyWith(
        type: ForecastType.goalTarget,
        currentOutstanding: total,
        targetAmount: max(total, item.targetAmount),
      );
      await _isar.writeTxn(() async {
        await _isar.forecastItems.putById(fixed);
      });
      _forecastItems[_forecastItems.indexOf(item)] = fixed;
    }
    await _saveAppliedAmounts();
  }

  double _getPriorPaymentsThisMonth(
      int categoryId, TransactionModel currentTx,
      {bool onlyEarlier = false}) {
    final now = currentTx.date;
    return _transactions
        .where((t) =>
    t.categoryId == categoryId &&
        t.id != currentTx.id &&
        (!onlyEarlier || t.id < currentTx.id) &&
        t.date.year == now.year &&
        t.date.month == now.month)
        .fold(0.0, (sum, t) => sum + t.amount);
  }

  Future<ForecastItem> _ensureCategoryForForecastItem(
      ForecastItem item) async {
    final bucket =
    item.isLiability ? CategoryBucket.liability : CategoryBucket.goal;

    // Check if a category with this name already exists
    final existingCatIndex = _categories.indexWhere(
            (c) => c.name == item.name && c.bucket == bucket);

    if (existingCatIndex != -1) {
      return item.copyWith(categoryId: _categories[existingCatIndex].id);
    }

    // Create new
    final newId = (_categories.isEmpty
        ? 1000
        : _categories.map((c) => c.id).reduce(max)) +
        1;
    final newCat = CategoryModel(
        id: newId,
        name: item.name,
        icon: item.icon,
        bucket: bucket,
        isDefault: false);

    await addCategory(newCat);
    return item.copyWith(categoryId: newId);
  }

  Color _pickNextForecastColor() {
    const colors = [
      Color(0xFF3B82F6),
      Color(0xFF10B981),
      Color(0xFFF59E0B),
      Color(0xFFEF4444),
      Color(0xFF8B5CF6)
    ];
    if (_forecastItems.isEmpty) return colors.first;
    return colors[_forecastItems.length % colors.length];
  }

  // ─── DASHBOARD HELPERS ───
  double get totalIncome => _transactions
      .where((t) => t.type == TransactionType.income)
      .fold(0.0, (sum, t) => sum + t.amount);
  double get totalExpenses => _transactions
      .where((t) => t.type == TransactionType.expense)
      .fold(0.0, (sum, t) => sum + t.amount);
  double get totalInvestments => _transactions
      .where((t) => t.type == TransactionType.investment)
      .fold(0.0, (sum, t) => sum + t.amount);

  /// Money left in hand: what came in, less what was spent or invested.
  double get totalBalance => totalIncome - totalExpenses - totalInvestments;

  // ─── SAFE TO SPEND ───
  /// Money in hand less this month's planned bills that are not paid yet.
  ///
  /// The balance carries over from earlier months, so a salary paid on the
  /// 30th still counts on the 1st.
  double get safeToSpend => totalBalance - pendingBills;

  /// What is left to pay this month on categories with a monthly plan.
  double get pendingBills {
    final now = DateTime.now();
    double pending = 0.0;
    for (var cat in _categories.where((c) =>
        c.bucket != CategoryBucket.income &&
        c.isMandate &&
        (c.monthlyMandate ?? 0) > 0)) {
      final paid = _transactions
          .where((t) =>
              t.categoryId == cat.id &&
              t.date.month == now.month &&
              t.date.year == now.year)
          .fold(0.0, (sum, t) => sum + t.amount);
      pending += max(0.0, cat.monthlyMandate! - paid);
    }
    return pending;
  }

  // ─── BACKUP ───

  Future<List<RecurringPattern>> getRecurringPatterns() =>
      _isar.recurringPatterns.where().findAll();

  /// Merges a backup into the database in one step: either all of it is
  /// restored or nothing changes. Records with the same id are replaced.
  /// Balances come from the backup, so transactions are not applied again.
  Future<void> restoreBackup({
    required List<CategoryModel> categories,
    required List<TransactionModel> transactions,
    required List<ForecastItem> forecastItems,
    required List<RecurringPattern> recurringPatterns,
    required Map<int, double> appliedAmounts,
  }) async {
    await _isar.writeTxn(() async {
      await _isar.categoryModels.putAllById(categories);
      await _isar.forecastItems.putAllById(forecastItems);

      // Rule ids are per device, so a rule may get a new one here.
      final existing = await _isar.recurringPatterns.where().findAll();
      final newRuleIds = <int, int>{};
      for (final rule in recurringPatterns) {
        final backupId = rule.id;
        final same = existing.where((e) =>
            e.name == rule.name &&
            e.categoryId == rule.categoryId &&
            e.amount == rule.amount &&
            e.frequency == rule.frequency);
        if (same.isNotEmpty) {
          newRuleIds[backupId] = same.first.id;
          continue;
        }
        if (existing.any((e) => e.id == backupId)) {
          rule.id = Isar.autoIncrement;
        }
        newRuleIds[backupId] = await _isar.recurringPatterns.put(rule);
      }

      await _isar.transactionModels.putAllById(transactions
          .map((t) => t.recurringRuleId == null
              ? t
              : t.withRecurringRule(newRuleIds[t.recurringRuleId]))
          .toList());
    });

    _appliedAmounts.addAll(appliedAmounts);
    await _saveAppliedAmounts();
    await loadData();
  }

  // ─── DATA MIGRATION ───
  Future<void> _addDefaultCategories() async {
    final defaults = DefaultCategories.defaults;
    await _isar.writeTxn(() async {
      await _isar.categoryModels.putAll(defaults);
    });
    _categories = defaults;
  }

  Future<void> _migrateFromSharedPreferences() async {
    final prefs = await SharedPreferences.getInstance();

    // 1. Categories
    final catString = prefs.getString('categories');
    List<CategoryModel> legacyCats = [];
    if (catString != null) {
      final List decoded = json.decode(catString);
      legacyCats =
          decoded.map((e) => CategoryModel.fromJson(e)).toList();
    }

    // 1b. Pinned IDs (Merge into CategoryModel)
    final pinnedList = prefs.getStringList('pinned_categories');
    if (pinnedList != null && legacyCats.isNotEmpty) {
      final pinnedIds =
      pinnedList.map((e) => int.parse(e)).toSet();
      legacyCats = legacyCats.map((c) {
        if (pinnedIds.contains(c.id)) {
          return c.copyWith(isPinned: true);
        }
        return c;
      }).toList();
    }

    // 2. Transactions
    final txString = prefs.getString('transactions');
    List<TransactionModel> legacyTx = [];
    if (txString != null) {
      final List decoded = json.decode(txString);
      legacyTx =
          decoded.map((e) => TransactionModel.fromJson(e)).toList();
    }

    // 3. Forecast
    final fcString = prefs.getString('forecast_items');
    List<ForecastItem> legacyFc = [];
    if (fcString != null) {
      final List decoded = json.decode(fcString);
      legacyFc =
          decoded.map((e) => ForecastItem.fromJson(e)).toList();
    }

    if (legacyCats.isEmpty && legacyTx.isEmpty) return;

    debugPrint("🔄 Migrating ${legacyTx.length} TXs to Isar...");

    await _isar.writeTxn(() async {
      await _isar.categoryModels.putAll(legacyCats);
      await _isar.transactionModels.putAll(legacyTx);
      await _isar.forecastItems.putAll(legacyFc);
    });
  }
}
