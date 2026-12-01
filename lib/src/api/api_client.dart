import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../platform/session.dart';
import '../version/client_identity.dart';

/// Failure classes the UI explains differently.
enum ApiFailureKind {
  /// The request never reached the API, or the answer was lost (timeout, network): the outcome
  /// is UNKNOWN and must be checked before any retry of a write.
  unreachable,

  /// The API answered with a business or validation error: nothing was saved.
  rejected,

  /// The session expired or the operator lacks permission.
  unauthorized,

  /// The commercial module is not contracted.
  notContracted,
}

class ApiException implements Exception {
  ApiException(this.kind, this.message, {this.status, this.code, this.fields = const []});

  final ApiFailureKind kind;
  final String message;
  final int? status;
  final String? code;
  final List<String> fields;

  bool get outcomeUnknown => kind == ApiFailureKind.unreachable;

  @override
  String toString() => message;
}

/// Thin JSON client of the MNSCloud API. Authorization stays on the server: the client only
/// carries the POS session (its own Bearer token, never the App cookie session) and the tenant
/// header.
class ApiClient {
  ApiClient({String? baseUrl, http.Client? client, this.timeout = const Duration(seconds: 20)})
    : baseUrl = (baseUrl == null || baseUrl.isEmpty) ? defaultApiBase() : baseUrl,
      _http = client ?? createHttpClient();

  final String baseUrl;
  final Duration timeout;
  final http.Client _http;

  /// Access token of the POS session (web and installed apps), kept only in memory.
  String? bearerToken;

  /// Refresh token of installed apps, kept only in memory. The web keeps it as an HttpOnly cookie
  /// scoped to `/api/v1/pos/auth`, which scripts cannot read.
  String? refreshToken;

  /// Renews the POS session after a 401; true when a new access token is in place. Requests are
  /// repeated once after it, except device-signed ones (their counter must never be reused).
  Future<bool> Function()? onSessionExpired;

  /// Active tenant (`X-Environment-UUID`).
  String? environmentUuid;

  /// Customer commerce account (shop) being operated (`X-Commerce-Account-UUID`); null for the
  /// internal operation. The server re-checks the operator's assignment on every request.
  String? commerceAccountUuid;

  /// Called when the API refuses this app version (426 `CLIENT_VERSION_UNSUPPORTED`); the update
  /// notice then becomes critical. Shared by every client of the app (foreground and sync).
  static void Function()? onClientVersionUnsupported;

  /// Web bundle (refresh token in an HttpOnly cookie) or installed app (refresh token in memory).
  bool get isWebClient => isWebPlatform;

  Uri _uri(String path, [Map<String, String>? query]) {
    final clean = path.startsWith('/') ? path.substring(1) : path;
    final uri = Uri.parse('$baseUrl/$clean');
    return query == null || query.isEmpty ? uri : uri.replace(queryParameters: {...uri.queryParameters, ...query});
  }

  Map<String, String> _headers({bool write = false, String? idempotencyKey}) {
    final headers = <String, String>{'Accept': 'application/json'};
    if (write) headers['Content-Type'] = 'application/json';
    final token = bearerToken;
    if (token != null && token.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
    }
    final env = environmentUuid;
    if (env != null && env.isNotEmpty) headers['X-Environment-UUID'] = env;
    final account = commerceAccountUuid;
    if (account != null && account.isNotEmpty) {
      headers['X-Commerce-Account-UUID'] = account;
    }
    if (idempotencyKey != null) headers['Idempotency-Key'] = idempotencyKey;
    headers.addAll(clientIdentityHeaders());
    return headers;
  }

  Future<Map<String, String>> Function(String method, Uri uri, String body)? deviceSigner;
  Future<dynamic> Function(Future<dynamic> Function())? deviceRequestLock;
  Future<void> _queue = Future.value();

