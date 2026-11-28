import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:parkshare_backend/config/config.dart';

/// A sanitised Razorpay failure.
///
/// SECURITY: [userMessage] is safe to surface to a client. Raw Razorpay error
/// bodies are never propagated (they can echo request data), and the key
/// secret / webhook secret are never included in any string this class builds.
class RazorpayException implements Exception {
  /// HTTP status from Razorpay, or 0 for a transport/parse failure.
  final int statusCode;

  /// Razorpay error code (e.g. `BAD_REQUEST_ERROR`), when present.
  final String? code;

  /// Safe, generic message for the API layer.
  final String userMessage;

  /// Razorpay `error.reason` (machine code such as
  /// `linked_account_id_does_not_exist`), when present. Never user data.
  final String? reason;

  /// Razorpay `error.field` (request field name such as `ifsc_code`), when
  /// present. A field NAME, never the submitted value.
  final String? field;

  /// ParkShare classification of the provider description (see
  /// [RazorpayErrorHint]). The raw description itself is never kept because it
  /// can echo request values.
  final String? hint;

  RazorpayException(
    this.statusCode,
    this.userMessage, {
    this.code,
    this.reason,
    this.field,
    this.hint,
  });

  /// True for a transport-level failure where the request MAY have reached
  /// Razorpay (timeout / dropped connection). Callers must reconcile before
  /// retrying a non-idempotent create.
  bool get isUncertain =>
      statusCode == 0 && (code == 'TIMEOUT' || code == 'CONNECTION_ERROR');

  /// True for a provider-side or transport failure worth retrying later.
  bool get isTransient => isUncertain || statusCode >= 500 || statusCode == 429;

  @override
  String toString() =>
      'RazorpayException($statusCode, ${code ?? '-'}, ${reason ?? '-'}, '
      '${hint ?? '-'})';
}

/// Stable classifications of Razorpay error descriptions.
///
/// Razorpay documents several onboarding errors only by their description
/// text. ParkShare maps the known ones to a short code so it can show the
/// owner a precise, curated action without ever storing or forwarding the raw
/// provider text.
class RazorpayErrorHint {
  RazorpayErrorHint._();
  static const String emailExists = 'EMAIL_ALREADY_EXISTS';
  static const String invalidIfsc = 'INVALID_IFSC';
  static const String invalidName = 'INVALID_NAME';
  static const String accountNumberLength = 'ACCOUNT_NUMBER_LENGTH';
  static const String beneficiaryNameMismatch = 'BENEFICIARY_NAME_MISMATCH';
  static const String stakeholderLimit = 'STAKEHOLDER_ALREADY_EXISTS';
  static const String linkedAccountMissing = 'LINKED_ACCOUNT_NOT_FOUND';
  static const String formLocked = 'FORM_LOCKED_FOR_REVIEW';
  static const String routeNotEnabled = 'ROUTE_NOT_ENABLED';
  static const String invalidPan = 'INVALID_PAN';
  static const String invalidPhone = 'INVALID_PHONE';
  static const String invalidAddress = 'INVALID_ADDRESS';
  static const String insufficientBalance = 'INSUFFICIENT_BALANCE';
  static const String transferExceedsCaptured = 'TRANSFER_EXCEEDS_CAPTURED';
  static const String transferBelowMinimum = 'TRANSFER_BELOW_MINIMUM';
  static const String refundInitiated = 'PAYMENT_REFUND_INITIATED';
  static const String authentication = 'AUTHENTICATION_FAILED';
  static const String invalidRequest = 'INVALID_REQUEST';

