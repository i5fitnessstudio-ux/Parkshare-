import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:parkshare_backend/config/config.dart';
import 'package:parkshare_backend/database/db.dart';
import 'package:parkshare_backend/middleware/middleware.dart';
import 'package:parkshare_backend/services/parking_service.dart';
import 'package:parkshare_backend/services/payout_details_cipher.dart';
import 'package:parkshare_backend/services/razorpay_service.dart';
import 'package:postgres/postgres.dart';

/// The owner-facing onboarding states (the Flutter app renders exactly these).
///
/// Every value except [notStarted] and [pending] is derived ONLY from a
/// Razorpay response or a Razorpay error. ParkShare never sets [verified] on
/// its own: see [RouteStatusMapper.derive].
class RouteOnboardingStatus {
  RouteOnboardingStatus._();
  static const String notStarted = 'NOT_STARTED';
  static const String pending = 'PENDING';
  static const String underReview = 'UNDER_REVIEW';
  static const String actionRequired = 'ACTION_REQUIRED';
  static const String verified = 'VERIFIED';
  static const String rejected = 'REJECTED';
  static const String failed = 'FAILED';

  static const Set<String> all = {
    notStarted,
    pending,
    underReview,
    actionRequired,
    verified,
    rejected,
    failed,
  };
}

/// How a step failure should be treated.
class RouteErrorKind {
  RouteErrorKind._();

  /// The owner must change something they submitted.
  static const String ownerAction = 'OWNER_ACTION';

  /// Razorpay is reviewing; edits are locked until the review finishes.
  static const String locked = 'LOCKED';

  /// Network / 5xx / timeout: safe to retry later.
  static const String transient = 'TRANSIENT';

  /// ParkShare / merchant configuration problem (not the owner's fault).
  static const String platform = 'PLATFORM';

  /// A previous create MAY have succeeded at Razorpay but its id is unknown;
  /// an administrator must attach it (never guessed).
  static const String recovery = 'RECOVERY';
}

/// Result of [RouteStatusMapper.derive].
class RouteDerivedState {
  final String status;
  final bool settlementEnabled;
  const RouteDerivedState(this.status, this.settlementEnabled);

  @override
  String toString() => 'RouteDerivedState($status, $settlementEnabled)';
}

/// Pure mapping from Razorpay's raw states to the ParkShare UI states.
///
/// Public and side-effect free so every rule is unit-tested.
class RouteStatusMapper {
  RouteStatusMapper._();

  /// Razorpay Route product `activation_status` values (documented):
  /// requested, needs_clarification, under_review, activated, suspended.
  static const String productActivated = 'activated';

  static RouteDerivedState derive({
    required bool hasLinkedAccount,
    required bool hasStakeholder,
    required bool hasProduct,
    required bool settlementSubmitted,
    String? accountStatus,
    String? productStatus,
    List<Map<String, dynamic>> requirements = const [],
    String? lastErrorKind,
  }) {
    final acc = (accountStatus ?? '').trim().toLowerCase();
    final prod = (productStatus ?? '').trim().toLowerCase();

    // 1. Provider says no: never pay out.
    if (acc == 'suspended' ||
        acc == 'rejected' ||
        prod == 'suspended' ||
        prod == 'rejected') {
      return const RouteDerivedState(RouteOnboardingStatus.rejected, false);
    }

    // 2. Provider confirms activation AND every step ParkShare needs exists.
    final fullyProvisioned =
        hasLinkedAccount && hasStakeholder && hasProduct && settlementSubmitted;
    if (prod == productActivated && fullyProvisioned) {
      return const RouteDerivedState(RouteOnboardingStatus.verified, true);
    }

    // 3. Something the owner (or support) must fix.
    if (lastErrorKind == RouteErrorKind.ownerAction ||
        lastErrorKind == RouteErrorKind.recovery) {
      return const RouteDerivedState(
        RouteOnboardingStatus.actionRequired,
        false,
      );
    }
    final openRequirements =
        settlementSubmitted && requirements.any(_isOpenRequirement);
    if (prod == 'needs_clarification' ||
        acc == 'needs_clarification' ||
        openRequirements) {
      return const RouteDerivedState(
        RouteOnboardingStatus.actionRequired,
        false,
      );
    }

    // 4. Under provider review.
    if (prod == 'under_review' ||
        acc == 'under_review' ||
        lastErrorKind == RouteErrorKind.locked) {
      return const RouteDerivedState(RouteOnboardingStatus.underReview, false);
    }

    // 5. A step failed for a reason that is not the owner's to fix.
    if (lastErrorKind == RouteErrorKind.transient ||
        lastErrorKind == RouteErrorKind.platform) {
      return const RouteDerivedState(RouteOnboardingStatus.failed, false);
    }

    return const RouteDerivedState(RouteOnboardingStatus.pending, false);
  }

  static bool _isOpenRequirement(Map<String, dynamic> r) {
    final status = (r['status']?.toString() ?? 'required').toLowerCase();
    return status == 'required' || status.isEmpty;
  }

  /// Error kind for a provider failure at an onboarding step.
  static String errorKind(RazorpayException e) {
    if (e.isTransient) return RouteErrorKind.transient;
    switch (e.hint) {
      case RazorpayErrorHint.formLocked:
        return RouteErrorKind.locked;
      case RazorpayErrorHint.routeNotEnabled:
      case RazorpayErrorHint.authentication:
      case RazorpayErrorHint.linkedAccountMissing:
        return RouteErrorKind.platform;
      case RazorpayErrorHint.emailExists:
      case RazorpayErrorHint.invalidIfsc:
      case RazorpayErrorHint.invalidName:
      case RazorpayErrorHint.accountNumberLength:
      case RazorpayErrorHint.beneficiaryNameMismatch:
      case RazorpayErrorHint.invalidPan:
      case RazorpayErrorHint.invalidPhone:
      case RazorpayErrorHint.invalidAddress:
      case RazorpayErrorHint.invalidRequest:
        return RouteErrorKind.ownerAction;
    }
    if (e.statusCode == 0) return RouteErrorKind.platform;
    if (e.statusCode >= 400 && e.statusCode < 500) {
      return RouteErrorKind.ownerAction;
    }
    return RouteErrorKind.transient;
  }

  /// Curated, owner-safe message for a provider failure. Never includes the
  /// raw provider text or any submitted value.
  static String errorMessage(RazorpayException e, {required String step}) {
    if (e.isUncertain) {
      return 'Razorpay did not respond in time. Your details are saved; tap '
          'Retry to continue verification.';
    }
    if (e.isTransient) {
      return 'Razorpay is temporarily unavailable. Your details are saved; '
          'please retry in a few minutes.';
    }
    switch (e.hint) {
      case RazorpayErrorHint.emailExists:
        return 'This email is already registered with another Razorpay '
            'Linked Account. Use a different business email and resubmit, '
            'or contact ParkShare support.';
      case RazorpayErrorHint.invalidIfsc:
        return 'Razorpay rejected the IFSC code. Check it and resubmit.';
      case RazorpayErrorHint.accountNumberLength:
        return 'Razorpay rejected the bank account number. Check it and '
            'resubmit.';
      case RazorpayErrorHint.beneficiaryNameMismatch:
        return 'The bank account holder name does not match the name '
            'registered with the bank. Enter the exact name and resubmit.';
      case RazorpayErrorHint.invalidName:
        return 'Razorpay rejected the name. Use letters, digits and spaces '
            'only, exactly as on your PAN / bank records.';
      case RazorpayErrorHint.invalidPan:
        return 'Razorpay rejected the PAN. Check the PAN and the name as '
            'printed on it, then resubmit.';
      case RazorpayErrorHint.invalidPhone:
        return 'Razorpay rejected the mobile number. Check it and resubmit.';
      case RazorpayErrorHint.invalidAddress:
        final where = _fieldHint(e.field);
        return 'Razorpay rejected an address${where.isEmpty ? '' : ' ($where)'}. '
            'Check street, city, state and PIN code, then resubmit.';
      case RazorpayErrorHint.formLocked:
        return 'Razorpay is reviewing your account. Changes can be made after '
            'the review completes.';
      case RazorpayErrorHint.routeNotEnabled:
      case RazorpayErrorHint.authentication:
        return 'ParkShare is completing its payment-provider setup. Your '
            'details are saved and verification will continue automatically.';
      case RazorpayErrorHint.linkedAccountMissing:
        return 'Your Razorpay account record needs attention from ParkShare '
            'support. Your details are saved.';
    }
    return 'Razorpay could not accept the $step details. Review your details '
        'and resubmit, or contact ParkShare support.';
  }

