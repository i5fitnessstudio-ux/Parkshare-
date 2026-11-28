import 'dart:convert';

import 'package:parkshare_backend/config/config.dart';
import 'package:parkshare_backend/database/db.dart';
import 'package:parkshare_backend/middleware/middleware.dart';
import 'package:parkshare_backend/services/parking_service.dart';
import 'package:parkshare_backend/services/payout_details_cipher.dart';
import 'package:parkshare_backend/services/route_onboarding_service.dart';
import 'package:postgres/postgres.dart';

/// Provider keys stored on `owner_payment_accounts.provider`.
///
/// Only Razorpay is wired today; the column exists so a second provider can be
/// added without a competing settlement path.
class OwnerPaymentProvider {
  OwnerPaymentProvider._();
  static const String razorpay = 'RAZORPAY';
}

/// Onboarding states stored on `owner_payment_accounts.razorpay_onboarding_status`.
///
/// IMPORTANT: ParkShare must never *claim* a provider state it has not
/// received. A locally saved setup is [pending]; every other state is derived
/// by `RouteOnboardingService` from actual Razorpay responses.
class OnboardingStatus {
  OnboardingStatus._();
  static const String notStarted = 'NOT_STARTED';
  static const String pending = 'PENDING';
  static const String underReview = 'UNDER_REVIEW';
  static const String verified = 'VERIFIED';
  static const String actionRequired = 'ACTION_REQUIRED';
  static const String rejected = 'REJECTED';
  static const String failed = 'FAILED';

  static const Set<String> all = {
    notStarted,
    pending,
    underReview,
    verified,
    actionRequired,
    rejected,
    failed,
  };

  /// States only the provider-backed onboarding may set.
  static const Set<String> providerOwned = {
    underReview,
    verified,
    actionRequired,
    rejected,
    failed,
  };
}

/// Legal / business account types accepted by the setup form.
class OwnerAccountType {
  OwnerAccountType._();
  static const String individual = 'INDIVIDUAL';
  static const String proprietor = 'PROPRIETOR';
  static const String company = 'COMPANY';
  static const Set<String> all = {individual, proprietor, company};

  static String label(String type) => switch (type) {
    individual => 'Individual',
    proprietor => 'Proprietor',
    company => 'Company / Business',
    _ => type,
  };
}

/// Owner payment & settlement account.
///
/// This is the ONLY code that reads or writes `owner_payment_accounts`. It is a
/// hard privacy boundary:
///   * the owner-facing projection exposes only `bank_last4`, never the full
///     account number, IFSC, ciphertext or provider secret;
///   * the full destination needed to make a manual bank payout is stored
///     AES-256-GCM encrypted (see [PayoutDetailsCipher]) and is readable only
///     through the admin-only settlement service;
///   * the owner id always comes from the verified JWT, never from a client
///     field, so one owner can never read or edit another's setup.
class OwnerPaymentAccountService {
  /// IFSC: 4 letters, a literal 0, then 6 alphanumerics (RBI format).
  static final RegExp _ifsc = RegExp(r'^[A-Z]{4}0[A-Z0-9]{6}$');

  static final RegExp _email = RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$');

  /// Indian bank account numbers are 9-18 digits.
  static final RegExp _accountNumber = RegExp(r'^\d{9,18}$');

  /// Indian mobile: 10 digits starting 6-9.
  static final RegExp _mobile = RegExp(r'^[6-9]\d{9}$');

  /// Any PAN: 5 letters, 4 digits, 1 letter.
  static final RegExp _pan = RegExp(r'^[A-Z]{5}[0-9]{4}[A-Z]$');

  /// Business types whose Linked Account must carry the ENTITY's PAN.
  static const Set<String> _entityBusinessTypes = {
    'partnership',
    'private_limited',
    'public_limited',
    'llp',
    'trust',
    'society',
    'ngo',
  };

  OwnerPaymentAccountService({RouteOnboardingService? onboarding})
    : _onboarding = onboarding ?? RouteOnboardingService();