  /// Classifies a provider [description] (+ optional [field]/[reason]).
  /// Pure and public so the mapping is unit-tested.
  static String? classify({
    required int status,
    String? description,
    String? field,
    String? reason,
  }) {
    final d = (description ?? '').toLowerCase();
    final f = (field ?? '').toLowerCase();
    final r = (reason ?? '').toLowerCase();
    if (status == 401) return authentication;
    if (r == 'linked_account_id_does_not_exist' ||
        d.contains('linked account does not exist')) {
      return linkedAccountMissing;
    }
    if (d.contains('requested url was not found')) return routeNotEnabled;
    if (d.contains('email already exists') ||
        (d.contains('already exists') && f.contains('email'))) {
      return emailExists;
    }
    if (d.contains('stakeholders cannot be more than one')) {
      return stakeholderLimit;
    }
    if (d.contains('locked for editing') ||
        r == 'field_locked' ||
        r.contains('locked')) {
      return formLocked;
    }
    if (d.contains('beneficiary name does not match')) {
      return beneficiaryNameMismatch;
    }
    if (d.contains('invalid ifsc') || f.contains('ifsc')) return invalidIfsc;
    if (d.contains('account number must be between') ||
        f.contains('account_number')) {
      return accountNumberLength;
    }
    if (d.contains('insufficient balance')) return insufficientBalance;
    if (d.contains('greater than the captured amount')) {
      return transferExceedsCaptured;
    }
    if (d.contains('must be at least 100')) return transferBelowMinimum;
    if (d.contains('refund')) return refundInitiated;
    if (f.contains('pan') || d.contains(' pan')) return invalidPan;
    if (f.contains('phone') || d.contains('phone')) return invalidPhone;
    if (f.contains('street') ||
        f.contains('postal_code') ||
        f.contains('state') ||
        f.contains('city') ||
        f.contains('address')) {
      return invalidAddress;
    }
    if (d.contains('name may only contain') ||
        d.contains('valid name') ||
        f.contains('legal_business_name') ||
        f.contains('contact_name') ||
        f == 'name') {
      return invalidName;
    }
    if (status == 400) return invalidRequest;
    return null;
  }
}

/// A created Razorpay order (only the fields the backend needs).
class RazorpayOrder {
  final String id;
  final int amountPaise;
  final String currency;
  final String receipt;
  final String status;

  const RazorpayOrder({
    required this.id,
    required this.amountPaise,
    required this.currency,
    required this.receipt,
    required this.status,
  });

  factory RazorpayOrder.fromJson(Map<String, dynamic> json) => RazorpayOrder(
    id: json['id']?.toString() ?? '',
    amountPaise: (json['amount'] as num?)?.toInt() ?? 0,
    currency: json['currency']?.toString() ?? 'INR',
    receipt: json['receipt']?.toString() ?? '',
    status: json['status']?.toString() ?? '',
  );
}

/// Thin, focused Razorpay REST client.
///
/// Responsibilities: Basic-Auth calls to the Razorpay API (create order, fetch
/// payment, create Route transfer), plus the two HMAC verifications. It knows
/// nothing about ParkShare's booking state machine, which is why it stays
/// testable without a database.
class RazorpayService {
  RazorpayService({HttpClient? httpClient})
    : _httpClient = httpClient ?? HttpClient() {
    _httpClient.connectionTimeout = _timeout;
  }

  final HttpClient _httpClient;

  static const String _apiBase = 'https://api.razorpay.com/v1';
  static const Duration _timeout = Duration(seconds: 20);

  bool get isConfigured => Config.razorpayConfigured;

  /// `Authorization: Basic base64(key_id:key_secret)`.
  ///
  /// The header value is built here and never logged.
  String get _basicAuthHeader {
    final raw = '${Config.razorpayKeyId}:${Config.razorpayKeySecret}';
    return 'Basic ${base64.encode(utf8.encode(raw))}';
  }

  // ---------------------------------------------------------------------
  // Orders / payments / transfers
  // ---------------------------------------------------------------------

  /// Creates an order. [amountPaise] is the authoritative integer amount.
  Future<RazorpayOrder> createOrder({
    required int amountPaise,
    required String receipt,
    Map<String, String> notes = const {},
  }) async {
    _requireConfigured();
    final json = await _post('/orders', {
      'amount': amountPaise,
      'currency': 'INR',
      'receipt': receipt,
      // Auto-capture so no separate capture call is needed; the webhook then
      // reports `payment.captured`.
      'payment_capture': 1,
      'notes': notes,
    });
    return RazorpayOrder.fromJson(json);
  }

  /// `GET /v1/orders/{id}/payments` — every payment attempt on an order.
  /// Used before creating a NEW order for a booking, so a late capture on an
  /// older order is reconciled instead of charging the customer twice.
  Future<List<Map<String, dynamic>>> fetchOrderPayments(String orderId) async {
    _requireConfigured();
    if (orderId.trim().isEmpty) {
      throw RazorpayException(0, 'Order id is required.');
    }
    final json = await _get('/orders/$orderId/payments');
    return collectionItems(json);
  }

