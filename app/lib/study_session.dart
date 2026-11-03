import 'models.dart';

/// The complete daily queue. Persistent cooldowns space retrieval attempts.
class StudyGroup {
  StudyGroup(Iterable<String> candidates) : pending = candidates.toList();

  final List<String> pending;

  int recalled = 0, introduced = 0;

  String? next(
    DateTime now,
    Map<String, dynamic> plan,
    Map<String, dynamic> progress, {
    bool continueWithoutWaiting = false,
  }) {
    String? waiting;
    // Due retrieval takes priority over introducing another new word.
    final ordered = [
      ...pending.where(
        (id) => !isUnlearned(Map<String, dynamic>.from(progress[id] ?? {})),
      ),
      ...pending.where(
        (id) => isUnlearned(Map<String, dynamic>.from(progress[id] ?? {})),
      ),
    ];
    for (final id in ordered) {
      if ((plan['done'] as List).contains(id) ||
          progress[id]?['status'] == 'known') {
        continue;
      }
      final ready = practiceReadyAt(plan, id, progress);
      if (ready == null || !now.isBefore(ready)) return id;
      waiting ??= id;
    }
    return continueWithoutWaiting ? waiting : null;
  }

  void record(String id, {bool exposure = false, bool complete = false}) {
    pending.remove(id);
    if (exposure) {
      introduced++;
    }
    if (complete) {
      recalled++;
    } else {
      pending.add(id);
    }
  }
}