  final RouteOnboardingService _onboarding;

  // ---------------------------------------------------------------------
  // GET /api/payments/owner/payment-account
  // ---------------------------------------------------------------------

  /// Masked status/summary for the authenticated owner. Returns a
  /// `NOT_STARTED` shape when no setup exists yet, so the app has a stable
  /// contract to render in both states.
  Future<Map<String, dynamic>> getForOwner({required String ownerId}) async {
    if (!ParkingService.isUuid(ownerId)) {
      throw ApiError.validation('A valid owner id is required.');
    }
    final row = await Db.pool.withConnection((conn) async {
      final res = await conn.execute(
        Sql.named('''
        SELECT provider, razorpay_onboarding_status, razorpay_settlement_enabled,
               legal_name, account_type, account_holder_name, bank_last4,
               consent_accepted_at, updated_at,
               registered_address_encrypted, operating_address_encrypted,
               residential_address_encrypted, business_type, razorpay_route_tnc_accepted_at,
               stakeholder_pan_last4, stakeholder_name,
               contact_email, contact_mobile,
               (legal_pan_encrypted IS NOT NULL) AS business_pan_on_file,
               (stakeholder_pan_encrypted IS NOT NULL) AS stakeholder_pan_on_file,
               (payout_account_number_encrypted IS NOT NULL
                 AND payout_ifsc_encrypted IS NOT NULL) AS payout_details_available
        FROM owner_payment_accounts
        WHERE owner_id = @ownerId
        '''),
        parameters: {'ownerId': ownerId},
      );
      return res.isEmpty ? null : res.first.toColumnMap();
    });
    final result = maskProjection(row, ownerId: ownerId);
    if (row != null) {
      Map<String, dynamic> readAddress(Object? encrypted) {
        if (encrypted == null || encrypted.toString().isEmpty) return {};
        try {
          final decoded = jsonDecode(PayoutDetailsCipher.decrypt(encrypted.toString()));
          return decoded is Map<String, dynamic> ? decoded : {};
        } catch (_) { return {}; }
      }
      result['registeredAddress'] = readAddress(row['registered_address_encrypted']);
      result['operatingAddress'] = readAddress(row['operating_address_encrypted']);
      result['residentialAddress'] = readAddress(row['residential_address_encrypted']);
      result['businessType'] = row['business_type']?.toString() ?? '';
      result['razorpayTncAccepted'] = row['razorpay_route_tnc_accepted_at'] != null;
      result['stakeholderName'] = row['stakeholder_name']?.toString() ?? '';
      // Masked only: the full PAN is never returned to the app.
      final panLast4 = row['stakeholder_pan_last4']?.toString() ?? '';
      result['stakeholderPanMasked'] = panLast4.isEmpty
          ? ''
          : 'XXXXXX$panLast4';
      result['stakeholderPanOnFile'] = row['stakeholder_pan_on_file'] == true;
      result['businessPanOnFile'] = row['business_pan_on_file'] == true;
      // The owner's own saved contact details (used for Razorpay; the email
      // cannot change once the Linked Account exists, so the form must show
      // the saved value, not the login email).
      result['contactEmail'] = row['contact_email']?.toString() ?? '';
      result['contactMobile'] = row['contact_mobile']?.toString() ?? '';
    }

    // Provider-backed onboarding state (never invented locally).
    final onboarding = await _onboarding.viewForOwner(ownerId: ownerId);
    result['onboarding'] = onboarding;
    if (row != null) {
      result['onboardingStatus'] = onboarding['status'];
      result['settlementEnabled'] = onboarding['settlementEnabled'] == true;
    }
    return result;
  }

  // ---------------------------------------------------------------------
  // PUT /api/payments/owner/payment-account
  // ---------------------------------------------------------------------

