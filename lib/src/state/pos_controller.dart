import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../platform/device_key.dart';
import '../security/seller_pin.dart';

import 'dart:ui' show Locale;

import 'package:flutter/foundation.dart';

import '../api/api_client.dart';
import '../api/pos_api.dart';
import '../core/ids.dart';
import '../core/models.dart';
import '../core/money.dart';
import '../offline/device_host.dart';
import '../offline/device_runtime.dart';
import '../offline/device_sync_api.dart' as device_api;
import '../offline/background_sync.dart';
import '../offline/p256.dart';
import '../offline/session_vault.dart';
import '../offline/sync_engine.dart';
import '../fiscal/fiscal_device.dart';
import '../platform/session.dart' show isWebPlatform;
import '../platform/brand_dom.dart';
import '../brand/brand.dart';
import '../version/app_build_info.dart';

enum ConnectionStatus { online, unreachable, unknown }

enum PosStage { activation, signIn, openSession, selling }

/// Single source of truth of the POS screen state. On the web nothing is persisted locally: the
/// cart lives in memory and only a server confirmation shows a sale as saved. An installed app
/// whose terminal is provisioned on this device works local-first ([DeviceRuntime]): sales and
/// cash events are stored on the device and synchronized, online or offline.
class PosController extends ChangeNotifier {
  PosController(this.api, {this.host, DateTime Function()? clock})
    : _clock = clock ?? DateTime.now,
      vault = host == null ? null : SessionVault(host.store, clock: clock) {
    api.client.onSessionExpired = _renewSession;
    identity = DeviceKey(host);
  }

  final DateTime Function() _clock;
  late final DeviceKey identity;
  List<Map<String, dynamic>> _onlineSellers = [];
  bool _retrySellers = false;
  Object? _sellerLoad;
  List<Map<String, dynamic>> get sellers {
    if (user == null || needsPin || stage == PosStage.signIn) return const [];
    if (host != null && (connection == ConnectionStatus.unreachable || api.client.bearerToken == null)) {
      return SellerPin(host!.store).sellers;
    }
    return _onlineSellers;
  }

  String? _saleSellerUuid;
  String? get saleSellerUuid => sellers.any((s) => s['SaleSellerUUID'] == _saleSellerUuid) ? _saleSellerUuid : null;
  set saleSellerUuid(String? value) {
    if (saleInDoubt) return;
    _saleSellerUuid = value;
    notifyListeners();
  }

  String profile = 'seller';
  Decimal sellerDiscount = Decimal.zero();
  Future<({String code, String pin})?> Function(String action)? supervisorPrompt;
  Future<String?> _authorize(String action, {bool local = false, String? reference}) async {
    final credentials = await supervisorPrompt?.call(action);
    if (credentials == null) throw StateError('Autorização cancelada.');
    if (local) {
      final row = SellerPin(host!.store).verify(credentials.code, credentials.pin, supervisor: true);
      device!.overrideSellerUuid = row['SaleSellerUUID'].toString();
      return null;
    }
    return api.supervisor(credentials.code, credentials.pin, action, reference: reference ?? session?.uuid);
  }

  Future<bool> _prepareOverride(String action, {bool local = false, String? reference}) async {
    try {
      _overrideToken = await _authorize(action, local: local, reference: reference);
      return true;
    } catch (e) {
      error = e.toString();
      notifyListeners();
      return false;
    }
  }

  String? _overrideToken;
  String? _takeOverride() {
    final token = _overrideToken;
    _overrideToken = null;
    return token;
  }

  bool get _ownsCash =>
      session?.operatorUuid != null && normalizeUuid(session!.operatorUuid!) == normalizeUuid(user?.uuid ?? '');

  Timer? _idleTimer;
  Duration idleTimeout = const Duration(minutes: 5);
  void activity() {
    _idleTimer?.cancel();
    if (user != null && !locked) _idleTimer = Timer(idleTimeout, lockNow);
  }

  Future<void> activate(String code, String name) async {
    await _run(() async {
      if (identity.row != null) {
        throw StateError('Este dispositivo já está ativado.');
      }
      await identity.generate();
      final normalized = code.trim().toUpperCase().replaceAll(RegExp('[^A-Z0-9]'), '');
      final timestamp = DateTime.now().toUtc().toIso8601String();
      final row = await api.client.post('pos/auth/terminal/activate', {
        'activationCode': normalized,
        'name': name.trim(),
        'platform': host?.platform ?? 'web',
        'publicKey': await identity.publicKey(),
        'timestamp': timestamp,
        'proof': await identity.sign('MNSCLOUD-POS-TERMINAL-ACTIVATE-V1\n$normalized\n$timestamp'),
        'appVersion': appBuildInfo.version,
      });
      await identity.saveRow((row as Map).cast<String, dynamic>());
      _bindDevice();
      stage = PosStage.signIn;
    });
  }

