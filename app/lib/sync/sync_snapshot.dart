import 'dart:convert';
import 'package:crypto/crypto.dart';
import '../models.dart';

/// Only study data belongs in a snapshot. Device credentials and display mode
/// live outside StudyStore and are never included.
class SyncSnapshot {
  SyncSnapshot(
    this.data,
    this.updatedAt,
    this.revision, {
    Map<String, SyncVersion>? learnerVersions,
    SyncVersion? sharedVersion,
  }) : learnerVersions = {
         for (final row in data['learners'] as List)
           row['id'] as String:
               learnerVersions?[row['id']] ?? legacyVersion(data, row['id']),
       },
       sharedVersion =
           sharedVersion ??
           SyncVersion(
             0,
             hash(sharedData(data)).substring(0, 32),
             legacy: true,
           );
  final Map<String, dynamic> data;
  final int updatedAt;
  final String revision;
  final Map<String, SyncVersion> learnerVersions;
  final SyncVersion sharedVersion;

  static Object? canonical(Object? value) {
    if (value is Map) {
      final keys = value.keys.cast<String>().toList()..sort();
      return {for (final key in keys) key: canonical(value[key])};
    }
    if (value is List) return value.map(canonical).toList();
    return value;
  }

  static String hash(Object? value) =>
      sha256.convert(utf8.encode(jsonEncode(canonical(value)))).toString();
  static Map<String, dynamic> sharedData(Map<String, dynamic> value) => {
    'model': value['model'],
    'wordContent': value['wordContent'],
  };
  static Object? learnerData(Map<String, dynamic> value, String id) {
    final row = (value['learners'] as List)
        .where((row) => row['id'] == id)
        .firstOrNull;
    return row == null
        ? null
        : {'learner': row, 'profile': value['profiles'][id]};
  }

  String learnerDigest(String id) => hash(learnerData(data, id));
  Map<String, dynamic> get _normalizedData => {
    ...data,
    'learners': [...data['learners'] as List]
      ..sort((a, b) => (a['id'] as String).compareTo(b['id'] as String)),
  };
  String get digest => hash(_normalizedData);
  Map<String, dynamic> get _state => {
    'data': _normalizedData,
    'learnerVersions': {
      for (final entry in learnerVersions.entries)
        entry.key: entry.value.toJson(),
    },
    'sharedVersion': sharedVersion.toJson(),
  };
  String get stateDigest => hash(_state);

  Map<String, dynamic> toJson() {
    final payload = {
      'format': 'ngsl-go-sync',
      'version': 2,
      'updatedAt': updatedAt,
      'revision': revision,
      ..._state,
    };
    return {...payload, 'sha256': hash(payload)};
  }

  static Map<String, dynamic> studyData(Map<String, dynamic> source) => {
    for (final key in [
      'version',
      'learners',
      'profiles',
      'wordContent',
      'model',
    ])
      key: source[key],
  };

  /// Old files have only a file timestamp. Use actual activity belonging to this
  /// learner instead: another person's work must never advance this version.
  /// Ambiguous legacy changes at the same time are reported rather than guessed.
  static SyncVersion legacyVersion(Map<String, dynamic> data, String id) {
    var latest = 0;
    void visit(Object? value) {
      if (value is Map) {
        for (final entry in value.entries) {
          if ({
                'at',
                'introducedAt',
                'lastSeen',
                'createdAt',
                'familiarSince',
              }.contains(entry.key) &&
              entry.value is String) {
            final time = DateTime.tryParse(entry.value);
            if (time != null && time.toUtc().microsecondsSinceEpoch > latest) {
              latest = time.toUtc().microsecondsSinceEpoch;
            }
          }
          visit(entry.value);
        }
      } else if (value is List) {
        for (final entry in value) {
          visit(entry);
        }
      }
    }

    final profile = data['profiles'][id] as Map;
    visit(profile['progress']);
    visit(profile['practiceLog']);
    visit(profile['stories']);
    return SyncVersion(
      latest,
      hash(learnerData(data, id)).substring(0, 32),
      legacy: true,
    );
  }

