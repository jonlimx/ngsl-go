import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:ngsl_go/sync/sync_widgets.dart';
import '../tooling/check_sync.dart' show Fixture;
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ngsl_go/models.dart';
import 'package:ngsl_go/network_policy.dart';
import 'package:ngsl_go/store.dart';
import 'package:ngsl_go/sync/baidu_auth.dart';
import 'package:ngsl_go/sync/baidu_remote.dart';
import 'package:ngsl_go/sync/sync_snapshot.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    NetworkPolicy.configure(offline: false);
    FlutterSecureStorage.setMockInitialValues({
      BaiduSyncAuth.key: jsonEncode({
        'token': 'test-token',
        'expiresAt': DateTime.now()
            .add(const Duration(days: 1))
            .millisecondsSinceEpoch,
      }),
      'ngsl_chatgpt_plan_session': 'untouched',
    });
  });
  Future<void> nativeReturn(String url) async {
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          BaiduSyncAuth.callbackChannel.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('oauthReturn', url),
          ),
          null,
        );
  }

  String callback(
    Uri launch, {
    String token = 'automatic-token',
    String? state,
  }) => Uri.parse(launch.queryParameters['redirect_uri']!)
      .replace(
        fragment: Uri(
          queryParameters: {
            'state': state ?? launch.queryParameters['state']!,
            'access_token': token,
            'expires_in': '2592000',
            'token_type': 'bearer',
          },
        ).query,
      )
      .toString();

  testWidgets('default Android build uses the HTTPS authorization callback', (
    tester,
  ) async {
    Uri? launched;
    final auth = BaiduSyncAuth(
      openUrl: (uri) async {
        launched = uri;
        return true;
      },
    );
    addTearDown(auth.dispose);
    expect(auth.automaticReturnSupported, isFalse);
    await auth.start();
    expect(launched!.queryParameters['redirect_uri'], BaiduSyncAuth.redirect);
    await auth.complete(callback(launched!, token: 'manual-token'));
    expect(await auth.token(), 'manual-token');
  }, variant: const TargetPlatformVariant({TargetPlatform.android}));

  test(
    'Android callback saves authorization automatically and stops keep-alive',
    () async {
      Uri? launched;
      final calls = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(BaiduSyncAuth.callbackChannel, (
        call,
      ) async {
        calls.add(call.method);
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          BaiduSyncAuth.callbackChannel,
          null,
        ),
      );
      final auth = BaiduSyncAuth(
        automaticReturnSupported: true,
        openUrl: (uri) async {
          launched = uri;
          return true;
        },
      );
      addTearDown(auth.dispose);
      await auth.start();
      expect(
        launched!.queryParameters['redirect_uri'],
        BaiduSyncAuth.androidRedirect,
      );
      expect(calls, contains('prepareAuth'));
      final returned = auth.returns.first;
      await nativeReturn(callback(launched!));
      expect(await returned, isNull);
      expect(await auth.token(), 'automatic-token');
      expect(calls, contains('stopAuth'));
      await nativeReturn(callback(launched!, token: 'replayed-token'));
      expect(await auth.token(), 'automatic-token');
    },
  );

  test(
    'Android rejects stale state and wrong routes without changing existing credentials',
    () async {
      Uri? launched;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        BaiduSyncAuth.callbackChannel,
        (_) async => null,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          BaiduSyncAuth.callbackChannel,
          null,
        ),
      );
      final auth = BaiduSyncAuth(
        automaticReturnSupported: true,
        openUrl: (uri) async {
          launched = uri;
          return true;
        },
      );
      addTearDown(auth.dispose);
      await auth.start();
      final wrongState = auth.returns.first;
      await nativeReturn(callback(launched!, state: 'old-state'));
      expect(await wrongState, isNotNull);
      expect(await auth.token(), 'test-token');
      final wrongHost = auth.returns.first;
      await nativeReturn(
        callback(launched!).replaceFirst('baidu-oauth', 'other-app'),
      );
      expect(await wrongHost, isNotNull);
      expect(await auth.token(), 'test-token');
      final valid = auth.returns.first;
      await nativeReturn(callback(launched!));
      expect(await valid, isNull);
      expect(await auth.token(), 'automatic-token');
    },
  );

  test(
    'manual fallback starts a fresh default-redirect flow rather than reusing a rejected custom callback',
    () async {
      Uri? launched;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        BaiduSyncAuth.callbackChannel,
        (_) async => null,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          BaiduSyncAuth.callbackChannel,
          null,
        ),
      );
      final auth = BaiduSyncAuth(
        automaticReturnSupported: true,
        openUrl: (uri) async {
          launched = uri;
          return true;
        },
      );
      addTearDown(auth.dispose);
      await auth.start();
      final old = launched!;
      await auth.start(manual: true);
      expect(launched!.queryParameters['redirect_uri'], BaiduSyncAuth.redirect);
      expect(
        launched!.queryParameters['state'],
        isNot(old.queryParameters['state']),
      );
      await expectLater(
        auth.complete(callback(old)),
        throwsA(isA<ContentException>()),
      );
      await auth.complete(callback(launched!, token: 'manual-token'));
      expect(await auth.token(), 'manual-token');
    },
  );

  testWidgets(
    'Android login dialog closes and syncs after automatic return without showing a paste field',
    (tester) async {
      final fixture = (await tester.runAsync(
        () => Fixture.create(authorized: false),
      ))!;
      Uri? launched;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        BaiduSyncAuth.callbackChannel,
        (_) async => null,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          BaiduSyncAuth.callbackChannel,
          null,
        ),
      );
      final auth = BaiduSyncAuth(
        automaticReturnSupported: true,
        openUrl: (uri) async {
          launched = uri;
          return true;
        },
      );
      addTearDown(auth.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CloudSyncCard(sync: fixture.sync, auth: auth),
          ),
        ),
      );
      await tester.tap(find.text('连接百度网盘'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      await tester.runAsync(() async {
        await tester.tap(find.text('打开百度授权页面'));
      });
      await tester.pumpAndSettle();
      expect(launched, isNotNull);
      await tester.runAsync(() => nativeReturn(callback(launched!)));
      await tester.pump();
      // Navigator completes the dialog before the store's real-async idle
      // future resumes the automatic sync. Give that event turn a chance.
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byType(TextField), findsNothing);
      expect(fixture.sync.enabled, isTrue);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(fixture.close);
    },
  );
  test(
    'Baidu OAuth validates state and keeps its own credential namespace',
    () async {
      Uri? launched;
      final auth = BaiduSyncAuth(
        openUrl: (uri) async {
          launched = uri;
          return true;
        },
      );
      await auth.start();
      expect(launched!.host, 'openapi.baidu.com');
      expect(launched!.queryParameters['scope'], 'basic,netdisk');
      String callback(String state) => Uri.parse(BaiduSyncAuth.redirect)
          .replace(
            fragment: Uri(
              queryParameters: {
                'state': state,
                'access_token': 'new-token',
                'expires_in': '2592000',
                'token_type': 'bearer',
              },
            ).query,
          )
          .toString();
      await expectLater(
        auth.complete(callback('wrong')),
        throwsA(isA<ContentException>()),
      );
      await auth.complete(callback(launched!.queryParameters['state']!));
      expect(await auth.token(), 'new-token');
      await auth.disconnect();
      expect(await auth.connected, isFalse);
      expect(
        await auth.storage.read(key: 'ngsl_chatgpt_plan_session'),
        'untouched',
      );
    },
  );
  test(
    'offline policy blocks Baidu authorization before browser launch',
    () async {
      var opened = false;
      final auth = BaiduSyncAuth(
        openUrl: (_) async {
          opened = true;
          return true;
        },
      );
      NetworkPolicy.configure(offline: true);
      addTearDown(() => NetworkPolicy.configure(offline: false));
      await expectLater(auth.start(), throwsA(isA<ContentException>()));
      expect(opened, isFalse);
    },
  );
  test(
    'Baidu download joins adult and child from every device snapshot',
    () async {
      final dir = await Directory.systemTemp.createTemp('baidu_sync_test_');
      final store = StudyStore(dir);
      addTearDown(() async {
        store.dispose();
        await dir.delete(recursive: true);
      });
      final adult = await store.createLearner('大聖', false);
      final child = await store.createLearner('逍遥', true);
      final baseline = store.syncSnapshot;
      await store.markKnown(adult, ['w0'], true);
      final first = store.syncSnapshot;
      final data =
          jsonDecode(jsonEncode(baseline.data)) as Map<String, dynamic>;
      (data['learners'] as List).firstWhere(
        (row) => row['id'] == child,
      )['dailyNew'] = 60;
      final second = SyncSnapshot(
        data,
        first.updatedAt + 100,
        'ffffffffffffffffffffffffffffffff',
        learnerVersions: {
          ...baseline.learnerVersions,
          child: SyncVersion(
            first.updatedAt + 100,
            'ffffffffffffffffffffffffffffffff',
          ),
        },
        sharedVersion: first.sharedVersion,
      );
      final names = ['state_${'a' * 32}.json.gz', 'state_${'b' * 32}.json.gz'];
      final client = MockClient((request) async {
        final method = request.url.queryParameters['method'];
        if (method == 'list') {
          return http.Response(
            jsonEncode({
              'errno': 0,
              'list': [
                for (var i = 0; i < 2; i++)
                  {
                    'server_filename': names[i],
                    'fs_id': i,
                    'md5': '$i',
                    'isdir': 0,
                    'size': 100,
                  },
              ],
            }),
            200,
          );
        }
        if (method == 'filemetas') {
          final id = (jsonDecode(request.url.queryParameters['fsids']!) as List)
              .single;
          return http.Response(
            jsonEncode({
              'errno': 0,
              'list': [
                {'dlink': 'https://d.pcs.baidu.com/$id'},
              ],
            }),
            200,
          );
        }
        final snapshot = request.url.path == '/0' ? first : second;
        expect(request.url.queryParameters['access_token'], 'test-token');
        return http.Response.bytes(
          gzip.encode(utf8.encode(jsonEncode(snapshot.toJson()))),
          200,
        );
      });
      final remote = BaiduSyncRemote(BaiduSyncAuth(), 'c' * 32, client: client);
      final latest = await remote.readLatest();
      expect(latest!.digest, first.merge(second).digest);
      expect(
        latest.data['profiles'][adult]['progress']['w0']['status'],
        'known',
      );
      expect(
        (latest.data['learners'] as List).firstWhere(
          (row) => row['id'] == child,
        )['dailyNew'],
        60,
      );
      remote.dispose();
    },
  );
  test(
    'Baidu upload uses precreate, multipart block and final create',
    () async {
      final dir = await Directory.systemTemp.createTemp('baidu_upload_test_');
      final store = StudyStore(dir);
      addTearDown(() async {
        store.dispose();
        await dir.delete(recursive: true);
      });
      await store.createLearner('大聖', false);
      final snapshot = store.syncSnapshot;
      final hashes = <String>[];
      final calls = <String>[];
      final client = MockClient((request) async {
        final method = request.url.queryParameters['method']!;
        calls.add(method);
        if (method == 'precreate') {
          final form = Uri.splitQueryString(request.body);
          hashes.addAll(
            (jsonDecode(form['block_list']!) as List).cast<String>(),
          );
          expect(form['rtype'], '3');
          return http.Response(
            jsonEncode({
              'errno': 0,
              'uploadid': 'upload-1',
              'block_list': [0],
            }),
            200,
          );
        }
        if (method == 'upload') {
          expect(
            request.headers['content-type'],
            contains('multipart/form-data'),
          );
          expect(request.url.queryParameters['partseq'], '0');
          // Request body includes the compressed snapshot, not a raw token file.
          return http.Response(jsonEncode({'md5': hashes.single}), 200);
        }
        final form = Uri.splitQueryString(request.body);
        if (form['isdir'] == '1') return http.Response('{"errno":-8}', 200);
        expect(form['uploadid'], 'upload-1');
        expect(form['rtype'], '3');
        expect(
          hashes.single,
          md5
              .convert(gzip.encode(utf8.encode(jsonEncode(snapshot.toJson()))))
              .toString(),
        );
        return http.Response(
          jsonEncode({
            'errno': 0,
            'path': '${BaiduSyncRemote.folder}/state_${'c' * 32}.json.gz',
          }),
          200,
        );
      });
      final remote = BaiduSyncRemote(BaiduSyncAuth(), 'c' * 32, client: client);
      await remote.write(snapshot);
      expect(calls, ['create', 'precreate', 'upload', 'create']);
      remote.dispose();
    },
  );
}
