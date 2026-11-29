import 'package:flutter_test/flutter_test.dart';
import 'package:ngsl_go/models.dart';

void main() {
  test(
    'child review resolves an existing spelling task to a supported skill',
    () {
      const day = '2026-11-29';
      final memory = {
        for (final skill in MemorySkill.values)
          skill.name: {
            'due': skill == MemorySkill.spelling ? '2026-11-28' : '2026-12-15',
            'interval': 15,
          },
      };
      final progress = {
        'introducedAt': '2026-11-01T12:00:00',
        'memory': memory,
      };
      final plan = {
        'practice': {
          'w0': {'skill': 'spelling'},
        },
      };

      expect(nextMemorySkill(progress, day), MemorySkill.spelling);
      expect(nextMemorySkill(progress, day, child: true), MemorySkill.meaning);
      expect(
        plannedMemorySkill(plan, progress, 'w0', day),
        MemorySkill.spelling,
      );
      expect(
        plannedMemorySkill(plan, progress, 'w0', day, child: true),
        MemorySkill.meaning,
      );
      final reviewed = scheduleReview(progress, Recall.good, day, child: true);
      expect(reviewed['due'], '2026-12-15');
      expect(reviewed['memory']['spelling'], memory['spelling']);
    },
  );
}
