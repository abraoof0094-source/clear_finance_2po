import 'package:isar/isar.dart';
import 'category_model.dart'; // Import for CategoryBucket if needed

part 'recurring_pattern.g.dart';

enum RecurrenceFrequency {
  daily,
  weekly,
  monthly,
  yearly,
}

@collection
class RecurringPattern {
  Id id = Isar.autoIncrement;

  late String name; // e.g., "Netflix", "House Rent"
  late double amount;
  late String emoji; // Visual cue

  // Link to the category (Foreign Key logic)
  late int categoryId;
  @Enumerated(EnumType.ordinal)
  late CategoryBucket categoryBucket;

  // 🗓️ TIMING LOGIC
  late DateTime startDate;
  late DateTime nextDueDate;

  @Enumerated(EnumType.ordinal)
  late RecurrenceFrequency frequency;

  // ⚙️ SETTINGS
  bool isActive = true; // User can pause subscription without deleting
  bool autoLog = true;  // If true, creates TX automatically. If false, just reminds user.

  // 💾 BACKUP SUPPORT
  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'amount': amount,
        'emoji': emoji,
        'categoryId': categoryId,
        'categoryBucket': categoryBucketToString(categoryBucket),
        'startDate': startDate.toIso8601String(),
        'nextDueDate': nextDueDate.toIso8601String(),
        'frequency': frequency.name,
        'isActive': isActive,
        'autoLog': autoLog,
      };

  static RecurringPattern fromJson(Map<String, dynamic> json) {
    return RecurringPattern()
      ..id = json['id'] as int
      ..name = json['name'] as String
      ..amount = (json['amount'] as num).toDouble()
      ..emoji = json['emoji'] as String? ?? '📝'
      ..categoryId = json['categoryId'] as int
      ..categoryBucket =
          categoryBucketFromString(json['categoryBucket'] as String?)
      ..startDate = DateTime.parse(json['startDate'] as String)
      ..nextDueDate = DateTime.parse(json['nextDueDate'] as String)
      ..frequency =
          RecurrenceFrequency.values.byName(json['frequency'] as String)
      ..isActive = json['isActive'] as bool? ?? true
      ..autoLog = json['autoLog'] as bool? ?? true;
  }
}
