import 'dart:async';

import 'package:http_parser/http_parser.dart' as http_parser;
import 'package:meta/meta.dart';

import '../base/winche_app.dart';
import '../http/winche_http.dart';
import '../models/winche_exception.dart';

/// How an app proves to its project that it's the project's own app: the
/// `provider` the server checks it with, and the proof itself.
///
/// [WincheDebugIntegrity] (a debug token made in the console) works anywhere;
/// App Attest, Play Integrity and a browser check come with their own packages.
abstract class WincheIntegrityProvider {
  /// A provider.
  const WincheIntegrityProvider();

  /// What the server checks the proof with: `debug`, `appAttest`, …
  String get provider;

  /// The proof for [request]'s app, sent with [provider] to the exchange (its
  /// fields beside `app` and `provider`). Ask for a challenge with
  /// [WincheIntegrityRequest.challenge] when the proof answers one.
  Future<Map<String, Object?>> proof(WincheIntegrityRequest request);

  /// The project refused the last proof, for [reason] (`integrity-unknown-key`,
  /// `integrity-rejected`, …). True to be asked for a proof again at once (after
  /// starting over, e.g. with a new key); false waits for the retry delay.
  bool refused(String? reason) => false;
}

/// A challenge from the project: answerable once, until [expiresAt]; with what
/// the project tells the app for it (its Google Cloud project number, for Play
/// Integrity; its Turnstile site key, for the browser check).
final class WincheIntegrityChallenge {
  /// The challenge.
  final String value;

  /// When it can no longer be answered.
  final DateTime expiresAt;

  /// The app's Google Cloud project number (Play Integrity), when the project has one for it.
  final int? androidCloudProjectNumber;

  /// The app's Turnstile site key (the browser check), when the project has one for it.
  final String? webSiteKey;

  /// A challenge.
  const WincheIntegrityChallenge(this.value, this.expiresAt, {this.androidCloudProjectNumber, this.webSiteKey});
}

/// What a [WincheIntegrityProvider] is asked to prove: which app, and a way to
/// get a challenge from the project (single use, a few minutes).
final class WincheIntegrityRequest {
  /// The app's id in the project.
  final String appId;

  /// A new challenge from the project (`POST /integrity/v1/challenge`).
  final Future<WincheIntegrityChallenge> Function() challenge;

  /// What to prove, for [appId].
  const WincheIntegrityRequest(this.appId, this.challenge);
}

/// Proof by a debug token (Integrity → Debug tokens in the console, or
/// `winche integrity:debug-tokens:create`): for simulators, emulators,
/// desktop builds and CI. Keep it out of release builds.
///
/// ```dart
/// if (kDebugMode) app.useIntegrity(const WincheDebugIntegrity(String.fromEnvironment('WINCHE_DEBUG_TOKEN')));
/// ```
final class WincheDebugIntegrity extends WincheIntegrityProvider {
  /// The debug token (`wdt_…`).
  final String debugToken;

  /// Proof by [debugToken].
  const WincheDebugIntegrity(this.debugToken);

  @override
  String get provider => 'debug';

  @override
  Future<Map<String, Object?>> proof(WincheIntegrityRequest request) async => {'debugToken': debugToken};
}

/// An Integrity token and when it stops working.
final class WincheIntegrityToken {
  /// The token, as sent in `X-Winche-Integrity`.
  final String token;

  /// When the project stops taking it, by this device's clock (its lifetime
  /// from now, so a device clock that's off doesn't matter).
  final DateTime expiresAt;

  /// A token and its expiry.
  const WincheIntegrityToken(this.token, this.expiresAt);
}

/// An app's Integrity tokens: got from the project with the app's
/// [WincheIntegrityProvider] (see [WincheApp.useIntegrity]), kept until shortly
/// before they expire, and sent by [WincheHttp] with every request (header
/// `X-Winche-Integrity`; WebSockets send it as that header too, with
/// [webSocketHeaders], or in their address with [withToken] in a browser).
///
/// Without a provider, or an `appId` in the options, nothing is sent: a project
/// that enforces Integrity refuses the requests, one that monitors counts them
/// as unverified. A failed exchange is reported on [errors] and tried again
/// after [retryAfter] (or [setupRetryAfter], doubling up to an hour, when the
/// project can't give this app tokens at all; a proof refused again and again,
/// `integrity-rejected`, waits [retryAfter] doubling up to an hour, until an
/// exchange works); requests go on without a token meanwhile.
final class WincheIntegrity {
  final WincheApp _app;
  WincheIntegrityProvider? _provider;
  WincheIntegrityToken? _current;
  Future<WincheIntegrityToken?>? _inFlight;
  DateTime? _failedAt;
  Duration _waitAfterFailure = Duration.zero;
  // The wait after the last `integrity-rejected` (zero when the last exchange worked): each new proof costs the
  // device's attestation service a request (Play Integrity has a daily quota), so repeated refusals back off.
  Duration _waitAfterRejected = Duration.zero;
  final StreamController<Object> _errors = StreamController<Object>.broadcast();