  /// Validates and upserts the authenticated owner's setup.
  ///
  /// The full bank account number and IFSC are validated and stored encrypted
  /// (never in plaintext). `settlement_enabled` is left FALSE and the onboarding
  /// status becomes [OnboardingStatus.pending]: ParkShare does not fake a
  /// completed Razorpay Route onboarding. The encrypted destination is used by
  /// the admin-only manual settlement path instead.
  Future<Map<String, dynamic>> saveForOwner({
    required String ownerId,
    required Map<String, dynamic> body,
    bool startOnboarding = true,
  }) async {
    if (!ParkingService.isUuid(ownerId)) {
      throw ApiError.validation('A valid owner id is required.');
    }

    final legalName = _str(body['legalName']);
    final accountType = _str(body['accountType']).toUpperCase();
    final mobile = _str(body['mobile']).replaceAll(RegExp(r'\s|-'), '');
    final email = _str(body['email']).toLowerCase();
    final holder = _str(body['accountHolderName']);
    final accountNumber = _str(
      body['bankAccountNumber'],
    ).replaceAll(RegExp(r'\s|-'), '');
    final confirm = _str(
      body['confirmBankAccountNumber'],
    ).replaceAll(RegExp(r'\s|-'), '');
    final ifsc = _str(body['ifscCode']).toUpperCase().replaceAll(' ', '');
    final consent = body['consent'] == true;
    final businessType = _str(body['businessType']).toLowerCase();
    final razorpayTncAccepted = body['razorpayTncAccepted'] == true;
    final legalPan = _str(body['legalPan']).toUpperCase();
    final stakeholderPan = _str(body['stakeholderPan']).toUpperCase();
    final stakeholderName = _str(body['stakeholderName']).isEmpty
        ? legalName
        : _str(body['stakeholderName']);

    // Validation order follows the form (and keeps every original message), so
    // the first problem the owner sees is the first field on the screen.
    if (legalName.length < 2) {
      throw ApiError.validation('Legal / account holder name is required.');
    }
    if (!OwnerAccountType.all.contains(accountType)) {
      throw ApiError.validation('Select a valid account type.');
    }
    if (!_mobile.hasMatch(mobile)) {
      throw ApiError.validation('Enter a valid 10-digit mobile number.');
    }
    if (!_email.hasMatch(email) || email.length > 132) {
      throw ApiError.validation('Enter a valid email address.');
    }
    if (holder.length < 2) {
      throw ApiError.validation('Bank account holder name is required.');
    }
    if (!_accountNumber.hasMatch(accountNumber)) {
      throw ApiError.validation(
        'Enter a valid bank account number (9-18 digits).',
      );
    }
    if (accountNumber != confirm) {
      throw ApiError.validation('Bank account numbers do not match.');
    }
    if (!_ifsc.hasMatch(ifsc)) {
      throw ApiError.validation('Enter a valid IFSC code (e.g. HDFC0001234).');
    }
    if (!consent) {
      throw ApiError.validation(
        'Please accept the settlement terms to continue.',
      );
    }
    if (!RoutePayloadBuilder.razorpayBusinessTypes.contains(businessType)) {
      throw ApiError.validation('Select a valid business type.');
    }
    // Razorpay: legal_business_name 4-200 chars, letters/digits/spaces only.
    if (RoutePayloadBuilder.sanitizeName(legalName).length < 4) {
      throw ApiError.validation(
        'Legal name must contain at least 4 letters or digits.',
      );
    }
    if (legalPan.isNotEmpty && !_pan.hasMatch(legalPan)) {
      throw ApiError.validation('Enter a valid Business PAN.');
    }
    if (_entityBusinessTypes.contains(businessType) &&
        !RoutePayloadBuilder.isBusinessPan(legalPan)) {
      throw ApiError.validation(
        'Enter the Business PAN of the entity (4th character C, H, F, A, T, '
        'B, J, G or L).',
      );
    }
    if (stakeholderPan.isNotEmpty &&
        !RoutePayloadBuilder.personalPan.hasMatch(stakeholderPan)) {
      throw ApiError.validation(
        'Enter a valid personal PAN of the owner / signatory (4th character '
        'must be P).',
      );
    }
    if (stakeholderName.length < 2 || stakeholderName.length > 255) {
      throw ApiError.validation('Enter the name exactly as printed on the PAN.');
    }
    final registeredAddress = _address(body['registeredAddress'], 'registered');
    final operatingAddress = body['operatingSameAsRegistered'] == true
        ? Map<String, String>.of(registeredAddress)
        : _address(body['operatingAddress'], 'operating');
    final residentialAddress = _address(
      body['residentialAddress'],
      'residential',
      residential: true,
    );
    if (!razorpayTncAccepted) {
      throw ApiError.validation('Please accept Razorpay Route terms.');
    }

    final last4 = accountNumber.substring(accountNumber.length - 4);
    final encryptedAccount = PayoutDetailsCipher.encrypt(accountNumber);
    final encryptedIfsc = PayoutDetailsCipher.encrypt(ifsc);
    final registeredAddressEncrypted = PayoutDetailsCipher.encrypt(
      jsonEncode(registeredAddress),
    );
    final operatingAddressEncrypted = PayoutDetailsCipher.encrypt(
      jsonEncode(operatingAddress),
    );
    final residentialAddressEncrypted = PayoutDetailsCipher.encrypt(
      jsonEncode(residentialAddress),
    );
    final legalPanEncrypted = legalPan.isEmpty
        ? null
        : PayoutDetailsCipher.encrypt(legalPan);
    final stakeholderPanEncrypted = stakeholderPan.isEmpty
        ? null
        : PayoutDetailsCipher.encrypt(stakeholderPan);
    final stakeholderPanLast4 = stakeholderPan.isEmpty
        ? null
        : stakeholderPan.substring(stakeholderPan.length - 4);
    // Business PAN is kept from storage only for a business type that uses
    // one; switching to "individual" / "not yet registered" clears it.
    final keepBusinessPan =
        businessType != 'individual' && businessType != 'not_yet_registered';

    await Db.pool.withConnection((conn) async {
      await conn.runTx((tx) async {
        // A personal PAN is mandatory for Razorpay stakeholder KYC. It may be
        // omitted on an UPDATE only when one is already stored (the app never
        // receives the full PAN back, so it cannot re-send it).
        if (stakeholderPanEncrypted == null) {
          final existing = await tx.execute(
            Sql.named(
              'SELECT stakeholder_pan_encrypted FROM owner_payment_accounts '
              'WHERE owner_id = @ownerId',
            ),
            parameters: {'ownerId': ownerId},
          );
          final stored = existing.isEmpty
              ? ''
              : (existing.first.toColumnMap()['stakeholder_pan_encrypted']
                        ?.toString() ??
                    '');
          if (stored.isEmpty) {
            throw ApiError.validation(
              'Enter the personal PAN of the owner / signatory.',
            );
          }
        }

        await tx.execute(
          Sql.named(_upsertSql),
          parameters: {
            'ownerId': ownerId,
            'provider': OwnerPaymentProvider.razorpay,
            'status': OnboardingStatus.pending,
            'legalName': legalName,
            'accountType': accountType,
            'holder': holder,
            'last4': last4,
            'encryptedAccount': encryptedAccount,
            'encryptedIfsc': encryptedIfsc,
            'mobile': mobile,
            'email': email,
            'registeredAddress': registeredAddressEncrypted,
            'operatingAddress': operatingAddressEncrypted,
            'residentialAddress': residentialAddressEncrypted,
            'businessType': businessType,
            'legalPan': legalPanEncrypted,
            'keepBusinessPan': keepBusinessPan,
            'stakeholderPan': stakeholderPanEncrypted,
            'stakeholderPanLast4': stakeholderPanLast4,
            'stakeholderName': stakeholderName,
            'termsVersion': Config.razorpayRouteTermsVersion,
          },
        );
      });
    });

    // Steps 2-6: Razorpay Route onboarding. The local save above is already
    // committed, so a provider failure never loses the owner's input; the
    // failure is recorded and shown as FAILED / ACTION_REQUIRED instead.
    if (startOnboarding) {
      try {
        await _onboarding.onboard(ownerId: ownerId);
      } on ApiError catch (e) {
        if (e.statusCode >= 500) rethrow;
        // Missing / unreadable data is reported through the onboarding view.
      }
    }

    return getForOwner(ownerId: ownerId);
  }