  /// Fetches a payment (used for reconciliation / diagnostics).
  Future<Map<String, dynamic>> fetchPayment(String paymentId) async {
    _requireConfigured();
    return _get('/payments/$paymentId');
  }

  /// Creates a Route transfer of [amountPaise] to [linkedAccountId].
  ///
  /// Only ever called when `RAZORPAY_ROUTE_ENABLED` is true AND the linked
  /// account comes from the database. Never accepts a client-supplied account.
  Future<Map<String, dynamic>> createTransfer({
    required String razorpayPaymentId,
    required int amountPaise,
    required String linkedAccountId,
    Map<String, String> notes = const {},
  }) async {
    _requireConfigured();
    return _post('/payments/$razorpayPaymentId/transfers', {
      'transfers': [
        {
          'account': linkedAccountId,
          'amount': amountPaise,
          'currency': 'INR',
          'notes': notes,
        },
      ],
    });
  }

  /// Creates a Razorpay Route Linked Account.
  ///
  /// Razorpay's documented flow is multi-step: create account, create
  /// stakeholder, request Route product configuration, then update that
  /// product with settlement bank details. Bank details do NOT belong in the
  /// initial /v2/accounts payload.
  ///
  /// [details] must contain the required `email`, `phone`,
  /// `legal_business_name`, `business_type`, and `profile` fields. The caller
  /// must validate the values against Razorpay's current business-type,
  /// category and subcategory lists before calling this method.
  Future<Map<String, dynamic>> createLinkedAccount({
    required Map<String, dynamic> details,
  }) async {
    _requireConfigured();
    final email = details['email']?.toString().trim() ?? '';
    final phone = details['phone']?.toString().trim() ?? '';
    final legalName = details['legal_business_name']?.toString().trim() ?? '';
    final businessType = details['business_type']?.toString().trim() ?? '';
    final profile = details['profile'];
    if (email.isEmpty ||
        phone.isEmpty ||
        legalName.length < 4 ||
        businessType.isEmpty ||
        profile is! Map<String, dynamic>) {
      throw RazorpayException(
        0,
        'Required owner business details are missing.',
        code: 'INVALID_LINKED_ACCOUNT_DETAILS',
      );
    }
    if (details['type'] != 'route') {
      throw RazorpayException(
        0,
        'Invalid linked account type.',
        code: 'INVALID_LINKED_ACCOUNT_TYPE',
      );
    }
    return _postV2('/accounts', details);
  }

  /// Creates the single stakeholder required for a Route linked account.
  /// PAN and residential address must be supplied only after owner consent.
  Future<Map<String, dynamic>> createStakeholder({
    required String linkedAccountId,
    required Map<String, dynamic> details,
  }) async {
    _requireConfigured();
    if (linkedAccountId.trim().isEmpty ||
        (details['name']?.toString().trim().isEmpty ?? true) ||
        (details['email']?.toString().trim().isEmpty ?? true)) {
      throw RazorpayException(
        0,
        'Required stakeholder details are missing.',
        code: 'INVALID_STAKEHOLDER_DETAILS',
      );
    }
    return _postV2('/accounts/$linkedAccountId/stakeholders', details);
  }

  /// Requests the Route product configuration. `tncAccepted` must come from
  /// an explicit, recorded acceptance of Razorpay's Route terms by the owner;
  /// it must never be hard-coded to true.
  Future<Map<String, dynamic>> requestRouteProductConfiguration({
    required String linkedAccountId,
    required bool tncAccepted,
  }) async {
    _requireConfigured();
    if (linkedAccountId.trim().isEmpty || !tncAccepted) {
      throw RazorpayException(
        0,
        'The owner must accept Razorpay Route terms before continuing.',
        code: 'ROUTE_TNC_NOT_ACCEPTED',
      );
    }
    return _postV2('/accounts/$linkedAccountId/products', {
      'product_name': 'route',
      'tnc_accepted': true,
    });
  }