  /// Legacy clients re-saved generated daily plans without recording a learner
  /// edit time. Combining untouched plans is safe if all actual study data and
  /// preferences are identical. Conflicting completed/started plans are not guessed.
  static Map<String, dynamic>? joinGeneratedPlans(Object? left, Object? right) {
    final a = Map<String, dynamic>.from(left as Map);
    final b = Map<String, dynamic>.from(right as Map);
    final leftPlans = a.remove('plans') as Map;
    final rightPlans = b.remove('plans') as Map;
    if (hash(a) != hash(b)) return null;
    bool untouched(Map plan) =>
        plan['started'] != true &&
        (plan['done'] as List).isEmpty &&
        ((plan['practice'] as Map?)?.values.every(
              (value) => value is Map && (value['attempts'] as num? ?? 0) == 0,
            ) ??
            true);
    final days = {
      ...leftPlans.keys.cast<String>(),
      ...rightPlans.keys.cast<String>(),
    }.toList()..sort();
    final plans = <String, dynamic>{};
    for (final day in days) {
      final one = leftPlans[day] as Map?, two = rightPlans[day] as Map?;
      if (one == null || two == null) {
        plans[day] = one ?? two;
        continue;
      }
      if (hash(one) == hash(two)) {
        plans[day] = one;
        continue;
      }
      if (!untouched(one) || !untouched(two)) return null;
      plans[day] = hash(one).compareTo(hash(two)) > 0 ? one : two;
    }
    return {...a, 'plans': plans};
  }

  /// Keep recorded learning from both devices. The version winner still owns
  /// settings and explicit screening changes such as unmarking a known word.
  static Map<String, dynamic> preserveHistory(
    Map<String, dynamic> winner,
    Map<String, dynamic> older,
  ) {
    final currentEvents = (winner['practiceLog'] as List?) ?? const [];
    final olderEvents = (older['practiceLog'] as List?) ?? const [];
    final events = {
      for (final event in [...currentEvents, ...olderEvents])
        hash(event): event,
    };
    final log = events.values.toList()
      ..sort((a, b) {
        final time = (a['at'] as String? ?? '').compareTo(
          b['at'] as String? ?? '',
        );
        return time != 0 ? time : hash(a).compareTo(hash(b));
      });

    // Exposure after a rollback can be newer than a real review. A first view
    // should not supersede recorded recall or a manual familiarity change.
    Map<String, String> lastStudy(List events) {
      final result = <String, String>{};
      for (final event in events) {
        final id = event['wordId'], at = event['at'];
        if (id is String &&
            at is String &&
            {
              'retrieval',
              'familiarity',
              'sameDayPractice',
            }.contains(event['kind']) &&
            at.compareTo(result[id] ?? '') > 0) {
          result[id] = at;
        }
      }
      return result;
    }

    final currentStudy = lastStudy(currentEvents),
        olderStudy = lastStudy(olderEvents);
    final progress = Map<String, dynamic>.from(winner['progress'] as Map);
    for (final entry in (older['progress'] as Map).entries) {
      final id = entry.key as String;
      final prior = entry.value as Map;
      final current = progress[id] as Map?;
      if (current?['status'] == 'known' || prior['status'] == 'known') continue;
      final oldAction = olderStudy[id] ?? prior['lastSeen'] as String? ?? '';
      final newAction =
          currentStudy[id] ?? current?['lastSeen'] as String? ?? '';
      final usePrior =
          !isUnlearned(prior) &&
          (oldAction.compareTo(newAction) > 0 ||
              (isUnlearned(current) && newAction.isEmpty));
      final selected = usePrior ? prior : current;
      if (selected == null) continue;
      final earlier = prior['introducedAt'] as String?;
      final introduced = selected['introducedAt'] as String?;
      progress[id] = {
        ...selected,
        if (earlier != null &&
            !isUnlearned(selected) &&
            (introduced == null || earlier.compareTo(introduced) < 0))
          'introducedAt': earlier,
      };
    }

    final plans = {
      ...Map<String, dynamic>.from(older['plans'] as Map),
      ...Map<String, dynamic>.from(winner['plans'] as Map),
    };
    final days = plans.keys.toList()..sort();
    for (final day in days) {
      final plan = Map<String, dynamic>.from(plans[day] as Map);
      final archived = older['plans'][day] as Map?;
      if (day != days.last && archived != null) {
        final completed = archived['done'] as List;
        plan['wordIds'] = {...plan['wordIds'] as List, ...completed}.toList();
        plan['done'] = {...plan['done'] as List, ...completed}.toList();
      }
      final newIds = plan['newIds'] as List?;
      if (newIds != null) {
        plan['newIds'] = newIds.where((id) {
          final introduced = DateTime.tryParse(
            progress[id]?['introducedAt'] as String? ?? '',
          );
          return introduced == null || day.compareTo(dayKey(introduced)) <= 0;
        }).toList();
      }
      plans[day] = plan;
    }

    final stories =
        {
          for (final story in [
            ...older['stories'] as List,
            ...winner['stories'] as List,
          ])
            story['id']: story,
        }.values.toList()..sort((a, b) {
          final at = (a['createdAt'] as String? ?? '').compareTo(
            b['createdAt'] as String? ?? '',
          );
          return at != 0
              ? at
              : (a['id'] as String).compareTo(b['id'] as String);
        });
    return {
      ...winner,
      'progress': progress,
      'plans': plans,
      'stories': stories,
      if (winner.containsKey('practiceLog') || olderEvents.isNotEmpty)
        'practiceLog': log,
      if (winner.containsKey('wordContent') ||
          (older['wordContent'] as Map?)?.isNotEmpty == true)
        'wordContent': {
          ...?older['wordContent'] as Map?,
          ...?winner['wordContent'] as Map?,
        },
    };
  }

