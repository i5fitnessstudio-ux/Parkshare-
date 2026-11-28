// Razorpay Route onboarding + transfer regression tests (database-free).
//
// Covers the pure, money- and status-critical rules:
//   * the UI status is derived ONLY from Razorpay states (never faked);
//   * Razorpay error classification -> owner action vs retry vs platform;
//   * request payloads follow Razorpay's documented field names;
//   * commission split is integer paise;
//   * transfer status mapping / ordering (out-of-order webhooks);
//   * a lost transfer response is matched by its ParkShare note;
//   * webhook payloads are stored without sensitive fields.
import 'dart:convert';

import 'package:parkshare_backend/config/config.dart';
import 'package:parkshare_backend/services/admin_settlement_service.dart'
    as admin;
import 'package:parkshare_backend/services/razorpay_payment_service.dart';
import 'package:parkshare_backend/services/razorpay_service.dart';
import 'package:parkshare_backend/services/route_onboarding_service.dart';
import 'package:test/test.dart';

import 'support/test_env.dart';

void main() {
  TestEnv.install();

  group('RouteStatusMapper.derive (no fake VERIFIED)', () {
    RouteDerivedState derive({
      bool linked = true,
      bool stakeholder = true,
      bool product = true,
      bool settlement = true,
      String? acc = 'created',
      String? prod,
      List<Map<String, dynamic>> reqs = const [],
      String? errorKind,
    }) => RouteStatusMapper.derive(
      hasLinkedAccount: linked,
      hasStakeholder: stakeholder,
      hasProduct: product,
      settlementSubmitted: settlement,
      accountStatus: acc,
      productStatus: prod,
      requirements: reqs,
      lastErrorKind: errorKind,
    );

    test('activated product + every step = VERIFIED with payouts on', () {
      final s = derive(prod: 'activated');
      expect(s.status, RouteOnboardingStatus.verified);
      expect(s.settlementEnabled, isTrue);
    });

    test('activated product but bank details never submitted is NOT verified',
        () {
      final s = derive(prod: 'activated', settlement: false);
      expect(s.status, isNot(RouteOnboardingStatus.verified));
      expect(s.settlementEnabled, isFalse);
    });

    test('a request merely accepted (requested) stays PENDING', () {
      final s = derive(prod: 'requested');
      expect(s.status, RouteOnboardingStatus.pending);
      expect(s.settlementEnabled, isFalse);
    });

    test('under_review -> UNDER_REVIEW', () {
      expect(derive(prod: 'under_review').status,
          RouteOnboardingStatus.underReview);
    });

    test('needs_clarification -> ACTION_REQUIRED', () {
      expect(derive(prod: 'needs_clarification').status,
          RouteOnboardingStatus.actionRequired);
    });

    test('open requirements after bank submission -> ACTION_REQUIRED', () {
      final s = derive(prod: 'requested', reqs: [
        {'field_reference': 'settlements.ifsc_code', 'status': 'required'},
      ]);
      expect(s.status, RouteOnboardingStatus.actionRequired);
    });

    test('field_missing requirements BEFORE bank submission are expected', () {
      final s = derive(prod: 'needs_clarification', settlement: false, reqs: [
        {'field_reference': 'settlements.account_number', 'status': 'required'},
      ]);
      // needs_clarification from Razorpay is still surfaced, never VERIFIED.
      expect(s.settlementEnabled, isFalse);
    });

    test('suspended account or product -> REJECTED, payouts off', () {
      expect(derive(acc: 'suspended', prod: 'activated').status,
          RouteOnboardingStatus.rejected);
      expect(derive(acc: 'suspended', prod: 'activated').settlementEnabled,
          isFalse);
      expect(derive(prod: 'suspended').status, RouteOnboardingStatus.rejected);
    });

    test('owner-data error -> ACTION_REQUIRED; transient -> FAILED', () {
      expect(derive(prod: null, errorKind: RouteErrorKind.ownerAction).status,
          RouteOnboardingStatus.actionRequired);
      expect(derive(prod: null, errorKind: RouteErrorKind.transient).status,
          RouteOnboardingStatus.failed);
      expect(derive(prod: null, errorKind: RouteErrorKind.locked).status,
          RouteOnboardingStatus.underReview);
    });
  });

  group('RazorpayErrorHint.classify', () {
    String? c(int status, String d, {String? field, String? reason}) =>
        RazorpayErrorHint.classify(
          status: status,
          description: d,
          field: field,
          reason: reason,
        );

    test('documented onboarding errors are recognised', () {
      expect(c(400, 'Merchant email already exists for account - x'),
          RazorpayErrorHint.emailExists);
      expect(c(400, 'Invalid IFSC Code'), RazorpayErrorHint.invalidIfsc);
      expect(c(400, 'Stakeholders cannot be more than one for Route product'),
          RazorpayErrorHint.stakeholderLimit);
      expect(
        c(400, 'Linked account does not exist',
            reason: 'linked_account_id_does_not_exist'),
        RazorpayErrorHint.linkedAccountMissing,
      );
      expect(
        c(400, 'Merchant activation form has been locked for editing by admin'),
        RazorpayErrorHint.formLocked,
      );
      expect(
        c(422, 'The beneficiary name does not match the name registered'),
        RazorpayErrorHint.beneficiaryNameMismatch,
      );
      expect(c(409, 'Field cannot be updated', reason: 'field_locked'),
          RazorpayErrorHint.formLocked);
      expect(c(400, 'The requested URL was not found on the server.'),
          RazorpayErrorHint.routeNotEnabled);
      expect(c(400, 'Transfer cannot be made due to insufficient balance'),
          RazorpayErrorHint.insufficientBalance);
      expect(c(401, 'The api key provided is invalid'),
          RazorpayErrorHint.authentication);
    });

    test('a timeout is uncertain and transient', () {
      final e = RazorpayException(0, 'x', code: 'TIMEOUT');
      expect(e.isUncertain, isTrue);
      expect(e.isTransient, isTrue);
      expect(RouteStatusMapper.errorKind(e), RouteErrorKind.transient);
    });

    test('owner-fixable errors map to OWNER_ACTION with a curated message', () {
      final e = RazorpayException(400, 'x', hint: RazorpayErrorHint.emailExists);
      expect(RouteStatusMapper.errorKind(e), RouteErrorKind.ownerAction);
      expect(RouteStatusMapper.errorMessage(e, step: 'business'),
          contains('already registered'));
    });

    test('Route not enabled / bad keys are PLATFORM, not owner errors', () {
      for (final hint in [
        RazorpayErrorHint.routeNotEnabled,
        RazorpayErrorHint.authentication,
      ]) {
        final e = RazorpayException(400, 'x', hint: hint);
        expect(RouteStatusMapper.errorKind(e), RouteErrorKind.platform);
      }
    });
  });

  group('RoutePayloadBuilder (documented Razorpay fields)', () {
    final reg = {
      'line1': '12 Anna Salai',
      'line2': 'Teynampet',
      'city': 'Chennai',
      'state': 'Tamil Nadu',
      'pinCode': '600018',
      'country': 'India',
    };

    test('linked account payload', () {
      final p = RoutePayloadBuilder.linkedAccount(
        email: 'o@example.com',
        phone: '9876543210',
        legalBusinessName: "Poorani's Parking & Co.",
        businessType: 'proprietorship',
        contactName: 'Poorani S',
        registeredAddress: reg,
        operatingAddress: reg,
        businessPan: 'ABCPD1234E', // personal PAN: must NOT go to legal_info
      );
      expect(p['type'], 'route');
      expect(p['business_type'], 'proprietorship');
      // Only letters, digits and spaces are allowed by Razorpay.
      expect(p['legal_business_name'], 'Poorani s Parking Co');
      final profile = p['profile'] as Map;
      expect(profile['category'], 'transport');
      expect(profile['subcategory'], 'parking_lots_and_garages');
      final registered = (profile['addresses'] as Map)['registered'] as Map;
      expect(registered.keys, containsAll(
          ['street1', 'street2', 'city', 'state', 'postal_code', 'country']));
      expect(registered['state'], 'TAMIL NADU');
      expect(registered['country'], 'IN');
      // Razorpay types the Linked Account postal_code as an integer.
      expect(registered['postal_code'], 600018);
      expect(p.containsKey('legal_info'), isFalse);
      // Bank details never belong to /v2/accounts.
      expect(jsonEncode(p), isNot(contains('account_number')));
      expect(jsonEncode(p), isNot(contains('ifsc')));
    });

    test('entity PAN goes to legal_info.pan', () {
      final p = RoutePayloadBuilder.linkedAccount(
        email: 'o@example.com',
        phone: '9876543210',
        legalBusinessName: 'Acme Parking Pvt Ltd',
        businessType: 'private_limited',
        contactName: 'Poorani S',
        registeredAddress: reg,
        operatingAddress: reg,
        businessPan: 'AAACA1234C',
      );
      expect((p['legal_info'] as Map)['pan'], 'AAACA1234C');
    });

    test('stakeholder payload uses kyc.pan and residential street', () {
      final p = RoutePayloadBuilder.stakeholder(
        name: 'Poorani S',
        email: 'o@example.com',
        phone: '9876543210',
        personalPan: 'ABCPD1234E',
        residentialAddress: reg,
      );
      expect((p['kyc'] as Map)['pan'], 'ABCPD1234E');
      final res = (p['addresses'] as Map)['residential'] as Map;
      expect(res['street'], '12 Anna Salai, Teynampet');
      expect(res['postal_code'], '600018');
      expect((p['phone'] as Map)['primary'], 9876543210);
    });

    test('states are normalised to the Razorpay state table', () {
      expect(RoutePayloadBuilder.normalizeState('Tamil Nadu'), 'TAMIL NADU');
      expect(RoutePayloadBuilder.normalizeState('tamilnadu'), 'TAMIL NADU');
      expect(RoutePayloadBuilder.normalizeState('TN'), 'TAMIL NADU');
      expect(RoutePayloadBuilder.normalizeState('Orissa'), 'ODISHA');
      expect(RoutePayloadBuilder.normalizeState('Jammu & Kashmir'),
          'JAMMU AND KASHMIR');
      expect(RoutePayloadBuilder.normalizeState('karnataka'), 'KARNATAKA');
    });

    test('PAN classes', () {
      expect(RoutePayloadBuilder.personalPan.hasMatch('ABCPD1234E'), isTrue);
      expect(RoutePayloadBuilder.personalPan.hasMatch('ABCCD1234E'), isFalse);
      expect(RoutePayloadBuilder.isBusinessPan('AAACA1234C'), isTrue);
      expect(RoutePayloadBuilder.isBusinessPan('ABCPD1234E'), isFalse);
    });

    test('fingerprint is stable for key order and changes with content', () {
      final a = RoutePayloadBuilder.fingerprint({'b': 1, 'a': {'y': 2, 'x': 1}});
      final b = RoutePayloadBuilder.fingerprint({'a': {'x': 1, 'y': 2}, 'b': 1});
      final c = RoutePayloadBuilder.fingerprint({'a': {'x': 1, 'y': 3}, 'b': 1});
      expect(a, b);
      expect(a, isNot(c));
      expect(a, matches(RegExp(r'^[0-9a-f]{64}$')));
    });
  });

  group('immutable Linked Account fields', () {
    test('a field Razorpay did not return is not "changed"', () {
      expect(
        RouteOnboardingService.immutableFieldsChanged(
          remote: const {'id': 'acc_1'},
          email: 'a@b.in',
          businessType: 'individual',
        ),
        isEmpty,
      );
    });
    test('case / spaces do not count as a change', () {
      expect(
        RouteOnboardingService.immutableFieldsChanged(
          remote: const {'email': ' A@B.in ', 'business_type': 'Individual'},
          email: 'a@b.in',
          businessType: 'individual',
        ),
        isEmpty,
      );
    });
    test('Razorpay storing individual as not_yet_registered is not a change',
        () {
      expect(
        RouteOnboardingService.immutableFieldsChanged(
          remote: const {
            'email': 'a@b.in',
            'business_type': 'not_yet_registered',
          },
          email: 'a@b.in',
          businessType: 'individual',
        ),
        isEmpty,
      );
    });

    test('a real change is reported by field name', () {
      expect(
        RouteOnboardingService.immutableFieldsChanged(
          remote: const {'email': 'x@b.in', 'business_type': 'proprietorship'},
          email: 'a@b.in',
          businessType: 'individual',
        ),
        ['email', 'business_type'],
      );
    });
  });

  group('owner onboarding view is a whitelist', () {
    test('never contains provider ids, PAN or bank details', () {
      final view = RouteOnboardingService.buildView(
        ownerRow: const {'razorpay_onboarding_status': 'PENDING'},
        routeRow: {
          'onboarding_status': 'ACTION_REQUIRED',
          'settlement_enabled': false,
          'linked_account_id': 'acc_SECRET123',
          'stakeholder_id': 'sth_SECRET123',
          'route_product_id': 'acc_prd_SECRET123',
          'account_status': 'created',
          'product_activation_status': 'needs_clarification',
          'settlement_submitted_at': DateTime.utc(2026),
          'requirements': [
            {
              'field_reference': 'settlements.ifsc_code',
              'reason_code': 'needs_clarification',
              'status': 'required',
            },
          ],
          'last_error_message': null,
        },
        mode: 'test',
        routeEnabled: true,
      );
      final json = jsonEncode(view);
      expect(json, isNot(contains('SECRET')));
      expect(view['status'], 'ACTION_REQUIRED');
      expect((view['requirements'] as List).single['message'],
          contains('bank details'));
      expect((view['steps'] as Map)['linkedAccountCreated'], isTrue);
      expect(view['canRetry'], isTrue);
    });

    test('no saved setup -> NOT_STARTED', () {
      final view = RouteOnboardingService.buildView(
        ownerRow: null,
        routeRow: null,
        mode: 'test',
        routeEnabled: false,
      );
      expect(view['status'], RouteOnboardingStatus.notStarted);
      expect(view['settlementEnabled'], isFalse);
    });

    test('saved but Route disabled -> PENDING, never VERIFIED', () {
      final view = RouteOnboardingService.buildView(
        ownerRow: const {'razorpay_onboarding_status': 'PENDING'},
        routeRow: null,
        mode: 'test',
        routeEnabled: false,
      );
      expect(view['status'], RouteOnboardingStatus.pending);
      expect(view['canRetry'], isFalse);
    });
  });

  group('commission + transfers (integer paise)', () {
    test('splitPaise', () {
      expect(RazorpayPaymentService.splitPaise(10000, 1000), (fee: 1000, owner: 9000));
      expect(RazorpayPaymentService.splitPaise(10001, 750), (fee: 750, owner: 9251));
      expect(RazorpayPaymentService.splitPaise(999, 0), (fee: 0, owner: 999));
      expect(RazorpayPaymentService.splitPaise(5000, 10000), (fee: 5000, owner: 0));
      final s = RazorpayPaymentService.splitPaise(12345, 1234);
      expect(s.fee + s.owner, 12345);
    });

    test('owner-borne Razorpay fee is deducted from the owner share', () {
      // ₹100 gross, 10% commission, Razorpay fee ₹2.36 (incl. GST).
      final o = RazorpayPaymentService.ownerShareAfterGatewayFee(
        grossPaise: 10000,
        platformFeePaise: 1000,
        gatewayFeePaise: 236,
        ownerBearsFee: true,
      );
      expect(o, (gatewayFee: 236, owner: 8764));
      // Platform-borne: recorded, owner share unchanged.
      final p = RazorpayPaymentService.ownerShareAfterGatewayFee(
        grossPaise: 10000,
        platformFeePaise: 1000,
        gatewayFeePaise: 236,
        ownerBearsFee: false,
      );
      expect(p, (gatewayFee: 236, owner: 9000));
      // A fee larger than the share is capped: owner never goes negative.
      final c = RazorpayPaymentService.ownerShareAfterGatewayFee(
        grossPaise: 100,
        platformFeePaise: 90,
        gatewayFeePaise: 50,
        ownerBearsFee: true,
      );
      expect(c, (gatewayFee: 10, owner: 0));
    });

    test('configured commission parses to basis points', () {
      // TestEnv sets PARKSHARE_COMMISSION_PERCENT=0.
      expect(Config.parkShareCommissionBasisPoints, 0);
      expect(Config.parkShareCommissionPercent, 0);
    });

    test('provider transfer status mapping', () {
      expect(RazorpayPaymentService.ledgerStatusFor('processed'), 'PROCESSED');
      expect(RazorpayPaymentService.ledgerStatusFor('failed'), 'FAILED');
      expect(RazorpayPaymentService.ledgerStatusFor('reversed'), 'REVERSED');
      expect(RazorpayPaymentService.ledgerStatusFor('pending'), 'INITIATED');
      expect(RazorpayPaymentService.ledgerStatusFor('created'), 'INITIATED');
    });

    test('out-of-order: a late "pending" never overwrites PROCESSED', () {
      final processed = RazorpayPaymentService.transferRank('PROCESSED');
      final initiated = RazorpayPaymentService.transferRank('INITIATED');
      expect(initiated < processed, isTrue);
      expect(RazorpayPaymentService.transferRank('REVERSED') > processed,
          isTrue);
    });

    test('a lost create response is recovered by its ParkShare note', () {
      final items = [
        {
          'id': 'trf_other',
          'recipient': 'acc_X',
          'notes': {'parkshare_payment_transfer_id': 'other-ledger'},
        },
        {
          'id': 'trf_mine',
          'recipient': 'acc_A',
          'notes': {'parkshare_payment_transfer_id': 'ledger-1'},
        },
      ];
      final t = RazorpayPaymentService.findLedgerTransfer(
        items,
        ledgerId: 'ledger-1',
        linkedAccountId: 'acc_A',
      );
      expect(t?['id'], 'trf_mine');
      // Same note but a different recipient is NOT accepted.
      expect(
        RazorpayPaymentService.findLedgerTransfer(
          items,
          ledgerId: 'ledger-1',
          linkedAccountId: 'acc_B',
        ),
        isNull,
      );
    });

    test('Razorpay collection responses are parsed (items)', () {
      final items = RazorpayService.collectionItems({
        'entity': 'collection',
        'count': 1,
        'items': [
          {'id': 'trf_1', 'status': 'pending'},
        ],
      });
      expect(items.single['id'], 'trf_1');
      expect(RazorpayService.collectionItems({'id': 'x'}), isEmpty);
    });

    test('manual settlement is blocked while a Route transfer exists', () {
      expect(admin.SettlementStatus.manualSettlementAllowed('PENDING'), isTrue);
      expect(admin.SettlementStatus.manualSettlementAllowed('FAILED'), isTrue);
      for (final s in ['INITIATING', 'INITIATED', 'PROCESSED', 'TRANSFERRED']) {
        expect(admin.SettlementStatus.manualSettlementAllowed(s), isFalse,
            reason: s);
      }
    });
  });

  group('webhook payload handling', () {
    final transferEvent = <String, dynamic>{
      'entity': 'event',
      'event': 'transfer.processed',
      'created_at': 1767225600,
      'payload': {
        'transfer': {
          'entity': {
            'id': 'trf_ABC',
            'status': 'processed',
            'recipient': 'acc_A',
            'amount': 9000,
            'notes': {'customer_email': 'someone@example.com'},
          },
        },
      },
    };

    test('entity id is extracted for every Route event type', () {
      expect(RazorpayPaymentService.webhookEntityId(transferEvent), 'trf_ABC');
      expect(
        RazorpayPaymentService.webhookEntityId({
          'payload': {
            'merchant_product': {
              'entity': {'id': 'acc_prd_1', 'merchant_id': 'acc_A'},
            },
          },
        }),
        'acc_prd_1',
      );
    });

    test('stored payload drops notes and other free-form data', () {
      final stored = jsonEncode(
        RazorpayPaymentService.sanitiseEvent(transferEvent),
      );
      expect(stored, contains('trf_ABC'));
      expect(stored, isNot(contains('someone@example.com')));
    });
  });
}
