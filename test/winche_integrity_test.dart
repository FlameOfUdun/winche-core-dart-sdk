import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:winche_core/winche_core.dart';

/// A project at api.example.com: its exchange (debug tokens only) and one API (/documents/v1/x) that enforces
/// Integrity, refusing unknown tokens.
final class FakeProject {
  final List<http.Request> sent = [];
  final Set<String> valid = {};
  int exchanges = 0;
  String debugToken = 'wdt_good';
  int lifetimeMinutes = 60;
  bool exchangeDown = false;
  DateTime Function() now = DateTime.now;

  final Set<String> challenges = {};
  final Set<String> knownKeys = {};

  late final client = MockClient((request) async {
    sent.add(request);
    if (request.url.path == '/integrity/v1/challenge') {
      final c = 'ch-${challenges.length + 1}';
      challenges.add(c);
      return http.Response(jsonEncode({'challenge': c, 'expiresAt': '2030-01-01T00:00:00Z'}), 200);
    }
    if (request.url.path == '/integrity/v1/exchange') {
      exchanges++;
      if (exchangeDown) return http.Response('{"error":{"code":"unavailable","message":"down"}}', 503);
      final body = jsonDecode(request.body) as Map<String, Object?>;
      if (body['provider'] == 'keyed') {
        // A challenge answered once; a key either attested now or known from before.
        if (!challenges.remove(body['challenge'])) return http.Response('{"error":{"code":"permission-denied","message":"x","reason":"integrity-challenge"}}', 403);
        if (body['attestation'] != null) {
          knownKeys.add(body['keyId'] as String);
        } else if (!knownKeys.contains(body['keyId'])) {
          return http.Response('{"error":{"code":"permission-denied","message":"x","reason":"integrity-unknown-key"}}', 403);
        }
        final token = 'wit1.$exchanges';
        valid.add(token);
        return http.Response(jsonEncode({'token': token, 'expiresAt': now().toUtc().add(const Duration(hours: 1)).toIso8601String()}), 200);
      }
      if (body['provider'] != 'debug' || body['debugToken'] != debugToken || body['app'] != 'clinic-app') {
        return http.Response('{"error":{"code":"permission-denied","message":"no","reason":"integrity-rejected"}}', 403);
      }
      final token = 'wit1.$exchanges';
      valid.add(token);
      final expires = now().toUtc().add(Duration(minutes: lifetimeMinutes)).toIso8601String();
      return http.Response(jsonEncode({'token': token, 'expiresAt': expires}), 200);
    }
    if (!valid.contains(request.headers['x-winche-integrity'])) {
      return http.Response('{"error":{"code":"permission-denied","message":"only our apps","reason":"integrity-required"}}', 403);
    }
    return http.Response('{"ok":true}', 200);
  });
}

/// A provider like App Attest: a key it attests once, then assertions; a key the project doesn't know: a new one.
final class KeyedProvider extends WincheIntegrityProvider {
  String? keyId;
  bool attested = false;
  int keys = 0;
  final List<String?> refusals = [];

  @override
  String get provider => 'keyed';

  @override
  Future<Map<String, Object?>> proof(WincheIntegrityRequest request) async {
    keyId ??= 'key-${++keys}';
    final challenge = (await request.challenge()).value;
    return attested
        ? {'keyId': keyId, 'challenge': challenge, 'assertion': 'a'}
        : {'keyId': keyId, 'challenge': challenge, 'attestation': 'x'};
  }

  @override
  bool refused(String? reason) {
    refusals.add(reason);
    if (reason != 'integrity-unknown-key') return false;
    keyId = null;
    attested = false;
    return true;
  }
}