  /// Submits the owner's bank settlement destination to the Route product.
  /// This is a separate step after account, stakeholder and product creation.
  ///
  /// `PATCH /v2/accounts/{account_id}/products/{product_id}` with
  /// `settlements` + `tnc_accepted` (both documented by Razorpay). The bank
  /// details are sent ONLY here — never in the `/v2/accounts` payload.
  Future<Map<String, dynamic>> updateRouteSettlementDetails({
    required String linkedAccountId,
    required String productId,
    required String accountNumber,
    required String ifscCode,
    required String beneficiaryName,
    bool tncAccepted = false,
  }) async {
    _requireConfigured();
    if (linkedAccountId.trim().isEmpty ||
        productId.trim().isEmpty ||
        accountNumber.trim().isEmpty ||
        ifscCode.trim().isEmpty ||
        beneficiaryName.trim().isEmpty) {
      throw RazorpayException(
        0,
        'Required bank settlement details are missing.',
        code: 'INVALID_SETTLEMENT_DETAILS',
      );
    }
    if (!tncAccepted) {
      throw RazorpayException(
        0,
        'The owner must accept Razorpay Route terms before continuing.',
        code: 'ROUTE_TNC_NOT_ACCEPTED',
      );
    }
    return _patchV2('/accounts/$linkedAccountId/products/$productId', {
      'settlements': {
        'account_number': accountNumber,
        'ifsc_code': ifscCode,
        'beneficiary_name': beneficiaryName,
      },
      'tnc_accepted': true,
    });
  }

  /// `PATCH /v2/accounts/{account_id}` — Razorpay allows every field except
  /// `business_type` and `email` to be changed after creation.
  Future<Map<String, dynamic>> updateLinkedAccount({
    required String linkedAccountId,
    required Map<String, dynamic> details,
  }) async {
    _requireConfigured();
    if (linkedAccountId.trim().isEmpty) {
      throw RazorpayException(0, 'Linked account id is required.');
    }
    final body = Map<String, dynamic>.of(details)
      ..remove('email')
      ..remove('business_type')
      ..remove('type')
      ..remove('reference_id');
    return _patchV2('/accounts/$linkedAccountId', body);
  }

  /// `GET /v2/accounts/{account_id}/stakeholders` — used to recover a
  /// stakeholder created by a request whose response was lost (timeout), so a
  /// retry never tries to create a second one (Route allows only one).
  Future<List<Map<String, dynamic>>> fetchStakeholders(
    String linkedAccountId,
  ) async {
    _requireConfigured();
    if (linkedAccountId.trim().isEmpty) {
      throw RazorpayException(0, 'Linked account id is required.');
    }
    final json = await _getV2('/accounts/$linkedAccountId/stakeholders');
    return collectionItems(json);
  }

  /// `PATCH /v2/accounts/{account_id}/stakeholders/{stakeholder_id}`.
  Future<Map<String, dynamic>> updateStakeholder({
    required String linkedAccountId,
    required String stakeholderId,
    required Map<String, dynamic> details,
  }) async {
    _requireConfigured();
    if (linkedAccountId.trim().isEmpty || stakeholderId.trim().isEmpty) {
      throw RazorpayException(0, 'Stakeholder id is required.');
    }
    return _patchV2(
      '/accounts/$linkedAccountId/stakeholders/$stakeholderId',
      details,
    );
  }

  /// `GET /v1/transfers/{id}` — authoritative transfer state.
  Future<Map<String, dynamic>> fetchTransfer(String transferId) async {
    _requireConfigured();
    if (transferId.trim().isEmpty) {
      throw RazorpayException(0, 'Transfer id is required.');
    }
    return _get('/transfers/$transferId');
  }

  /// `GET /v1/payments/{id}/transfers` — every transfer already created from a
  /// payment. Used before (re)creating a transfer so a lost response can never
  /// lead to a duplicate payout.
  Future<List<Map<String, dynamic>>> fetchPaymentTransfers(
    String razorpayPaymentId,
  ) async {
    _requireConfigured();
    if (razorpayPaymentId.trim().isEmpty) {
      throw RazorpayException(0, 'Payment id is required.');
    }
    final json = await _get('/payments/$razorpayPaymentId/transfers');
    return collectionItems(json);
  }