  /// Resumes / retries the provider onboarding without re-submitting the form.
  Future<Map<String, dynamic>> retryOnboarding({required String ownerId}) async {
    await _onboarding.onboard(ownerId: ownerId);
    return getForOwner(ownerId: ownerId);
  }

  /// Refreshes the status from Razorpay (rate-limited per owner).
  Future<Map<String, dynamic>> syncOnboarding({required String ownerId}) async {
    await _onboarding.sync(ownerId: ownerId);
    return getForOwner(ownerId: ownerId);
  }

  static const String _upsertSql = '''
    INSERT INTO owner_payment_accounts (
      owner_id, provider, razorpay_onboarding_status,
      razorpay_settlement_enabled,
      legal_name, account_type, account_holder_name, bank_last4,
      payout_account_number_encrypted, payout_ifsc_encrypted,
      payout_details_updated_at,
      contact_mobile, contact_email, consent_accepted_at, updated_at,
      registered_address_encrypted, operating_address_encrypted,
      residential_address_encrypted, business_type, legal_pan_encrypted,
      stakeholder_pan_encrypted, stakeholder_pan_last4, stakeholder_name,
      razorpay_route_tnc_accepted_at, route_terms_version
    ) VALUES (
      @ownerId, @provider, @status,
      FALSE,
      @legalName, @accountType, @holder, @last4,
      @encryptedAccount, @encryptedIfsc, NOW(),
      @mobile, @email, NOW(), NOW(),
      @registeredAddress, @operatingAddress, @residentialAddress,
      @businessType, @legalPan,
      @stakeholderPan, @stakeholderPanLast4, @stakeholderName,
      NOW(), @termsVersion
    )
    ON CONFLICT (owner_id) DO UPDATE SET
      provider = @provider,
      -- Provider-derived states are owned by the onboarding service and are
      -- never overwritten by a form save.
      razorpay_onboarding_status = CASE
        WHEN COALESCE(owner_payment_accounts.razorpay_onboarding_status, '')
             IN ('', 'NOT_STARTED')
        THEN @status
        ELSE owner_payment_accounts.razorpay_onboarding_status
      END,
      legal_name = @legalName,
      account_type = @accountType,
      account_holder_name = @holder,
      bank_last4 = @last4,
      payout_account_number_encrypted = @encryptedAccount,
      payout_ifsc_encrypted = @encryptedIfsc,
      payout_details_updated_at = NOW(),
      contact_mobile = @mobile,
      contact_email = @email,
      registered_address_encrypted = @registeredAddress,
      operating_address_encrypted = @operatingAddress,
      residential_address_encrypted = @residentialAddress,
      business_type = @businessType,
      legal_pan_encrypted = CASE
        WHEN @keepBusinessPan
        THEN COALESCE(@legalPan, owner_payment_accounts.legal_pan_encrypted)
        ELSE NULL
      END,
      stakeholder_pan_encrypted = COALESCE(
        @stakeholderPan, owner_payment_accounts.stakeholder_pan_encrypted),
      stakeholder_pan_last4 = COALESCE(
        @stakeholderPanLast4, owner_payment_accounts.stakeholder_pan_last4),
      stakeholder_name = @stakeholderName,
      -- Each save is an explicit, fresh acceptance of the Route terms.
      razorpay_route_tnc_accepted_at = NOW(),
      route_terms_version = @termsVersion,
      consent_accepted_at =
        COALESCE(owner_payment_accounts.consent_accepted_at, NOW()),
      updated_at = NOW()
  ''';

