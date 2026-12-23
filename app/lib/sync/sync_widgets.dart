import 'dart:async';
import 'package:flutter/material.dart';
import '../network_policy.dart';
import '../models.dart';
import 'study_sync.dart';
import 'baidu_auth.dart';

class CloudSyncCard extends StatefulWidget {
  const CloudSyncCard({super.key, required this.sync, required this.auth});
  final StudySync sync;
  final BaiduSyncAuth auth;
  @override
  State<CloudSyncCard> createState() => _CloudSyncCardState();
}

class _CloudSyncCardState extends State<CloudSyncCard> {
  @override
  void initState() {
    super.initState();
    widget.sync.addListener(_changed);
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.sync.removeListener(_changed);
    super.dispose();
  }

  Future<void> _connect() async {
    if (widget.sync.busy) return;
    final wasEnabled = await widget.sync.pauseForAuthorization();
    if (!mounted) return;
    final success = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _BaiduConnectDialog(auth: widget.auth),
    );
    if (success == true || wasEnabled) await widget.sync.connected();
  }

  @override
  Widget build(BuildContext context) {
    final sync = widget.sync;
    final offline = NetworkPolicy.offline;
    return Card(
      key: const ValueKey('cloud-sync-card'),
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '百度网盘同步',
              style: TextStyle(fontSize: 21, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 12),
            const Text('每位学习者分别比较和同步档案、设置、筛词结果、学习进度及故事。不同设备上较新的大人和孩子记录都会保留。'),
            const SizedBox(height: 12),
            Text(
              offline ? '墨水屏模式完全离线，同步已暂停。' : sync.status,
              key: const ValueKey('cloud-sync-status'),
            ),
            if (sync.lastSynced case final time?)
              Text('上次同步：${time.toLocal().toString().split('.').first}'),
            if (sync.busy) ...[
              const SizedBox(height: 12),
              const LinearProgressIndicator(),
            ],
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  onPressed: offline || sync.busy ? null : _connect,
                  icon: const Icon(Icons.cloud_outlined),
                  label: Text(sync.enabled ? '重新授权' : '连接百度网盘'),
                ),
                if (sync.enabled) ...[
                  TextButton(
                    onPressed: offline || sync.busy ? null : () => sync.sync(),
                    child: const Text('立即同步'),
                  ),
                  TextButton(
                    onPressed: sync.busy ? null : sync.disconnect,
                    child: const Text('断开连接'),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              '某位学习者的云端记录较新时，只更新该学习者并提示，更新前自动备份。两台设备请连接同一个百度账号。登录授权和设备显示模式仅保留在各自设备。',
              style: TextStyle(fontSize: 13),
            ),
          ],
        ),
      ),
    );
  }
}

class _BaiduConnectDialog extends StatefulWidget {
  const _BaiduConnectDialog({required this.auth});
  final BaiduSyncAuth auth;
  @override
  State<_BaiduConnectDialog> createState() => _BaiduConnectDialogState();
}

class _BaiduConnectDialogState extends State<_BaiduConnectDialog> {
  final controller = TextEditingController();
  bool launched = false, busy = false, manual = false;
  StreamSubscription<String?>? _returns;
  @override
  void initState() {
    super.initState();
    _returns = widget.auth.returns.listen((message) {
      if (!mounted) return;
      if (message == null) {
        controller.clear();
        Navigator.pop(context, true);
      } else {
        setState(() {
          error = message;
          busy = false;
        });
      }
    });
  }

  String? error;
  Future<void> _start({bool manualFallback = false}) async {
    setState(() {
      busy = true;
      error = null;
      manual = manualFallback || !widget.auth.automaticReturnSupported;
    });
    try {
      await widget.auth.start(manual: manual);
      if (mounted) setState(() => launched = true);
    } catch (_) {
      if (mounted) setState(() => error = '无法打开百度授权页面，请重试或改用手动授权。');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _complete() async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await widget.auth.complete(controller.text);
      controller.clear();
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        setState(
          () => error = e is ContentException ? e.message : '无法保存授权，请重试。',
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  void dispose() {
    unawaited(_returns?.cancel());
    controller.dispose();
    widget.auth.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('连接百度网盘'),
    content: SizedBox(
      width: 460,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.auth.automaticReturnSupported && !manual
                  ? '在百度官网登录并允许访问网盘。授权完成后会自动返回 NGSL Go，无需复制链接。'
                  : '在百度官网登录并允许访问网盘。授权完成后，复制浏览器地址栏的完整链接，返回这里粘贴。',
            ),
            const SizedBox(height: 16),
            OutlinedButton(
              onPressed: busy ? null : () => _start(manualFallback: manual),
              child: Text(launched ? '重新打开授权页面' : '打开百度授权页面'),
            ),
            if (launched && !manual) ...[
              const SizedBox(height: 12),
              const Text('正在等待百度授权，完成后会自动继续同步。'),
            ],
            if (widget.auth.automaticReturnSupported)
              TextButton(
                onPressed: busy ? null : () => _start(manualFallback: true),
                child: const Text('无法自动返回？改用手动授权'),
              ),
            if (launched && manual) ...[
              const SizedBox(height: 16),
              TextField(
                controller: controller,
                obscureText: true,
                enableSuggestions: false,
                autocorrect: false,
                decoration: const InputDecoration(labelText: '粘贴授权完成后的完整链接'),
              ),
            ],
            if (error != null) ...[const SizedBox(height: 12), Text(error!)],
            if (busy) ...[
              const SizedBox(height: 12),
              const LinearProgressIndicator(),
            ],
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: busy ? null : () => Navigator.pop(context, false),
        child: const Text('取消'),
      ),
      if (launched && manual)
        FilledButton(
          onPressed: busy ? null : _complete,
          child: const Text('完成连接'),
        ),
    ],
  );
}
