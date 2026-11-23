import 'dart:async';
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
  String? exchangeRefusal;   // a reason the exchange answers with (404), when set
  bool rejectKeyed = false;   // a keyed proof is refused (integrity-rejected), when set
  String? rateLimitedFor;   // the challenge and exchange answer 429 (with this Retry-After, if not empty), when set
  bool sendDate = false;   // the HTTP Date header, from [now]
  int? expiresIn;   // sent beside expiresAt, when set
  DateTime Function() now = DateTime.now;

  final Set<String> challenges = {};
  final Set<String> knownKeys = {};

  late final client = MockClient((request) async {
    sent.add(request);
    if (rateLimitedFor case final wait? when request.url.path.startsWith('/integrity/v1/')) {
      if (request.url.path.endsWith('/exchange')) exchanges++;
      return http.Response('{"error":{"code":"resource-exhausted","message":"slow down","reason":"integrity-rate-limited"}}', 429,
          headers: {if (wait.isNotEmpty) 'retry-after': wait});
    }
    if (request.url.path == '/integrity/v1/challenge') {
      final c = 'ch-${challenges.length + 1}';
      challenges.add(c);
      return http.Response(jsonEncode({'challenge': c, 'expiresAt': '2030-01-01T00:00:00Z'}), 200);
    }
    if (request.url.path == '/integrity/v1/exchange') {
      exchanges++;
      if (exchangeDown) return http.Response('{"error":{"code":"unavailable","message":"down"}}', 503);
      if (exchangeRefusal case final reason?) return http.Response('{"error":{"code":"not-found","message":"no","reason":"$reason"}}', 404);
      final body = jsonDecode(request.body) as Map<String, Object?>;
      if (body['provider'] == 'keyed') {
        // A challenge answered once; a key either attested now or known from before.
        if (!challenges.remove(body['challenge'])) return http.Response('{"error":{"code":"permission-denied","message":"x","reason":"integrity-challenge"}}', 403);
        if (rejectKeyed) return http.Response('{"error":{"code":"permission-denied","message":"x","reason":"integrity-rejected"}}', 403);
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
      return http.Response(jsonEncode({'token': token, 'expiresAt': expires, 'expiresIn': ?expiresIn}), 200,
          headers: {if (sendDate) 'date': httpDate(now())});
    }
    if (!valid.contains(request.headers['x-winche-integrity'])) {
      return http.Response('{"error":{"code":"permission-denied","message":"only our apps","reason":"integrity-required"}}', 403);
    }
    return http.Response('{"ok":true}', 200);
  });
}

String httpDate(DateTime t) {
  t = t.toUtc();
  const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  String two(int n) => n.toString().padLeft(2, '0');
  return '${days[t.weekday - 1]}, ${two(t.day)} ${months[t.month - 1]} ${t.year} ${two(t.hour)}:${two(t.minute)}:${two(t.second)} GMT';
}

/// A debug provider whose proof waits until [release] completes.
final class SlowDebugIntegrity extends WincheIntegrityProvider {
  final release = Completer<void>();

  @override
  String get provider => 'debug';

  @override
  Future<Map<String, Object?>> proof(WincheIntegrityRequest request) async {
    await release.future;
    return {'debugToken': 'wdt_good'};
  }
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

