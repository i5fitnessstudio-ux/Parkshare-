import 'booking.dart';

/// Payment details of the OWNER of one selected parking listing.
///
/// Returned by `GET /api/payments/parking/{parkingId}/owner` so the payment
/// screen can show (and pay) that owner's own UPI id — never a global one.
///
/// [hasUpiId] drives the UI: when the owner has not configured a UPI id the
/// screen must show "This parking owner has not configured a UPI ID yet…" and
/// push the user towards Cash on Delivery.
class OwnerPaymentInfo {
  final String parkingId;
  final String parkingName;
  final String address;
  final String? city;
  final String ownerId;
  final String ownerName;

  /// Dialler-ready number, or null when the owner has no usable phone.
  final String? ownerPhone;

  /// The owner's own UPI virtual payment address (normalised), or null.
  final String? ownerUpiId;

  final bool hasUpiId;
  final List<String> paymentMethods;
  final bool upiAvailable;
  final bool codAvailable;

  const OwnerPaymentInfo({
    required this.parkingId,
    required this.parkingName,
    required this.address,
    required this.ownerId,
    required this.ownerName,
    this.city,
    this.ownerPhone,
    this.ownerUpiId,
    this.hasUpiId = false,
    this.paymentMethods = const [PaymentMethod.upi, PaymentMethod.cod],
    this.upiAvailable = false,
    this.codAvailable = true,
  });

  /// Only UPI and COD are ever offered. Derived from [paymentMethods] but
  /// intersected with the supported set, so an unexpected server value can
  /// never surface a Card / NetBanking option.
  List<String> get availableMethods => paymentMethods
      .where((m) => PaymentMethod.all.contains(m.toUpperCase()))
      .map((m) => m.toUpperCase())
      .toSet()
      .toList();

  factory OwnerPaymentInfo.fromJson(Map<String, dynamic> json) {
    final upi = (json['ownerUpiId']?.toString() ?? '').trim().toLowerCase();
    final hasUpi = upi.isNotEmpty;
    return OwnerPaymentInfo(
      parkingId: json['parkingId']?.toString() ?? '',
      parkingName: json['parkingName']?.toString() ?? '',
      address: json['address']?.toString() ?? '',
      city: (json['city']?.toString() ?? '').trim().isEmpty
          ? null
          : json['city'].toString(),
      ownerId: json['ownerId']?.toString() ?? '',
      ownerName: json['ownerName']?.toString() ?? '',
      ownerPhone: (json['ownerPhone']?.toString() ?? '').trim().isEmpty
          ? null
          : json['ownerPhone'].toString().trim(),
      ownerUpiId: hasUpi ? upi : null,
      hasUpiId: json['hasUpiId'] == true || hasUpi,
      paymentMethods: json['paymentMethods'] is List
          ? (json['paymentMethods'] as List).map((e) => e.toString()).toList()
          : const [PaymentMethod.upi, PaymentMethod.cod],
      upiAvailable: json['upiAvailable'] == true || hasUpi,
      codAvailable: json['codAvailable'] != false,
    );
  }
}

/// Owner contact block shown to the user on the COD screen
/// ("Please contact your parking owner").
class OwnerContact {
  final String name;
  final String? phone;

  /// Optional: shown when the owner also accepts UPI.
  final String? upiId;

  final String parkingName;
  final String address;

  const OwnerContact({
    required this.name,
    required this.parkingName,
    required this.address,
    this.phone,
    this.upiId,
  });

  factory OwnerContact.fromJson(Map<String, dynamic>? json) => OwnerContact(
    name: json?['name']?.toString() ?? '',
    phone: (json?['phone']?.toString() ?? '').trim().isEmpty
        ? null
        : json!['phone'].toString().trim(),
    upiId: (json?['upiId']?.toString() ?? '').trim().isEmpty
        ? null
        : json!['upiId'].toString().trim().toLowerCase(),
    parkingName: json?['parkingName']?.toString() ?? '',
    address: json?['address']?.toString() ?? '',
  );

  bool get hasPhone => (phone ?? '').isNotEmpty;
  bool get hasUpiId => (upiId ?? '').isNotEmpty;
}