  /// Join every device by stable learner ID, never by the snapshot's file time
  /// or by display name. One learner's winner cannot replace another's profile.
  SyncSnapshot merge(SyncSnapshot other) {
    final rows = <String, dynamic>{};
    final profiles = <String, dynamic>{};
    final versions = <String, SyncVersion>{};
    final candidates = <String, List<SyncSnapshot>>{};
    for (final source in [this, other]) {
      for (final row in source.data['learners'] as List) {
        candidates.putIfAbsent(row['id'], () => []).add(source);
      }
    }
    for (final entry in candidates.entries) {
      final id = entry.key;
      var chosen = entry.value.first;
      Map<String, dynamic>? joinedProfile;
      SyncVersion? joinedVersion;
      if (entry.value.length == 2) {
        final contender = entry.value.last;
        final a = chosen.learnerVersions[id]!,
            b = contender.learnerVersions[id]!;
        final different =
            chosen.learnerDigest(id) != contender.learnerDigest(id);
        if (different &&
            ((a.legacy && b.legacy && a.updatedAt == b.updatedAt) ||
                (a.compareTo(b) == 0))) {
          final row = (chosen.data['learners'] as List).firstWhere(
            (row) => row['id'] == id,
          );
          final otherRow = (contender.data['learners'] as List).firstWhere(
            (row) => row['id'] == id,
          );
          if (hash(row) == hash(otherRow)) {
            joinedProfile = joinGeneratedPlans(
              chosen.data['profiles'][id],
              contender.data['profiles'][id],
            );
          }
          if (joinedProfile == null) {
            throw ContentException(
              '「${row['name']}」的两份记录存在无法判断新旧的冲突，已暂停自动覆盖并保留两端数据。',
            );
          }
        }
        if (b.compareTo(a) > 0) chosen = contender;
        if (different && joinedProfile == null) {
          final winner = chosen.data['profiles'][id] as Map<String, dynamic>;
          final older =
              (identical(chosen, contender) ? entry.value.first : contender)
                      .data['profiles'][id]
                  as Map<String, dynamic>;
          final combined = preserveHistory(winner, older);
          final digest = hash(combined);
          if (digest != hash(winner)) {
            joinedProfile = combined;
            joinedVersion = SyncVersion(
              chosen.learnerVersions[id]!.updatedAt + 1,
              digest.substring(0, 32),
            );
          }
        }
      }
      rows[id] = (chosen.data['learners'] as List).firstWhere(
        (row) => row['id'] == id,
      );
      profiles[id] = joinedProfile ?? chosen.data['profiles'][id];
      versions[id] = joinedVersion ?? chosen.learnerVersions[id]!;
    }
    if (rows.values.map((row) => row['name']).toSet().length != rows.length) {
      throw const ContentException('发现名字相同但学习者 ID 不同的档案，已保留两端数据；请先区分档案名称再同步。');
    }
    final ids = rows.keys.toList()..sort();
    final shared = other.sharedVersion.compareTo(sharedVersion) > 0
        ? other
        : this;
    final merged = SyncSnapshot(
      {
        'version': 1,
        'learners': [for (final id in ids) rows[id]],
        'profiles': {for (final id in ids) id: profiles[id]},
        ...sharedData(shared.data),
      },
      [
        updatedAt,
        other.updatedAt,
        ...versions.values.map((v) => v.updatedAt),
      ].reduce((a, b) => a > b ? a : b),
      revision,
      learnerVersions: versions,
      sharedVersion: shared.sharedVersion,
    );
    if (merged.stateDigest == stateDigest) return this;
    if (merged.stateDigest == other.stateDigest) return other;
    return SyncSnapshot(
      merged.data,
      merged.updatedAt,
      merged.stateDigest.substring(0, 32),
      learnerVersions: versions,
      sharedVersion: shared.sharedVersion,
    );
  }

