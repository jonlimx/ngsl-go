import 'dart:async';
import '../store.dart';
import '../models.dart';
import 'sync_snapshot.dart';

abstract class SyncRemote {
  Future<bool> get connected;
  Future<SyncSnapshot?> readLatest();
  Future<void> write(SyncSnapshot snapshot);
  Future<void> disconnect();
}

/// Merge each learner independently across devices. An in-flight download
/// never replaces a concurrent local edit; untouched learners keep their clocks.
class StudySync {
  StudySync(this.store, this.remote, {required this.online});
  final StudyStore store;
  final SyncRemote remote;
  final bool Function() online;
  bool Function()? canDownload;
  final _listeners = <void Function()>[];
  Timer? _uploadTimer;
  Timer? _retryTimer;
  Future<void>? _running;
  bool _disposed = false;
  bool enabled = false, busy = false;
  bool _rerun = false;
  String status = '连接百度网盘后，在设备间同步学习档案和进度。';
  String? notice;
  DateTime? lastSynced;
  int _observedGeneration = 0;
  String? _uploadedRevision;

  void addListener(void Function() listener) => _listeners.add(listener);
  void removeListener(void Function() listener) => _listeners.remove(listener);
  void _notify() {
    if (_disposed) return;
    for (final listener in List.of(_listeners)) {
      listener();
    }
  }

  Future<void> initialize() async {
    _observedGeneration = store.syncGeneration;
    store.addListener(_changed);
    if (!online()) {
      status = '墨水屏模式完全离线，百度网盘同步已暂停。';
      return;
    }
    try {
      enabled = await remote.connected;
    } catch (_) {
      status = '无法读取百度网盘授权，请在设置中重新连接。';
    }
    if (enabled) await sync();
  }

  Future<void> resume() async {
    if (_disposed || !online()) return;
    if (!enabled) {
      try {
        enabled = await remote.connected;
      } catch (_) {
        return;
      }
    }
    await sync();
  }

  void _changed() {
    if (_observedGeneration == store.syncGeneration) return;
    _observedGeneration = store.syncGeneration;
    if (store.syncApplying || !enabled || _disposed) return;
    status = '本机有更新，等待同步…';
    _schedule();
    _notify();
  }

  void _schedule() {
    _uploadTimer?.cancel();
    _uploadTimer = Timer(const Duration(seconds: 3), () => unawaited(sync()));
  }

  void dismissNotice() {
    notice = null;
    _notify();
  }

  Future<bool> pauseForAuthorization() async {
    final wasEnabled = enabled;
    enabled = false;
    _uploadTimer?.cancel();
    _retryTimer?.cancel();
    await _running;
    return wasEnabled;
  }

  Future<void> connected() async {
    _uploadedRevision = null;
    enabled = true;
    await sync();
  }

  Future<void> disconnect() async {
    // Do not race a request that could publish to the previous account.
    enabled = false;
    _uploadTimer?.cancel();
    _retryTimer?.cancel();
    await _running;
    await remote.disconnect();
    _uploadedRevision = null;
    status = '已断开百度网盘，本机学习记录保留。';
    _notify();
  }

  Future<void> sync({bool allowDownload = true}) {
    if (_running != null) {
      _rerun = true;
      return _running!;
    }
    if (_disposed || !enabled) return Future.value();
    _uploadTimer?.cancel();
    _retryTimer?.cancel();
    final work = _sync(allowDownload: allowDownload);
    _running = work;
    return work.whenComplete(() {
      _running = null;
      if (_rerun && !_disposed) {
        _rerun = false;
        _schedule();
      }
    });
  }

  Future<void> _sync({required bool allowDownload}) async {
    if (!online()) {
      status = '墨水屏模式完全离线，百度网盘同步已暂停。';
      _notify();
      return;
    }
    busy = true;
    status = '正在检查百度网盘进度…';
    _notify();
    try {
      await store.idle;
      final generation = store.syncGeneration;
      final before = store.syncSnapshot;
      final remoteData = await remote.readLatest().timeout(
        const Duration(seconds: 30),
      );
      if (_disposed || !enabled || !online()) return;
      if (store.syncGeneration != generation) {
        status = '检查期间有新的学习记录，将重新同步。';
        _rerun = true;
        return;
      }
      final merged = remoteData == null ? before : before.merge(remoteData);
      if (merged.stateDigest != before.stateDigest) {
        if (!allowDownload || !(canDownload?.call() ?? true)) {
          status = '云端有学习者更新，将在返回首页时合并。';
          return;
        }
        final changedNames = (merged.data['learners'] as List)
            .where(
              (row) =>
                  merged.learnerDigest(row['id']) !=
                  before.learnerDigest(row['id']),
            )
            .map((row) => row['name'] as String)
            .toList();
        final applied = await store.applySyncSnapshot(merged, generation);
        if (!applied) {
          _rerun = true;
          return;
        }
        if (changedNames.isNotEmpty || merged.digest != before.digest) {
          notice =
              '已从百度网盘更新${changedNames.isEmpty ? '学习设置' : changedNames.join('、')}的记录，其他学习者的较新进度已保留。更新前已自动备份。';
        }
      }
      // Publish the joined adult + child, including locally newer learners.
      // Looking only at the container timestamp would lose one branch again.
      if ((remoteData == null ||
              merged.stateDigest != remoteData.stateDigest) &&
          (remoteData == null || _uploadedRevision != merged.stateDigest)) {
        SyncSnapshot.validateData(merged.data);
        if (store.syncSnapshot.stateDigest != merged.stateDigest) {
          _rerun = true;
          return;
        }
        await remote.write(merged);
        if (_disposed || !enabled || !online()) return;
        _uploadedRevision = merged.stateDigest;
        if (store.syncSnapshot.stateDigest != merged.stateDigest) _rerun = true;
      }
      lastSynced = DateTime.now();
      status = '已按学习者分别同步档案、设置、进度和故事。';
    } catch (error) {
      // Transport exceptions can contain URLs with access tokens. Never display
      // those; API/validation errors use explicitly sanitized messages.
      status = error is ContentException
          ? error.message
          : '同步暂未完成，本机记录已保留；联网后会重试。';
      if (!_disposed && enabled && online()) {
        _retryTimer = Timer(
          const Duration(minutes: 1),
          () => unawaited(sync()),
        );
      }
    } finally {
      busy = false;
      _notify();
    }
  }

  void dispose() {
    _disposed = true;
    _uploadTimer?.cancel();
    _retryTimer?.cancel();
    store.removeListener(_changed);
    _listeners.clear();
  }
}
