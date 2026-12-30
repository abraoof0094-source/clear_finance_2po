import 'dart:convert';

import 'package:clearfinance/models/category_model.dart';
import 'package:clearfinance/models/recurring_pattern.dart';
import 'package:clearfinance/models/transaction_model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a recurring rule survives a backup', () {
    final rule = RecurringPattern()
      ..id = 7
      ..name = 'House Rent'
      ..amount = 35000
      ..emoji = '🏡'
      ..categoryId = 3
      ..categoryBucket = CategoryBucket.expense
      ..startDate = DateTime(2026, 1, 31)
      ..nextDueDate = DateTime(2027, 1, 31)
      ..frequency = RecurrenceFrequency.monthly
      ..isActive = false
      ..autoLog = false;

    final copy =
        RecurringPattern.fromJson(jsonDecode(jsonEncode(rule.toJson())));
    expect(copy.toJson(), rule.toJson());
  });

  test('a transaction can be unlinked from its rule', () {
    final tx = TransactionModel(
      id: 1,
      amount: 99.5,
      type: TransactionType.expense,
      categoryName: 'Rent',
      date: DateTime(2027, 1, 1),
      categoryBucket: CategoryBucket.expense,
      recurringRuleId: 7,
    );
    expect(tx.withRecurringRule(null).recurringRuleId, isNull);
    expect(tx.withRecurringRule(9).recurringRuleId, 9);
    expect(tx.withRecurringRule(9).amount, 99.5);
  });
}