  void _bindDevice() {
    final row = identity.row!;
    api.client.environmentUuid = row['TenantUUID'].toString();
    api.client.commerceAccountUuid = row['CommerceAccountUUID'].toString();
    api.client.deviceRequestLock = identity.exclusive;
    api.client.deviceSigner = (method, uri, body) async {
      final counter = '${await identity.nextCounter()}';
      final timestamp = DateTime.now().toUtc().toIso8601String();
      return {
        'X-Device-Id': row['DeviceUUID'].toString(),
        'X-Device-Counter': counter,
        'X-Device-Timestamp': timestamp,
        'X-Device-Signature': await identity.sign(
          deviceSignatureMessage(
            method,
            deviceSignedPath(uri)!,
            timestamp,
            counter,
            sha256.convert(utf8.encode(body)).toString(),
          ),
        ),
      };
    };
  }

  /// Installed apps: the POS session kept in the encrypted store and the operator PIN that opens
  /// it again (null on the web).
  final SessionVault? vault;

  /// The app was reopened or stayed in the background: the operator PIN is asked before anything.
  bool locked = false;

  /// Signed in on an installed app without a PIN for this operator yet: asked once.
  bool needsPin = false;

  PosSessionGrant? _authenticatedGrant;
  DateTime? _backgroundAt;

  final PosApi api;

  /// Local store and secure storage of installed apps (null on the web).
  final DeviceHost? host;

  /// Local-first runtime of the provisioned terminal (null = online mode).
  DeviceRuntime? device;
  FiscalDevice? _fiscal;
  Timer? _syncTimer;
  String? syncMessage;

  /// NFC-e of the last sale on an installed device: 'online', 'contingency' (signed offline) or null.
  String? lastFiscalMode;
  Map<String, dynamic>? lastFiscalDocument;
  String? fiscalMessage;

  bool get deviceMode => device != null;
  bool get canOperate => user != null && !locked && !needsPin;

  /// Brand of the host (web only); null keeps the MNSCloud defaults.
  final ValueNotifier<Brand?> brand = ValueNotifier<Brand?>(null);

  /// Language chosen on the access screens; null follows the device. Kept in memory only: the web
  /// POS stores nothing in the browser.
  final ValueNotifier<Locale?> locale = ValueNotifier<Locale?>(null);

  /// Loads the POS brand of the domain (Settings › Themes). Never blocks or fails the POS.
  Future<void> loadBrand() async {
    if (!isWebPlatform) return;
    try {
      final loaded = Brand.fromContext(await api.client.get('public/theme/context', {'app': 'pos'}));
      if (loaded == null) return;
      final favicon = loaded.faviconUrl;
      if (favicon != null) applyFavicon(favicon);
      brand.value = loaded;
    } catch (_) {
      // No brand: the MNSCloud defaults stay.
    }
  }

  PosStage stage = PosStage.signIn;
  ConnectionStatus connection = ConnectionStatus.unknown;
  SignedInUser? user;
  List<TenantOption> tenants = const [];
  TenantOption? tenant;

  /// Accounts of the tenant the operator may sell for; [account] null = internal operation.
  List<CommerceAccountOption> accounts = const [];
  CommerceAccountOption? account;
  List<PosTerminal> terminals = const [];
  PosTerminal? terminal;
  CashSession? session;
  final List<CartLine> cart = [];
  final List<PaymentEntry> payments = [];

  /// Sale being submitted: same UUID and payload until the server confirms it.
  Map<String, dynamic>? pendingSale;
  String? _pendingOperator;
  PosSaleResult? lastSale;

  /// Session just closed on this screen, for the closing summary.
  CashSession? lastClosedSession;
  String? error;
  bool busy = false;

  Decimal get subtotal => cart.fold(Decimal.zero(), (sum, line) => sum + line.gross);
  Decimal get discount => cart.fold(Decimal.zero(), (sum, line) => sum + line.discount);
  Decimal get total => subtotal - discount;
  Decimal get paid => payments.fold(Decimal.zero(), (sum, p) => sum + p.amount);
  Decimal get cashPaid =>
      payments.where((p) => p.method == PaymentMethod.cash).fold(Decimal.zero(), (sum, p) => sum + p.amount);
  Decimal get remaining => (total - paid).max(Decimal.zero());
  Decimal get change => (paid - total).max(Decimal.zero()).min(cashPaid);

