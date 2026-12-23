import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import '../models.dart';
import '../network_policy.dart';
import 'baidu_auth.dart';
import 'study_sync.dart';
import 'sync_snapshot.dart';

/// Mirrors the official xpan list/filemetas and precreate/superfile2/create
/// flows used by raz_reader. Each device owns one file; concurrent uploads do
/// not overwrite another device's last snapshot.
class BaiduSyncRemote implements SyncRemote {
  BaiduSyncRemote(this.auth, this.deviceId, {http.Client? client})
    : client = client ?? OfflineAwareClient();
  static const folder = '/NGSL-Go';
  static const maxBytes = 32 * 1024 * 1024;
  final BaiduSyncAuth auth;
  final String deviceId;
  final http.Client client;
  final _cache = <String, ({String md5, SyncSnapshot snapshot})>{};
  @override
  Future<bool> get connected => auth.connected;
  @override
  Future<void> disconnect() async {
    _cache.clear();
    await auth.disconnect();
  }

  static Future<String> loadDeviceId(Directory directory) async {
    final file = File('${directory.path}/sync-device.json');
    if (await file.exists()) {
      try {
        final id = (jsonDecode(await file.readAsString()) as Map)['id'];
        if (id is String && RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) return id;
      } catch (_) {
        /* Regenerate only the device ID, never study data. */
      }
    }
    final id = List.generate(
      16,
      (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    await file.writeAsString(jsonEncode({'id': id}), flush: true);
    return id;
  }

  Uri _uri(
    String endpoint,
    String method,
    String token, [
    Map<String, String> extra = const {},
  ]) => Uri.https('pan.baidu.com', '/rest/2.0/xpan/$endpoint', {
    'method': method,
    'access_token': token,
    ...extra,
  });
  static const headers = {'User-Agent': 'pan.baidu.com'};
  Future<Map<String, dynamic>> _response(Future<http.Response> response) async {
    final result = await response.timeout(const Duration(seconds: 30));
    if (result.statusCode < 200 || result.statusCode >= 300) {
      throw const ContentException('百度网盘请求失败，请检查网络后重试。');
    }
    final body =
        jsonDecode(utf8.decode(result.bodyBytes)) as Map<String, dynamic>;
    final error = body['errno'] ?? body['error_code'] ?? 0;
    if (error != 0) {
      if ({110, 111, -6, 31023}.contains(error)) {
        throw const ContentException('百度网盘授权失效，请重新连接。');
      }
      throw ContentException('百度网盘操作失败（错误码 $error），本机记录已保留。');
    }
    return body;
  }

  Future<Map<String, dynamic>> _post(
    String token,
    String method,
    Map<String, String> body,
  ) => _response(
    client.post(_uri('file', method, token), headers: headers, body: body),
  );

  @override
  Future<SyncSnapshot?> readLatest() async {
    final token = await auth.token();
    SyncSnapshot? latest;
    for (var start = 0; ; start += 1000) {
      // Only a confirmed missing directory means there is no remote data.
      final response = await client
          .get(
            _uri('file', 'list', token, {
              'dir': folder,
              'start': '$start',
              'limit': '1000',
              'web': '1',
            }),
            headers: headers,
          )
          .timeout(const Duration(seconds: 30));
      if (response.statusCode == 200 &&
          (jsonDecode(response.body) as Map)['errno'] == -9) {
        return null;
      }
      final body = await _response(Future.value(response));
      final files = body['list'];
      if (files is! List) throw const ContentException('百度网盘目录结果不完整，已停止同步。');
      for (final entry in files.cast<Map>()) {
        final name = entry['server_filename'];
        if (name is! String ||
            !RegExp(r'^state_[a-f0-9]{32}\.json\.gz$').hasMatch(name)) {
          continue;
        }
        if (entry['isdir'] != 0 ||
            entry['size'] is! num ||
            entry['size'] > maxBytes) {
          throw const ContentException('云端同步文件异常，已保留本机记录。');
        }
        final hash = entry['md5'] as String? ?? '';
        SyncSnapshot snapshot;
        if (hash.isNotEmpty && _cache[name]?.md5 == hash) {
          snapshot = _cache[name]!.snapshot;
        } else {
          final meta = await _response(
            client.get(
              _uri('multimedia', 'filemetas', token, {
                'fsids': jsonEncode([entry['fs_id']]),
                'dlink': '1',
              }),
              headers: headers,
            ),
          );
          final items = meta['list'] as List;
          final dlink = items.single['dlink'] as String;
          var uri = Uri.parse(dlink);
          if (uri.scheme != 'https' ||
              uri.userInfo.isNotEmpty ||
              !(uri.host == 'baidu.com' ||
                  uri.host.endsWith('.baidu.com') ||
                  uri.host.endsWith('.baidupcs.com'))) {
            throw const ContentException('百度网盘返回的下载地址异常，已停止同步。');
          }
          uri = uri.replace(
            queryParameters: {...uri.queryParameters, 'access_token': token},
          );
          final request = http.Request('GET', uri)..headers.addAll(headers);
          final result = await client
              .send(request)
              .timeout(const Duration(seconds: 30));
          if (result.statusCode != 200) {
            throw const ContentException('云端进度下载失败，本机记录已保留。');
          }
          final compressed = <int>[];
          await for (final bytes in result.stream.timeout(
            const Duration(seconds: 30),
          )) {
            compressed.addAll(bytes);
            if (compressed.length > maxBytes) {
              throw const ContentException('云端同步文件过大，已停止下载。');
            }
          }
          final decoded = <int>[];
          await for (final bytes in gzip.decoder.bind(
            Stream.value(compressed),
          )) {
            decoded.addAll(bytes);
            if (decoded.length > maxBytes) {
              throw const ContentException('云端学习数据过大，已停止同步。');
            }
          }
          snapshot = SyncSnapshot.parse(jsonDecode(utf8.decode(decoded)));
          _cache[name] = (md5: hash, snapshot: snapshot);
        }
        latest = latest == null ? snapshot : latest.merge(snapshot);
      }
      if (files.length < 1000) return latest;
    }
  }

  @override
  Future<void> write(SyncSnapshot snapshot) async {
    final token = await auth.token();
    SyncSnapshot.validateData(snapshot.data);
    final raw = utf8.encode(jsonEncode(snapshot.toJson()));
    if (raw.length > maxBytes) {
      throw const ContentException('学习数据超过同步容量，本机记录已保留。');
    }
    final bytes = gzip.encode(raw);
    // Create just our own folder; never touch RAZBooks.
    final folderResponse = await client
        .post(
          _uri('file', 'create', token),
          headers: headers,
          body: {'path': folder, 'isdir': '1', 'size': '0', 'rtype': '0'},
        )
        .timeout(const Duration(seconds: 30));
    final folderBody = jsonDecode(folderResponse.body) as Map;
    if (folderResponse.statusCode != 200 ||
        !{0, -8}.contains(folderBody['errno'])) {
      await _response(Future.value(folderResponse));
    }
    final path = '$folder/state_$deviceId.json.gz';
    const blockSize = 4 * 1024 * 1024;
    final blocks = <List<int>>[
      for (var offset = 0; offset < bytes.length; offset += blockSize)
        bytes.sublist(offset, min(offset + blockSize, bytes.length)),
    ];
    final hashes = blocks
        .map((block) => md5.convert(block).toString())
        .toList();
    final pre = await _post(token, 'precreate', {
      'path': path,
      'size': '${bytes.length}',
      'isdir': '0',
      'autoinit': '1',
      'rtype': '3',
      'block_list': jsonEncode(hashes),
    });
    if (pre['return_type'] == 2) return;
    final uploadId = pre['uploadid'] as String;
    final requested =
        (pre['block_list'] as List?) ?? List.generate(blocks.length, (i) => i);
    for (final index in requested.cast<int>()) {
      if (index < 0 || index >= blocks.length) {
        throw const ContentException('百度网盘分片结果异常。');
      }
      final uri = Uri.https('d.pcs.baidu.com', '/rest/2.0/pcs/superfile2', {
        'method': 'upload',
        'access_token': token,
        'path': path,
        'uploadid': uploadId,
        'partseq': '$index',
        'type': 'tmpfile',
      });
      final request = http.MultipartRequest('POST', uri)
        ..headers.addAll(headers)
        ..files.add(
          http.MultipartFile.fromBytes(
            'file',
            blocks[index],
            filename: 'state.gz',
          ),
        );
      final response = await _response(() async {
        final streamed = await client.send(request);
        return http.Response.fromStream(streamed);
      }());
      if (response['md5'] != hashes[index]) {
        throw const ContentException('云端上传校验失败，将在下次重试。');
      }
    }
    final created = await _post(token, 'create', {
      'path': path,
      'size': '${bytes.length}',
      'isdir': '0',
      'rtype': '3',
      'uploadid': uploadId,
      'block_list': jsonEncode(hashes),
    });
    if (created['path'] != path) {
      throw const ContentException('云端保存路径不符，请重试同步。');
    }
  }

  void dispose() => client.close();
}