void main() {
  final api = Uri.parse('https://api.example.com/documents/v1/x');
  late WincheApp app;
  late FakeProject project;

  setUp(() {
    project = FakeProject();
    app = WincheApp('integrity-test', options: WincheOptions(baseUrl: Uri.parse('https://api.example.com'), appId: 'clinic-app'));
    app.http.useClient(project.client);
  });
  tearDown(() => app.dispose());

  test('a debug token is traded for an Integrity token once, which every request then carries', () async {
    app.useIntegrity(const WincheDebugIntegrity('wdt_good'));
    await app.http.send(WincheRequest.get(api));
    await app.http.send(WincheRequest.get(api));
    expect(project.exchanges, 1);
    final exchange = project.sent.first;
    expect(exchange.url.toString(), 'https://api.example.com/integrity/v1/exchange');
    expect(jsonDecode(exchange.body), {'debugToken': 'wdt_good', 'app': 'clinic-app', 'provider': 'debug'});
    expect(exchange.headers.containsKey('x-winche-integrity'), isFalse);
    expect(project.sent.skip(1).map((r) => r.headers['x-winche-integrity']), ['wit1.1', 'wit1.1']);
    expect(app.integrity.current?.token, 'wit1.1');
  });

  test('a token about to expire is replaced before it does; concurrent requests share one exchange', () async {
    project.lifetimeMinutes = 4;   // inside refreshBefore (5 minutes): each request wants a new one
    app.useIntegrity(const WincheDebugIntegrity('wdt_good'));
    await Future.wait([app.http.send(WincheRequest.get(api)), app.http.send(WincheRequest.get(api))]);
    expect(project.exchanges, 1);
    await app.http.send(WincheRequest.get(api));
    expect(project.exchanges, 2);
  });

  test('refused for its token (revoked early): one new exchange and one retry, even for a POST', () async {
    app.useIntegrity(const WincheDebugIntegrity('wdt_good'));
    await app.http.send(WincheRequest.get(api));
    project.valid.clear();   // the project dropped it (its debug token was replaced, say)
    final r = await app.http.send(WincheRequest.post(api, json: {'a': 1}));
    expect(r.status, 200);
    expect(project.exchanges, 2);
    expect(project.sent.last.headers['x-winche-integrity'], 'wit1.2');
  });

  test('without a provider or an app id nothing is sent; a refused proof is reported, not retried at once', () async {
    await expectLater(app.http.send(WincheRequest.get(api)), throwsA(isA<WincheHttpException>().having((e) => e.reason, 'reason', 'integrity-required')));
    expect(project.exchanges, 0);

    final errors = <Object>[];
    app.integrity.errors.listen(errors.add);
    app.useIntegrity(const WincheDebugIntegrity('wdt_wrong'));
    await expectLater(app.http.send(WincheRequest.get(api)), throwsA(isA<WincheHttpException>()));
    await expectLater(app.http.send(WincheRequest.get(api)), throwsA(isA<WincheHttpException>()));
    expect(project.exchanges, 1);   // not again until retryAfter
    await Future<void>.delayed(Duration.zero);
    expect(errors.single, isA<WincheHttpException>().having((e) => e.reason, 'reason', 'integrity-rejected'));

    // Later (the clock moved on), with the right token: it works.
    app.useIntegrity(const WincheDebugIntegrity('wdt_good'));
    expect((await app.http.send(WincheRequest.get(api))).status, 200);

    final anonymous = WincheApp('no-id', options: WincheOptions(baseUrl: Uri.parse('https://api.example.com')));
    anonymous.http.useClient(project.client);
    anonymous.useIntegrity(const WincheDebugIntegrity('wdt_good'));
    expect(await anonymous.integrity.token(), isNull);   // no appId: nothing to prove
    await anonymous.dispose();
  });

  test('a failed exchange is tried again after retryAfter; until then a still-valid token is used', () async {
    var now = DateTime.utc(2026, 11, 21, 12);
    app.integrity.now = project.now = () => now;
    project.lifetimeMinutes = 30;
    app.useIntegrity(const WincheDebugIntegrity('wdt_good'));
    expect(await app.integrity.token(), 'wit1.1');
    // 26 minutes on: within refreshBefore of expiry, so a new one is wanted, but the exchange is down.
    now = now.add(const Duration(minutes: 26));
    project.exchangeDown = true;
    expect(await app.integrity.token(), 'wit1.1');   // still valid for 4 minutes: used meanwhile
    expect(project.exchanges, 2);
    expect(await app.integrity.token(), 'wit1.1');
    expect(project.exchanges, 2);   // within retryAfter: not tried again
    now = now.add(const Duration(minutes: 2));
    project.exchangeDown = false;
    expect(await app.integrity.token(), 'wit1.3');
    // Expired with the exchange down: nothing to send.
    now = now.add(const Duration(minutes: 40));
    project.exchangeDown = true;
    expect(await app.integrity.token(), isNull);
  });

  test('a provider answers a fresh challenge each time; a key the project forgot is replaced at once', () async {
    final keyed = KeyedProvider();
    app.useIntegrity(keyed);
    expect(await app.integrity.token(), isNotNull);
    expect(project.knownKeys, {'key-1'});
    keyed.attested = true;
    app.integrity.invalidate();
    expect(await app.integrity.token(), isNotNull);   // an assertion with key-1
    expect(keyed.refusals, isEmpty);

    project.knownKeys.clear();   // the project forgot it (the app's Apple ids changed, say)
    app.integrity.invalidate();
    expect(await app.integrity.token(), isNotNull);
    expect(keyed.refusals, ['integrity-unknown-key']);
    expect(project.knownKeys, {'key-2'});   // attested a new key, in the same call
    expect(project.sent.where((r) => r.url.path == '/integrity/v1/challenge').length, 4);
  });

  test('WebSocket addresses carry the token in their query', () async {
    final ws = Uri.parse('wss://api.example.com/documents/v1/ws?x=1');
    expect(await app.integrity.withToken(ws), ws);   // none yet
    app.useIntegrity(const WincheDebugIntegrity('wdt_good'));
    expect((await app.integrity.withToken(ws)).toString(), 'wss://api.example.com/documents/v1/ws?x=1&winche_integrity=wit1.1');
  });
}