/// Owner settlement totals, **computed by the backend**.
///
/// AUDIT C-02: the owner dashboard used to derive "Total Earnings" by summing
/// `bookings.amount` for every locally-loaded booking whose status was in the
/// paid set. That is a money figure, client-side, dependent on which page of
/// bookings happened to be cached, and checked by nobody but the owner's own
/// phone. This model carries the server's aggregate instead; the dashboard
/// falls back to the local derivation only if this call fails, and says so.
class OwnerEarningsSummary {
  final String ownerId;

  /// Money the owner has actually received: SUCCESS + COD_CONFIRMED only.
  /// A `UPI_PENDING_VERIFICATION` booking is excluded server-side.
  final double totalEarnings;

  final int paidBookings;

  /// COD chosen, cash not yet handed over — worth nothing yet.
  final int codPending;

  /// UPI claimed by the customer, not yet verified by the owner. Surfaced so
  /// the owner can go and settle it.
  final int upiAwaitingVerification;

  final int pendingRequests;
  final int activeBookings;
  final int completedBookings;
  final int totalBookings;

  /// Online (Razorpay) owner share awaiting settlement, in integer paise.
  ///
  /// This is the marketplace ledger (`payment_transfers`). COD is deliberately
  /// excluded: that cash is already in the owner's hand, so it is not "pending
  /// settlement". Payment PAID does NOT imply settlement complete.
  final int pendingSettlementPaise;

  /// Owner share already paid out and recorded as settled, in integer paise.
  /// This remains 0 while Razorpay Route is disabled; once an administrator
  /// records a real manual bank/UPI payout it reflects that settlement.
  final int settledPaise;

  /// Number of settlement-ledger entries (Razorpay earnings) for this owner.
  final int transferCount;

  /// Newest-first, owner-scoped settlement entries for the Payments screen.
  final List<OwnerSettlementEntry> settlementEntries;

  /// `'server'` — recorded so the UI can label the figure's provenance.
  final String source;

  /// The authenticated owner's name, read by the backend from `users`.
  final String ownerName;

  /// Razorpay Route transfers that Razorpay reports as processed.
  final int completedTransfers;
  final int completedTransfersPaise;

  /// Razorpay Route transfers that failed (retried by ParkShare).
  final int failedTransfers;
  final int failedTransfersPaise;

  /// Transfers created at Razorpay but not yet processed.
  final int transfersInProgress;
  final int transfersInProgressPaise;

  const OwnerEarningsSummary({
    required this.ownerId,
    required this.totalEarnings,
    this.ownerName = '',
    this.completedTransfers = 0,
    this.completedTransfersPaise = 0,
    this.failedTransfers = 0,
    this.failedTransfersPaise = 0,
    this.transfersInProgress = 0,
    this.transfersInProgressPaise = 0,
    this.paidBookings = 0,
    this.codPending = 0,
    this.upiAwaitingVerification = 0,
    this.pendingRequests = 0,
    this.activeBookings = 0,
    this.completedBookings = 0,
    this.totalBookings = 0,
    this.pendingSettlementPaise = 0,
    this.settledPaise = 0,
    this.transferCount = 0,
    this.settlementEntries = const [],
    this.source = 'server',
  });

  /// Bookings waiting on the owner to confirm money, either way.
  int get awaitingOwnerVerification => codPending + upiAwaitingVerification;

  /// True when the figure came from the server rather than a client sum.
  bool get isAuthoritative => source == 'server';

  factory OwnerEarningsSummary.fromJson(Map<String, dynamic> json) {
    double d(Object? v) =>
        v is num ? v.toDouble() : double.tryParse(v?.toString() ?? '') ?? 0;
    int i(Object? v) =>
        v is num ? v.toInt() : int.tryParse(v?.toString() ?? '') ?? 0;
    final entries = json['settlementEntries'];
    return OwnerEarningsSummary(
      ownerId: json['ownerId']?.toString() ?? '',
      ownerName: (json['ownerName']?.toString() ?? '').trim(),
      completedTransfers: i(json['completedTransfers']),
      completedTransfersPaise: i(json['completedTransfersPaise']),
      failedTransfers: i(json['failedTransfers']),
      failedTransfersPaise: i(json['failedTransfersPaise']),
      transfersInProgress: i(json['transfersInProgress']),
      transfersInProgressPaise: i(json['transfersInProgressPaise']),
      totalEarnings: d(json['totalEarnings']),
      paidBookings: i(json['paidBookings']),
      codPending: i(json['codPending']),
      upiAwaitingVerification: i(json['upiAwaitingVerification']),
      pendingRequests: i(json['pendingRequests']),
      activeBookings: i(json['activeBookings']),
      completedBookings: i(json['completedBookings']),
      totalBookings: i(json['totalBookings']),
      pendingSettlementPaise: i(json['pendingSettlementPaise']),
      settledPaise: i(json['settledPaise']),
      transferCount: i(json['transferCount']),
      settlementEntries: entries is List
          ? entries
                .whereType<Map>()
                .map(
                  (e) =>
                      OwnerSettlementEntry.fromJson(e.cast<String, dynamic>()),
                )
                .toList()
          : const [],
      source: json['source']?.toString() ?? 'server',
    );
  }
}

