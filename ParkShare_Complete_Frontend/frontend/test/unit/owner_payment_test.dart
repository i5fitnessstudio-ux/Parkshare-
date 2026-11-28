import 'package:flutter_test/flutter_test.dart';
import 'package:parkshare_new/shared/models/booking.dart';
import 'package:parkshare_new/shared/models/owner_payment_info.dart';
import 'package:parkshare_new/shared/utils/owner_payment_validation.dart';

/// Locks in the owner "Payments & Settlements" contract:
///  * the setup validators reject bad bank input with the right message;
///  * the owner-facing payment-account model is masked and NEVER reads a full
///    account number even if one were ever sent;
///  * a Razorpay booking is not a legacy direct-UPI booking, so the owner UI can
///    never offer a manual "Verify UPI" or expose the owner's UPI id.
void main() {
  group('OwnerPaymentValidation', () {
    test('accepts a complete, well-formed setup', () {
      expect(OwnerPaymentValidation.validateLegalName('Poorani S'), isNull);
      expect(OwnerPaymentValidation.validateAccountType('INDIVIDUAL'), isNull);
      expect(OwnerPaymentValidation.validateMobile('9876543210'), isNull);
      expect(
        OwnerPaymentValidation.validateEmail('poorani@example.com'),
        isNull,
      );
      expect(
        OwnerPaymentValidation.validateAccountHolderName('Poorani S'),
        isNull,
      );
      expect(
        OwnerPaymentValidation.validateAccountNumber('123456789012'),
        isNull,
      );
      expect(
        OwnerPaymentValidation.validateConfirmAccountNumber(
          '123456789012',
          '123456789012',
        ),
        isNull,
      );
      expect(OwnerPaymentValidation.validateIfsc('HDFC0001234'), isNull);
      expect(OwnerPaymentValidation.validateConsent(true), isNull);
    });

    test('rejects a bank account confirmation mismatch', () {
      expect(
        OwnerPaymentValidation.validateConfirmAccountNumber(
          '999999999999',
          '123456789012',
        ),
        contains('do not match'),
      );
    });

    test('rejects an invalid IFSC', () {
      expect(
        OwnerPaymentValidation.validateIfsc('HDFC1234567'),
        contains('IFSC'),
      );
      expect(
        OwnerPaymentValidation.validateIfsc('HDF0001234'),
        contains('IFSC'),
      );
    });

    test('rejects a too-short account number', () {
      expect(
        OwnerPaymentValidation.validateAccountNumber('12345'),
        contains('account number'),
      );
    });

    test('rejects an invalid email', () {
      expect(
        OwnerPaymentValidation.validateEmail('not-an-email'),
        contains('email'),
      );
    });

    test('rejects an invalid mobile number', () {
      expect(
        OwnerPaymentValidation.validateMobile('12345'),
        contains('mobile'),
      );
    });

    test('requires consent', () {
      expect(
        OwnerPaymentValidation.validateConsent(false),
        contains('settlement terms'),
      );
    });

    test('extracts the last four digits', () {
      expect(OwnerPaymentValidation.last4('123456789012'), '9012');
      expect(OwnerPaymentValidation.last4('1234'), '1234');
    });
  });

  group('OwnerPaymentAccount.fromJson is masked', () {
    test('reads only the last four digits', () {
      final account = OwnerPaymentAccount.fromJson(const {
        'ownerId': 'o_1',
        'provider': 'RAZORPAY',
        'onboardingStatus': 'PENDING',
        'settlementEnabled': false,
        'setupCompleted': true,
        'accountHolderName': 'Poorani S',
        'bankLast4': '9012',
      });

      expect(account.bankLast4, '9012');
      expect(account.maskedBank, '•••• 9012');
      expect(account.isPending, isTrue);
      expect(account.isNotStarted, isFalse);
      // A saved-but-unverified account shows Pending and settlement stays
      // NOT enabled — the app must never claim Verified/Enabled on its own.
      expect(account.statusLabel, 'Pending');
      expect(account.settlementEnabled, isFalse);
      expect(account.settlementLabel, 'Not Enabled');
    });

    test('ignores a full account number if one is ever sent', () {
      final account = OwnerPaymentAccount.fromJson(const {
        'ownerId': 'o_1',
        'bankAccountNumber': '123456789012',
        'ifscCode': 'HDFC0001234',
      });

      // No whitelisted bankLast4 → nothing is displayed, and there is no getter
      // that could surface the raw account number.
      expect(account.bankLast4, '');
      expect(account.maskedBank, isNull);
    });

    test('a missing account is NOT_STARTED', () {
      final account = OwnerPaymentAccount.fromJson(const {});
      expect(account.isNotStarted, isTrue);
      expect(account.setupCompleted, isFalse);
      expect(account.onboardingStatus, OwnerPaymentAccount.notStarted);
    });
  });

  group('OwnerEarningsSummary settlement fields', () {
    test('parses settlement totals and entries', () {
      final summary = OwnerEarningsSummary.fromJson(const {
        'ownerId': 'o_1',
        'totalEarnings': 1200,
        'pendingSettlementPaise': 95000,
        'settledPaise': 0,
        'transferCount': 2,
        'settlementEntries': [
          {
            'bookingId': 'b_1',
            'parkingName': 'Sunrise',
            'grossAmountPaise': 100000,
            'platformFeePaise': 5000,
            'ownerAmountPaise': 95000,
            'settlementStatus': 'PENDING',
            'paymentStatus': 'SUCCESS',
          },
        ],
      });

      expect(summary.pendingSettlementPaise, 95000);
      expect(summary.settledPaise, 0);
      expect(summary.transferCount, 2);
      expect(summary.settlementEntries, hasLength(1));
      expect(summary.settlementEntries.first.isSettled, isFalse);
      expect(summary.settlementEntries.first.ownerAmountPaise, 95000);
    });
  });

  group('Booking legacy-UPI vs Razorpay gating', () {
    Map<String, dynamic> base() => {
      'bookingId': 'b_1',
      'parkingId': 'p_1',
      'userId': 'u_1',
      'ownerId': 'o_1',
      'vehicleId': 'v_1',
      'amount': 500,
      'status': BookingStatus.confirmed,
      'createdAt': '2024-01-01T00:00:00.000Z',
      'updatedAt': '2024-01-01T00:00:00.000Z',
      'owner': {'id': 'o_1', 'name': 'Owner A', 'upiId': 'owner@upi'},
    };

    test('a Razorpay booking is never a legacy direct-UPI booking', () {
      final booking = Booking.fromJson({
        ...base(),
        'paymentMethod': 'RAZORPAY',
        'paymentStatus': 'SUCCESS',
      });

      expect(booking.isRazorpay, isTrue);
      expect(booking.isLegacyDirectUpi, isFalse);
      // Even though the owner has a UPI id, a Razorpay booking must not expose
      // it in the owner UI.
      expect(booking.showsOwnerUpiId, isFalse);
    });

    test('a pending direct-UPI booking is a legacy booking', () {
      final booking = Booking.fromJson({
        ...base(),
        'paymentMethod': 'UPI',
        'paymentStatus': 'UPI_PENDING_VERIFICATION',
      });

      expect(booking.isLegacyDirectUpi, isTrue);
      expect(booking.showsOwnerUpiId, isTrue);
    });

    test('a paid direct-UPI booking is no longer pending verification', () {
      final booking = Booking.fromJson({
        ...base(),
        'paymentMethod': 'UPI',
        'paymentStatus': 'SUCCESS',
      });
      expect(booking.isLegacyDirectUpi, isFalse);
    });

    test('COD is unaffected', () {
      final booking = Booking.fromJson({
        ...base(),
        'paymentMethod': 'COD',
        'paymentStatus': 'COD_PENDING',
        'status': BookingStatus.codPending,
      });
      expect(booking.isCod, isTrue);
      expect(booking.isLegacyDirectUpi, isFalse);
      expect(booking.isCodPending, isTrue);
    });
  });

  group('Razorpay Route onboarding contract', () {
    test('parses the provider-backed onboarding block', () {
      final account = OwnerPaymentAccount.fromJson({
        'ownerId': 'o1',
        'onboardingStatus': 'UNDER_REVIEW',
        'settlementEnabled': false,
        'setupCompleted': true,
        'stakeholderPanMasked': 'XXXXXX234E',
        'stakeholderPanOnFile': true,
        'onboarding': {
          'status': 'UNDER_REVIEW',
          'settlementEnabled': false,
          'routeEnabled': true,
          'providerProductStatus': 'under_review',
          'actionMessage': 'Razorpay is reviewing your details.',
          'requirements': [
            {'field': 'kyc.pan', 'reasonCode': 'document_missing', 'message': 'x'},
          ],
          'steps': {
            'linkedAccountCreated': true,
            'stakeholderCreated': true,
            'routeProductRequested': true,
            'bankDetailsSubmitted': false,
          },
          'canRetry': false,
          // A provider id must never be needed or read by the app.
          'linkedAccountId': 'acc_SHOULD_NOT_BE_READ',
        },
      });
      expect(account.isUnderReview, isTrue);
      expect(account.statusLabel, 'Under review');
      expect(account.settlementEligible, isFalse);
      expect(account.onboarding.completedSteps, 3);
      expect(account.onboarding.requirements.single.reasonCode,
          'document_missing');
      expect(account.stakeholderPanMasked, 'XXXXXX234E');
    });

    test('settlementEligible needs BOTH verified and enabled', () {
      final notEnabled = OwnerPaymentAccount.fromJson({
        'ownerId': 'o1',
        'onboardingStatus': 'VERIFIED',
        'settlementEnabled': false,
        'setupCompleted': true,
      });
      expect(notEnabled.settlementEligible, isFalse);
      final failed = OwnerPaymentAccount.fromJson({
        'ownerId': 'o1',
        'onboardingStatus': 'FAILED',
        'setupCompleted': true,
      });
      expect(failed.isFailed, isTrue);
      expect(failed.statusLabel, 'Failed');
    });

    test('earnings summary carries owner name and transfer outcomes', () {
      final summary = OwnerEarningsSummary.fromJson({
        'ownerId': 'o1',
        'ownerName': ' Owner One ',
        'totalEarnings': 100,
        'completedTransfers': 3,
        'completedTransfersPaise': '27000',
        'failedTransfers': 1,
        'transfersInProgress': 2,
      });
      expect(summary.ownerName, 'Owner One');
      expect(summary.completedTransfers, 3);
      expect(summary.completedTransfersPaise, 27000);
      expect(summary.failedTransfers, 1);
      expect(summary.transfersInProgress, 2);
    });

    test('owner-borne Razorpay fee is parsed for display', () {
      final e = OwnerSettlementEntry.fromJson({
        'grossAmountPaise': 10000,
        'platformFeePaise': 1000,
        'gatewayFeePaise': 236,
        'gatewayFeeBorneBy': 'owner',
        'ownerAmountPaise': 8764,
      });
      expect(e.gatewayFeeBorneByOwner, isTrue);
      expect(e.gatewayFeePaise, 236);
      expect(e.ownerAmountPaise, 8764);
    });

    test('settlement entry transfer labels', () {
      OwnerSettlementEntry e(String s) => OwnerSettlementEntry.fromJson({
        'grossAmountPaise': 1,
        'transferStatus': s,
      });
      expect(e('PROCESSED').transferLabel, 'TRANSFERRED');
      expect(e('INITIATED').transferLabel, 'IN PROGRESS');
      expect(e('FAILED').transferLabel, 'FAILED');
      expect(e('PENDING').transferLabel, 'NOT STARTED');
    });

    test('input sends stakeholder KYC only when entered', () {
      const base = OwnerPaymentAccountInput(
        legalName: 'Poorani S',
        accountType: 'INDIVIDUAL',
        businessType: 'individual',
        legalPan: '',
        razorpayTncAccepted: true,
        stakeholderName: 'Poorani S',
        mobile: '9876543210',
        email: 'p@example.com',
        accountHolderName: 'Poorani S',
        bankAccountNumber: '123456789012',
        confirmBankAccountNumber: '123456789012',
        ifscCode: 'HDFC0001234',
        consent: true,
        registeredAddress: {},
        operatingAddress: {},
        operatingSameAsRegistered: true,
        residentialAddress: {},
      );
      expect(base.toJson().containsKey('stakeholderPan'), isFalse);
      expect(base.toJson()['stakeholderName'], 'Poorani S');
    });
  });

  group('Route KYC validators', () {
    test('personal PAN must have P as the 4th character', () {
      expect(OwnerPaymentValidation.validateStakeholderPan('ABCPD1234E'),
          isNull);
      expect(OwnerPaymentValidation.validateStakeholderPan('AAACA1234C'),
          isNotNull);
      expect(OwnerPaymentValidation.validateStakeholderPan(''), isNotNull);
      expect(
        OwnerPaymentValidation.validateStakeholderPan('', onFile: true),
        isNull,
      );
    });

    test('entity PAN is required for companies, optional for proprietors', () {
      expect(
        OwnerPaymentValidation.validateBusinessPan('', 'private_limited'),
        isNotNull,
      );
      expect(
        OwnerPaymentValidation.validateBusinessPan(
          'ABCPD1234E',
          'private_limited',
        ),
        isNotNull,
      );
      expect(
        OwnerPaymentValidation.validateBusinessPan(
          'AAACA1234C',
          'private_limited',
        ),
        isNull,
      );
      expect(
        OwnerPaymentValidation.validateBusinessPan('', 'proprietorship'),
        isNull,
      );
      expect(OwnerPaymentValidation.businessPanApplies('individual'), isFalse);
    });

    test('Razorpay name / address limits', () {
      expect(OwnerPaymentValidation.validateLegalName('A.B'), isNotNull);
      expect(OwnerPaymentValidation.validateLegalName('Ravi K'), isNull);
      expect(OwnerPaymentValidation.validatePinCode('60001'), isNotNull);
      expect(OwnerPaymentValidation.validatePinCode('600018'), isNull);
      expect(
        OwnerPaymentValidation.validateResidentialStreet('No 1', ''),
        isNotNull,
      );
      expect(
        OwnerPaymentValidation.validateResidentialStreet('12 Anna Salai', ''),
        isNull,
      );
      expect(
        OwnerPaymentValidation.validateAddressLine('x' * 101),
        isNotNull,
      );
    });
  });
}
