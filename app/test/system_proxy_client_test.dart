import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ngsl_go/system_proxy_client.dart';

void main() {
  test('uses current system proxy and keeps loopback direct', () async {
    var proxy = 'PROXY 127.0.0.1:7897';
    final routes = <String>[];
    final resolved = <Uri>[];
    final client = SystemProxyClient(
      resolve: (uri) async {
        resolved.add(uri);
        return proxy;
      },
      createTransport: (route) => MockClient((request) async {
        routes.add(route);
        return http.Response('ok', 200);
      }),
    );
    addTearDown(client.close);
    await client.get(Uri.parse('https://auth.openai.com/'));
    proxy = 'PROXY 127.0.0.1:8888';
    await client.get(Uri.parse('https://auth.openai.com/'));
    await client.get(Uri.parse('http://127.0.0.1:1234/auth/callback'));
    proxy = 'DIRECT';
    await client.get(Uri.parse('https://api.openai.com/'));
    expect(routes, [
      'PROXY 127.0.0.1:7897',
      'PROXY 127.0.0.1:8888',
      'DIRECT',
      'DIRECT',
    ]);
    expect(resolved, hasLength(3));
  });

  test('closing during proxy resolution prevents network access', () async {
    final route = Completer<String>();
    var created = false;
    final client = SystemProxyClient(
      resolve: (_) => route.future,
      createTransport: (_) {
        created = true;
        return MockClient((_) async => http.Response('unexpected', 200));
      },
    );
    final pending = client.get(Uri.parse('https://auth.openai.com/'));
    final expectation = expectLater(
      pending,
      throwsA(isA<http.ClientException>()),
    );
    client.close();
    route.complete('DIRECT');
    await expectation;
    expect(created, isFalse);
  });
}