  /// Human hint for a Razorpay field NAME (never a value), e.g.
  /// `profile.addresses.registered.postal_code` -> `registered PIN code`.
  static String _fieldHint(String? field) {
    final f = _safeToken(field ?? '').toLowerCase();
    if (f.isEmpty) return '';
    final section = f.contains('registered')
        ? 'registered '
        : f.contains('operation')
        ? 'operating '
        : f.contains('residential')
        ? 'residential '
        : '';
    final last = f.split('.').last;
    final label = switch (last) {
      'postal_code' => 'PIN code',
      'street1' || 'street2' || 'street' => 'street',
      'city' => 'city',
      'state' => 'state',
      'country' => 'country',
      _ => last.replaceAll('_', ' '),
    };
    return '$section$label';
  }

  /// Owner-safe message for one Razorpay requirement.
  static Map<String, String> requirementView(Map<String, dynamic> r) {
    final field = _safeToken(r['field_reference']?.toString() ?? '');
    final reason = _safeToken(r['reason_code']?.toString() ?? '');
    final f = field.toLowerCase();
    String message;
    if (reason == 'document_missing') {
      message = 'Razorpay needs a supporting document'
          '${field.isEmpty ? '' : ' for ${_label(f)}'}. ParkShare support will '
          'contact you to collect it.';
    } else if (f.startsWith('settlements.') ||
        f.contains('bank') ||
        f.contains('ifsc') ||
        f.contains('account_number') ||
        f.contains('beneficiary')) {
      message = 'Update your bank details (${_label(f)}) and resubmit.';
    } else if (f.contains('pan')) {
      message = 'Update your PAN details and resubmit.';
    } else if (f.contains('address') ||
        f.contains('street') ||
        f.contains('postal')) {
      message = 'Update your address details and resubmit.';
    } else if (f.isEmpty) {
      message = 'Razorpay needs more information. ParkShare support will '
          'contact you.';
    } else {
      message = 'Razorpay needs ${_label(f)} to be updated. Review your '
          'details and resubmit.';
    }
    return {'field': field, 'reasonCode': reason, 'message': message};
  }

  static String _label(String field) {
    final last = field.split('.').last.replaceAll('_', ' ').trim();
    return last.isEmpty ? 'a field' : last;
  }

  static String _safeToken(String s) =>
      RegExp(r'^[A-Za-z0-9_.\[\]]{1,80}$').hasMatch(s) ? s : '';
}

/// Builds the Razorpay request bodies from the owner's decrypted setup.
///
/// Pure (no I/O) so the field mapping is unit-tested against the documented
/// Razorpay contract (`/v2/accounts`, stakeholders, product settlements).
class RoutePayloadBuilder {
  RoutePayloadBuilder._();

  /// Razorpay Route `business_type` values (integration guide).
  static const Set<String> razorpayBusinessTypes = {
    'llp',
    'ngo',
    'other',
    'individual',
    'partnership',
    'proprietorship',
    'public_limited',
    'private_limited',
    'trust',
    'society',
    'not_yet_registered',
    'educational_institutes',
  };

  /// 4th PAN character allowed by Razorpay for `legal_info.pan` (business).
  static const String businessPanEntityChars = 'CHFATBJGL';

  /// Personal PAN (4th character `P`) required for `kyc.pan` (stakeholder).
  static final RegExp personalPan = RegExp(r'^[A-Z]{3}P[A-Z]\d{4}[A-Z]$');

  static final RegExp anyPan = RegExp(r'^[A-Z]{5}\d{4}[A-Z]$');

  static bool isBusinessPan(String pan) =>
      anyPan.hasMatch(pan) && businessPanEntityChars.contains(pan[3]);