  static SyncSnapshot parse(Object? value) {
    try {
      final json = value as Map<String, dynamic>;
      if (json['format'] != 'ngsl-go-sync' ||
          !{1, 2}.contains(json['version']) ||
          json['updatedAt'] is! int ||
          (json['updatedAt'] as int) < 0 ||
          json['revision'] is! String ||
          !RegExp(r'^[a-f0-9]{32}$').hasMatch(json['revision'])) {
        throw const FormatException();
      }
      final data = Map<String, dynamic>.from(json['data'] as Map);
      validateData(data);
      Map<String, SyncVersion>? versions;
      SyncVersion? shared;
      if (json['version'] == 1) {
        if (sha256.convert(utf8.encode(jsonEncode(data))).toString() !=
            json['sha256']) {
          throw const FormatException();
        }
      } else {
        final payload = Map<String, dynamic>.from(json)..remove('sha256');
        if (hash(payload) != json['sha256']) throw const FormatException();
        versions = (json['learnerVersions'] as Map).map(
          (id, stamp) => MapEntry(id as String, SyncVersion.parse(stamp)),
        );
        final ids = (data['learners'] as List).map((row) => row['id']).toSet();
        if (versions.length != ids.length ||
            !versions.keys.every(ids.contains)) {
          throw const FormatException();
        }
        shared = SyncVersion.parse(json['sharedVersion']);
      }
      return SyncSnapshot(
        data,
        json['updatedAt'],
        json['revision'],
        learnerVersions: versions,
        sharedVersion: shared,
      );
    } catch (_) {
      throw const ContentException('云端学习数据不完整或校验失败，已保留本机记录。');
    }
  }

  static void validateData(Map<String, dynamic> data) {
    if (data.keys.toSet().difference({
          'version',
          'learners',
          'profiles',
          'wordContent',
          'model',
        }).isNotEmpty ||
        data['version'] != 1 ||
        data['learners'] is! List ||
        data['profiles'] is! Map ||
        data['wordContent'] is! Map ||
        data['model'] is! String) {
      throw const FormatException();
    }
    final ids = <String>{}, names = <String>{};
    for (final raw in data['learners']) {
      final row = Map<String, dynamic>.from(raw as Map);
      final id = row['id'];
      if (id is! String ||
          id.isEmpty ||
          !ids.add(id) ||
          row['name'] is! String ||
          (row['name'] as String).trim().isEmpty ||
          !names.add(row['name']) ||
          row['child'] is! bool ||
          row['dailyNew'] is! int ||
          row['dailyNew'] < 0 ||
          row['dailyNew'] > maxDailyNew ||
          (row['minimumNew'] != null &&
              (row['minimumNew'] is! int ||
                  row['minimumNew'] < 0 ||
                  row['minimumNew'] > maxDailyNew)) ||
          row['topic'] is! String ||
          !{'uk', 'us'}.contains(row['accent'])) {
        throw const FormatException();
      }
      final profile = data['profiles'][id];
      if (profile is! Map ||
          profile['progress'] is! Map ||
          profile['plans'] is! Map ||
          profile['stories'] is! List ||
          (profile['practiceLog'] != null && profile['practiceLog'] is! List) ||
          (profile['wordContent'] != null && profile['wordContent'] is! Map)) {
        throw const FormatException();
      }
      for (final entry in (profile['progress'] as Map).entries) {
        if (entry.key is! String ||
            entry.value is! Map ||
            !{
              'new',
              'known',
              'familiar',
              'learning',
            }.contains(entry.value['status']) ||
            (entry.value['memory'] != null && entry.value['memory'] is! Map)) {
          throw const FormatException();
        }
      }
      for (final plan in (profile['plans'] as Map).values) {
        if (plan is! Map ||
            plan['wordIds'] is! List ||
            plan['done'] is! List ||
            !(plan['wordIds'] as List).every((id) => id is String) ||
            !(plan['done'] as List).every(
              (id) => (plan['wordIds'] as List).contains(id),
            ) ||
            (plan['practice'] != null && plan['practice'] is! Map)) {
          throw const FormatException();
        }
      }
      if (!(profile['stories'] as List).every(
        (story) =>
            story is Map && story['id'] is String && story['words'] is List,
      )) {
        throw const FormatException();
      }
    }
    if ((data['profiles'] as Map).keys.toSet().difference(ids).isNotEmpty) {
      throw const FormatException();
    }
  }
}

class SyncVersion {
  const SyncVersion(this.updatedAt, this.revision, {this.legacy = false});
  final int updatedAt;
  final String revision;
  final bool legacy;
  int compareTo(SyncVersion other) {
    final time = updatedAt.compareTo(other.updatedAt);
    if (time != 0) return time;
    if (legacy != other.legacy) return legacy ? -1 : 1;
    return revision.compareTo(other.revision);
  }

  Map<String, dynamic> toJson() => {
    'updatedAt': updatedAt,
    'revision': revision,
    if (legacy) 'legacy': true,
  };
  static SyncVersion parse(Object? raw) {
    final value = raw as Map;
    if (value['updatedAt'] is! int ||
        value['updatedAt'] < 0 ||
        value['revision'] is! String ||
        !RegExp(r'^[a-f0-9]{32}$').hasMatch(value['revision']) ||
        (value['legacy'] != null && value['legacy'] is! bool)) {
      throw const FormatException();
    }
    return SyncVersion(
      value['updatedAt'],
      value['revision'],
      legacy: value['legacy'] == true,
    );
  }
}