  test('refused for its token with no new one to be had: the refusal, not a retry without a token', () async {
    app.useIntegrity(const WincheDebugIntegrity('wdt_good'));
    await app.http.send(WincheRequest.get(api));
    project.valid.clear();
    project.exchangeDown = true;
    final before = project.sent.length;
    await expectLater(app.http.send(WincheRequest.get(api)), throwsA(isA<WincheHttpException>().having((e) => e.reason, 'reason', 'integrity-required')));
    final calls = project.sent.skip(before).map((r) => r.url.path).toList();
    expect(calls, ['/documents/v1/x', '/integrity/v1/exchange']);   // no second try of the API
    expect(project.sent.last.headers.containsKey('x-winche-integrity'), isFalse);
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

  test('WebSockets carry the token as a header, or in their query in a browser', () async {
    final ws = Uri.parse('wss://api.example.com/documents/v1/ws?x=1');
    expect(await app.integrity.withToken(ws), ws);   // none yet
    expect(await app.integrity.webSocketHeaders(), isEmpty);
    app.useIntegrity(const WincheDebugIntegrity('wdt_good'));
    expect(await app.integrity.webSocketHeaders(), {'X-Winche-Integrity': 'wit1.1'});
    expect((await app.integrity.withToken(ws)).toString(), 'wss://api.example.com/documents/v1/ws?x=1&winche_integrity=wit1.1');
  });

  test("a device clock that's off doesn't matter: a token lasts its lifetime from now on this device", () async {
    final server = DateTime.utc(2026, 11, 21, 12);
    var device = server.add(const Duration(hours: 3));   // three hours fast: the server's expiresAt is past here
    project.now = () => server;
    app.integrity.now = () => device;
    project.sendDate = true;
    app.useIntegrity(const WincheDebugIntegrity('wdt_good'));
    await app.http.send(WincheRequest.get(api));
    await app.http.send(WincheRequest.get(api));
    expect(project.exchanges, 1);
    expect(app.integrity.current?.expiresAt, device.add(const Duration(minutes: 60)));
    device = device.add(const Duration(minutes: 56));   // within refreshBefore of its local expiry
    expect(await app.integrity.token(), 'wit1.2');

    // expiresIn, when the answer has it, wins.
    project.expiresIn = 1800;
    app.integrity.invalidate();
    await app.integrity.token();
    expect(app.integrity.current?.expiresAt, device.add(const Duration(minutes: 30)));
    project.expiresIn = null;

    // No Date header: the lifetime from the device's clock, at least a minute.
    project.sendDate = false;
    app.integrity.invalidate();
    expect(await app.integrity.token(), 'wit1.4');
    expect(app.integrity.current?.expiresAt, device.add(const Duration(minutes: 1)));
  });

  test('requests refused the same token at once share one new exchange', () async {
    app.useIntegrity(const WincheDebugIntegrity('wdt_good'));
    await app.http.send(WincheRequest.get(api));
    project.valid.clear();
    final answers = await Future.wait([for (var i = 0; i < 3; i++) app.http.send(WincheRequest.post(api, json: {'i': i}))]);
    expect(answers.map((r) => r.status), [200, 200, 200]);
    expect(project.exchanges, 2);
  });

  test("a refused token doesn't skip the wait after a failed exchange", () async {
    var now = DateTime.utc(2026, 11, 21, 12);
    app.integrity.now = project.now = () => now;
    project.lifetimeMinutes = 30;
    app.useIntegrity(const WincheDebugIntegrity('wdt_good'));
    await app.http.send(WincheRequest.get(api));
    now = now.add(const Duration(minutes: 26));
    project.exchangeDown = true;
    await app.integrity.token();   // a failed refresh
    expect(project.exchanges, 2);
    project.valid.clear();
    await expectLater(app.http.send(WincheRequest.get(api)), throwsA(isA<WincheHttpException>()));
    expect(project.exchanges, 2);   // not tried again within retryAfter
  });

  for (final reason in ['integrity-unknown-app', 'integrity-not-set-up']) {
    test("a project that can't give this app tokens ($reason) is asked again after 15 minutes, doubling to an hour", () async {
      var now = DateTime.utc(2026, 11, 21, 12);
      app.integrity.now = project.now = () => now;
      project.exchangeRefusal = reason;
      app.useIntegrity(const WincheDebugIntegrity('wdt_good'));
      Future<int> exchangesAfter(Duration d) async {
        now = now.add(d);
        await app.integrity.token();
        return project.exchanges;
      }

      expect(await exchangesAfter(Duration.zero), 1);
      expect(await exchangesAfter(const Duration(minutes: 2)), 1);
      expect(await exchangesAfter(const Duration(minutes: 13)), 2);   // 15 minutes
      expect(await exchangesAfter(const Duration(minutes: 20)), 2);
      expect(await exchangesAfter(const Duration(minutes: 10)), 3);   // 30
      expect(await exchangesAfter(const Duration(minutes: 59)), 3);
      expect(await exchangesAfter(const Duration(minutes: 1)), 4);   // 60
      expect(await exchangesAfter(const Duration(minutes: 60)), 5);   // still 60
      project.exchangeRefusal = null;
      expect(await exchangesAfter(const Duration(minutes: 60)), 6);
      expect(app.integrity.current, isNotNull);
    });
  }

  test('a proof refused again and again waits a minute, doubling to an hour; a token got starts over', () async {
    var now = DateTime.utc(2026, 11, 21, 12);
    app.integrity.now = project.now = () => now;
    project.debugToken = 'wdt_other';   // the app's proof is refused (integrity-rejected)
    app.useIntegrity(const WincheDebugIntegrity('wdt_good'));
    Future<int> exchangesAfter(Duration d) async {
      now = now.add(d);
      await app.integrity.token();
      return project.exchanges;
    }

    expect(await exchangesAfter(Duration.zero), 1);
    expect(await exchangesAfter(const Duration(seconds: 59)), 1);
    expect(await exchangesAfter(const Duration(seconds: 1)), 2);   // 1 minute
    expect(await exchangesAfter(const Duration(minutes: 1)), 2);
    expect(await exchangesAfter(const Duration(minutes: 1)), 3);   // 2
    expect(await exchangesAfter(const Duration(minutes: 4)), 4);   // 4
    expect(await exchangesAfter(const Duration(minutes: 7)), 4);
    expect(await exchangesAfter(const Duration(minutes: 1)), 5);   // 8
    for (final wait in [16, 32, 60, 60]) {
      expect(await exchangesAfter(Duration(minutes: wait - 1)), project.exchanges);
      final before = project.exchanges;
      expect(await exchangesAfter(const Duration(minutes: 1)), before + 1);
    }

    project.debugToken = 'wdt_good';
    expect(await exchangesAfter(const Duration(minutes: 60)), 10);
    expect(app.integrity.current, isNotNull);
    project.debugToken = 'wdt_other';
    app.integrity.invalidate(ifToken: app.integrity.current!.token);
    expect(await exchangesAfter(Duration.zero), 11);
    expect(await exchangesAfter(const Duration(minutes: 1)), 12);   // a minute again, not an hour
  });

  test('a key the project forgot is still replaced at once after refused proofs', () async {
    var now = DateTime.utc(2026, 11, 21, 12);
    app.integrity.now = project.now = () => now;
    final keyed = KeyedProvider();
    app.useIntegrity(keyed);
    expect(await app.integrity.token(), isNotNull);
    keyed.attested = true;

    // Two proofs refused: the app backs off (a minute, then two).
    project.rejectKeyed = true;
    app.integrity.invalidate(ifToken: app.integrity.current!.token);
    expect(await app.integrity.token(), isNull);
    now = now.add(const Duration(minutes: 1));
    expect(await app.integrity.token(), isNull);
    expect(keyed.refusals, ['integrity-rejected', 'integrity-rejected']);

    // When the wait is over, the project has forgotten the key.
    project.rejectKeyed = false;
    project.knownKeys.clear();
    now = now.add(const Duration(minutes: 2));
    expect(await app.integrity.token(), isNotNull);   // unknown key: a new key attested in the same call
    expect(keyed.refusals, ['integrity-rejected', 'integrity-rejected', 'integrity-unknown-key']);
    expect(project.knownKeys, {'key-2'});
  });

  test('rate limited (429): not a refusal; tried again after its Retry-After, or a minute without one', () async {
    var now = DateTime.utc(2026, 11, 21, 12);
    app.integrity.now = project.now = () => now;
    final keyed = KeyedProvider();
    project.rateLimitedFor = '60';
    final errors = <Object>[];
    app.integrity.errors.listen(errors.add);
    app.useIntegrity(keyed);
    expect(await app.integrity.token(), isNull);
    await Future<void>.delayed(Duration.zero);
    expect(errors.single, isA<WincheHttpException>().having((e) => e.retryAfter, 'retryAfter', const Duration(seconds: 60)));
    expect(keyed.refusals, isEmpty);   // its key is fine
    final challenges = project.sent.length;
    now = now.add(const Duration(seconds: 59));
    expect(await app.integrity.token(), isNull);
    expect(project.sent.length, challenges);   // still waiting
    now = now.add(const Duration(seconds: 1));
    project.rateLimitedFor = '';
    expect(await app.integrity.token(), isNull);
    expect(project.sent.length, challenges + 1);
    now = now.add(const Duration(seconds: 59));
    project.rateLimitedFor = null;
    expect(await app.integrity.token(), isNull);   // no Retry-After: a minute
    expect(project.sent.length, challenges + 1);
    now = now.add(const Duration(seconds: 1));
    expect(await app.integrity.token(), isNotNull);
    expect(keyed.refusals, isEmpty);
  });

  test("switching provider mid-exchange: the old provider's token isn't kept", () async {
    final slow = SlowDebugIntegrity();
    app.useIntegrity(slow);
    final first = app.integrity.token();
    await Future<void>.delayed(Duration.zero);
    app.useIntegrity(const WincheDebugIntegrity('wdt_good'));
    expect(await app.integrity.token(), 'wit1.1');
    slow.release.complete();
    expect(await first, 'wit1.1');   // the token held by then, not the old provider's
    expect(project.exchanges, 2);
    expect(app.integrity.current?.token, 'wit1.1');
  });

  test("the token goes only to the project's own addresses, never to another host or outside the project's path", () async {
    final headers = <String, String?>{};
    final scoped = WincheApp('integrity-scope', options: WincheOptions(
      baseUrl: Uri.parse('https://api.example.com/projects/clinic'),
      endpoints: {'storage': Uri.parse('https://files.example.com:8443/files/v1')},
      appId: 'clinic-app',
    ));
    addTearDown(scoped.dispose);
    scoped.http.useClient(MockClient((request) async {
      if (request.url.path.endsWith('/integrity/v1/exchange')) {
        return http.Response(jsonEncode({'token': 'wit1.1', 'expiresAt': DateTime.now().toUtc().add(const Duration(hours: 1)).toIso8601String()}), 200);
      }
      headers[request.url.toString()] = request.headers['x-winche-integrity'];
      return http.Response('{"ok":true}', 200);
    }));
    scoped.useIntegrity(const WincheDebugIntegrity('wdt_good'));
    const ours = ['https://api.example.com/projects/clinic/documents/v1/x', 'https://files.example.com:8443/files/v1/a'];
    const others = [
      'https://bucket.s3.amazonaws.com/x',
      'https://api.example.com/projects/other/documents/v1/x',
      'https://api.example.com/projects/clinical/x',
      'http://api.example.com/projects/clinic/documents/v1/x',
      'https://api.example.com:444/projects/clinic/documents/v1/x',
      'https://files.example.com/files/v1/a',
      'https://files.example.com:8443/elsewhere',
      'https://api.example.com.evil.test/projects/clinic/x',
    ];
    for (final url in [...ours, ...others]) {
      await scoped.http.send(WincheRequest.get(Uri.parse(url)));
    }
    for (final url in ours) {
      expect(headers[url], 'wit1.1', reason: url);
    }
    for (final url in others) {
      expect(headers[url], isNull, reason: url);
    }
  });
}