  /// Items of a Razorpay collection (`{entity: collection, items: [...]}`).
  /// Also accepts the legacy `transfers` key and a bare list (wrapped by
  /// [_send] as `data`). Pure; unit-tested.
  static List<Map<String, dynamic>> collectionItems(Map<String, dynamic> json) {
    final raw = json['items'] ?? json['transfers'] ?? json['data'];
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item is Map) item.cast<String, dynamic>(),
    ];
  }

  /// Fetches the provider's current linked-account status.
  Future<Map<String, dynamic>> fetchLinkedAccount(
    String linkedAccountId,
  ) async {
    _requireConfigured();
    if (linkedAccountId.trim().isEmpty) {
      throw RazorpayException(0, 'Linked account id is required.');
    }
    return _getV2('/accounts/$linkedAccountId');
  }

  /// Fetches the provider's current Route product activation/requirements.
  Future<Map<String, dynamic>> fetchRouteProductConfiguration({
    required String linkedAccountId,
    required String productId,
  }) async {
    _requireConfigured();
    if (linkedAccountId.trim().isEmpty || productId.trim().isEmpty) {
      throw RazorpayException(
        0,
        'Linked account and product ids are required.',
      );
    }
    return _getV2('/accounts/$linkedAccountId/products/$productId');
  }

  // ---------------------------------------------------------------------
  // Signature verification (pure functions, unit-testable)
  // ---------------------------------------------------------------------

  /// Razorpay Orders checkout signature:
  ///   HMAC_SHA256(`<order_id>|<payment_id>`, key_secret), hex.
  ///
  /// [secret] is passed explicitly so tests can use a fixed secret. In
  /// production the caller passes [Config.razorpayKeySecret].
  static bool verifyCheckoutSignature({
    required String orderId,
    required String paymentId,
    required String signature,
    required String secret,
  }) {
    if (orderId.isEmpty || paymentId.isEmpty || signature.isEmpty) {
      return false;
    }
    return _hmacHexMatches(
      message: '$orderId|$paymentId',
      signatureHex: signature,
      secret: secret,
    );
  }

  /// Razorpay webhook signature: HMAC_SHA256(rawBody, webhook_secret), hex,
  /// compared against the `X-Razorpay-Signature` header.
  static bool verifyWebhookSignature({
    required String rawBody,
    required String signature,
    required String secret,
  }) {
    if (rawBody.isEmpty || signature.isEmpty || secret.isEmpty) return false;
    return _hmacHexMatches(
      message: rawBody,
      signatureHex: signature,
      secret: secret,
    );
  }

  /// True when `HMAC_SHA256(message, secret)` (hex) equals [signatureHex].
  ///
  /// Uses a constant-time comparison so a caller cannot learn the correct
  /// signature byte-by-byte from response timing.
  static bool _hmacHexMatches({
    required String message,
    required String signatureHex,
    required String secret,
  }) {
    if (secret.isEmpty) return false;
    final mac = Hmac(sha256, utf8.encode(secret));
    final expected = mac.convert(utf8.encode(message)).bytes;
    final provided = _hexToBytes(signatureHex);
    return constantTimeEquals(expected, provided);
  }

  /// Length-safe constant-time byte comparison.
  static bool constantTimeEquals(List<int> a, List<int> b) {
    // Compare a fixed number of bytes so the loop count does not depend on the
    // length mismatch; a differing length still fails.
    final maxLen = a.length > b.length ? a.length : b.length;
    var diff = a.length ^ b.length;
    for (var i = 0; i < maxLen; i++) {
      final av = i < a.length ? a[i] : 0;
      final bv = i < b.length ? b[i] : 0;
      diff |= av ^ bv;
    }
    return diff == 0;
  }

  /// Decodes a lowercase/uppercase hex string. Returns an empty list when the
  /// input is not valid hex, which then fails the comparison.
  static Uint8List _hexToBytes(String hex) {
    final clean = hex.trim();
    if (clean.isEmpty || clean.length.isOdd) return Uint8List(0);
    final out = Uint8List(clean.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      final byte = int.tryParse(clean.substring(i * 2, i * 2 + 2), radix: 16);
      if (byte == null) return Uint8List(0);
      out[i] = byte;
    }
    return out;
  }

  // ---------------------------------------------------------------------
  // Transport
  // ---------------------------------------------------------------------

  void _requireConfigured() {
    if (!isConfigured) {
      throw RazorpayException(
        0,
        'Online payment is not configured on the server yet.',
        code: 'NOT_CONFIGURED',
      );
    }
  }

  Future<Map<String, dynamic>> _get(String path) => _send('GET', path, null);

  Future<Map<String, dynamic>> _post(String path, Map<String, dynamic> body) =>
      _send('POST', path, body);

  Future<Map<String, dynamic>> _getV2(String path) =>
      _send('GET', 'https://api.razorpay.com/v2$path', null);

  Future<Map<String, dynamic>> _postV2(
    String path,
    Map<String, dynamic> body,
  ) => _send('POST', 'https://api.razorpay.com/v2$path', body);

  Future<Map<String, dynamic>> _patchV2(
    String path,
    Map<String, dynamic> body,
  ) => _send('PATCH', 'https://api.razorpay.com/v2$path', body);

  Future<Map<String, dynamic>> _send(
    String method,
    String path,
    Map<String, dynamic>? body,
  ) async {
    final uri = Uri.parse(
      path.startsWith('https://') ? path : '$_apiBase$path',
    );
    try {
      final request = await _httpClient.openUrl(method, uri).timeout(_timeout);
      request.headers.set(HttpHeaders.authorizationHeader, _basicAuthHeader);
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (body != null) {
        final bytes = utf8.encode(jsonEncode(body));
        request.headers.contentType = ContentType.json;
        request.contentLength = bytes.length;
        request.add(bytes);
      }
      final response = await request.close().timeout(_timeout);
      final responseBody = await response
          .transform(utf8.decoder)
          .join()
          .timeout(_timeout);

      if (response.statusCode >= 200 && response.statusCode < 300) {
        final decoded = jsonDecode(responseBody);
        if (decoded is Map<String, dynamic>) return decoded;
        if (decoded is List) {
          return {'data': decoded};
        }
        throw RazorpayException(
          response.statusCode,
          'Unexpected response from the payment gateway.',
        );
      }
      throw _mapError(response.statusCode, responseBody);
    } on RazorpayException {
      rethrow;
    } on TimeoutException {
      throw RazorpayException(
        0,
        'The payment gateway took too long to respond. Please try again.',
        code: 'TIMEOUT',
      );
    } on SocketException {
      throw RazorpayException(
        0,
        'Could not reach the payment gateway. Please try again.',
        code: 'CONNECTION_ERROR',
      );
    } on FormatException {
      throw RazorpayException(
        0,
        'The payment gateway returned an unreadable response.',
        code: 'MALFORMED_RESPONSE',
      );
    } catch (_) {
      throw RazorpayException(
        0,
        'The payment gateway request failed. Please try again.',
        code: 'UNKNOWN',
      );
    }
  }

  /// Maps a Razorpay 4xx/5xx to a safe [RazorpayException].
  ///
  /// Only generic wording and the non-sensitive error code are kept; the raw
  /// description is dropped so it can never reach the client or the logs.
  RazorpayException _mapError(int status, String body) {
    String? code;
    String? reason;
    String? field;
    String? description;
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        final error = decoded['error'];
        if (error is Map<String, dynamic>) {
          code = error['code']?.toString();
          reason = _shortToken(error['reason']);
          field = _shortToken(error['field']);
          // Read ONLY to classify; never stored, logged or returned.
          description = error['description']?.toString();
        }
      }
    } catch (_) {
      // Non-JSON error body: keep the generic message.
    }
    final message = status >= 500
        ? 'The payment gateway is temporarily unavailable. Please try again.'
        : 'The payment gateway rejected the request. Please try again.';
    return RazorpayException(
      status,
      message,
      code: code,
      reason: reason,
      field: field,
      hint: RazorpayErrorHint.classify(
        status: status,
        description: description,
        field: field,
        reason: reason,
      ),
    );
  }

  /// Keeps a provider token only when it looks like a machine identifier
  /// (snake_case / dotted field path), so a value can never leak through it.
  static String? _shortToken(Object? value) {
    final s = value?.toString().trim() ?? '';
    if (s.isEmpty || s.length > 80) return null;
    if (!RegExp(r'^[A-Za-z0-9_.\[\]]+$').hasMatch(s)) return null;
    return s;
  }
}
