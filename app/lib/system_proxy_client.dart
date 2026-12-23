import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

/// Resolves macOS proxy settings for each request, including runtime changes.
class SystemProxyClient extends http.BaseClient {
  SystemProxyClient({
    Future<String> Function(Uri)? resolve,
    http.Client Function(String)? createTransport,
  }) : _resolve = resolve ?? _systemProxy,
       _createTransport = createTransport ?? _transport;

  static const _channel = MethodChannel('com.jonlimx.ngsl_go/network');
  final Future<String> Function(Uri) _resolve;
  final http.Client Function(String) _createTransport;
  final _clients = <String, http.Client>{};
  bool _closed = false;

  static bool _loopback(Uri uri) =>
      uri.host == 'localhost' ||
      uri.host == '::1' ||
      uri.host.startsWith('127.');

  static Future<String> _systemProxy(Uri uri) async {
    final proxy = await _channel.invokeMethod<String>('proxyForUrl', {
      'url': uri.toString(),
    });
    if (proxy == null) {
      throw http.ClientException('无法读取 Mac 系统代理设置。', uri);
    }
    return proxy;
  }

  static http.Client _transport(String proxy) => IOClient(
    HttpClient()..findProxy = (uri) => _loopback(uri) ? 'DIRECT' : proxy,
  );

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (_closed) throw http.ClientException('Client is closed', request.url);
    final proxy = _loopback(request.url)
        ? 'DIRECT'
        : await _resolve(request.url);
    if (_closed) throw http.ClientException('Client is closed', request.url);
    final client = _clients.putIfAbsent(proxy, () => _createTransport(proxy));
    return client.send(request);
  }

  @override
  void close() {
    _closed = true;
    for (final client in _clients.values) {
      client.close();
    }
    _clients.clear();
  }
}