  /// How long after a failed exchange the next is tried.
  final Duration retryAfter;

  /// How long before a token expires a new one is got.
  final Duration refreshBefore;

  /// How long after the project said it can't give this app tokens at all
  /// (`integrity-unavailable` or `integrity-not-set-up`: not set up;
  /// `integrity-unknown-app`) the next
  /// exchange is tried; doubled each time it says so again, up to an hour. A
  /// `Retry-After` is kept to instead. Asked to slow down
  /// (`integrity-rate-limited`) without a `Retry-After` (a browser can't read
  /// one the server doesn't expose), it waits [retryAfter].
  final Duration setupRetryAfter;

  static const _maxSetupRetryAfter = Duration(hours: 1);

  /// The clock; tests replace it.
  @visibleForTesting
  DateTime Function() now = DateTime.now;

  /// The tokens of [_app]; reach them as [WincheApp.integrity].
  @internal
  WincheIntegrity(this._app,
      {this.retryAfter = const Duration(minutes: 1), this.refreshBefore = const Duration(minutes: 5), this.setupRetryAfter = const Duration(minutes: 15)});

  /// How this app proves itself, or null.
  WincheIntegrityProvider? get provider => _provider;

  /// Failed exchanges (a [WincheHttpException], or the provider's own error).
  Stream<Object> get errors => _errors.stream;

  /// The token held now, if any (it may be about to expire).
  WincheIntegrityToken? get current => _current;

  /// Gets tokens with [provider] from now on (see [WincheApp.useIntegrity]).
  @internal
  void use(WincheIntegrityProvider? provider) {
    _provider = provider;
    _inFlight = null;   // an exchange with the old provider no longer counts
    invalidate();
  }

  /// Drops the token held: the next request gets a new one. With [ifToken],
  /// only when that's still the token held (it was refused), and without
  /// skipping the wait after a failed exchange.
  void invalidate({String? ifToken}) {
    if (ifToken != null) {
      if (_current?.token == ifToken) _current = null;
      return;
    }
    _current = null;
    _failedAt = null;
    _waitAfterFailure = Duration.zero;
    _waitAfterRejected = Duration.zero;
  }

  /// A token to send, getting one when there's none or it's about to expire;
  /// null when the app can't get one (no provider or app id, or the exchange
  /// failed less than [retryAfter] ago).
  Future<String?> token() async {
    final appId = _app.options?.appId;
    if (_provider == null || appId == null) return null;
    final held = _current;
    if (held != null && held.expiresAt.subtract(refreshBefore).isAfter(now())) return held.token;
    // The token held by then (not one refused meanwhile, or the old provider's), while it lasts.
    String? stillGood() => switch (_current) {
      final c? when c.expiresAt.isAfter(now()) => c.token,
      _ => null,
    };
    if (_failedAt case final at? when now().difference(at) < _waitAfterFailure) return stillGood();
    // A failed refresh keeps the token held while it lasts.
    var exchange = _inFlight;
    if (exchange == null) {
      late final Future<WincheIntegrityToken?> started;
      started = _exchange(appId).whenComplete(() {
        if (identical(_inFlight, started)) _inFlight = null;
      });
      exchange = _inFlight = started;
    }
    return (await exchange)?.token ?? stillGood();
  }

  Future<WincheIntegrityChallenge> _challenge(String appId) async {
    final url = _app.options!.endpointFor('integrity', path: '/integrity/v1/challenge');
    final response = await _app.http.send(WincheRequest.post(url, json: {'app': appId}, auth: WincheRequestAuth.none, service: 'integrity'));
    final body = response.json as Map<String, Object?>;
    return WincheIntegrityChallenge(body['challenge'] as String, DateTime.parse(body['expiresAt'] as String),
        androidCloudProjectNumber: (body['androidCloudProjectNumber'] as num?)?.toInt(), webSiteKey: body['webSiteKey'] as String?);
  }

