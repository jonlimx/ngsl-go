import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import '../models.dart';
import '../network_policy.dart';

/// Uses RAZ Reader's registered public client ID, never its stored user tokens.
/// Native clients use implicit OAuth without embedding an app secret.
class BaiduSyncAuth {
  BaiduSyncAuth({
    FlutterSecureStorage? storage,
    Future<bool> Function(Uri)? openUrl,
    bool? automaticReturnSupported,
  }) : automaticReturnSupported =
           automaticReturnSupported ??
           (defaultTargetPlatform == TargetPlatform.android &&
               const bool.fromEnvironment('BAIDU_ANDROID_AUTO_RETURN')),
       openUrl =
           openUrl ??
           ((uri) => launchUrl(uri, mode: LaunchMode.externalApplication)),
       storage =
           storage ??
           const FlutterSecureStorage(
             mOptions: MacOsOptions(usesDataProtectionKeychain: false),
           );
  static const clientId = String.fromEnvironment(
    'BAIDU_CLIENT_ID',
    defaultValue: 'HNFXD9CbwjbXF2ywNsVg7R5izqdSzl3E',
  );
  static const androidRedirect = 'ngslgo://baidu-oauth/return';
  static const callbackChannel = MethodChannel(
    'com.jonlimx.ngsl_go/baidu_auth',
  );
  static const redirect = 'https://openapi.baidu.com/oauth/2.0/login_success';
  static const key = 'ngsl_baidu_sync_session_v1';
  final FlutterSecureStorage storage;
  final Future<bool> Function(Uri) openUrl;
  final bool automaticReturnSupported;
  final _returns = StreamController<String?>.broadcast();
  Stream<String?> get returns => _returns.stream;
  bool _nativeListening = false;
  int _attempt = 0;
  bool _saving = false;
  bool _disposed = false;
  String _expectedRedirect = redirect;
  String? _state;
  DateTime? _started;

  Future<bool> get connected async => (await storage.read(key: key)) != null;
  Future<String> token() async {
    NetworkPolicy.requireOnline();
    final raw = await storage.read(key: key);
    if (raw == null) throw const ContentException('请先连接百度网盘。');
    final session = jsonDecode(raw) as Map<String, dynamic>;
    if (DateTime.now().millisecondsSinceEpoch >= session['expiresAt']) {
      throw const ContentException('百度网盘授权已过期，请重新连接；本机记录已保留。');
    }
    return session['token'] as String;
  }

  Future<void> start({bool manual = false}) async {
    NetworkPolicy.requireOnline();
    if (_disposed || _saving) throw const ContentException('授权正在保存，请稍候。');
    cancel();
    final attempt = ++_attempt;
    _expectedRedirect = automaticReturnSupported && !manual
        ? androidRedirect
        : redirect;
    _state = List.generate(
      24,
      (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    _started = DateTime.now();
    final uri = Uri.https('openapi.baidu.com', '/oauth/2.0/authorize', {
      'response_type': 'token',
      'client_id': clientId,
      'redirect_uri': _expectedRedirect,
      'scope': 'basic,netdisk',
      'display': 'mobile',
      'state': _state!,
    });
    if (_expectedRedirect == androidRedirect) {
      // Attach before opening the browser so fast SSO callbacks cannot be lost.
      callbackChannel.setMethodCallHandler(_receiveReturn);
      _nativeListening = true;
      await callbackChannel.invokeMethod<void>('prepareAuth');
    }
    if (attempt != _attempt) return;
    if (!await openUrl(uri)) {
      cancel();
      throw const ContentException('无法打开百度授权页面，请重试。');
    }
  }

  Future<void> _receiveReturn(MethodCall call) async {
    if (_saving ||
        call.method != 'oauthReturn' ||
        !_nativeListening ||
        _state == null ||
        _disposed) {
      return;
    }
    if (call.arguments is! String) return;
    try {
      await complete(call.arguments as String);
      if (!_disposed) _returns.add(null);
    } on ContentException catch (error) {
      if (!_disposed) _returns.add(error.message);
    } catch (_) {
      if (!_disposed) _returns.add('百度授权未完成，请重试或改用手动授权。');
    }
  }

  Future<void> complete(String returnUrl) async {
    NetworkPolicy.requireOnline();
    if (_saving) throw const ContentException('授权正在保存，请稍候。');
    final expected = Uri.parse(_expectedRedirect);
    final uri = Uri.tryParse(returnUrl.trim());
    if (_state == null ||
        _started == null ||
        DateTime.now().difference(_started!) > const Duration(minutes: 10) ||
        returnUrl.length > 16384 ||
        uri == null ||
        uri.scheme != expected.scheme ||
        uri.host != expected.host ||
        uri.port != expected.port ||
        (expected.scheme == 'ngslgo' && uri.hasPort) ||
        uri.userInfo.isNotEmpty ||
        uri.path != expected.path ||
        uri.query.isNotEmpty) {
      throw const ContentException('请粘贴本次百度授权完成后，浏览器地址栏中的完整链接。');
    }
    final params = Uri(query: uri.fragment).queryParametersAll;
    if (params.values.any((values) => values.length != 1)) {
      throw const ContentException('授权链接包含重复参数，请重新复制完整链接。');
    }
    final all = Uri.splitQueryString(uri.fragment);
    if (all['state'] == _state && all['error'] != null) {
      throw const ContentException('你取消了百度授权，可重试连接。');
    }
    final seconds = int.tryParse(all['expires_in'] ?? '');
    if (all['state'] != _state ||
        (all['access_token'] ?? '').isEmpty ||
        seconds == null ||
        seconds <= 120 ||
        seconds > 31536000 ||
        (all['token_type'] != null &&
            all['token_type']!.toLowerCase() != 'bearer')) {
      throw const ContentException('授权结果无效或不属于本次连接，请重新授权。');
    }
    _saving = true;
    try {
      await storage.write(
        key: key,
        value: jsonEncode({
          'token': all['access_token'],
          'expiresAt': DateTime.now()
              .add(Duration(seconds: seconds - 120))
              .millisecondsSinceEpoch,
        }),
      );
      cancel();
    } finally {
      _saving = false;
    }
  }

  void cancel() {
    ++_attempt;
    if (_nativeListening) {
      _nativeListening = false;
      callbackChannel.setMethodCallHandler(null);
      unawaited(
        callbackChannel.invokeMethod<void>('stopAuth').catchError((_) {}),
      );
    }
    _state = null;
    _started = null;
  }

  void dispose() {
    cancel();
    _disposed = true;
    unawaited(_returns.close());
  }

  Future<void> disconnect() async {
    cancel();
    await storage.delete(key: key);
  }
}