/// One owner settlement-ledger line (a Razorpay booking's owner share).
///
/// Values are integer paise. `settlementStatus` is independent of the payment
/// status: a booking can be `PAID` while its settlement is still `PENDING`.
class OwnerSettlementEntry {
  final String? bookingId;
  final String parkingName;
  final int grossAmountPaise;
  final int platformFeePaise;
  final int ownerAmountPaise;

  /// Razorpay's actual gateway fee for this payment (0 until known).
  final int gatewayFeePaise;

  /// True when that fee was deducted from the owner's share.
  final bool gatewayFeeBorneByOwner;
  final String currency;
  final String settlementStatus;
  final String transferStatus;
  final String paymentStatus;
  final String? razorpayPaymentId;
  final DateTime? createdAt;

  const OwnerSettlementEntry({
    required this.bookingId,
    required this.parkingName,
    required this.grossAmountPaise,
    required this.platformFeePaise,
    required this.ownerAmountPaise,
    this.gatewayFeePaise = 0,
    this.gatewayFeeBorneByOwner = false,
    this.currency = 'INR',
    this.settlementStatus = 'PENDING',
    this.transferStatus = 'PENDING',
    this.paymentStatus = '',
    this.razorpayPaymentId,
    this.createdAt,
  });

  bool get isSettled => settlementStatus.toUpperCase() == 'SETTLED';

  /// Human label for the Razorpay Route transfer state of this earning.
  String get transferLabel => switch (transferStatus.toUpperCase()) {
    'PROCESSED' || 'TRANSFERRED' => 'TRANSFERRED',
    'INITIATING' || 'INITIATED' => 'IN PROGRESS',
    'FAILED' => 'FAILED',
    'REVERSED' => 'REVERSED',
    _ => 'NOT STARTED',
  };

  factory OwnerSettlementEntry.fromJson(Map<String, dynamic> json) {
    int i(Object? v) =>
        v is num ? v.toInt() : int.tryParse(v?.toString() ?? '') ?? 0;
    final rawDate = json['createdAt']?.toString();
    return OwnerSettlementEntry(
      bookingId: (json['bookingId']?.toString() ?? '').trim().isEmpty
          ? null
          : json['bookingId'].toString(),
      parkingName: json['parkingName']?.toString() ?? '',
      grossAmountPaise: i(json['grossAmountPaise']),
      platformFeePaise: i(json['platformFeePaise']),
      ownerAmountPaise: i(json['ownerAmountPaise']),
      gatewayFeePaise: i(json['gatewayFeePaise']),
      gatewayFeeBorneByOwner:
          json['gatewayFeeBorneBy']?.toString().toLowerCase() == 'owner',
      currency: json['currency']?.toString() ?? 'INR',
      settlementStatus: json['settlementStatus']?.toString() ?? 'PENDING',
      transferStatus: json['transferStatus']?.toString() ?? 'PENDING',
      paymentStatus: json['paymentStatus']?.toString() ?? '',
      razorpayPaymentId:
          (json['razorpayPaymentId']?.toString() ?? '').trim().isEmpty
          ? null
          : json['razorpayPaymentId'].toString(),
      createdAt: rawDate == null ? null : DateTime.tryParse(rawDate),
    );
  }
}

/// Owner payment / settlement account status, as returned by
/// `GET /api/payments/owner/payment-account`.
///
/// This model is intentionally masked: it only ever carries [bankLast4] and a
/// masked PAN, never a full account number, IFSC, full PAN, linked-account id
/// or provider secret. Those values are private to the owner↔backend boundary and are not
/// returned to the app after setup.
class OwnerPaymentAccount {
  final String ownerId;
  final String provider;

