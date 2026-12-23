// Reconcile a verified pre-sync backup with current data for one learner.
// Close NGSL Go before passing --apply. The default is a read-only preview.
import 'dart:io';

import 'package:ngsl_go/store.dart';
import 'package:ngsl_go/sync/sync_snapshot.dart';

Future<void> main(List<String> args) async {
  if (args.length < 3 ||
      args.length > 4 ||
      (args.length == 4 && args.last != '--apply')) {
    stderr.writeln(
      'Usage: dart run tooling/recover_study_history.dart '
      '<study directory> <backup JSON> <learner name> [--apply]',
    );
    exitCode = 64;
    return;
  }
  final store = StudyStore(Directory(args[0]));
  final backupPath = File(args[1]).absolute;
  final currentFile = File('${store.directory.path}/study.json');
  if (!await currentFile.exists() ||
      !await backupPath.exists() ||
      await backupPath.resolveSymbolicLinks() ==
          await currentFile.resolveSymbolicLinks()) {
    throw StateError('需要分别指定现有学习记录和同步前的备份文件。');
  }
  final originalContents = await currentFile.readAsString();
  await store.load();
  // StudyStore loads the canonical filename. Use a private temporary copy so
  // neither the working file nor the original backup can be changed by reading.
  final scratch = await Directory.systemTemp.createTemp('ngsl_recovery_');
  final archive = StudyStore(scratch);
  try {
    await backupPath.copy('${scratch.path}/study.json');
    await archive.load();
    final learner = store.learners.singleWhere((row) => row.name == args[2]);
    final previous = archive.profile(learner.id);
    if (previous.isEmpty) throw StateError('备份中没有同一 ID 的学习者。');
    final current = store.syncSnapshot;
    final winner = current.data['profiles'][learner.id] as Map<String, dynamic>;
    final recovered = SyncSnapshot.preserveHistory(winner, previous);
    final digest = SyncSnapshot.hash(recovered);
    final changed = digest != SyncSnapshot.hash(winner);
    final progress = recovered['progress'] as Map;
    final oldProgress = winner['progress'] as Map;
    final differences = progress.entries
        .where(
          (entry) =>
              SyncSnapshot.hash(entry.value) !=
              SyncSnapshot.hash(oldProgress[entry.key]),
        )
        .toList();
    final logCount = (recovered['practiceLog'] as List?)?.length ?? 0;
    final previousLogCount = (winner['practiceLog'] as List?)?.length ?? 0;
    stdout.writeln(
      '${learner.name}：校正 ${differences.length} 个词的记录，补回 ${logCount - previousLogCount} 条练习历史。',
    );
    if (!changed || args.length == 3) {
      stdout.writeln(changed ? '预览完成，现有学习记录未修改。' : '没有需要恢复的记录。');
      return;
    }
    final installedData = Directory(
      '${Platform.environment['HOME']}/Library/Containers/'
      'com.jonlimx.ngslGo/Data/Documents/ngsl_go',
    );
    if (Platform.isMacOS &&
        await installedData.exists() &&
        await installedData.resolveSymbolicLinks() ==
            await store.directory.resolveSymbolicLinks()) {
      final process = await Process.run('pgrep', ['-x', 'ngsl_go']);
      if (process.exitCode != 1) throw StateError('请先退出 NGSL Go 再写入恢复结果。');
    }
    if (await currentFile.readAsString() != originalContents) {
      throw StateError('恢复期间学习记录已变动，请重新检查。');
    }
    final now = DateTime.now().microsecondsSinceEpoch;
    final time = now > current.updatedAt ? now : current.updatedAt + 1;
    final revision = digest.substring(0, 32);
    final repaired = SyncSnapshot(
      {
        ...current.data,
        'profiles': {...current.data['profiles'] as Map, learner.id: recovered},
      },
      time,
      revision,
      learnerVersions: {
        ...current.learnerVersions,
        learner.id: SyncVersion(time, revision),
      },
      sharedVersion: current.sharedVersion,
    );
    if (!await store.applySyncSnapshot(repaired, store.syncGeneration)) {
      throw StateError('恢复期间学习记录已变动，请重新检查。');
    }
    stdout.writeln('恢复已保存，恢复前的数据已另行备份。');
  } finally {
    store.dispose();
    archive.dispose();
    await scratch.delete(recursive: true);
  }
}