  Future<WincheIntegrityToken?> _exchange(String appId, {bool again = false}) async {
    final provider = _provider!;
    try {
      final url = _app.options!.endpointFor('integrity', path: '/integrity/v1/exchange');
      final proof = await provider.proof(WincheIntegrityRequest(appId, () => _challenge(appId)));
      final response = await _app.http.send(WincheRequest.post(
        url,
        json: {...proof, 'app': appId, 'provider': provider.provider},
        auth: WincheRequestAuth.none,
        service: 'integrity',
      ));
      final body = response.json as Map<String, Object?>;
      // Switched provider meanwhile (use()): this one's token isn't wanted.
      if (!identical(provider, _provider)) return null;
      final got = WincheIntegrityToken(body['token'] as String, now().add(_lifetime(body, response.headers)));
      _current = got;
      _failedAt = null;
      _waitAfterFailure = Duration.zero;
      _waitAfterRejected = Duration.zero;
      return got;
    } on WincheHttpException catch (e) {
      if (!identical(provider, _provider)) return null;
      // Too many exchanges (429): not a refusal of the proof; wait as long as the project asks.
      final limited = e.reason == 'integrity-rate-limited' || e.code == WincheErrorCode.resourceExhausted;
      // The provider may start over (a key the project forgot): one more try at once.
      if (!again && !limited && provider.refused(e.reason)) return _exchange(appId, again: true);
      // The project can't give this app tokens at all (not set up, or no such app): asking every minute won't help.
      final cantGive = e.reason == 'integrity-unknown-app' ||
          e.reason == 'integrity-not-set-up' ||
          (e.reason == 'integrity-unavailable' && e.code != WincheErrorCode.unavailable);
      // The proof refused (the device or its proof isn't trusted): each try costs a new proof, so wait longer each time.
      if (e.reason == 'integrity-rejected' && !limited && !cantGive) {
        _waitAfterRejected = _waitAfterRejected < retryAfter ? retryAfter : _min(_waitAfterRejected * 2, _maxSetupRetryAfter);
        _failed(_waitAfterRejected, e);
        return null;
      }
      final asked = e.retryAfter == null ? null : _min(e.retryAfter!, _maxSetupRetryAfter);
      final wait = asked != null && (limited || e.reason == 'integrity-unavailable')
          ? (asked < retryAfter ? retryAfter : asked)
          : !cantGive   // includes rate-limited without a Retry-After (a browser may not see it): a minute
              ? retryAfter
              : _waitAfterFailure < setupRetryAfter
                  ? setupRetryAfter
                  : _min(_waitAfterFailure * 2, _maxSetupRetryAfter);
      _failed(wait, e);
      return null;
    } catch (e) {
      if (identical(provider, _provider)) _failed(retryAfter, e);
      return null;
    }
  }

  void _failed(Duration wait, Object error) {
    _failedAt = now();
    _waitAfterFailure = wait;
    if (!_errors.isClosed) _errors.add(error);
  }

  static Duration _min(Duration a, Duration b) => a < b ? a : b;

  /// The time in an HTTP `Date` header, or null when there's none or it isn't one.
  static DateTime? _httpDate(String? value) {
    if (value == null) return null;
    try {
      return http_parser.parseHttpDate(value.trim());
    } on FormatException {
      return null;
    }
  }

  /// How long a token from the exchange lasts: `expiresIn` (seconds) when the
  /// answer has it, else its `expiresAt` less the server's time (`Date`), else
  /// less this device's time; between a minute and a day.
  Duration _lifetime(Map<String, Object?> body, Map<String, String> headers) {
    final expiresAt = DateTime.parse(body['expiresAt'] as String);
    final serverNow = _httpDate(headers['date']);
    final lifetime = switch (body['expiresIn']) {
      final num seconds => Duration(milliseconds: (seconds * 1000).round()),
      _ => expiresAt.difference(serverNow ?? now()),
    };
    const shortest = Duration(minutes: 1), longest = Duration(hours: 24);
    return lifetime < shortest ? shortest : (lifetime > longest ? longest : lifetime);
  }

  /// The headers a WebSocket sends when it opens: the token as
  /// `X-Winche-Integrity`. Empty without one. Not for browsers, which can't set
  /// a WebSocket's headers: use [withToken] there.
  Future<Map<String, String>> webSocketHeaders() async {
    final t = await token();
    return t == null ? const {} : {'X-Winche-Integrity': t};
  }

  /// [url] (a WebSocket's address) with the token in its query
  /// (`winche_integrity`): for browsers, whose WebSockets can't carry the
  /// header (elsewhere use [webSocketHeaders], so the token stays out of
  /// addresses and logs). Unchanged without one.
  Future<Uri> withToken(Uri url) async {
    final t = await token();
    return t == null ? url : url.replace(queryParameters: {...url.queryParameters, 'winche_integrity': t});
  }

  /// Closes [errors] (with the app).
  @internal
  Future<void> dispose() => _errors.close();
}