  /// NOT_STARTED / PENDING / VERIFIED / ACTION_REQUIRED / REJECTED.
  final String onboardingStatus;

  /// Whether ParkShare can pay this owner out through the provider. Stays
  /// false until Razorpay Route onboarding actually completes.
  final bool settlementEnabled;

  /// True once the owner has saved any setup (even if the provider has not yet
  /// verified it).
  final bool setupCompleted;

  final String accountHolderName;
  final String legalName;
  final String accountType;

  /// Last four digits only, e.g. "4582".
  final String bankLast4;
  final DateTime? consentAcceptedAt;
  final DateTime? updatedAt;
  final Map<String, String> registeredAddress;
  final Map<String, String> operatingAddress;
  final Map<String, String> residentialAddress;
  final String businessType;

  /// Name exactly as printed on the owner's / signatory's PAN.
  final String stakeholderName;

  /// Masked personal PAN, e.g. "XXXXXX234F" (never the full value).
  final String stakeholderPanMasked;
  final bool stakeholderPanOnFile;
  final bool businessPanOnFile;

  /// Razorpay Route onboarding, as reported by the backend from Razorpay.
  final OwnerRouteOnboarding onboarding;

  /// Contact details saved with the setup (sent to Razorpay).
  final String contactEmail;
  final String contactMobile;

  const OwnerPaymentAccount({
    required this.ownerId,
    this.provider = 'RAZORPAY',
    this.onboardingStatus = 'NOT_STARTED',
    this.settlementEnabled = false,
    this.setupCompleted = false,
    this.accountHolderName = '',
    this.legalName = '',
    this.accountType = '',
    this.bankLast4 = '',
    this.consentAcceptedAt,
    this.updatedAt,
    this.registeredAddress = const {},
    this.operatingAddress = const {},
    this.residentialAddress = const {},
    this.businessType = '',
    this.stakeholderName = '',
    this.stakeholderPanMasked = '',
    this.stakeholderPanOnFile = false,
    this.businessPanOnFile = false,
    this.onboarding = const OwnerRouteOnboarding(),
    this.contactEmail = '',
    this.contactMobile = '',
  });

  /// Razorpay does not allow email / business type to change once the
  /// Linked Account exists.
  bool get identityLocked => onboarding.linkedAccountCreated;

  static const String notStarted = 'NOT_STARTED';
  static const String pending = 'PENDING';
  static const String underReview = 'UNDER_REVIEW';
  static const String verified = 'VERIFIED';
  static const String actionRequired = 'ACTION_REQUIRED';
  static const String rejected = 'REJECTED';
  static const String failed = 'FAILED';

  bool get isNotStarted =>
      !setupCompleted || onboardingStatus.toUpperCase() == notStarted;
  bool get isVerified => onboardingStatus.toUpperCase() == verified;
  bool get isPending => onboardingStatus.toUpperCase() == pending;
  bool get isUnderReview => onboardingStatus.toUpperCase() == underReview;
  bool get isFailed => onboardingStatus.toUpperCase() == failed;
  bool get isRejected => onboardingStatus.toUpperCase() == rejected;
  bool get needsAction =>
      onboardingStatus.toUpperCase() == actionRequired ||
      onboardingStatus.toUpperCase() == rejected;

  /// True only when the backend reports Razorpay-verified payouts.
  bool get settlementEligible => isVerified && settlementEnabled;

  bool get hasBank => bankLast4.isNotEmpty;

  /// Masked label, e.g. "•••• 4582", or null when nothing is stored yet.
  String? get maskedBank => hasBank ? '•••• $bankLast4' : null;

  String get statusLabel => switch (onboardingStatus.toUpperCase()) {
    verified => 'Verified',
    pending => 'Pending',
    underReview => 'Under review',
    actionRequired => 'Action required',
    rejected => 'Rejected',
    failed => 'Failed',
    _ => 'Not completed',
  };

  /// Account-level settlement state. Stays "Not Enabled" until the provider
  /// (Razorpay Route) actually turns payouts on server-side — the app never
  /// advances this on its own.
  String get settlementLabel => settlementEnabled ? 'Enabled' : 'Not Enabled';

