import 'dart:async';

import 'package:meta/meta.dart';

import '../base/winche_app.dart';
import '../http/winche_http.dart';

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

  /// When the project stops taking it.
  final DateTime expiresAt;

  /// A token and its expiry.
  const WincheIntegrityToken(this.token, this.expiresAt);
}

/// An app's Integrity tokens: got from the project with the app's
/// [WincheIntegrityProvider] (see [WincheApp.useIntegrity]), kept until shortly
/// before they expire, and sent by [WincheHttp] with every request (header
/// `X-Winche-Integrity`; WebSockets add it to their address with [withToken]).
///
/// Without a provider, or an `appId` in the options, nothing is sent: a project
/// that enforces Integrity refuses the requests, one that monitors counts them
/// as unverified. A failed exchange is reported on [errors] and tried again
/// after [retryAfter]; requests go on without a token meanwhile.
final class WincheIntegrity {
  final WincheApp _app;
  WincheIntegrityProvider? _provider;
  WincheIntegrityToken? _current;
  Future<WincheIntegrityToken?>? _inFlight;
  DateTime? _failedAt;
  final StreamController<Object> _errors = StreamController<Object>.broadcast();

  /// How long after a failed exchange the next is tried.
  final Duration retryAfter;

  /// How long before a token expires a new one is got.
  final Duration refreshBefore;

  /// The clock; tests replace it.
  @visibleForTesting
  DateTime Function() now = DateTime.now;

  /// The tokens of [_app]; reach them as [WincheApp.integrity].
  @internal
  WincheIntegrity(this._app, {this.retryAfter = const Duration(minutes: 1), this.refreshBefore = const Duration(minutes: 5)});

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
    invalidate();
  }

  /// Drops the token held: the next request gets a new one.
  void invalidate() {
    _current = null;
    _failedAt = null;
  }

  /// A token to send, getting one when there's none or it's about to expire;
  /// null when the app can't get one (no provider or app id, or the exchange
  /// failed less than [retryAfter] ago).
  Future<String?> token() async {
    final appId = _app.options?.appId;
    if (_provider == null || appId == null) return null;
    final held = _current;
    if (held != null && held.expiresAt.subtract(refreshBefore).isAfter(now())) return held.token;
    String? stillGood() => held != null && held.expiresAt.isAfter(now()) ? held.token : null;
    if (_failedAt case final at? when now().difference(at) < retryAfter) return stillGood();
    // A failed refresh keeps the token held while it lasts.
    return (await (_inFlight ??= _exchange(appId).whenComplete(() => _inFlight = null)))?.token ?? stillGood();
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
      final got = WincheIntegrityToken(body['token'] as String, DateTime.parse(body['expiresAt'] as String));
      if (identical(provider, _provider)) {
        _current = got;
        _failedAt = null;
      }
      return got;
    } on WincheHttpException catch (e) {
      // The provider may start over (a key the project forgot): one more try at once.
      if (!again && identical(provider, _provider) && provider.refused(e.reason)) return _exchange(appId, again: true);
      _failedAt = now();
      if (!_errors.isClosed) _errors.add(e);
      return null;
    } catch (e) {
      _failedAt = now();
      if (!_errors.isClosed) _errors.add(e);
      return null;
    }
  }

  /// [url] (a WebSocket's address) with the token in its query
  /// (`winche_integrity`), since a browser's WebSocket can't carry the header.
  /// Unchanged without one.
  Future<Uri> withToken(Uri url) async {
    final t = await token();
    return t == null ? url : url.replace(queryParameters: {...url.queryParameters, 'winche_integrity': t});
  }

  /// Closes [errors] (with the app).
  @internal
  Future<void> dispose() => _errors.close();
}
