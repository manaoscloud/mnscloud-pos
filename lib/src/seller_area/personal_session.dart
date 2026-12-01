import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../api/api_client.dart';
import '../api/pos_api.dart';
import '../core/ids.dart';
import '../offline/device_host.dart';

/// Independent from the terminal client: never binds a device, register or offline vault.
class PersonalSession extends ChangeNotifier {
  PersonalSession(this.client, {this.host}) {
    client.onSessionExpired = refresh;
  }
  final ApiClient client;
  final DeviceHost? host;
  Map<String, dynamic>? state;
  bool _disposed = false;
  Future<bool>? _refreshing;
  bool get mustChange =>
      state?['PasswordMustChange'] == true ||
      '${state?['PasswordMustChange']}' == '1';
  String get _secretKey =>
      'seller_personal_refresh_${Uri.encodeComponent(client.baseUrl)}';

  static bool validPassword(String current, String next) =>
      next != current &&
      next.runes.length >= 10 &&
      utf8.encode(next).length <= 72;

  Future<void> signIn(String code, String password) async {
    if (!client.isWebClient && host == null) {
      throw StateError('Secure storage unavailable');
    }
    final normalized = code.toUpperCase().split(RegExp(r'[\s-]+')).join();
    await _apply(
      await client.post('pos/auth/seller/personal/signin', {
        'loginCode': normalized,
        'password': password,
        'clientKind': client.isWebClient ? 'web' : 'native',
      }),
    );
  }

  Future<void> _apply(dynamic data) async {
    if (_disposed) return;
    final next = Map<String, dynamic>.from(data['session'] as Map);
    if (next['Kind'] != 'personal' ||
        next['DeviceUUID'] != null ||
        next['TerminalUUID'] != null) {
      throw StateError('Invalid personal session');
    }
    final previous = state;
    if (previous != null) {
      for (final key in [
        'SaleSellerUUID',
        'TenantUUID',
        'CommerceAccountUUID',
        'SessionUUID',
      ]) {
        if (normalizeUuid('${previous[key]}') !=
            normalizeUuid('${next[key]}')) {
          throw StateError('Personal session identity changed');
        }
      }
    }
    final grant = PosSessionGrant.fromData(data);
    if (grant.accessToken.isEmpty) throw StateError('Invalid personal session');
    if (!client.isWebClient) {
      await host?.writeSecret(_secretKey, grant.refreshToken);
      if (_disposed) return;
      client.refreshToken = grant.refreshToken;
    } else {
      client.refreshToken = null;
    }
    client.bearerToken = grant.accessToken;
    state = next;
    if (!_disposed) notifyListeners();
  }

  Future<bool> refresh() =>
      _refreshing ??= _refresh().whenComplete(() => _refreshing = null);
  Future<bool> _refresh() async {
    try {
      final token = client.isWebClient
          ? null
          : client.refreshToken ?? await host?.readSecret(_secretKey);
      if (!client.isWebClient && token == null) return false;
      await _apply(
        await client.post('pos/auth/seller/personal/refresh', {
          if (!client.isWebClient && token != null) 'refreshToken': token,
        }),
      );
      return true;
    } catch (_) {
      await clear();
      return false;
    }
  }

  Future<void> password(String current, String next) async {
    if (!validPassword(current, next)) {
      throw const FormatException(
        'Use a different password, 10 characters minimum and 72 UTF-8 bytes maximum.',
      );
    }
    await client.post('pos/auth/seller/personal/password', {
      'currentPassword': current,
      'newPassword': next,
    });
    await clear(); // API revokes this session after changing its password.
  }

  Future<void> signOut() async {
    // Keep the screen open on failure so the user can retry server revocation.
    try {
      await client.post('pos/auth/seller/personal/signout', const {});
    } on ApiException catch (error) {
      if (error.status != 401) rethrow;
    }
    await clear();
  }

  Future<void> clear() async {
    client.bearerToken = null;
    client.refreshToken = null;
    state = null;
    try {
      if (!client.isWebClient) await host?.writeSecret(_secretKey, null);
    } finally {
      if (!_disposed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    client.onSessionExpired = null;
    client.bearerToken = null;
    client.refreshToken = null;
    super.dispose();
  }
}