  static Map<String, String> _stringMap(Object? value) => value is Map
      ? value.map((k, v) => MapEntry(k.toString(), v?.toString() ?? ''))
      : const {};

  factory OwnerPaymentAccount.fromJson(Map<String, dynamic> json) {
    DateTime? date(Object? v) {
      final s = v?.toString();
      return (s == null || s.trim().isEmpty) ? null : DateTime.tryParse(s);
    }

    return OwnerPaymentAccount(
      ownerId: json['ownerId']?.toString() ?? '',
      provider: (json['provider']?.toString() ?? '').trim().isEmpty
          ? 'RAZORPAY'
          : json['provider'].toString(),
      onboardingStatus:
          (json['onboardingStatus']?.toString() ?? '').trim().isEmpty
          ? notStarted
          : json['onboardingStatus'].toString().trim().toUpperCase(),
      settlementEnabled: json['settlementEnabled'] == true,
      setupCompleted: json['setupCompleted'] == true,
      accountHolderName: json['accountHolderName']?.toString() ?? '',
      legalName: json['legalName']?.toString() ?? '',
      accountType: json['accountType']?.toString() ?? '',
      bankLast4: json['bankLast4']?.toString() ?? '',
      consentAcceptedAt: date(json['consentAcceptedAt']),
      updatedAt: date(json['updatedAt']),
      registeredAddress: _stringMap(json['registeredAddress']),
      operatingAddress: _stringMap(json['operatingAddress']),
      residentialAddress: _stringMap(json['residentialAddress']),
      businessType: json['businessType']?.toString() ?? '',
      stakeholderName: json['stakeholderName']?.toString() ?? '',
      stakeholderPanMasked: json['stakeholderPanMasked']?.toString() ?? '',
      stakeholderPanOnFile: json['stakeholderPanOnFile'] == true,
      businessPanOnFile: json['businessPanOnFile'] == true,
      onboarding: json['onboarding'] is Map
          ? OwnerRouteOnboarding.fromJson(
              (json['onboarding'] as Map).cast<String, dynamic>(),
            )
          : const OwnerRouteOnboarding(),
      contactEmail: json['contactEmail']?.toString() ?? '',
      contactMobile: json['contactMobile']?.toString() ?? '',
    );
  }
}

/// One Razorpay requirement, already translated by the backend into an
/// owner-safe message (no values, only field names).
class OwnerOnboardingRequirement {
  final String field;
  final String reasonCode;
  final String message;

  const OwnerOnboardingRequirement({
    required this.field,
    required this.reasonCode,
    required this.message,
  });

  factory OwnerOnboardingRequirement.fromJson(Map<String, dynamic> json) =>
      OwnerOnboardingRequirement(
        field: json['field']?.toString() ?? '',
        reasonCode: json['reasonCode']?.toString() ?? '',
        message: json['message']?.toString() ?? '',
      );
}

/// Razorpay Route onboarding progress for the signed-in owner.
///
/// Every status here comes from the backend, which derives it from actual
/// Razorpay responses. The app never upgrades it on its own.
class OwnerRouteOnboarding {
  final String status;
  final bool settlementEnabled;
  final bool routeEnabled;
  final String? providerAccountStatus;
  final String? providerProductStatus;
  final String? actionMessage;
  final List<OwnerOnboardingRequirement> requirements;
  final bool linkedAccountCreated;
  final bool stakeholderCreated;
  final bool routeProductRequested;
  final bool bankDetailsSubmitted;
  final bool canRetry;
  final DateTime? lastSyncedAt;

  const OwnerRouteOnboarding({
    this.status = OwnerPaymentAccount.notStarted,
    this.settlementEnabled = false,
    this.routeEnabled = false,
    this.providerAccountStatus,
    this.providerProductStatus,
    this.actionMessage,
    this.requirements = const [],
    this.linkedAccountCreated = false,
    this.stakeholderCreated = false,
    this.routeProductRequested = false,
    this.bankDetailsSubmitted = false,
    this.canRetry = false,
    this.lastSyncedAt,
  });

  bool get hasRequirements => requirements.isNotEmpty;

  /// Steps completed out of the four Razorpay onboarding steps.
  int get completedSteps => [
    linkedAccountCreated,
    stakeholderCreated,
    routeProductRequested,
    bankDetailsSubmitted,
  ].where((s) => s).length;