  /// Razorpay allows only letters, digits and spaces in
  /// `legal_business_name` (4-200 chars).
  static String sanitizeName(String value, {int max = 200}) {
    final cleaned = value
        .replaceAll(RegExp(r'[^A-Za-z0-9 ]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return cleaned.length > max ? cleaned.substring(0, max).trim() : cleaned;
  }

  static String _cut(String value, int max) =>
      value.length > max ? value.substring(0, max).trim() : value;

  /// Razorpay's Indian state table (full names). Owners type states in many
  /// ways ("Tamilnadu", "TN", "tamil nadu"); they are normalised to this
  /// table so the Linked Account address is accepted.
  static const Map<String, String> _stateCodes = {
    'AN': 'ANDAMAN AND NICOBAR ISLANDS',
    'AP': 'ANDHRA PRADESH',
    'AR': 'ARUNACHAL PRADESH',
    'AS': 'ASSAM',
    'BR': 'BIHAR',
    'CH': 'CHANDIGARH',
    'CT': 'CHHATTISGARH',
    'CG': 'CHHATTISGARH',
    'DN': 'DADRA AND NAGAR HAVELI',
    'DD': 'DAMAN AND DIU',
    'DL': 'DELHI',
    'GA': 'GOA',
    'GJ': 'GUJARAT',
    'HR': 'HARYANA',
    'HP': 'HIMACHAL PRADESH',
    'JK': 'JAMMU AND KASHMIR',
    'JH': 'JHARKHAND',
    'KA': 'KARNATAKA',
    'KL': 'KERALA',
    'LA': 'LADAKH',
    'LD': 'LAKSHADWEEP',
    'MP': 'MADHYA PRADESH',
    'MH': 'MAHARASHTRA',
    'MN': 'MANIPUR',
    'ML': 'MEGHALAYA',
    'MZ': 'MIZORAM',
    'NL': 'NAGALAND',
    'OR': 'ODISHA',
    'OD': 'ODISHA',
    'PY': 'PUDUCHERRY',
    'PB': 'PUNJAB',
    'RJ': 'RAJASTHAN',
    'SK': 'SIKKIM',
    'TN': 'TAMIL NADU',
    'TG': 'TELANGANA',
    'TS': 'TELANGANA',
    'TR': 'TRIPURA',
    'UP': 'UTTAR PRADESH',
    'UT': 'UTTARAKHAND',
    'UK': 'UTTARAKHAND',
    'WB': 'WEST BENGAL',
  };

  /// Common alternative spellings -> Razorpay table name.
  static const Map<String, String> _stateAliases = {
    'ORISSA': 'ODISHA',
    'PONDICHERRY': 'PUDUCHERRY',
    'NEWDELHI': 'DELHI',
    'NCTOFDELHI': 'DELHI',
    'UTTARANCHAL': 'UTTARAKHAND',
    'JAMMUKASHMIR': 'JAMMU AND KASHMIR',
    'ANDAMANNICOBAR': 'ANDAMAN AND NICOBAR ISLANDS',
    'ANDAMANANDNICOBAR': 'ANDAMAN AND NICOBAR ISLANDS',
  };

  /// Normalises a typed state to Razorpay's state table. Pure; unit-tested.
  static String normalizeState(String value) {
    final upper = value.trim().toUpperCase().replaceAll('&', ' AND ');
    final compact = upper.replaceAll(RegExp(r'[^A-Z]'), '');
    if (compact.isEmpty) return '';
    if (_stateCodes.containsKey(compact)) return _stateCodes[compact]!;
    if (_stateAliases.containsKey(compact)) return _stateAliases[compact]!;
    for (final name in _stateCodes.values) {
      if (name.replaceAll(' ', '') == compact) return name;
    }
    return _cut(upper.replaceAll(RegExp(r'\s+'), ' '), 32);
  }

  static String _state(String value) => normalizeState(value);

  /// Linked Account address. Razorpay types `postal_code` here as an
  /// INTEGER (exactly 6 digits), unlike the stakeholder address (string).
  static Map<String, dynamic> businessAddress(Map<String, String> a) {
    final pin = (a['pinCode'] ?? '').trim();
    return {
      'street1': _cut(a['line1'] ?? '', 100),
      if ((a['line2'] ?? '').isNotEmpty) 'street2': _cut(a['line2']!, 100),
      'city': _cut(a['city'] ?? '', 100),
      'state': _state(a['state'] ?? ''),
      'postal_code': int.tryParse(pin) ?? pin,
      'country': 'IN',
    };
  }

  static Map<String, dynamic> linkedAccount({
    required String email,
    required String phone,
    required String legalBusinessName,
    required String businessType,
    required String contactName,
    required Map<String, String> registeredAddress,
    required Map<String, String> operatingAddress,
    String businessPan = '',
  }) {
    return {
      'email': email,
      'phone': phone,
      'type': 'route',
      'legal_business_name': sanitizeName(legalBusinessName),
      'business_type': businessType,
      'contact_name': _cut(sanitizeName(contactName, max: 255), 255),
      'profile': {
        'category': Config.razorpayRouteBusinessCategory,
        'subcategory': Config.razorpayRouteBusinessSubcategory,
        'business_model': Config.razorpayRouteBusinessModel,
        'addresses': {
          'registered': businessAddress(registeredAddress),
          'operation': businessAddress(operatingAddress),
        },
      },
      if (isBusinessPan(businessPan)) 'legal_info': {'pan': businessPan},
    };
  }

  static Map<String, dynamic> stakeholder({
    required String name,
    required String email,
    required String phone,
    required String personalPan,
    required Map<String, String> residentialAddress,
  }) {
    final street = [
      residentialAddress['line1'] ?? '',
      residentialAddress['line2'] ?? '',
    ].where((s) => s.trim().isNotEmpty).join(', ');
    final phoneInt = int.tryParse(phone);
    return {
      'name': _cut(name.trim(), 255),
      'email': email,
      if (phoneInt != null) 'phone': {'primary': phoneInt},
      'addresses': {
        'residential': {
          'street': _cut(street, 255),
          'city': _cut(residentialAddress['city'] ?? '', 32),
          'state': _state(residentialAddress['state'] ?? ''),
          'postal_code': residentialAddress['pinCode'] ?? '',
          'country': 'IN',
        },
      },
      'kyc': {'pan': personalPan},
    };
  }

  /// Canonical (sorted-key) JSON so equal payloads always hash equally.
  static String canonicalJson(Object? value) {
    if (value is Map) {
      final keys = value.keys.map((k) => k.toString()).toList()..sort();
      return '{${keys.map((k) => '${jsonEncode(k)}:${canonicalJson(value[k])}').join(',')}}';
    }
    if (value is List) return '[${value.map(canonicalJson).join(',')}]';
    return jsonEncode(value);
  }

  /// Keyed fingerprint of a payload. Keyed with the payout encryption key so
  /// a low-entropy value (e.g. a bank account number) cannot be brute-forced
  /// from a leaked hash.
  static String fingerprint(Object? payload) {
    final mac = Hmac(sha256, utf8.encode(Config.ownerPayoutEncryptionKey));
    return mac.convert(utf8.encode(canonicalJson(payload))).toString();
  }
}

/// Orchestrates Razorpay Route onboarding for ONE owner.
///
/// Steps (Razorpay's documented order), each persisted as soon as Razorpay
/// accepts it so a retry RESUMES instead of starting over:
///   1. create Linked Account           (POST  /v2/accounts)
///   2. create the single stakeholder   (POST  /v2/accounts/{id}/stakeholders)
///   3. request Route product config    (POST  /v2/accounts/{id}/products)
///   4. submit bank settlement details  (PATCH /v2/accounts/{id}/products/{pid})
///   5. read back account + product status and derive the UI state.
///
/// Idempotency:
///   * provider ids are stored per (owner, mode) and reused on every retry;
///   * a stakeholder whose create response was lost is recovered by listing;
///   * unchanged details (same keyed fingerprint) are never re-sent;
///   * a per-owner lease stops two concurrent submits running the steps twice.
///
/// It never invents a provider id and never marks anything verified on its own.
class RouteOnboardingService {
  RouteOnboardingService({RazorpayService? razorpay, this.onVerified})
    : _razorpay = razorpay ?? RazorpayService();

  final RazorpayService _razorpay;

  /// Called (best effort) when an owner newly becomes VERIFIED, so pending
  /// owner earnings can be transferred.
  final Future<void> Function(String ownerId)? onVerified;

  static const Duration _lease = Duration(minutes: 2);
  static const Duration _minSyncInterval = Duration(seconds: 15);

  /// True when this server may call the Route onboarding APIs at all.
  static bool get routeAvailable =>
      Config.razorpayRouteEnabled && Config.razorpayConfigured;

  static String get currentMode => Config.razorpayMode;

  // ---------------------------------------------------------------------
  // Public entry points
  // ---------------------------------------------------------------------

  /// Runs (or resumes) the full onboarding. Safe to call any number of times.
  /// Returns the owner-facing onboarding view (see [viewForOwner]).
  Future<Map<String, dynamic>> onboard({required String ownerId}) async {
    _requireUuid(ownerId);
    if (!routeAvailable) {
      await _mirrorDisabled(ownerId);
      return viewForOwner(ownerId: ownerId);
    }
    final mode = currentMode;
    final owner = await _loadOwnerSetup(ownerId);
    if (owner == null) {
      throw ApiError.conflict('Save your payment account details first.');
    }
    final row = await _ensureRow(ownerId, mode);
    final lease = await _claimLease(row['id'].toString());
    if (lease == null) {
      // Another request for this owner is already running the steps.
      return viewForOwner(ownerId: ownerId);
    }
    final wasVerified =
        row['onboarding_status']?.toString() == RouteOnboardingStatus.verified;
    try {
      await _runSteps(rowId: row['id'].toString(), owner: owner, mode: mode);
    } finally {
      await _releaseLease(row['id'].toString(), lease);
    }
    final view = await viewForOwner(ownerId: ownerId);
    if (!wasVerified && view['status'] == RouteOnboardingStatus.verified) {
      await _notifyVerified(ownerId);
    }
    return view;
  }

  /// Refreshes provider status only (no create/update calls).
  ///
  /// With [strict], a transient Razorpay failure is rethrown instead of being
  /// absorbed (used by webhooks, so the event can fall back to its signed
  /// payload or be retried by Razorpay).
  Future<Map<String, dynamic>> sync({
    required String ownerId,
    bool force = false,
    bool strict = false,
  }) async {
    _requireUuid(ownerId);
    if (!routeAvailable) return viewForOwner(ownerId: ownerId);
    final row = await _rowFor(ownerId, currentMode);
    if (row == null ||
        (row['linked_account_id']?.toString() ?? '').isEmpty) {
      return viewForOwner(ownerId: ownerId);
    }
    final last = row['last_synced_at'];
    if (!force &&
        last is DateTime &&
        DateTime.now().toUtc().difference(last.toUtc()) < _minSyncInterval) {
      return viewForOwner(ownerId: ownerId);
    }
    final rowId = row['id'].toString();
    final lease = await _claimLease(rowId);
    if (lease == null) return viewForOwner(ownerId: ownerId);
    final wasVerified =
        row['onboarding_status']?.toString() == RouteOnboardingStatus.verified;
    try {
      await _syncProvider(rowId, strict: strict);
    } finally {
      await _releaseLease(rowId, lease);
    }
    final view = await viewForOwner(ownerId: ownerId);
    if (!wasVerified && view['status'] == RouteOnboardingStatus.verified) {
      await _notifyVerified(ownerId);
    }
    return view;
  }

  /// Webhook entry: re-reads the AUTHORITATIVE state from Razorpay for the
  /// ParkShare owner that owns [linkedAccountId]. Fetching (instead of
  /// trusting the event order) makes out-of-order events harmless.
  ///
  /// Returns a short outcome code. Unknown accounts (e.g. Linked Accounts of
  /// another project on the same merchant) are ignored.
  Future<String> syncByLinkedAccount(
    String linkedAccountId, {
    String? fallbackProductStatus,
    List<Map<String, dynamic>> fallbackRequirements = const [],
    DateTime? eventAt,
  }) async {
    if (linkedAccountId.isEmpty) return 'ignored:no-account';
    final row = await Db.pool.withConnection((conn) async {
      final res = await conn.execute(
        Sql.named('''
        SELECT id, owner_id, mode FROM razorpay_route_accounts
        WHERE linked_account_id = @acc
        '''),
        parameters: {'acc': linkedAccountId},
      );
      return res.isEmpty ? null : res.first.toColumnMap();
    });
    if (row == null) return 'ignored:unknown-account';
    if (row['mode']?.toString() != currentMode) {
      return 'ignored:other-mode';
    }
    final ownerId = row['owner_id'].toString();
    try {
      await sync(ownerId: ownerId, force: true, strict: true);
      return 'synced';
    } on RazorpayException {
      // Razorpay fetch failed: apply the signed event payload, but only if it
      // is newer than what is stored (out-of-order protection).
      if (fallbackProductStatus == null) rethrow;
      await _applyEventFallback(
        rowId: row['id'].toString(),
        productStatus: fallbackProductStatus,
        requirements: fallbackRequirements,
        eventAt: eventAt ?? DateTime.now().toUtc(),
      );
      return 'applied-event';
    }
  }

  /// ADMIN recovery: attach an EXISTING Linked Account to an owner after
  /// verifying with Razorpay that it is a Route account whose email matches
  /// the owner's saved business email. Used only when a create request timed
  /// out and Razorpay then reports the email as already registered.
  Future<Map<String, dynamic>> adminAttachLinkedAccount({
    required String ownerId,
    required String linkedAccountId,
  }) async {
    _requireUuid(ownerId);
    final acc = linkedAccountId.trim();
    if (!RegExp(r'^acc_[A-Za-z0-9]{6,32}$').hasMatch(acc)) {
      throw ApiError.validation('A valid Razorpay Linked Account id is required.');
    }
    if (!routeAvailable) {
      throw ApiError(503, 'Razorpay Route is not enabled on this server.');
    }
    final owner = await _loadOwnerSetup(ownerId);
    if (owner == null) throw ApiError.notFound('Owner payment setup not found.');

    final Map<String, dynamic> remote;
    try {
      remote = await _razorpay.fetchLinkedAccount(acc);
    } on RazorpayException catch (e) {
      throw ApiError(
        e.statusCode >= 500 || e.statusCode == 0 ? 503 : 400,
        'Razorpay could not confirm this Linked Account for the current mode.',
      );
    }
    final remoteEmail = remote['email']?.toString().trim().toLowerCase() ?? '';
    if (remote['type']?.toString() != 'route' ||
        remoteEmail != owner.email.toLowerCase()) {
      throw ApiError.conflict(
        'This Linked Account does not belong to this owner (type/email '
        'mismatch). It was not attached.',
      );
    }
    final row = await _ensureRow(ownerId, currentMode);
    final existing = row['linked_account_id']?.toString() ?? '';
    if (existing.isNotEmpty && existing != acc) {
      throw ApiError.conflict(
        'This owner already has a different Linked Account for this mode.',
      );
    }
    try {
      await Db.pool.withConnection((conn) async {
        await conn.execute(
          Sql.named('''
          UPDATE razorpay_route_accounts
          SET linked_account_id = @acc,
              account_status = @status,
              account_created_at = COALESCE(account_created_at, NOW()),
              last_error_step = NULL, last_error_code = NULL,
              last_error_message = NULL, last_error_at = NULL,
              updated_at = NOW()
          WHERE id = @id AND linked_account_id IS NULL
          '''),
          parameters: {
            'id': row['id'].toString(),
            'acc': acc,
            'status': remote['status']?.toString(),
          },
        );
      });
    } on ServerException catch (e) {
      if (e.code == '23505') {
        throw ApiError.conflict(
          'This Linked Account is already attached to another owner.',
        );
      }
      rethrow;
    }
    return onboard(ownerId: ownerId);
  }

  /// ADMIN: onboarding records for the current mode (no secrets, no bank).
  Future<List<Map<String, dynamic>>> adminList({String? status}) async {
    final rows = await Db.pool.withConnection((conn) async {
      final res = await conn.execute(
        Sql.named('''
        SELECT ra.owner_id, ra.mode, ra.linked_account_id, ra.account_status,
               ra.product_activation_status, ra.onboarding_status,
               ra.settlement_enabled, ra.last_error_step, ra.last_error_code,
               ra.last_synced_at, ra.updated_at, u.name AS owner_name,
               u.email AS owner_email
        FROM razorpay_route_accounts ra
        JOIN users u ON u.id = ra.owner_id
        WHERE ra.mode = @mode
          AND (@status = '' OR ra.onboarding_status = @status)
        ORDER BY ra.updated_at DESC
        LIMIT 500
        '''),
        parameters: {'mode': currentMode, 'status': status ?? ''},
      );
      return res.map((r) => r.toColumnMap()).toList();
    });
    return [
      for (final r in rows)
        {
          'ownerId': r['owner_id']?.toString(),
          'ownerName': r['owner_name']?.toString() ?? '',
          'ownerEmail': r['owner_email']?.toString() ?? '',
          'mode': r['mode']?.toString(),
          'linkedAccountId': r['linked_account_id']?.toString(),
          'accountStatus': r['account_status']?.toString(),
          'productActivationStatus': r['product_activation_status']?.toString(),
          'onboardingStatus': r['onboarding_status']?.toString(),
          'settlementEnabled': r['settlement_enabled'] == true,
          'lastErrorStep': r['last_error_step']?.toString(),
          'lastErrorCode': r['last_error_code']?.toString(),
          'lastSyncedAt': r['last_synced_at']?.toString(),
          'updatedAt': r['updated_at']?.toString(),
        },
    ];
  }

  /// The linked account that may receive a transfer for [ownerId] in [mode],
  /// or null. Only a VERIFIED, settlement-enabled record qualifies; this is
  /// the single eligibility gate used by the transfer code.
  static Future<String?> eligibleLinkedAccount({
    required String ownerId,
    required String mode,
  }) async {
    final row = await Db.pool.withConnection((conn) async {
      final res = await conn.execute(
        Sql.named('''
        SELECT linked_account_id FROM razorpay_route_accounts
        WHERE owner_id = @ownerId AND mode = @mode
          AND settlement_enabled = TRUE
          AND onboarding_status = 'VERIFIED'
          AND linked_account_id IS NOT NULL
          AND COALESCE(account_status, '') NOT IN ('suspended', 'rejected')
          AND COALESCE(product_activation_status, '') = 'activated'
        '''),
        parameters: {'ownerId': ownerId, 'mode': mode},
      );
      return res.isEmpty ? null : res.first.toColumnMap();
    });
    final id = row?['linked_account_id']?.toString() ?? '';
    return id.isEmpty ? null : id;
  }

  /// Owner-facing onboarding block. Never contains a provider id, PAN, bank
  /// number or IFSC.
  Future<Map<String, dynamic>> viewForOwner({required String ownerId}) async {
    final mode = currentMode;
    final data = await Db.pool.withConnection((conn) async {
      final owner = await conn.execute(
        Sql.named('''
        SELECT razorpay_onboarding_status, onboarding_action_message
        FROM owner_payment_accounts WHERE owner_id = @ownerId
        '''),
        parameters: {'ownerId': ownerId},
      );
      final route = await conn.execute(
        Sql.named('''
        SELECT * FROM razorpay_route_accounts
        WHERE owner_id = @ownerId AND mode = @mode
        '''),
        parameters: {'ownerId': ownerId, 'mode': mode},
      );
      return (
        owner.isEmpty ? null : owner.first.toColumnMap(),
        route.isEmpty ? null : route.first.toColumnMap(),
      );
    });
    return buildView(
      ownerRow: data.$1,
      routeRow: data.$2,
      mode: mode,
      routeEnabled: routeAvailable,
    );
  }

  /// Pure projection (unit-tested): whitelisted keys only.
  static Map<String, dynamic> buildView({
    required Map<String, dynamic>? ownerRow,
    required Map<String, dynamic>? routeRow,
    required String mode,
    required bool routeEnabled,
  }) {
    if (ownerRow == null) {
      return {
        'status': RouteOnboardingStatus.notStarted,
        'settlementEnabled': false,
        'mode': mode,
        'routeEnabled': routeEnabled,
        'providerAccountStatus': null,
        'providerProductStatus': null,
        'requirements': const <Map<String, String>>[],
        'actionMessage': null,
        'steps': _steps(null),
        'canRetry': false,
        'lastSyncedAt': null,
      };
    }
    if (routeRow == null) {
      return {
        'status': RouteOnboardingStatus.pending,
        'settlementEnabled': false,
        'mode': mode,
        'routeEnabled': routeEnabled,
        'providerAccountStatus': null,
        'providerProductStatus': null,
        'requirements': const <Map<String, String>>[],
        'actionMessage': routeEnabled
            ? 'Verification with Razorpay has not started yet. Tap Retry to '
                  'start it.'
            : (ownerRow['onboarding_action_message']?.toString() ??
                  'Your details are saved. Verification with Razorpay will '
                      'start once ParkShare enables owner payouts.'),
        'steps': _steps(null),
        'canRetry': routeEnabled,
        'lastSyncedAt': null,
      };
    }
    final reqs = _requirementsOf(routeRow['requirements']);
    final status =
        routeRow['onboarding_status']?.toString() ??
        RouteOnboardingStatus.pending;
    final settlementOn = routeRow['settlement_enabled'] == true;
    String? message = routeRow['last_error_message']?.toString();
    if (message == null || message.isEmpty) {
      message = switch (status) {
        RouteOnboardingStatus.verified =>
          'Razorpay has verified your account. Payouts are enabled.',
        RouteOnboardingStatus.underReview =>
          'Razorpay is reviewing your details. This usually takes 1-3 '
              'working days.',
        RouteOnboardingStatus.rejected =>
          'Razorpay has not approved this account for payouts. Contact '
              'ParkShare support.',
        RouteOnboardingStatus.actionRequired =>
          reqs.isNotEmpty
              ? 'Razorpay needs a few corrections before payouts can start.'
              : 'Razorpay needs more information to activate payouts for this '
                    'account. ParkShare support will check the request in the '
                    'Razorpay Dashboard; make sure your name, PAN and bank '
                    'details exactly match your records.',
        _ => 'Verification with Razorpay is in progress.',
      };
    }
    return {
      'status': status,
      'settlementEnabled': settlementOn,
      'mode': mode,
      'routeEnabled': routeEnabled,
      'providerAccountStatus': routeRow['account_status']?.toString(),
      'providerProductStatus': routeRow['product_activation_status']
          ?.toString(),
      'requirements': [
        for (final r in reqs) RouteStatusMapper.requirementView(r),
      ],
      'actionMessage': message,
      'steps': _steps(routeRow),
      'canRetry':
          routeEnabled &&
          status != RouteOnboardingStatus.verified &&
          status != RouteOnboardingStatus.rejected &&
          status != RouteOnboardingStatus.underReview,
      'lastSyncedAt': routeRow['last_synced_at']?.toString(),
    };
  }

  static Map<String, bool> _steps(Map<String, dynamic>? r) => {
    'linkedAccountCreated':
        (r?['linked_account_id']?.toString() ?? '').isNotEmpty,
    'stakeholderCreated': (r?['stakeholder_id']?.toString() ?? '').isNotEmpty,
    'routeProductRequested':
        (r?['route_product_id']?.toString() ?? '').isNotEmpty,
    'bankDetailsSubmitted': r?['settlement_submitted_at'] != null,
  };

  // ---------------------------------------------------------------------
  // Steps
  // ---------------------------------------------------------------------

  Future<void> _runSteps({
    required String rowId,
    required _OwnerSetup owner,
    required String mode,
  }) async {
    final accountPayload = RoutePayloadBuilder.linkedAccount(
      email: owner.email,
      phone: owner.mobile,
      legalBusinessName: owner.legalName,
      businessType: owner.businessType,
      contactName: owner.stakeholderName,
      registeredAddress: owner.registeredAddress,
      operatingAddress: owner.operatingAddress,
      businessPan: owner.businessPan,
    );
    final stakeholderPayload = RoutePayloadBuilder.stakeholder(
      name: owner.stakeholderName,
      email: owner.email,
      phone: owner.mobile,
      personalPan: owner.stakeholderPan,
      residentialAddress: owner.residentialAddress,
    );
    final settlementPayload = {
      'account_number': owner.bankAccountNumber,
      'ifsc_code': owner.ifsc,
      'beneficiary_name': owner.accountHolderName,
    };
    final accountHash = RoutePayloadBuilder.fingerprint(accountPayload);
    final stakeholderHash = RoutePayloadBuilder.fingerprint(stakeholderPayload);
    final settlementHash = RoutePayloadBuilder.fingerprint(settlementPayload);

    var row = await _rowById(rowId);
    await _update(rowId, {'attempt_count_inc': true});

    // ---- 1. Linked Account --------------------------------------------
    var accountId = row['linked_account_id']?.toString() ?? '';
    if (accountId.isEmpty) {
      final previousAttemptUncertain =
          row['account_requested_at'] != null &&
          row['last_error_step'] == 'linked_account' &&
          (row['last_error_code'] == '${RouteErrorKind.transient}:TIMEOUT' ||
              row['last_error_code'] ==
                  '${RouteErrorKind.transient}:CONNECTION_ERROR');
      await _markStepStarted(rowId, 'account_requested_at');
      try {
        final created = await _razorpay.createLinkedAccount(
          details: accountPayload,
        );
        accountId = created['id']?.toString() ?? '';
        if (!accountId.startsWith('acc_')) {
          await _recordError(
            rowId,
            step: 'linked_account',
            code: 'MALFORMED_RESPONSE',
            message:
                'Razorpay returned an incomplete response. Your details are '
                'saved; tap Retry.',
            kind: RouteErrorKind.transient,
          );
          return;
        }
        await _saveLinkedAccount(
          rowId,
          accountId: accountId,
          status: created['status']?.toString(),
          hash: accountHash,
        );
      } on RazorpayException catch (e) {
        if (previousAttemptUncertain &&
            e.hint == RazorpayErrorHint.emailExists) {
          // The earlier, timed-out create most likely succeeded. Its id is
          // unknown and MUST NOT be guessed: support attaches it after
          // checking it in the Razorpay Dashboard.
          await _recordError(
            rowId,
            step: 'linked_account',
            code: 'LINKED_ACCOUNT_RECOVERY_REQUIRED',
            message:
                'Your earlier verification request may already have reached '
                'Razorpay. ParkShare support will link it to your profile; no '
                'action is needed from you.',
            kind: RouteErrorKind.recovery,
          );
          return;
        }
        await _recordProviderError(rowId, 'linked_account', e);
        return;
      }
    } else if (row['account_payload_hash']?.toString() != accountHash) {
      try {
        final remote = await _razorpay.fetchLinkedAccount(accountId);
        final changed = immutableFieldsChanged(
          remote: remote,
          email: owner.email,
          businessType: owner.businessType,
        );
        // Operational log: field NAMES only, never values.
        print(
          '[route] account $accountId update check: '
          'remote has email=${(remote['email']?.toString() ?? '').isNotEmpty} '
          'business_type=${remote['business_type'] ?? '-'} '
          'changed=${changed.isEmpty ? 'none' : changed.join(',')}',
        );
        if (changed.isNotEmpty) {
          await _recordError(
            rowId,
            step: 'linked_account',
            code: 'IMMUTABLE_FIELD_CHANGED',
            message:
                'Razorpay does not allow the email or business type to change '
                'after verification has started. Restore the original values '
                'or contact ParkShare support.',
            kind: RouteErrorKind.ownerAction,
          );
          return;
        }
        await _razorpay.updateLinkedAccount(
          linkedAccountId: accountId,
          details: accountPayload,
        );
        await _update(rowId, {'account_payload_hash': accountHash});
      } on RazorpayException catch (e) {
        await _recordProviderError(rowId, 'linked_account', e);
        return;
      }
    }

    // ---- 2. Stakeholder -----------------------------------------------
    row = await _rowById(rowId);
    var stakeholderId = row['stakeholder_id']?.toString() ?? '';
    try {
      if (stakeholderId.isEmpty) {
        // Recover one created by a request whose response was lost.
        stakeholderId = await _existingStakeholderId(accountId);
        if (stakeholderId.isEmpty) {
          try {
            final created = await _razorpay.createStakeholder(
              linkedAccountId: accountId,
              details: stakeholderPayload,
            );
            stakeholderId = created['id']?.toString() ?? '';
          } on RazorpayException catch (e) {
            if (e.hint != RazorpayErrorHint.stakeholderLimit) rethrow;
            stakeholderId = await _existingStakeholderId(accountId);
          }
        }
        if (!stakeholderId.startsWith('sth_')) {
          await _recordError(
            rowId,
            step: 'stakeholder',
            code: 'MALFORMED_RESPONSE',
            message:
                'Razorpay returned an incomplete response. Your details are '
                'saved; tap Retry.',
            kind: RouteErrorKind.transient,
          );
          return;
        }
        await _saveStakeholder(rowId, stakeholderId, stakeholderHash);
      } else if (row['stakeholder_payload_hash']?.toString() !=
          stakeholderHash) {
        await _razorpay.updateStakeholder(
          linkedAccountId: accountId,
          stakeholderId: stakeholderId,
          details: stakeholderPayload,
        );
        await _update(rowId, {'stakeholder_payload_hash': stakeholderHash});
      }
    } on RazorpayException catch (e) {
      await _recordProviderError(rowId, 'stakeholder', e);
      return;
    }

    // ---- 3. Route product configuration --------------------------------
    row = await _rowById(rowId);
    var productId = row['route_product_id']?.toString() ?? '';
    if (productId.isEmpty) {
      if (!owner.routeTncAccepted) {
        await _recordError(
          rowId,
          step: 'route_product',
          code: 'ROUTE_TNC_NOT_ACCEPTED',
          message: 'Accept the Razorpay Route terms and resubmit.',
          kind: RouteErrorKind.ownerAction,
        );
        return;
      }
      await _markStepStarted(rowId, 'product_requested_at');
      try {
        final product = await _razorpay.requestRouteProductConfiguration(
          linkedAccountId: accountId,
          tncAccepted: owner.routeTncAccepted,
        );
        productId = product['id']?.toString() ?? '';
        if (!productId.startsWith('acc_prd_')) {
          await _recordError(
            rowId,
            step: 'route_product',
            code: 'MALFORMED_RESPONSE',
            message:
                'Razorpay returned an incomplete response. Your details are '
                'saved; tap Retry.',
            kind: RouteErrorKind.transient,
          );
          return;
        }
        await _saveProduct(rowId, productId, product);
      } on RazorpayException catch (e) {
        await _recordProviderError(rowId, 'route_product', e);
        return;
      }
    }

    // ---- 4. Bank settlement details -------------------------------------
    row = await _rowById(rowId);
    if (row['settlement_payload_hash']?.toString() != settlementHash ||
        row['settlement_submitted_at'] == null) {
      try {
        final product = await _razorpay.updateRouteSettlementDetails(
          linkedAccountId: accountId,
          productId: productId,
          accountNumber: owner.bankAccountNumber,
          ifscCode: owner.ifsc,
          beneficiaryName: owner.accountHolderName,
          tncAccepted: owner.routeTncAccepted,
        );
        await _saveProduct(rowId, productId, product);
        await _update(rowId, {
          'settlement_payload_hash': settlementHash,
          'settlement_submitted_now': true,
        });
      } on RazorpayException catch (e) {
        await _recordProviderError(rowId, 'settlement', e);
        return;
      }
    }

    // ---- 5. Authoritative status ----------------------------------------
    await _clearError(rowId);
    await _syncProvider(rowId);
  }

  /// Names of Razorpay-immutable fields (email, business_type) that really
  /// differ from the owner's saved values. A field Razorpay did not return is
  /// NOT treated as changed. Comparison ignores case and surrounding spaces.
  /// Pure; unit-tested.
  static List<String> immutableFieldsChanged({
    required Map<String, dynamic> remote,
    required String email,
    required String businessType,
  }) {
    String norm(Object? v) => (v?.toString() ?? '').trim().toLowerCase();
    final changed = <String>[];
    final remoteEmail = norm(remote['email']);
    if (remoteEmail.isNotEmpty && remoteEmail != norm(email)) {
      changed.add('email');
    }
    // Razorpay stores an "individual" Route account as "not_yet_registered"
    // (both are an unregistered person), so the two are the same type here.
    String typeKey(String t) => t == 'individual' ? 'not_yet_registered' : t;
    final remoteType = norm(remote['business_type']);
    if (remoteType.isNotEmpty &&
        typeKey(remoteType) != typeKey(norm(businessType))) {
      changed.add('business_type');
    }
    return changed;
  }

  Future<String> _existingStakeholderId(String accountId) async {
    final list = await _razorpay.fetchStakeholders(accountId);
    for (final s in list) {
      final id = s['id']?.toString() ?? '';
      if (id.startsWith('sth_')) return id;
    }
    return '';
  }

  /// Reads the Linked Account + Route product from Razorpay and stores the
  /// derived state. A fetch failure is recorded as a sync error but never
  /// changes an already-derived provider state.
  Future<void> _syncProvider(String rowId, {bool strict = false}) async {
    final row = await _rowById(rowId);
    final accountId = row['linked_account_id']?.toString() ?? '';
    if (accountId.isEmpty) {
      await _derive(rowId);
      return;
    }
    try {
      final account = await _razorpay.fetchLinkedAccount(accountId);
      await _update(rowId, {'account_status': account['status']?.toString()});
      final productId = row['route_product_id']?.toString() ?? '';
      if (productId.isNotEmpty) {
        final product = await _razorpay.fetchRouteProductConfiguration(
          linkedAccountId: accountId,
          productId: productId,
        );
        await _saveProduct(rowId, productId, product);
      }
      await _update(rowId, {'synced_now': true});
    } on RazorpayException catch (e) {
      if (!e.isTransient) {
        await _recordProviderError(rowId, 'status_sync', e);
        return;
      }
      // Transient: keep the last known provider state.
      if (strict) rethrow;
    }
    await _derive(rowId);
  }

  Future<void> _applyEventFallback({
    required String rowId,
    required String productStatus,
    required List<Map<String, dynamic>> requirements,
    required DateTime eventAt,
  }) async {
    await Db.pool.withConnection((conn) async {
      await conn.execute(
        Sql.named('''
        UPDATE razorpay_route_accounts
        SET product_activation_status = @status,
            requirements = CAST(@reqs AS jsonb),
            provider_status_at = @at,
            updated_at = NOW()
        WHERE id = @id
          AND (provider_status_at IS NULL OR provider_status_at < @at)
        '''),
        parameters: {
          'id': rowId,
          'status': productStatus,
          'reqs': jsonEncode(requirements),
          'at': eventAt.toUtc(),
        },
      );
    });
    await _derive(rowId);
  }

  /// Recomputes the UI state from the stored provider facts and mirrors it to
  /// `owner_payment_accounts` (current mode only).
  Future<void> _derive(String rowId) async {
    final row = await _rowById(rowId);
    final state = RouteStatusMapper.derive(
      hasLinkedAccount: (row['linked_account_id']?.toString() ?? '').isNotEmpty,
      hasStakeholder: (row['stakeholder_id']?.toString() ?? '').isNotEmpty,
      hasProduct: (row['route_product_id']?.toString() ?? '').isNotEmpty,
      settlementSubmitted: row['settlement_submitted_at'] != null,
      accountStatus: row['account_status']?.toString(),
      productStatus: row['product_activation_status']?.toString(),
      requirements: _requirementsOf(row['requirements']),
      lastErrorKind: _kindOfStoredError(row),
    );
    await Db.pool.withConnection((conn) async {
      await conn.runTx((tx) async {
        await tx.execute(
          Sql.named('''
          UPDATE razorpay_route_accounts
          SET onboarding_status = @status,
              settlement_enabled = @enabled,
              activated_at = CASE WHEN @enabled THEN COALESCE(activated_at, NOW())
                                  ELSE activated_at END,
              updated_at = NOW()
          WHERE id = @id
          '''),
          parameters: {
            'id': rowId,
            'status': state.status,
            'enabled': state.settlementEnabled,
          },
        );
        // Mirror for existing readers (admin queue, dashboard). Only the row
        // of the server's CURRENT mode is mirrored.
        await tx.execute(
          Sql.named('''
          UPDATE owner_payment_accounts opa
          SET razorpay_onboarding_status = ra.onboarding_status,
              razorpay_settlement_enabled = ra.settlement_enabled,
              razorpay_linked_account_id = ra.linked_account_id,
              razorpay_stakeholder_id = ra.stakeholder_id,
              razorpay_route_product_id = ra.route_product_id,
              razorpay_route_product_status = ra.product_activation_status,
              razorpay_route_requested_at = ra.product_requested_at,
              razorpay_route_mode = ra.mode,
              onboarding_action_message = ra.last_error_message,
              onboarding_synced_at = ra.last_synced_at,
              updated_at = NOW()
          FROM razorpay_route_accounts ra
          WHERE ra.id = @id
            AND opa.owner_id = ra.owner_id
            AND ra.mode = @currentMode
          '''),
          parameters: {'id': rowId, 'currentMode': currentMode},
        );
      });
    });
  }

  static String? _kindOfStoredError(Map<String, dynamic> row) {
    final code = row['last_error_code']?.toString();
    if (code == null || code.isEmpty) return null;
    final step = row['last_error_step']?.toString() ?? '';
    // Kind is encoded in the stored code prefix: "<KIND>:<CODE>".
    final idx = code.indexOf(':');
    if (idx > 0) return code.substring(0, idx);
    return step.isEmpty ? null : RouteErrorKind.platform;
  }

  // ---------------------------------------------------------------------
  // Persistence helpers
  // ---------------------------------------------------------------------

  Future<Map<String, dynamic>> _ensureRow(String ownerId, String mode) async {
    return Db.pool.withConnection((conn) async {
      await conn.execute(
        Sql.named('''
        INSERT INTO razorpay_route_accounts (owner_id, mode)
        VALUES (@ownerId, @mode)
        ON CONFLICT (owner_id, mode) DO NOTHING
        '''),
        parameters: {'ownerId': ownerId, 'mode': mode},
      );
      final res = await conn.execute(
        Sql.named('''
        SELECT * FROM razorpay_route_accounts
        WHERE owner_id = @ownerId AND mode = @mode
        '''),
        parameters: {'ownerId': ownerId, 'mode': mode},
      );
      return res.first.toColumnMap();
    });
  }

  Future<Map<String, dynamic>?> _rowFor(String ownerId, String mode) async {
    return Db.pool.withConnection((conn) async {
      final res = await conn.execute(
        Sql.named('''
        SELECT * FROM razorpay_route_accounts
        WHERE owner_id = @ownerId AND mode = @mode
        '''),
        parameters: {'ownerId': ownerId, 'mode': mode},
      );
      return res.isEmpty ? null : res.first.toColumnMap();
    });
  }

  Future<Map<String, dynamic>> _rowById(String id) async {
    return Db.pool.withConnection((conn) async {
      final res = await conn.execute(
        Sql.named('SELECT * FROM razorpay_route_accounts WHERE id = @id'),
        parameters: {'id': id},
      );
      if (res.isEmpty) throw ApiError.server('Onboarding record missing.');
      return res.first.toColumnMap();
    });
  }

  Future<String?> _claimLease(String rowId) async {
    final token = _randomToken();
    final claimed = await Db.pool.withConnection((conn) async {
      final res = await conn.execute(
        Sql.named('''
        UPDATE razorpay_route_accounts
        SET lease_token = @token,
            lease_until = NOW() + (@secs * INTERVAL '1 second')
        WHERE id = @id
          AND (lease_until IS NULL OR lease_until < NOW())
        RETURNING id
        '''),
        parameters: {
          'id': rowId,
          'token': token,
          'secs': _lease.inSeconds,
        },
      );
      return res.isNotEmpty;
    });
    return claimed ? token : null;
  }

  Future<void> _releaseLease(String rowId, String token) async {
    await Db.pool.withConnection((conn) async {
      await conn.execute(
        Sql.named('''
        UPDATE razorpay_route_accounts
        SET lease_token = NULL, lease_until = NULL
        WHERE id = @id AND lease_token = @token
        '''),
        parameters: {'id': rowId, 'token': token},
      );
    });
  }

  Future<void> _markStepStarted(String rowId, String column) async {
    // Column names are fixed literals chosen by this class, never input.
    const allowed = {'account_requested_at', 'product_requested_at'};
    if (!allowed.contains(column)) throw ArgumentError(column);
    await Db.pool.withConnection((conn) async {
      await conn.execute(
        Sql.named('''
        UPDATE razorpay_route_accounts
        SET $column = NOW(), updated_at = NOW()
        WHERE id = @id
        '''),
        parameters: {'id': rowId},
      );
    });
  }

  Future<void> _saveLinkedAccount(
    String rowId, {
    required String accountId,
    required String? status,
    required String hash,
  }) async {
    await Db.pool.withConnection((conn) async {
      await conn.execute(
        Sql.named('''
        UPDATE razorpay_route_accounts
        SET linked_account_id = @acc,
            account_status = @status,
            account_payload_hash = @hash,
            account_created_at = NOW(),
            updated_at = NOW()
        WHERE id = @id AND linked_account_id IS NULL
        '''),
        parameters: {
          'id': rowId,
          'acc': accountId,
          'status': status,
          'hash': hash,
        },
      );
    });
  }

  Future<void> _saveStakeholder(String rowId, String id, String hash) async {
    await Db.pool.withConnection((conn) async {
      await conn.execute(
        Sql.named('''
        UPDATE razorpay_route_accounts
        SET stakeholder_id = @sid,
            stakeholder_payload_hash = @hash,
            stakeholder_created_at = NOW(),
            updated_at = NOW()
        WHERE id = @id AND stakeholder_id IS NULL
        '''),
        parameters: {'id': rowId, 'sid': id, 'hash': hash},
      );
    });
  }

  Future<void> _saveProduct(
    String rowId,
    String productId,
    Map<String, dynamic> product,
  ) async {
    // A response WITHOUT a `requirements` key (e.g. some fetches) must not
    // wipe the requirements an earlier response reported.
    final hasReqs = product['requirements'] is List;
    final reqs = hasReqs
        ? (product['requirements'] as List)
              .whereType<Map>()
              .map((m) => _requirementRecord(m.cast<String, dynamic>()))
              .toList()
        : <Map<String, dynamic>>[];
    final status = product['activation_status']?.toString();
    // Operational log: status + requirement FIELD NAMES only (no values).
    print(
      '[route] product ${productId.isEmpty ? '-' : productId} '
      'status=${status ?? '-'} requirements='
      '${hasReqs ? (reqs.isEmpty ? 'none' : reqs.map((r) => '${r['field_reference']}(${r['reason_code']})').join(', ')) : 'not-in-response'}',
    );
    await Db.pool.withConnection((conn) async {
      await conn.execute(
        Sql.named('''
        UPDATE razorpay_route_accounts
        SET route_product_id = COALESCE(route_product_id, @pid),
            product_activation_status = COALESCE(@status, product_activation_status),
            requirements = CASE WHEN @hasReqs THEN CAST(@reqs AS jsonb)
                                ELSE requirements END,
            provider_status_at = NOW(),
            updated_at = NOW()
        WHERE id = @id
        '''),
        parameters: {
          'id': rowId,
          'pid': productId,
          'status': status,
          'hasReqs': hasReqs,
          'reqs': jsonEncode(reqs),
        },
      );
    });
  }

  /// Keeps only the documented, non-sensitive requirement keys.
  static Map<String, dynamic> _requirementRecord(Map<String, dynamic> r) => {
    'field_reference': RouteStatusMapper._safeToken(
      r['field_reference']?.toString() ?? '',
    ),
    'reason_code': RouteStatusMapper._safeToken(
      r['reason_code']?.toString() ?? '',
    ),
    'status': RouteStatusMapper._safeToken(r['status']?.toString() ?? ''),
  };

  static List<Map<String, dynamic>> _requirementsOf(Object? raw) {
    Object? value = raw;
    if (value is String) {
      try {
        value = jsonDecode(value);
      } catch (_) {
        return const [];
      }
    }
    if (value is! List) return const [];
    return [
      for (final item in value)
        if (item is Map) item.cast<String, dynamic>(),
    ];
  }

  /// Small, fixed-shape updates. Keys are literals chosen by this class.
  Future<void> _update(String rowId, Map<String, Object?> fields) async {
    final sets = <String>[];
    final params = <String, Object?>{'id': rowId};
    fields.forEach((key, value) {
      switch (key) {
        case 'attempt_count_inc':
          sets.add('attempt_count = attempt_count + 1');
        case 'settlement_submitted_now':
          sets.add('settlement_submitted_at = NOW()');
        case 'synced_now':
          sets.add('last_synced_at = NOW()');
        case 'account_status':
        case 'account_payload_hash':
        case 'stakeholder_payload_hash':
        case 'settlement_payload_hash':
          sets.add('$key = @$key');
          params[key] = value;
        default:
          throw ArgumentError('Unsupported field $key');
      }
    });
    if (sets.isEmpty) return;
    await Db.pool.withConnection((conn) async {
      await conn.execute(
        Sql.named('''
        UPDATE razorpay_route_accounts
        SET ${sets.join(', ')}, updated_at = NOW()
        WHERE id = @id
        '''),
        parameters: params,
      );
    });
  }

  Future<void> _recordProviderError(
    String rowId,
    String step,
    RazorpayException e,
  ) async {
    // Operational log: machine codes and field NAMES only (never values or
    // the raw provider text).
    print(
      '[route] step=$step failed: http=${e.statusCode} '
      'code=${e.code ?? '-'} reason=${e.reason ?? '-'} '
      'field=${e.field ?? '-'} hint=${e.hint ?? '-'}',
    );
    await _recordError(
      rowId,
      step: step,
      code: e.isUncertain
          ? e.code!
          : (e.hint ?? e.code ?? 'HTTP_${e.statusCode}'),
      message: RouteStatusMapper.errorMessage(e, step: _stepLabel(step)),
      kind: RouteStatusMapper.errorKind(e),
    );
  }

  static String _stepLabel(String step) => switch (step) {
    'linked_account' => 'business',
    'stakeholder' => 'owner identity (PAN)',
    'route_product' => 'payout product',
    'settlement' => 'bank',
    _ => 'account',
  };

  /// Stores `KIND:CODE` so the derived status survives a restart.
  Future<void> _recordError(
    String rowId, {
    required String step,
    required String code,
    required String message,
    required String kind,
  }) async {
    await Db.pool.withConnection((conn) async {
      await conn.execute(
        Sql.named('''
        UPDATE razorpay_route_accounts
        SET last_error_step = @step,
            last_error_code = @code,
            last_error_message = @message,
            last_error_at = NOW(),
            updated_at = NOW()
        WHERE id = @id
        '''),
        parameters: {
          'id': rowId,
          'step': step,
          'code': '$kind:$code',
          'message': message,
        },
      );
    });
    await _derive(rowId);
  }

  Future<void> _clearError(String rowId) async {
    await Db.pool.withConnection((conn) async {
      await conn.execute(
        Sql.named('''
        UPDATE razorpay_route_accounts
        SET last_error_step = NULL, last_error_code = NULL,
            last_error_message = NULL, last_error_at = NULL,
            updated_at = NOW()
        WHERE id = @id
        '''),
        parameters: {'id': rowId},
      );
    });
  }

  Future<void> _mirrorDisabled(String ownerId) async {
    await Db.pool.withConnection((conn) async {
      await conn.execute(
        Sql.named('''
        UPDATE owner_payment_accounts
        SET onboarding_action_message = @message, updated_at = NOW()
        WHERE owner_id = @ownerId
          AND COALESCE(razorpay_onboarding_status, 'PENDING') = 'PENDING'
        '''),
        parameters: {
          'ownerId': ownerId,
          'message':
              'Your details are saved. Verification with Razorpay will start '
              'once ParkShare enables owner payouts.',
        },
      );
    });
  }

  Future<void> _notifyVerified(String ownerId) async {
    final cb = onVerified;
    if (cb == null) return;
    try {
      await cb(ownerId);
    } catch (_) {
      // Best effort: transfers are retried by the admin endpoint / webhooks.
    }
  }

  // ---------------------------------------------------------------------
  // Owner data
  // ---------------------------------------------------------------------

  Future<_OwnerSetup?> _loadOwnerSetup(String ownerId) async {
    final row = await Db.pool.withConnection((conn) async {
      final res = await conn.execute(
        Sql.named('''
        SELECT opa.*, u.name AS user_name
        FROM owner_payment_accounts opa
        JOIN users u ON u.id = opa.owner_id
        WHERE opa.owner_id = @ownerId
        '''),
        parameters: {'ownerId': ownerId},
      );
      return res.isEmpty ? null : res.first.toColumnMap();
    });
    if (row == null) return null;
    String dec(Object? v) {
      final s = v?.toString() ?? '';
      if (s.isEmpty) return '';
      try {
        return PayoutDetailsCipher.decrypt(s);
      } catch (_) {
        throw ApiError.conflict(
          'Your saved payment details could not be read. Please re-enter '
          'them and save again.',
        );
      }
    }

    Map<String, String> addr(Object? v) {
      final s = dec(v);
      if (s.isEmpty) return const {};
      final decoded = jsonDecode(s);
      if (decoded is! Map) return const {};
      return decoded.map((k, val) => MapEntry(k.toString(), val?.toString() ?? ''));
    }

    final setup = _OwnerSetup(
      email: row['contact_email']?.toString() ?? '',
      mobile: row['contact_mobile']?.toString() ?? '',
      legalName: row['legal_name']?.toString() ?? '',
      businessType: row['business_type']?.toString() ?? '',
      stakeholderName: (row['stakeholder_name']?.toString() ?? '').isNotEmpty
          ? row['stakeholder_name'].toString()
          : (row['legal_name']?.toString() ?? ''),
      stakeholderPan: dec(row['stakeholder_pan_encrypted']),
      businessPan: dec(row['legal_pan_encrypted']),
      accountHolderName: row['account_holder_name']?.toString() ?? '',
      bankAccountNumber: dec(row['payout_account_number_encrypted']),
      ifsc: dec(row['payout_ifsc_encrypted']),
      registeredAddress: addr(row['registered_address_encrypted']),
      operatingAddress: addr(row['operating_address_encrypted']),
      residentialAddress: addr(row['residential_address_encrypted']),
      routeTncAccepted: row['razorpay_route_tnc_accepted_at'] != null,
    );
    final missing = setup.missingFields();
    if (missing.isNotEmpty) {
      throw ApiError.validation(
        'Complete your payment details before verification: '
        '${missing.join(', ')}.',
      );
    }
    return setup;
  }

  static void _requireUuid(String ownerId) {
    if (!ParkingService.isUuid(ownerId)) {
      throw ApiError.validation('A valid owner id is required.');
    }
  }

  static String _randomToken() {
    final r = Random.secure();
    return List<int>.generate(16, (_) => r.nextInt(256))
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
  }
}

/// Decrypted, in-memory owner setup. Lives only for one onboarding run and is
/// never logged or returned.
class _OwnerSetup {
  final String email;
  final String mobile;
  final String legalName;
  final String businessType;
  final String stakeholderName;
  final String stakeholderPan;
  final String businessPan;
  final String accountHolderName;
  final String bankAccountNumber;
  final String ifsc;
  final Map<String, String> registeredAddress;
  final Map<String, String> operatingAddress;
  final Map<String, String> residentialAddress;
  final bool routeTncAccepted;

  const _OwnerSetup({
    required this.email,
    required this.mobile,
    required this.legalName,
    required this.businessType,
    required this.stakeholderName,
    required this.stakeholderPan,
    required this.businessPan,
    required this.accountHolderName,
    required this.bankAccountNumber,
    required this.ifsc,
    required this.registeredAddress,
    required this.operatingAddress,
    required this.residentialAddress,
    required this.routeTncAccepted,
  });

  /// Field labels (never values) still missing for Razorpay onboarding.
  /// Older setups saved before the personal-PAN field existed land here.
  List<String> missingFields() => [
    if (email.isEmpty) 'email',
    if (mobile.isEmpty) 'mobile number',
    if (RoutePayloadBuilder.sanitizeName(legalName).length < 4)
      'legal name (4+ letters)',
    if (!RoutePayloadBuilder.razorpayBusinessTypes.contains(businessType))
      'business type',
    if (!RoutePayloadBuilder.personalPan.hasMatch(stakeholderPan))
      'owner personal PAN',
    if (stakeholderName.trim().length < 2) 'name as on PAN',
    if (accountHolderName.isEmpty) 'bank account holder name',
    if (bankAccountNumber.isEmpty) 'bank account number',
    if (ifsc.isEmpty) 'IFSC',
    if ((registeredAddress['line1'] ?? '').isEmpty) 'registered address',
    if ((operatingAddress['line1'] ?? '').isEmpty) 'operating address',
    if ((residentialAddress['line1'] ?? '').isEmpty) 'residential address',
  ];
}