  Future<T?> _run<T>(Future<T> Function() work) async {
    busy = true;
    error = null;
    notifyListeners();
    try {
      final result = await work();
      connection = ConnectionStatus.online;
      return result;
    } on ApiException catch (e) {
      connection = e.kind == ApiFailureKind.unreachable ? ConnectionStatus.unreachable : ConnectionStatus.online;
      error = e.message;
      if (e.code == 'POS_SELLER_PIN_CHANGE_REQUIRED') {
        needsPin = true;
      }
      if (e.kind == ApiFailureKind.unauthorized && !needsPin && stage != PosStage.signIn) {
        stage = PosStage.signIn;
      }
      return null;
    } catch (e) {
      error = e.toString();
      return null;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Restores the activated device identity; seller access always starts locked.
  Future<void> restore() async {
    try {
      await identity.load();
      if (identity.row == null) {
        stage = PosStage.activation;
      } else {
        _bindDevice();
        stage = PosStage.signIn;
      }
    } catch (e) {
      error = e.toString();
      stage = PosStage.activation;
    }
    notifyListeners();
  }

  void lockNow() {
    if (user == null) return;
    _renewTimer?.cancel();
    _idleTimer?.cancel();
    api.client.bearerToken = null;
    api.client.refreshToken = null;
    user = null;
    locked = true;
    device?.overrideSellerUuid = null;
    _overrideToken = null;
    needsPin = false;
    _saleSellerUuid = null;
    _onlineSellers = [];
    _sellerLoad = null;
    _retrySellers = false;
    stage = PosStage.signIn;
    notifyListeners();
  }

  Future<void> changePin(String current, String next) async {
    await _run(() => api.changePin(current, next));
    if (error != null) return;
    needsPin = false;
    _scheduleRenewal(600);
    await _afterSignIn();
    activity();
  }

  /// App lifecycle (installed apps): back from the background after [idleTimeout] asks for the
  /// PIN; the background sync stays out while the app is in front.
  void backgrounded() {
    _backgroundAt = _clock();
    vault?.markBackground();
  }

  void resumed() {
    final since = _backgroundAt;
    _backgroundAt = null;
    if (since != null && _clock().difference(since) >= idleTimeout) {
      lockNow();
    }
    unawaited(_loadSellers());
    unawaited(syncNow());
  }

  Future<void> signIn(String code, String pin) async {
    try {
      busy = true;
      error = null;
      notifyListeners();
      final grant = await api.signIn(code, pin);
      if (pendingSale != null && _pendingOperator != null && grant.user.uuid != _pendingOperator) {
        api.client.bearerToken = null;
        throw ApiException(ApiFailureKind.rejected, 'A venda pendente deve ser retomada pelo vendedor original.');
      }
      locked = false;
      await _started(grant);
    } on ApiException catch (e) {
      if (e.kind == ApiFailureKind.unreachable && host != null) {
        try {
          final seller = SellerPin(host!.store).verify(code, pin);
          user = SignedInUser(uuid: seller['SaleSellerUUID'].toString(), name: seller['Name'].toString(), email: '');
          final raw = host!.store.meta('terminal');
          if (raw == null) {
            throw StateError('Sincronize este caixa antes de operar offline.');
          }
          terminal = PosTerminal.fromJson((jsonDecode(raw) as Map).cast<String, dynamic>());
          if (!await _attachDevice(terminal!)) {
            throw StateError('Dispositivo offline indisponível.');
          }
          connection = ConnectionStatus.unreachable;
          profile = seller['Profile'].toString();
          sellerDiscount = Decimal.parse(seller['MaxDiscountPercent']);
          session = device!.localSession();
          locked = false;
          stage = session == null ? PosStage.openSession : PosStage.selling;
          activity();
        } catch (failure) {
          error = failure.toString();
        }
      } else {
        error = e.message;
      }
    } catch (e) {
      error = e.toString();
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Timer? _renewTimer;
  Future<bool>? _renewing;

  Future<void> _started(
    PosSessionGrant grant, {
    String? environmentUuid,
    String? terminalUuid,
    String? accountUuid,
  }) async {
    _authenticatedGrant = grant;
    user = grant.user;
    profile = grant.profile;
    sellerDiscount = Decimal.parse(grant.maxDiscountPercent);
    _onlineSellers = [];
    _sellerLoad = null;
    _saleSellerUuid = null;
    _retrySellers = true;
    needsPin = grant.pinMustChange;
    await _remember(grant);
    if (needsPin) {
      notifyListeners();
      return;
    }
    _scheduleRenewal(grant.expiresIn);
    await _afterSignIn(
      environmentUuid: grant.environmentUuid ?? environmentUuid,
      terminalUuid: grant.terminalUuid ?? terminalUuid,
      accountUuid: grant.commerceAccountUuid ?? accountUuid,
    );
    activity();
  }

  /// Installed apps keep the rotated refresh token and who signed in, in the encrypted store.
  Future<void> _remember(PosSessionGrant grant) async {
    final v = vault;
    if (v == null || api.client.isWebClient) return;
    final token = grant.refreshToken ?? api.client.refreshToken;
    if (token != null) await host!.writeSecret('seller_refresh', token);
    v.saveUser(uuid: grant.user.uuid, name: grant.user.name, email: grant.user.email);
    v.saveApiBase(api.client.baseUrl);
  }

  /// Renews the POS session. Installed apps read the refresh token from the store under the sync
  /// lease (the background sync may have rotated it) and store the new one at once.
  Future<PosSessionGrant> _rotate() async {
    final v = vault;
    if (v == null || api.client.isWebClient) return api.refresh(apply: false);
    return identity
        .exclusive(() async {
          api.client.refreshToken = await host!.readSecret('seller_refresh');
          return api.refresh(apply: false);
        })
        .then((value) => value as PosSessionGrant);
  }

  /// Renews the access token one minute before it expires, so requests rarely meet a 401.
  void _scheduleRenewal(int expiresIn) {
    _renewTimer?.cancel();
    final seconds = expiresIn > 120 ? expiresIn - 60 : 60;
    _renewTimer = Timer(Duration(seconds: seconds), () => unawaited(_renewSession()));
  }

  /// One renewal at a time. False when the POS session is over (sign in again) or the server
  /// cannot be reached (tried again shortly).
  Future<bool> _renewSession() => _renewing ??= _renew().whenComplete(() => _renewing = null);

  Future<bool> _renew() async {
    if (host == null || api.client.isWebClient) return _renewUnderLease();
    try {
      return await identity.exclusive(_renewUnderLease) as bool;
    } on ApiException catch (e) {
      if (e.kind != ApiFailureKind.unreachable) rethrow;
      _scheduleRenewal(90);
      return false;
    }
  }

  Future<bool> _renewUnderLease() async {
    if (user == null) return false;
    final authenticatedUser = user;
    final authenticatedGrant = _authenticatedGrant;
    try {
      final grant = await _rotate();
      if (!identical(user, authenticatedUser) ||
          normalizeUuid(grant.user.uuid) != normalizeUuid(authenticatedUser!.uuid) ||
          (authenticatedGrant != null &&
              (grant.sessionUuid != authenticatedGrant.sessionUuid ||
                  grant.environmentUuid != authenticatedGrant.environmentUuid ||
                  grant.terminalUuid != authenticatedGrant.terminalUuid ||
                  grant.commerceAccountUuid != authenticatedGrant.commerceAccountUuid))) {
        lockNow();
        return false;
      }
      if (locked || user == null) {
        api.client.bearerToken = null;
        api.client.refreshToken = null;
        return false;
      }
      api.client.bearerToken = grant.accessToken;
      api.client.refreshToken = grant.refreshToken;
      user = grant.user;
      needsPin = grant.pinMustChange;
      await _remember(grant);
      if (needsPin) {
        notifyListeners();
        return false;
      }
      connection = ConnectionStatus.online;
      _scheduleRenewal(grant.expiresIn);
      return true;
    } on ApiException catch (e) {
      if (e.kind == ApiFailureKind.unreachable) {
        _scheduleRenewal(90);
        return false;
      }
      if (saleInDoubt) {
        // Keep the screen: the operator signs in again and the same sale is checked or resent.
        error = 'Your POS session ended. Sign in again to confirm the sale in progress.';
        notifyListeners();
        return false;
      }
      _endSession(message: 'Your POS session ended. Sign in again.');
      return false;
    }
  }

  Future<void> _afterSignIn({String? environmentUuid, String? terminalUuid, String? accountUuid}) async {
    final row = identity.row;
    if (row == null) return;
    _bindDevice();
    final authenticatedUser = user;
    await _loadSellers();
    if (!identical(user, authenticatedUser) || locked) return;
    final fresh = await _run(() => api.terminal(row['TerminalUUID'].toString()));
    if (fresh != null) await selectTerminal(fresh);
  }

  /// Attribution is optional: failures must not alter register/session state.
  /// Retry only on the next sale or resume, with one request per sign-in at a time.
  Future<void> _loadSellers() async {
    if (!_retrySellers ||
        _sellerLoad != null ||
        _disposed ||
        user == null ||
        locked ||
        needsPin ||
        api.client.bearerToken == null) {
      return;
    }
    final request = Object();
    _sellerLoad = request;
    try {
      final available = await api.sellers();
      if (!identical(_sellerLoad, request) || _disposed || user == null || locked || needsPin) return;
      _onlineSellers = available;
      _retrySellers = false;
      notifyListeners();
    } catch (_) {
      // Keep the picker hidden and the operator as default until a later retry.
    } finally {
      if (identical(_sellerLoad, request)) _sellerLoad = null;
    }
  }

  Future<void> selectTerminal(PosTerminal value) async {
    final fresh = await _run(() => api.terminal(value.uuid));
    if (fresh == null) return;
    terminal = fresh;
    if (await _attachDevice(fresh)) {
      session = device!.localSession();
      stage = session == null ? PosStage.openSession : PosStage.selling;
      notifyListeners();
      unawaited(syncNow());
      return;
    }
    if (fresh.openSessionUuid != null) {
      session = await _run(() => api.session(fresh.openSessionUuid!));
      stage = session?.isOpen == true ? PosStage.selling : PosStage.openSession;
    } else {
      stage = PosStage.openSession;
    }
    notifyListeners();
  }

  /// Ends the POS session only: the server revokes it and drops its refresh cookie, and
  /// everything kept in memory (user, tenant, register, cart) is dropped. The App session of the
  /// same browser stays signed in. The cash session stays open on the server for the next
  /// operator. Refused while a sale submit is in doubt, so a sale is never lost. Local state is
  /// cleared even when the server cannot be reached.
  Future<bool> signOut() async {
    if (saleInDoubt) {
      error = 'A sale is still being confirmed. Wait for it before signing out.';
      notifyListeners();
      return false;
    }
    busy = true;
    notifyListeners();
    String? failure;
    try {
      await api.signOut();
    } on ApiException catch (e) {
      // An expired session is already signed out on the server.
      if (e.kind != ApiFailureKind.unauthorized) failure = e.message;
    }
    _endSession(
      message: failure == null
          ? null
          : 'Signed out on this screen, but the server session could not be ended: $failure',
    );
    return true;
  }

  void _endSession({String? message}) {
    _idleTimer?.cancel();
    _renewTimer?.cancel();
    _renewTimer = null;
    _detachDevice();
    // The stored session and the PIN go; pending sales, the device key and its grant stay.
    vault?.clear();
    if (host != null) unawaited(host!.writeSecret('seller_refresh', null));
    locked = false;
    needsPin = false;
    api.client.bearerToken = null;
    api.client.refreshToken = null;
    api.client.environmentUuid = identity.row?['TenantUUID']?.toString();
    api.client.commerceAccountUuid = identity.row?['CommerceAccountUUID']?.toString();
    user = null;
    _onlineSellers = [];
    _sellerLoad = null;
    _retrySellers = false;
    _saleSellerUuid = null;
    tenants = const [];
    tenant = null;
    accounts = const [];
    account = null;

    terminals = const [];
    terminal = null;
    session = null;
    lastSale = null;
    lastClosedSession = null;
    cart.clear();
    payments.clear();
    pendingSale = null;
    _pendingOperator = null;
    busy = false;
    error = message;
    stage = PosStage.signIn;
    notifyListeners();
  }

  void backToTerminals() => lockNow();

  Future<void> openSession(Decimal openingAmount) async {
    if (!canOperate) return;
    final t = terminal;
    if (t == null) return;
    if (profile == 'seller') {
      error = 'Abertura exige caixa ou supervisor.';
      notifyListeners();
      return;
    }
    if (deviceMode) {
      _local(() {
        session = device!.openSession(user!.uuid, openingAmount);
        stage = PosStage.selling;
      });
      return;
    }
    final key = 'open:${uuidV4()}';
    final opened = await _run(() => api.openSession(t.uuid, openingAmount.toString(), key));
    if (opened == null) return;
    session = opened;
    stage = PosStage.selling;
    notifyListeners();
  }

  Future<void> refreshSession() async {
    final s = session;
    if (s == null) return;
    if (deviceMode) {
      session = device!.localSession();
      notifyListeners();
      return;
    }
    final fresh = await _run(() => api.session(s.uuid));
    if (fresh != null) session = fresh;
    notifyListeners();
  }

  /// Supply or withdrawal; true when it was stored.
  Future<bool> cashMovement(String kind, Decimal amount, String? notes) async {
    try {
      if (!canOperate) return false;
      final s = session;
      if (s == null) return false;
      if (!_ownsCash && profile != 'supervisor' && !await _prepareOverride('movement', local: deviceMode)) {
        return false;
      }
      if (deviceMode) {
        return _local(() => session = device!.cashMovement(user!.uuid, s.uuid, kind, amount, notes));
      }
      final key = '$kind:${uuidV4()}';
      final fresh = await _run(
        () => api.cashMovement(s.uuid, kind, amount.toString(), notes, key, overrideToken: _takeOverride()),
      );
      if (fresh != null) session = fresh;
      notifyListeners();
      return fresh != null;
    } finally {
      _overrideToken = null;
      device?.overrideSellerUuid = null;
    }
  }

  /// Sales of the open session (online), so any of them can be canceled, not only the last one.
  Future<List<PosSaleResult>> sessionSales() async {
    final s = session;
    if (s == null || deviceMode) return const [];
    return await _run(() => api.sessionSales(s.uuid)) ?? const [];
  }

  Future<bool> closeSession(Decimal counted, String? notes) async {
    try {
      if (!canOperate) return false;
      final s = session;
      if (s == null) return false;
      if (!_ownsCash && profile != 'supervisor' && !await _prepareOverride('close', local: deviceMode)) {
        return false;
      }
      if (deviceMode) {
        final ok = _local(() => device!.closeSession(user!.uuid, s.uuid, counted, notes));
        if (!ok) return false;
        lastClosedSession = CashSession(
          uuid: s.uuid,
          status: 'closed',
          openedAt: s.openedAt,
          openingAmount: s.openingAmount,
          expectedCash: s.expectedCash,
          saleCount: s.saleCount,
          saleTotal: s.saleTotal,
          pendingPayments: s.pendingPayments,
          totalsByMethod: s.totalsByMethod,
          countedCash: counted,
        );
        session = null;
        stage = PosStage.openSession;
        clearSale();
        notifyListeners();
        return true;
      }
      final closed = await _run(
        () => api.closeSession(s.uuid, counted.toString(), notes, overrideToken: _takeOverride()),
      );
      if (closed == null) return false;
      lastClosedSession = closed;
      session = closed;
      stage = PosStage.openSession;
      clearSale();
      notifyListeners();
      return true;
    } finally {
      _overrideToken = null;
      device?.overrideSellerUuid = null;
    }
  }

  Future<List<CatalogItem>> search(String text) async {
    final t = terminal;
    if (t == null || text.trim().isEmpty) return const [];
    if (deviceMode) return device!.search(text);
    return await _run(() => api.catalog(t.uuid, search: text.trim())) ?? const [];
  }

  /// Scanner input: adds the item of the code; packaging codes add their quantity.
  Future<bool> scan(String code) async {
    final t = terminal;
    if (t == null || code.trim().isEmpty) return false;
    if (deviceMode) {
      final local = device!.scan(code);
      if (local == null) {
        error = 'No item uses this code.';
        notifyListeners();
        return false;
      }
      addItem(local.item, local.quantity);
      return true;
    }
    final found = await _run(() => api.catalog(t.uuid, barcode: code.trim(), limit: 1));
    if (found == null || found.isEmpty) {
      error ??= 'No item uses this code.';
      notifyListeners();
      return false;
    }
    addItem(found.first);
    return true;
  }

  void addItem(CatalogItem item, [Decimal? qty]) {
    if (saleInDoubt) return;
    final amount = qty ?? Decimal.fromInt(1, 6);
    final existing = cart.where((l) => l.item.uuid == item.uuid && l.discount.isZero);
    if (existing.isNotEmpty) {
      existing.first.quantity = existing.first.quantity + amount;
    } else {
      cart.add(CartLine(item: item, quantity: amount));
    }
    payments.clear();
    notifyListeners();
  }

  void setQuantity(CartLine line, Decimal value) {
    if (saleInDoubt) return;
    if (value <= Decimal.zero(6)) {
      cart.remove(line);
    } else {
      line.quantity = value;
    }
    payments.clear();
    notifyListeners();
  }

  /// Largest discount the terminal allows on this line.
  Decimal discountLimit(CartLine line) =>
      line.gross.percent((terminal?.maxDiscountPercent ?? Decimal.zero()).min(sellerDiscount));

  /// Applies a line discount within the terminal limit (the server checks it again).
  String? setDiscount(CartLine line, Decimal value) {
    if (saleInDoubt) return 'A sale is waiting for the server confirmation.';
    if (value.isNegative || value > line.gross) return 'Desconto inválido.';
    line.discount = value;
    payments.clear();
    notifyListeners();
    return null;
  }

  void removeLine(CartLine line) {
    if (saleInDoubt) return;
    cart.remove(line);
    payments.clear();
    notifyListeners();
  }

  void addPayment(PaymentEntry entry) {
    if (saleInDoubt) return;
    payments.add(entry);
    notifyListeners();
  }

  void removePayment(PaymentEntry entry) {
    if (saleInDoubt) return;
    payments.remove(entry);
    notifyListeners();
  }

  /// A submitted sale whose answer was lost: the cart is frozen until the server tells whether it
  /// was stored, so the retry can never become a second, different sale.
  bool get saleInDoubt => pendingSale != null;

  /// A sale is being built or confirmed: the web cart lives in memory only, so nothing may reload now.
  bool get saleInProgress => cart.isNotEmpty || payments.isNotEmpty || pendingSale != null;

  bool get canFinish => cart.isNotEmpty && total.isPositive && paid >= total && change <= cashPaid;

  Map<String, dynamic> _buildPayload() => {
    'saleUUID': uuidV4(),
    'terminalUUID': terminal!.uuid,
    'sessionUUID': session!.uuid,
    'origin': 'web',
    if (saleSellerUuid != null) 'sellerUUID': saleSellerUuid,
    'contractVersion': 1,
    'occurredAt': DateTime.now().toUtc().toIso8601String(),
    'items': [
      for (final line in cart)
        {
          'productUUID': line.item.uuid,
          'quantity': line.quantity.toString(),
          'unitPrice': line.item.price.toString(),
          'discount': line.discount.toString(),
        },
    ],
    'payments': [for (final p in payments) p.toJson()],
    'change': change.toString(),
  };

  /// Finishes the sale. Shows success only after the server stored it; on an unknown outcome the
  /// cart is kept with the same sale identity so a retry can never create a second sale.
  Future<PosSaleResult?> finish() async {
    try {
      if (!canOperate) return null;
      if (!canFinish || terminal == null || session == null) return null;
      if (cart.any((line) => line.discount > discountLimit(line)) &&
          !await _prepareOverride('discount', local: deviceMode)) {
        return null;
      }
      if (deviceMode) return _finishOnDevice();
      _pendingOperator ??= user?.uuid;
      pendingSale ??= _buildPayload();
      final outcome = await _run(() => api.submitSale(pendingSale!, overrideToken: _takeOverride()));
      if (outcome == null) {
        // Business rejection: nothing was saved; a corrected sale gets a new identity.
        if (connection != ConnectionStatus.unreachable) pendingSale = null;
        return null;
      }
      if (outcome.pending) {
        connection = ConnectionStatus.unreachable;
        error =
            'The sale was not confirmed by the server. Check the connection and try again: '
            'it will not be duplicated.';
        notifyListeners();
        return null;
      }
      lastSale = outcome.sale;
      clearSale();
      await refreshSession();
      return lastSale;
    } finally {
      _overrideToken = null;
      device?.overrideSellerUuid = null;
    }
  }

  /// Gives up a sale whose outcome stayed unknown only after the server confirmed it does not exist.
  Future<bool> discardSaleInDoubt() async {
    final pending = pendingSale;
    if (pending == null) return true;
    final existing = await _run(() => api.sale(pending['saleUUID'] as String));
    if (connection == ConnectionStatus.unreachable) return false;
    if (existing != null) {
      lastSale = existing;
      clearSale();
      await refreshSession();
      return true;
    }
    pendingSale = null;
    _pendingOperator = null;
    notifyListeners();
    return true;
  }

  void clearSale() {
    unawaited(_loadSellers());
    _saleSellerUuid = null;
    cart.clear();
    payments.clear();
    pendingSale = null;
    _pendingOperator = null;
    notifyListeners();
  }

  Future<PosSaleResult?> cancelSale(String saleUuid, String reason) async {
    try {
      if (!canOperate) return null;
      if (profile != 'supervisor' && !await _prepareOverride('cancel', reference: saleUuid)) {
        return null;
      }
      final result = await _run(() => api.cancelSale(saleUuid, reason, overrideToken: _takeOverride()));
      if (result != null) {
        lastSale = result;
        await refreshSession();
      }
      return result;
    } finally {
      _overrideToken = null;
      device?.overrideSellerUuid = null;
    }
  }

  Future<Map<String, dynamic>?> pixCharge(String paymentUuid) async =>
      canOperate ? _run(() => api.pixCharge(paymentUuid)) : null;

  Future<Map<String, dynamic>?> paymentStatus(String paymentUuid) => _run(() => api.payment(paymentUuid));

  Future<PosSaleResult?> confirmCard(String paymentUuid, String nsu, String? code) async {
    if (!canOperate) return null;
    final result = await _run(() => api.confirmCard(paymentUuid, nsu, code));
    if (result != null) lastSale = result;
    return result;
  }

  void dismissError() {
    error = null;
    notifyListeners();
  }

  // ---------- Installed device (local-first)

  /// Runs a local write; a storage failure (disk full, I/O) shows an error and nothing as saved.
  bool _local(void Function() work) {
    error = null;
    try {
      work();
      notifyListeners();
      unawaited(syncNow());
      return true;
    } on OfflineLimitException catch (e) {
      error = e.message;
    } catch (e) {
      error = 'This device could not store the operation ($e). Nothing was saved.';
    } finally {
      device?.overrideSellerUuid = null;
    }
    notifyListeners();
    return false;
  }

  PosSaleResult? _finishOnDevice() {
    final base = _buildPayload()..remove('origin');
    final totalNow = total;
    final changeNow = change;
    final cashNet = cashPaid - changeNow;
    final cartCopy = List<CartLine>.of(cart);
    final paymentsCopy = List<PaymentEntry>.of(payments);
    Map<String, dynamic>? stored;
    final ok = _local(() => stored = device!.recordSale(user!.uuid, base, totalNow, cashNet, cart));
    if (!ok || stored == null) return null;
    lastSale = PosSaleResult(
      uuid: stored!['saleUUID'] as String,
      number: '',
      total: totalNow,
      change: changeNow,
      commercialState: 'confirmed',
      paymentState: payments.every((p) => p.declaredState == 'confirmed' || p.declaredState == 'authorized')
          ? 'confirmed'
          : 'pending',
      fiscalState: 'none',
      syncState: 'pending',
      payments: [for (final p in payments) p.toJson()],
    );
    clearSale();
    session = device!.localSession();
    lastFiscalMode = null;
    lastFiscalDocument = null;
    fiscalMessage = null;
    notifyListeners();
    final operationUuid = device!.lastSaleOperationUuid;
    if (_fiscal?.enabled == true && operationUuid != null) {
      unawaited(_fiscalAfterSale(stored!, cartCopy, paymentsCopy, changeNow.toString(), operationUuid));
    }
    return lastSale;
  }

  /// NFC-e of a device sale: online when the server already has the sale, otherwise signed on the
  /// device in offline contingency (queued after the sale; the server transmits it later).
  Future<void> _fiscalAfterSale(
    Map<String, dynamic> sale,
    List<CartLine> cart,
    List<PaymentEntry> paid,
    String change,
    String saleOperation,
  ) async {
    final d = device;
    final operator = user?.uuid;
    final f = _fiscal;
    if (d == null || f == null || operator == null) return;
    await syncNow();
    final status = d.store.operationStatus(saleOperation);
    if (status == 'done' || status == 'conflict') {
      try {
        await api.client.post('fiscal/pos-sales/${sale['saleUUID']}/nfce', const {});
        lastFiscalMode = 'online';
        fiscalMessage = 'NFC-e sent to the tax authority.';
        notifyListeners();
        return;
      } on ApiException catch (e) {
        if (e.kind != ApiFailureKind.unreachable) {
          fiscalMessage = e.message;
          notifyListeners();
          return;
        }
      }
    }
    try {
      lastFiscalDocument = await f.emitContingency(
        sale: sale,
        cart: cart,
        payments: paid,
        change: change,
        operatorUuid: operator,
        saleOperationUuid: saleOperation,
        grantUuid: d.grant?.uuid,
      );
      lastFiscalMode = 'contingency';
      fiscalMessage = 'NFC-e issued in offline contingency; it is sent as soon as the connection returns.';
    } catch (error) {
      fiscalMessage = 'NFC-e not issued: $error';
    }
    notifyListeners();
    unawaited(syncNow());
  }

  /// Attaches the local runtime when this installation is provisioned for [t].
  Future<bool> _attachDevice(PosTerminal t) async {
    final h = host;
    if (h == null || !t.offlineEnabled) return false;
    final raw = h.store.meta('device');
    if (raw == null) return false;
    final row = (jsonDecode(raw) as Map).cast<String, dynamic>();
    if (normalizeUuid(row['PosTerminalPtmUUID'].toString()) != t.uuid) {
      return false;
    }
    final key = await h.loadKey();
    if (key == null) return false;
    _startDevice(h, key, normalizeUuid(row['SdvUUID'].toString()), t.uuid);
    return true;
  }

  void _startDevice(DeviceHost h, P256Key key, String deviceUuid, String terminalUuid) {
    // Device requests (here and in the background sync) go to the device's tenant.
    final environment = api.client.environmentUuid;
    if (environment != null && h.store.meta('device_environment') == null) {
      h.store.setMeta('device_environment', environment);
    }
    final transport = device_api.DeviceSyncApi(api.client, h.store, key, deviceUuid, appVersion: appBuildInfo.version);
    _fiscal = FiscalDevice(h.store, h, transport);
    device = DeviceRuntime(
      store: h.store,
      engine: SyncEngine(h.store, transport),
      deviceUuid: deviceUuid,
      terminalUuid: terminalUuid,
    );
    _syncTimer?.cancel();
    _syncTimer = Timer.periodic(const Duration(seconds: 30), (_) => syncNow());
    unawaited(scheduleBackgroundSync());
  }

  void _detachDevice() {
    _syncTimer?.cancel();
    _syncTimer = null;
    device = null;
    _fiscal = null;
  }

  /// Pushes pending operations and refreshes the catalog; failures leave everything stored.
  Future<void> syncNow() async {
    final d = device;
    if (d == null) return;
    final v = vault;
    if (v == null) return _sync(d);
    if (_backgroundAt == null) v.markForeground();
    // One sync at a time with the background task: it holds the lease, this tick is skipped.
    try {
      await identity.exclusive(() => _sync(d));
    } on ApiException catch (e) {
      if (e.kind != ApiFailureKind.unreachable) rethrow;
    }
  }

  Future<void> _sync(DeviceRuntime d) async {
    try {
      final report = await d.engine.sync();
      connection = report.reachable ? ConnectionStatus.online : ConnectionStatus.unreachable;
      syncMessage = null;
      // Offline NFC-e configuration: at most every 10 minutes while reachable.
      final last = DateTime.tryParse(d.store.meta('fiscal_refreshed_at') ?? '');
      if (report.reachable && _fiscal != null && (last == null || DateTime.now().difference(last).inMinutes >= 10)) {
        try {
          await _fiscal!.refresh();
          d.store.setMeta('fiscal_refreshed_at', DateTime.now().toIso8601String());
        } catch (_) {
          // Not enabled or not configured yet: sales go on; the NFC-e is issued online.
        }
      }
    } on ApiException catch (e) {
      if (e.code == 'DEVICE_SUSPENDED' || e.code == 'DEVICE_REVOKED') {
        // No more offline sales under a grant of a blocked device.
        d.store.setMeta('grant', null);
        syncMessage = 'This device was blocked by the server (${e.code}). Ask the manager to provision it again.';
      } else if (e.code == 'COMMERCE_ACCOUNT_FORBIDDEN') {
        // Shop suspended or access removed: pending operations stay (the push drains them), no
        // new offline sales.
        d.store.setMeta('grant', null);
        syncMessage = 'This shop is unavailable. Pending sales stay on the device and are sent when it is released.';
      } else {
        syncMessage = e.message;
      }
    } catch (e) {
      syncMessage = e.toString();
    }
    notifyListeners();
  }

  bool _disposed = false;

  /// A sync or renewal that finishes after the screen is gone changes nothing on it.
  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _syncTimer?.cancel();
    _renewTimer?.cancel();
    _idleTimer?.cancel();
    super.dispose();
  }
}
