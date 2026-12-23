// Socket-free integration checks, also included in flutter test.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:ngsl_go/models.dart';
import 'package:ngsl_go/store.dart';
import 'package:ngsl_go/sync/study_sync.dart';
import 'package:ngsl_go/sync/sync_snapshot.dart';

void check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

class MemoryRemote implements SyncRemote {
  SyncSnapshot? snapshot;
  bool authorized = true, fail = false;
  int reads = 0, writes = 0;
  Completer<void>? gate;
  @override
  Future<bool> get connected async => authorized;
  @override
  Future<SyncSnapshot?> readLatest() async {
    reads++;
    if (gate != null) await gate!.future;
    if (fail) throw StateError('fake network failure');
    return snapshot;
  }

  @override
  Future<void> write(SyncSnapshot data) async {
    writes++;
    snapshot = data;
  }

  @override
  Future<void> disconnect() async {
    authorized = false;
  }
}

class Fixture {
  Fixture(this.dir, this.store, this.remote, this.sync);
  final Directory dir;
  final StudyStore store;
  final MemoryRemote remote;
  final StudySync sync;
  static Future<Fixture> create({
    bool authorized = true,
    bool online = true,
  }) async {
    final dir = await Directory.systemTemp.createTemp('ngsl_sync_');
    final store = StudyStore(dir, clock: () => DateTime(2026, 11, 20, 10));
    final remote = MemoryRemote()..authorized = authorized;
    final sync = StudySync(store, remote, online: () => online);
    await store.load();
    return Fixture(dir, store, remote, sync);
  }

  Future<void> close() async {
    sync.dispose();
    await store.idle;
    store.dispose();
    await dir.delete(recursive: true);
  }
}

String legacyChecksum(Map<String, dynamic> data) =>
    sha256.convert(utf8.encode(jsonEncode(data))).toString();

Map<String, dynamic> clone(Map<String, dynamic> data) =>
    jsonDecode(jsonEncode(data)) as Map<String, dynamic>;
SyncSnapshot newer(SyncSnapshot original, {Map<String, dynamic>? data}) {
  final changed = data ?? original.data;
  final time = original.updatedAt + 1000000;
  const revision = 'ffffffffffffffffffffffffffffffff';
  return SyncSnapshot(
    changed,
    time,
    revision,
    learnerVersions: {
      for (final row in changed['learners'] as List)
        row['id']:
            SyncSnapshot.hash(SyncSnapshot.learnerData(changed, row['id'])) !=
                original.learnerDigest(row['id'])
            ? SyncVersion(time, revision)
            : original.learnerVersions[row['id']]!,
    },
    sharedVersion:
        SyncSnapshot.hash(SyncSnapshot.sharedData(changed)) !=
            SyncSnapshot.hash(SyncSnapshot.sharedData(original.data))
        ? const SyncVersion(9999999999999999, revision)
        : original.sharedVersion,
  );
}