  factory OwnerRouteOnboarding.fromJson(Map<String, dynamic> json) {
    final steps = json['steps'] is Map
        ? (json['steps'] as Map).cast<String, dynamic>()
        : const <String, dynamic>{};
    final reqs = json['requirements'];
    String? str(Object? v) {
      final s = v?.toString().trim() ?? '';
      return s.isEmpty ? null : s;
    }

    return OwnerRouteOnboarding(
      status: (json['status']?.toString() ?? '').trim().isEmpty
          ? OwnerPaymentAccount.notStarted
          : json['status'].toString().trim().toUpperCase(),
      settlementEnabled: json['settlementEnabled'] == true,
      routeEnabled: json['routeEnabled'] == true,
      providerAccountStatus: str(json['providerAccountStatus']),
      providerProductStatus: str(json['providerProductStatus']),
      actionMessage: str(json['actionMessage']),
      requirements: reqs is List
          ? reqs
                .whereType<Map>()
                .map(
                  (e) => OwnerOnboardingRequirement.fromJson(
                    e.cast<String, dynamic>(),
                  ),
                )
                .toList()
          : const [],
      linkedAccountCreated: steps['linkedAccountCreated'] == true,
      stakeholderCreated: steps['stakeholderCreated'] == true,
      routeProductRequested: steps['routeProductRequested'] == true,
      bankDetailsSubmitted: steps['bankDetailsSubmitted'] == true,
      canRetry: json['canRetry'] == true,
      lastSyncedAt: DateTime.tryParse(json['lastSyncedAt']?.toString() ?? ''),
    );
  }
}

/// The owner-entered setup payload sent to
/// `PUT /api/payments/owner/payment-account`.
///
/// The full account number / IFSC live only in this request object on the
/// device: the backend validates them and stores them encrypted for an
/// administrator-executed payout, returning only a masked projection.
class OwnerPaymentAccountInput {
  final String legalName;
  final String accountType;

  /// Razorpay Route business type selected by the owner in the app.
  /// Examples: individual, proprietorship, partnership, llp, private_limited.
  final String businessType;
  final String legalPan;
  final bool razorpayTncAccepted;

  /// Owner / authorised signatory: name exactly as on PAN, and their PERSONAL
  /// PAN (4th character P). Required by Razorpay stakeholder KYC. The PAN may
  /// be left empty on an update when one is already on file.
  final String stakeholderName;
  final String stakeholderPan;

  final String mobile;
  final String email;
  final String accountHolderName;
  final String bankAccountNumber;
  final String confirmBankAccountNumber;
  final String ifscCode;
  final bool consent;
  final Map<String, String> registeredAddress;
  final Map<String, String> operatingAddress;
  final bool operatingSameAsRegistered;
  final Map<String, String> residentialAddress;

  const OwnerPaymentAccountInput({
    required this.legalName,
    required this.accountType,
    required this.businessType,
    required this.legalPan,
    required this.razorpayTncAccepted,
    this.stakeholderName = '',
    this.stakeholderPan = '',
    required this.mobile,
    required this.email,
    required this.accountHolderName,
    required this.bankAccountNumber,
    required this.confirmBankAccountNumber,
    required this.ifscCode,
    required this.consent,
    required this.registeredAddress,
    required this.operatingAddress,
    required this.operatingSameAsRegistered,
    required this.residentialAddress,
  });

  Map<String, dynamic> toJson() => {
    'legalName': legalName,
    'accountType': accountType,
    'businessType': businessType,
    'legalPan': legalPan,
    'razorpayTncAccepted': razorpayTncAccepted,
    'stakeholderName': stakeholderName,
    if (stakeholderPan.isNotEmpty) 'stakeholderPan': stakeholderPan,
    'mobile': mobile,
    'email': email,
    'accountHolderName': accountHolderName,
    'bankAccountNumber': bankAccountNumber,
    'confirmBankAccountNumber': confirmBankAccountNumber,
    'ifscCode': ifscCode,
    'consent': consent,
    'registeredAddress': registeredAddress,
    'operatingAddress': operatingAddress,
    'operatingSameAsRegistered': operatingSameAsRegistered,
    'residentialAddress': residentialAddress,
  };
}