  Future<dynamic> _request(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    String? idempotencyKey,
    String? overrideToken,
    Map<String, String> Function(Uri, String)? extra,
  }) {
    if (deviceRequestLock != null) {
      return deviceRequestLock!(
        () => _enqueue(
          method,
          path,
          query: query,
          body: body,
          idempotencyKey: idempotencyKey,
          overrideToken: overrideToken,
          extra: extra,
        ),
      );
    }
    return _enqueue(
      method,
      path,
      query: query,
      body: body,
      idempotencyKey: idempotencyKey,
      overrideToken: overrideToken,
      extra: extra,
    );
  }

  Future<dynamic> _enqueue(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    String? idempotencyKey,
    String? overrideToken,
    Map<String, String> Function(Uri, String)? extra,
  }) {
    final result = Completer<dynamic>();
    _queue = _queue.then((_) async {
      try {
        Future<dynamic> send() async {
          final uri = _uri(path, query);
          final text = body == null ? '' : jsonEncode(body);
          final headers = _headers(write: body != null, idempotencyKey: idempotencyKey);
          if (overrideToken != null) headers['X-Pos-Override'] = overrideToken;
          if (extra != null) {
            headers.addAll(extra(uri, text));
          } else if (deviceSigner != null &&
              (path.startsWith('pos/') || path.startsWith('fiscal/')) &&
              path != 'pos/auth/terminal/activate') {
            headers.addAll(await deviceSigner!(method, uri, text));
          }
          headers.removeWhere((_, value) => value.isEmpty);
          return _send(
            () => switch (method) {
              'GET' => _http.get(uri, headers: headers),
              'PUT' => _http.put(uri, headers: headers, body: text),
              'DELETE' => _http.delete(uri, headers: headers),
              _ => _http.post(uri, headers: headers, body: text),
            },
          );
        }

        result.complete(await send());
      } catch (error, stack) {
        result.completeError(error, stack);
      }
    });
    return result.future;
  }

  Future<dynamic> get(String path, [Map<String, String>? query]) =>
      _authorized(path, () => _request('GET', path, query: query));
  Future<dynamic> post(String path, Object? body, {String? idempotencyKey, String? overrideToken}) => _authorized(
    path,
    () => _request('POST', path, body: body, idempotencyKey: idempotencyKey, overrideToken: overrideToken),
  );
  Future<dynamic> put(String path, Object? body) => _authorized(path, () => _request('PUT', path, body: body));
  Future<dynamic> delete(String path) => _authorized(path, () => _request('DELETE', path));
  Future<dynamic> signed(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    required Map<String, String> Function(Uri uri, String bodyText) headers,
  }) => _request(method, path, query: query, body: body, extra: headers);

  /// A 401 is answered before any handler runs, so repeating the same request (same idempotency
  /// key and payload) after renewing the session is safe. Session endpoints are never repeated.
  Future<dynamic> _authorized(String path, Future<dynamic> Function() request) async {
    try {
      return await request();
    } on ApiException catch (e) {
      final renew = onSessionExpired;
      if (e.status != 401 || renew == null || path.startsWith('pos/auth/')) {
        rethrow;
      }
      if (!await renew()) rethrow;
      return await request();
    }
  }

  Future<dynamic> _send(Future<http.Response> Function() request) async {
    http.Response response;
    try {
      response = await request().timeout(timeout);
    } on TimeoutException {
      throw ApiException(ApiFailureKind.unreachable, 'The server did not answer in time.');
    } catch (_) {
      throw ApiException(ApiFailureKind.unreachable, 'The server cannot be reached.');
    }
    final decoded = _decode(response);
    if (response.statusCode == 426 && decoded is Map && decoded['code'] == 'CLIENT_VERSION_UNSUPPORTED') {
      onClientVersionUnsupported?.call();
    }
    if (response.statusCode >= 200 && response.statusCode < 300) {
      return decoded is Map ? decoded['data'] : decoded;
    }
    throw _failure(response.statusCode, decoded is Map ? decoded : const {});
  }

  /// JSON body, or null when it is empty or not JSON.
  static dynamic _decode(http.Response response) {
    if (response.body.isEmpty) return null;
    try {
      return jsonDecode(utf8.decode(response.bodyBytes));
    } catch (_) {
      return null;
    }
  }

  static ApiException _failure(int status, Map body) {
    final message = (body['error'] ?? body['detail'] ?? 'Request failed ($status).').toString();
    final code = body['code']?.toString();
    if (status >= 500) {
      // A gateway error may hide a committed write: the caller checks before retrying.
      return ApiException(ApiFailureKind.unreachable, message, status: status, code: code);
    }
    if (status == 401 || status == 403) {
      return ApiException(ApiFailureKind.unauthorized, message, status: status, code: code);
    }
    if (status == 402) {
      return ApiException(ApiFailureKind.notContracted, message, status: status, code: code);
    }
    final fields = (body['fields'] is List) ? (body['fields'] as List).map((f) => f.toString()).toList() : <String>[];
    return ApiException(ApiFailureKind.rejected, message, status: status, code: code, fields: fields);
  }
}