  // ---------------------------------------------------------------------
  // Internals
  // ---------------------------------------------------------------------

  /// Builds the owner-facing projection. Never includes the full account
  /// number, IFSC, provider secret or linked-account id.
  ///
  /// Public (not `_`-private) so the response contract — a strict whitelist of
  /// safe keys — can be regression-tested directly.
  static Map<String, dynamic> maskProjection(
    Map<String, dynamic>? row, {
    required String ownerId,
  }) {
    if (row == null) {
      return {
        'ownerId': ownerId,
        'provider': OwnerPaymentProvider.razorpay,
        'onboardingStatus': OnboardingStatus.notStarted,
        'settlementEnabled': false,
        'setupCompleted': false,
        'accountHolderName': '',
        'legalName': '',
        'accountType': '',
        'bankLast4': '',
        'payoutDetailsAvailable': false,
        'consentAcceptedAt': null,
        'updatedAt': null,
      };
    }

    final rawStatus = (row['razorpay_onboarding_status']?.toString() ?? '')
        .trim()
        .toUpperCase();
    final status = rawStatus.isEmpty ? OnboardingStatus.notStarted : rawStatus;

    return {
      'ownerId': ownerId,
      'provider': (row['provider']?.toString() ?? '').trim().isEmpty
          ? OwnerPaymentProvider.razorpay
          : row['provider'].toString(),
      'onboardingStatus': status,
      'settlementEnabled': row['razorpay_settlement_enabled'] == true,
      'setupCompleted': true,
      'accountHolderName': row['account_holder_name']?.toString() ?? '',
      'legalName': row['legal_name']?.toString() ?? '',
      'accountType': row['account_type']?.toString() ?? '',
      'bankLast4': row['bank_last4']?.toString() ?? '',
      'payoutDetailsAvailable': row['payout_details_available'] == true,
      'consentAcceptedAt': row['consent_accepted_at']?.toString(),
      'updatedAt': row['updated_at']?.toString(),
    };
  }