Map<String, Future<void> Function()> syncChecks() => {
  'adult on A and child on B converge without rolling either back': () async {
    final a = await Fixture.create(), b = await Fixture.create();
    try {
      final adult = await a.store.createLearner('大聖', false);
      final child = await a.store.createLearner('逍遥', true);
      final baseline = a.store.syncSnapshot;
      await b.store.applySyncSnapshot(baseline, b.store.syncGeneration);
      await b.store.switchLearner(child);
      final oldChild = a.store.syncSnapshot.learnerVersions[child]!.toJson();
      await a.store.markKnown(adult, ['w0'], true);
      check(
        SyncSnapshot.hash(
              a.store.syncSnapshot.learnerVersions[child]!.toJson(),
            ) ==
            SyncSnapshot.hash(oldChild),
        'Adult edit re-dated child',
      );
      await b.store.markFamiliar(child, 'w1', true);
      final aOnly = a.store.syncSnapshot, bOnly = b.store.syncSnapshot;
      check(
        aOnly.learnerVersions[adult]!.compareTo(bOnly.learnerVersions[adult]!) >
            0,
        'Adult stamp not independent',
      );
      check(
        bOnly.learnerVersions[child]!.compareTo(aOnly.learnerVersions[child]!) >
            0,
        'Child stamp not independent',
      );
      a.remote.snapshot = bOnly;
      await a.sync.initialize();
      check(
        a.store.progress(adult)['w0']['status'] == 'known',
        'Adult progress rolled back',
      );
      check(
        a.store.progress(child)['w1']['status'] == 'familiar',
        'Child progress rolled back',
      );
      check(a.remote.writes == 1, 'Combined profiles were not republished');
      check(a.store.activeId == child, 'Sync switched learner');
      b.remote.snapshot = a.remote.snapshot;
      await b.sync.initialize();
      check(
        b.store.syncSnapshot.stateDigest == a.store.syncSnapshot.stateDigest,
        'Devices did not converge',
      );
      final writes = a.remote.writes + b.remote.writes;
      a.remote.snapshot = b.store.syncSnapshot;
      await a.sync.sync();
      await b.sync.sync();
      check(
        a.remote.writes + b.remote.writes == writes,
        'Merge generated an upload loop',
      );
      final loaded = StudyStore(a.dir);
      await loaded.load();
      check(
        loaded.syncSnapshot.stateDigest == a.store.syncSnapshot.stateDigest,
        'Restart lost learner versions',
      );
      loaded.dispose();
    } finally {
      await a.close();
      await b.close();
    }
  },
  'cloud merge considers every device even when its file header is older':
      () async {
        final a = await Fixture.create(), b = await Fixture.create();
        try {
          final adult = await a.store.createLearner('大聖', false);
          final child = await a.store.createLearner('逍遥', true);
          final baseline = a.store.syncSnapshot;
          await b.store.applySyncSnapshot(baseline, b.store.syncGeneration);
          await a.store.markKnown(adult, ['w0'], true);
          await b.store.markKnown(child, ['w1'], true);
          // A's file looks globally older despite owning the newer adult profile.
          final adultFile = SyncSnapshot(
            a.store.syncSnapshot.data,
            1,
            'a' * 32,
            learnerVersions: a.store.syncSnapshot.learnerVersions,
            sharedVersion: a.store.syncSnapshot.sharedVersion,
          );
          final childFile = SyncSnapshot(
            b.store.syncSnapshot.data,
            9999999999999999,
            'b' * 32,
            learnerVersions: b.store.syncSnapshot.learnerVersions,
            sharedVersion: b.store.syncSnapshot.sharedVersion,
          );
          final joined = adultFile.merge(childFile);
          final reverse = childFile.merge(adultFile);
          check(
            joined.data['profiles'][adult]['progress']['w0']['status'] ==
                'known',
            'Older file adult discarded',
          );
          check(
            joined.data['profiles'][child]['progress']['w1']['status'] ==
                'known',
            'Child discarded',
          );
          check(
            joined.stateDigest == reverse.stateDigest,
            'Cloud list order changed winners',
          );
          check(
            joined.merge(baseline).stateDigest == joined.stateDigest,
            'Stale third device rolled back winners',
          );
          check(
            joined.merge(joined).stateDigest == joined.stateDigest,
            'Join not idempotent',
          );
        } finally {
          await a.close();
          await b.close();
        }
      },
  'a learner missing on one device is added instead of deleting another':
      () async {
        final a = await Fixture.create(), b = await Fixture.create();
        try {
          final adult = await a.store.createLearner('大聖', false);
          final child = await b.store.createLearner('逍遥', true);
          a.remote.snapshot = b.store.syncSnapshot;
          await a.sync.initialize();
          check(
            a.store.learners.length == 2 &&
                a.store.progress(adult).isEmpty &&
                a.store.progress(child).isEmpty,
            'Learner union lost a profile',
          );
          check(
            a.store.activeId == adult,
            'Learner import changed local selection',
          );
        } finally {
          await a.close();
          await b.close();
        }
      },
  'newer forgetting state wins over a higher completed word count': () async {
    final a = await Fixture.create(), b = await Fixture.create();
    try {
      final adult = await a.store.createLearner('大聖', false);
      await a.store.markKnown(adult, ['w0'], true);
      await b.store.applySyncSnapshot(
        a.store.syncSnapshot,
        b.store.syncGeneration,
      );
      await b.store.markKnown(adult, ['w0'], false);
      a.remote.snapshot = b.store.syncSnapshot;
      await a.sync.initialize();
      check(
        a.store.progress(adult)['w0']['status'] == 'new',
        'Max-count heuristic erased forgetting',
      );
    } finally {
      await a.close();
      await b.close();
    }
  },
  'same learner retains earlier reviews after an accidental second exposure':
      () async {
        final fixture = await Fixture.create();
        try {
          final id = await fixture.store.createLearner('大聖', false);
          final a = clone(fixture.store.syncSnapshot.data);
          final b = clone(a);
          a['profiles'][id]['progress']['w0'] = {
            'status': 'learning',
            'introducedAt': '2026-11-18T10:00:00',
            'reviews': 2,
            'lastSeen': '2026-11-18',
            'due': '2026-11-19',
          };
          final retrieval = {
            'wordId': 'w0',
            'kind': 'retrieval',
            'at': '2026-11-18T11:00:00',
          };
          final exposure = {
            'wordId': 'w0',
            'kind': 'exposure',
            'at': '2026-11-23T10:00:00',
          };
          a['profiles'][id]['practiceLog'] = [retrieval];
          a['profiles'][id]['plans']['2026-11-18'] = {
            'wordIds': ['w0'],
            'done': ['w0'],
            'newIds': ['w0'],
          };
          b['profiles'][id]['progress']['w0'] = {
            'status': 'learning',
            'introducedAt': '2026-11-23T10:00:00',
          };
          b['profiles'][id]['practiceLog'] = [exposure];
          b['profiles'][id]['plans']['2026-11-23'] = {
            'wordIds': ['w0', 'w1'],
            'done': ['w1'],
            'newIds': ['w0', 'w1'],
          };
          final old = SyncSnapshot(
            a,
            100,
            'a' * 32,
            learnerVersions: {id: SyncVersion(100, 'a' * 32)},
          );
          final current = SyncSnapshot(
            b,
            200,
            'b' * 32,
            learnerVersions: {id: SyncVersion(200, 'b' * 32)},
          );
          final merged = current.merge(old);
          SyncSnapshot.validateData(merged.data);
          final profile = merged.data['profiles'][id];
          check(
            profile['progress']['w0']['reviews'] == 2,
            'Re-exposure erased reviews',
          );
          check(
            profile['progress']['w0']['due'] == '2026-11-19',
            'Original schedule lost',
          );
          check(
            (profile['practiceLog'] as List).length == 2,
            'A branch of history was lost',
          );
          check(
            (profile['plans']['2026-11-18']['done'] as List).contains('w0'),
            'Past completion lost',
          );
          final today = profile['plans']['2026-11-23'];
          check(
            !(today['newIds'] as List).contains('w0'),
            'Old word still counted as new',
          );
          check(
            (today['done'] as List).contains('w1'),
            'Current completion lost',
          );
          check(
            old.merge(current).stateDigest == merged.stateDigest,
            'Merge order changed result',
          );
          check(
            merged.merge(current).merge(old).stateDigest == merged.stateDigest,
            'Merge did not converge',
          );
        } finally {
          await fixture.close();
        }
      },
  'legacy snapshots migrate by learner activity rather than whole-file time':
      () async {
        final f = await Fixture.create();
        try {
          final adult = await f.store.createLearner('大聖', false);
          final child = await f.store.createLearner('逍遥', true);
          final a = clone(f.store.syncSnapshot.data),
              b = clone(f.store.syncSnapshot.data);
          a['profiles'][adult]['progress']['w0'] = {
            'status': 'learning',
            'introducedAt': '2026-11-20T10:00:00Z',
          };
          b['profiles'][child]['progress']['w1'] = {
            'status': 'learning',
            'introducedAt': '2026-11-20T11:00:00Z',
          };
          Map<String, dynamic> legacy(Map<String, dynamic> data, int time) => {
            'format': 'ngsl-go-sync',
            'version': 1,
            'data': data,
            'updatedAt': time,
            'revision': 'a' * 32,
            'sha256': legacyChecksum(data),
          };
          final joined = SyncSnapshot.parse(
            legacy(a, 1),
          ).merge(SyncSnapshot.parse(legacy(b, 9999999999999999)));
          check(
            joined.data['profiles'][adult]['progress'].containsKey('w0'),
            'Legacy adult discarded',
          );
          check(
            joined.data['profiles'][child]['progress'].containsKey('w1'),
            'Legacy child discarded',
          );
          final roundtrip = SyncSnapshot.parse(
            jsonDecode(jsonEncode(joined.toJson())),
          );
          check(
            roundtrip.stateDigest == joined.stateDigest &&
                roundtrip.toJson()['version'] == 2,
            'Legacy versions not migrated',
          );
        } finally {
          await f.close();
        }
      },
  'legacy automatic plan rollover does not conflict with unchanged progress':
      () async {
        final f = await Fixture.create();
        try {
          final id = await f.store.createLearner('大聖', false);
          final a = clone(f.store.syncSnapshot.data),
              b = clone(f.store.syncSnapshot.data);
          a['profiles'][id]['plans']['2026-11-20'] = {
            'wordIds': ['w0'],
            'done': <String>[],
            'practice': <String, dynamic>{},
          };
          b['profiles'][id]['plans']['2026-11-21'] = {
            'wordIds': ['w0'],
            'done': <String>[],
            'practice': <String, dynamic>{},
          };
          final one = SyncSnapshot(a, 1, 'a' * 32),
              two = SyncSnapshot(b, 2, 'b' * 32);
          final merged = one.merge(two);
          check(
            merged.data['profiles'][id]['plans'].length == 2,
            'Plan rollover discarded a day',
          );
          check(
            merged.stateDigest == two.merge(one).stateDigest,
            'Plan rollover depended on order',
          );
          check(
            merged.merge(one).stateDigest == merged.stateDigest,
            'Plan merge did not converge',
          );
        } finally {
          await f.close();
        }
      },
  'ambiguous legacy conflict preserves both sides instead of guessing':
      () async {
        final f = await Fixture.create();
        try {
          final id = await f.store.createLearner('大聖', false);
          final a = clone(f.store.syncSnapshot.data),
              b = clone(f.store.syncSnapshot.data);
          a['profiles'][id]['progress']['w0'] = {'status': 'known'};
          b['profiles'][id]['progress']['w1'] = {'status': 'known'};
          var rejected = false;
          try {
            SyncSnapshot(a, 1, 'a' * 32).merge(SyncSnapshot(b, 2, 'b' * 32));
          } on ContentException {
            rejected = true;
          }
          check(rejected, 'Legacy conflict silently discarded a side');
          check(
            a['profiles'][id]['progress'].containsKey('w0') &&
                b['profiles'][id]['progress'].containsKey('w1'),
            'Conflict modified input',
          );
        } finally {
          await f.close();
        }
      },
  'learner version metadata is covered by checksum': () async {
    final f = await Fixture.create();
    try {
      final id = await f.store.createLearner('大聖', false);
      final payload = f.store.syncSnapshot.toJson();
      payload['learnerVersions'][id]['updatedAt'] += 100000;
      var rejected = false;
      try {
        SyncSnapshot.parse(payload);
      } on ContentException {
        rejected = true;
      }
      check(rejected, 'Tampered learner version was trusted');
    } finally {
      await f.close();
    }
  },
  'all learners round-trip without device credentials': () async {
    final f = await Fixture.create();
    try {
      final adult = await f.store.createLearner('大聖', false);
      final child = await f.store.createLearner('逍遥', true);
      await f.store.configure(adult, dailyNew: 60);
      await f.store.markKnown(adult, ['w0'], true);
      final snapshot = f.store.syncSnapshot;
      final decoded = SyncSnapshot.parse(
        jsonDecode(jsonEncode(snapshot.toJson())),
      );
      check(
        decoded.digest == snapshot.digest &&
            decoded.data['learners'].length == 2,
        'Incomplete snapshot',
      );
      check(
        decoded.data['profiles'][adult]['progress']['w0']['status'] == 'known',
        'Progress missing',
      );
      check(
        !decoded.data.containsKey('activeId') &&
            !decoded.data.containsKey('syncStamp'),
        'Device fields leaked',
      );
      check(f.store.activeId == child, 'Export changed active learner');
    } finally {
      await f.close();
    }
  },
  'cloud replacement backs up locally and preserves selected learner':
      () async {
        final f = await Fixture.create();
        try {
          final adult = await f.store.createLearner('大聖', false);
          final child = await f.store.createLearner('逍遥', true);
          final old = f.store.syncSnapshot;
          final data = clone(old.data);
          data['profiles'][adult]['progress']['w0'] = {'status': 'known'};
          f.remote.snapshot = newer(old, data: data);
          await f.sync.initialize();
          check(
            f.store.progress(adult)['w0']['status'] == 'known',
            'Cloud not applied',
          );
          check(
            f.store.activeId == child && f.sync.notice != null,
            'Selection/notice lost',
          );
          final backups = await Directory(
            '${f.dir.path}/sync_backups',
          ).list().toList();
          check(backups.length == 1, 'No durable backup');
          final backup = jsonDecode(
            await File(backups.single.path).readAsString(),
          );
          check(
            jsonEncode(
                  SyncSnapshot.studyData(Map<String, dynamic>.from(backup)),
                ) ==
                jsonEncode(old.data),
            'Backup lost old data',
          );
          await f.store.configure(child, dailyNew: 30);
          check(await backups.single.exists(), 'Normal writes erased backup');
          final loaded = StudyStore(f.dir);
          await loaded.load();
          check(
            loaded.syncSnapshot.revision == f.store.syncSnapshot.revision,
            'Restart lost stamp',
          );
          loaded.dispose();
        } finally {
          await f.close();
        }
      },
  'newer local data uploads once without a sync loop': () async {
    final f = await Fixture.create();
    try {
      final id = await f.store.createLearner('大聖', false);
      f.remote.snapshot = f.store.syncSnapshot;
      await f.store.configure(id, dailyNew: 60);
      await f.sync.initialize();
      check(
        f.remote.writes == 1 &&
            f.remote.snapshot!.data['learners'][0]['dailyNew'] == 60,
        'Local update missing',
      );
      await f.sync.sync();
      check(f.remote.writes == 1, 'Unchanged data reuploaded');
    } finally {
      await f.close();
    }
  },
  'fresh device restores both learners before making a local plan': () async {
    final a = await Fixture.create(), b = await Fixture.create();
    try {
      await a.store.createLearner('大聖', false);
      await a.store.createLearner('逍遥', true);
      b.remote.snapshot = a.store.syncSnapshot;
      await b.sync.initialize();
      check(
        b.store.learners.length == 2 &&
            b.store.active != null &&
            b.remote.writes == 0,
        'Fresh device overwrote cloud',
      );
    } finally {
      await a.close();
      await b.close();
    }
  },
  'download never overwrites a concurrent local edit': () async {
    final f = await Fixture.create();
    try {
      final id = await f.store.createLearner('大聖', false);
      f.remote.snapshot = newer(f.store.syncSnapshot);
      f.remote.gate = Completer<void>();
      final pending = f.sync.initialize();
      while (f.remote.reads == 0) {
        await Future<void>.delayed(Duration.zero);
      }
      await f.store.configure(id, dailyNew: 30);
      f.remote.gate!.complete();
      await pending;
      check(
        f.store.active!.dailyNew == 30 && f.remote.writes == 0,
        'Concurrent edit lost',
      );
    } finally {
      await f.close();
    }
  },
  'active study defers incoming cloud progress': () async {
    final f = await Fixture.create();
    try {
      await f.store.createLearner('大聖', false);
      final data = clone(f.store.syncSnapshot.data);
      data['learners'][0]['dailyNew'] = 60;
      f.remote.snapshot = newer(f.store.syncSnapshot, data: data);
      f.sync.canDownload = () => false;
      await f.sync.initialize();
      check(
        f.store.active!.dailyNew == 5 && f.remote.writes == 0,
        'Active session replaced',
      );
      f.sync.canDownload = () => true;
      await f.sync.sync();
      check(f.store.active!.dailyNew == 60, 'Deferred data not applied');
    } finally {
      await f.close();
    }
  },
  'offline and unconnected devices never request the cloud': () async {
    for (final online in [true, false]) {
      final f = await Fixture.create(authorized: !online, online: online);
      try {
        await f.store.createLearner('大聖', false);
        await f.sync.initialize();
        await f.sync.sync();
        check(
          f.remote.reads == 0 && f.remote.writes == 0,
          'Offline network request',
        );
      } finally {
        await f.close();
      }
    }
  },
  'read failures never upload an empty or stale replacement': () async {
    final f = await Fixture.create();
    try {
      await f.store.createLearner('大聖', false);
      final before = f.store.syncSnapshot.digest;
      f.remote.fail = true;
      await f.sync.initialize();
      check(
        f.remote.writes == 0 && before == f.store.syncSnapshot.digest,
        'Read failure changed data',
      );
    } finally {
      await f.close();
    }
  },
  'checksum and profile validation reject malformed snapshots': () async {
    final f = await Fixture.create();
    try {
      await f.store.createLearner('大聖', false);
      final snapshot = f.store.syncSnapshot;
      var rejected = false;
      try {
        SyncSnapshot.parse(snapshot.toJson()..['sha256'] = 'invalid');
      } on ContentException {
        rejected = true;
      }
      check(rejected, 'Checksum ignored');
      final data = clone(snapshot.data)..['profiles'] = <String, dynamic>{};
      rejected = false;
      try {
        SyncSnapshot.parse(newer(snapshot, data: data).toJson());
      } on ContentException {
        rejected = true;
      }
      check(
        rejected && snapshot.digest == f.store.syncSnapshot.digest,
        'Invalid profile accepted',
      );
    } finally {
      await f.close();
    }
  },
  'learner switching and no-op settings never manufacture newer progress':
      () async {
        final f = await Fixture.create();
        try {
          final adult = await f.store.createLearner('大聖', false);
          await f.store.createLearner('逍遥', true);
          final revision = f.store.syncSnapshot.revision;
          await f.store.switchLearner(adult);
          await f.store.configure(adult, dailyNew: 5);
          check(
            f.store.syncSnapshot.revision == revision,
            'No-op changed cloud freshness',
          );
        } finally {
          await f.close();
        }
      },
};
Future<void> main() async {
  final cases = syncChecks();
  for (final entry in cases.entries) {
    await entry.value();
    stdout.writeln('PASS ${entry.key}');
  }
  stdout.writeln('${cases.length} sync checks passed.');
}