  static Map<String, String> _address(
    Object? value,
    String label, {
    bool residential = false,
  }) {
    if (value is! Map) throw ApiError.validation('Enter the $label address.');
    final map = <String, String>{};
    for (final key in ['line1', 'line2', 'city', 'state', 'pinCode', 'country']) {
      map[key] = value[key]?.toString().trim() ?? '';
    }
    for (final key in ['line1', 'city', 'state', 'pinCode', 'country']) {
      if (map[key]!.isEmpty) {
        throw ApiError.validation('Complete the $label address.');
      }
    }
    if (!RegExp(r'^\d{6}$').hasMatch(map['pinCode']!)) {
      throw ApiError.validation(
        'Enter a valid 6-digit PIN code in the $label address.',
      );
    }
    // Razorpay limits: street1/street2 <= 100, state 2-32, residential city
    // up to 32 and residential street 10-255 characters.
    if (map['line1']!.length > 100 || map['line2']!.length > 100) {
      throw ApiError.validation(
        'Each $label address line must be at most 100 characters.',
      );
    }
    if (map['state']!.length < 2 || map['state']!.length > 32) {
      throw ApiError.validation('Enter a valid state in the $label address.');
    }
    if (residential) {
      final street = [
        map['line1']!,
        map['line2']!,
      ].where((s) => s.isNotEmpty).join(', ');
      if (street.length < 10) {
        throw ApiError.validation(
          'The residential street address must be at least 10 characters.',
        );
      }
      if (map['city']!.length > 32) {
        throw ApiError.validation(
          'The residential city must be at most 32 characters.',
        );
      }
    }
    final country = map['country']!.toLowerCase();
    if (country != 'india' && country != 'in') {
      throw ApiError.validation(
        'Razorpay Route payouts support Indian addresses only.',
      );
    }
    map['country'] = 'India';
    return map;
  }

  static String _str(Object? value) => value?.toString().trim() ?? '';
}
