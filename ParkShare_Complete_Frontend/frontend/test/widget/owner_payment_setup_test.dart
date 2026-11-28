// Widget tests for the owner "Set Up Payment Account" form.
//
// Covers the client-side guarantees that matter for money safety:
//  * a mismatched confirmation blocks the submit and sends NOTHING;
//  * a valid submit sends exactly one request and the provider then holds the
//    masked account (last-4 only) the backend returned.
//
// The backend re-validates everything; these tests only prove the app does not
// fire a doomed request and does not invent a payout state.

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:parkshare_new/core/network/api_client.dart';
import 'package:parkshare_new/core/services/payment_service.dart';
import 'package:parkshare_new/core/storage/session_storage.dart';
import 'package:parkshare_new/core/storage/token_storage.dart';
import 'package:parkshare_new/modules/auth/providers/auth_provider.dart';
import 'package:parkshare_new/modules/auth/services/auth_service.dart';
import 'package:parkshare_new/modules/owner/payments/owner_payment_setup_screen.dart';
import 'package:parkshare_new/modules/owner/providers/owner_payments_provider.dart';
import 'package:parkshare_new/shared/models/user.dart';
import 'package:provider/provider.dart';

class _FakeTokenStorage extends TokenStorage {
  String? access = 'access-token';
  String? refresh = 'refresh-token';

  @override
  Future<String?> getAccessToken() async => access;

  @override
  Future<String?> getRefreshToken() async => refresh;

  @override
  Future<bool> hasTokens() async => access != null && refresh != null;

  @override
  Future<void> clear() async {
    access = null;
    refresh = null;
  }

  @override
  Future<void> saveTokens({
    required String accessToken,
    required String refreshToken,
  }) async {
    access = accessToken;
    refresh = refreshToken;
  }
}

class _FakeSessionStorage extends SessionStorage {
  User? user;
  @override
  Future<User?> getUser() async => user;
  @override
  Future<String?> getRole() async => user?.role;
  @override
  Future<void> saveSession(User user) async => this.user = user;
  @override
  Future<void> clear() async => user = null;
}

http.Response _envelope(Object? data, {int status = 200}) => http.Response(
  jsonEncode({'success': status < 400, 'message': 'ok', 'data': data}),
  status,
  headers: {'content-type': 'application/json'},
);

final _owner = User(
  id: '11111111-1111-1111-1111-111111111111',
  name: 'Owner One',
  email: 'owner@example.com',
  phone: '9876543210',
  role: UserRole.owner,
  isActive: true,
  createdAt: DateTime(2024),
);

void main() {
  late List<String> calls;
  late Map<String, dynamic> lastPutBody;
  late Map<String, dynamic> putResponse;

  MockClient client() {
    calls = [];
    lastPutBody = {};
    return MockClient((request) async {
      calls.add('${request.method} ${request.url.path}');
      if (request.method == 'GET' && request.url.path == '/api/auth/me') {
        return _envelope(_owner.toJson());
      }
      if (request.url.path == '/api/payments/owner/payment-account' &&
          request.method == 'PUT') {
        lastPutBody = jsonDecode(request.body) as Map<String, dynamic>;
        return _envelope(putResponse);
      }
      return _envelope(<String, dynamic>{});
    });
  }

  Future<(AuthProvider, OwnerPaymentsProvider)> pump(
    WidgetTester tester,
  ) async {
    // Tall enough that the whole (long) form is built and on screen.
    tester.view.physicalSize = const Size(1200, 7000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final mock = client();
    final api = ApiClient(client: mock, baseUrl: 'http://test');
    final auth = AuthProvider(
      authService: AuthService(api),
      tokenStorage: _FakeTokenStorage(),
      sessionStorage: _FakeSessionStorage(),
    );
    await auth.restoreSession();
    final payments = OwnerPaymentsProvider(
      paymentService: PaymentService(client: api),
    );

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: auth),
          ChangeNotifierProvider.value(value: payments),
        ],
        child: const MaterialApp(home: OwnerPaymentSetupScreen()),
      ),
    );
    await tester.pumpAndSettle();
    return (auth, payments);
  }

  Future<void> type(WidgetTester tester, String key, String value) async {
    await tester.enterText(find.byKey(Key(key)), value);
  }

  Future<void> tapCheckbox(WidgetTester tester, String key) async {
    await tester.tap(
      find.descendant(
        of: find.byKey(Key(key)),
        matching: find.byType(Checkbox),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> fillAddress(WidgetTester tester, String prefix) async {
    await type(tester, 'address-$prefix-line1', '12 Anna Salai, Teynampet');
    await type(tester, 'address-$prefix-city', 'Chennai');
    await type(tester, 'address-$prefix-state', 'Tamil Nadu');
    await type(tester, 'address-$prefix-pin', '600018');
  }

  Future<void> fillValid(WidgetTester tester) async {
    await type(tester, 'payment-legal-name', 'Poorani S');
    await type(tester, 'payment-stakeholder-name', 'Poorani S');
    await type(tester, 'payment-stakeholder-pan', 'ABCPD1234E');
    await type(tester, 'payment-mobile', '9876543210');
    await type(tester, 'payment-email', 'poorani@example.com');
    await fillAddress(tester, 'registered');
    await tapCheckbox(tester, 'address-operating-same');
    await fillAddress(tester, 'residential');
    await type(tester, 'payment-holder', 'Poorani S');
    await type(tester, 'payment-account-number', '123456789012');
    await type(tester, 'payment-confirm-account-number', '123456789012');
    await type(tester, 'payment-ifsc', 'HDFC0001234');
    await tapCheckbox(tester, 'payment-route-terms');
    await tapCheckbox(tester, 'payment-consent');
    await tester.pumpAndSettle();
  }

  Future<void> save(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('payment-save')));
    await tester.pumpAndSettle();
  }

  int putCount() => calls
      .where((c) => c.startsWith('PUT') && c.contains('payment-account'))
      .length;

  setUp(() {
    putResponse = const {
      'ownerId': '11111111-1111-1111-1111-111111111111',
      'provider': 'RAZORPAY',
      'onboardingStatus': 'PENDING',
      'settlementEnabled': false,
      'setupCompleted': true,
      'accountHolderName': 'Poorani S',
      'bankLast4': '9012',
      'stakeholderPanMasked': 'XXXXXX234E',
      'stakeholderPanOnFile': true,
    };
  });

  testWidgets('a mismatched confirmation blocks the submit and sends nothing', (
    tester,
  ) async {
    await pump(tester);
    await fillValid(tester);
    // Break the confirmation on purpose.
    await type(tester, 'payment-confirm-account-number', '999999999999');
    await tester.pumpAndSettle();

    await save(tester);

    expect(find.text('Bank account numbers do not match.'), findsOneWidget);
    expect(putCount(), 0);
  });

  testWidgets('a business PAN is rejected as the personal (stakeholder) PAN', (
    tester,
  ) async {
    await pump(tester);
    await fillValid(tester);
    await type(tester, 'payment-stakeholder-pan', 'AAACA1234C');
    await tester.pumpAndSettle();

    await save(tester);

    expect(
      find.text('Enter a personal PAN (the 4th character must be P).'),
      findsOneWidget,
    );
    expect(putCount(), 0);
  });

  testWidgets('a valid setup sends one request and stores the masked account', (
    tester,
  ) async {
    final (_, payments) = await pump(tester);
    await fillValid(tester);

    await save(tester);

    expect(putCount(), 1);
    // The KYC fields Razorpay needs travel in that single request.
    expect(lastPutBody['stakeholderPan'], 'ABCPD1234E');
    expect(lastPutBody['stakeholderName'], 'Poorani S');
    expect(lastPutBody['businessType'], 'individual');
    expect(lastPutBody['razorpayTncAccepted'], isTrue);
    expect(lastPutBody['operatingSameAsRegistered'], isTrue);
    // The provider now holds the backend's masked projection.
    expect(payments.account, isNotNull);
    // A valid save lands in PENDING — never VERIFIED, never settled locally.
    expect(payments.account!.isPending, isTrue);
    expect(payments.account!.isVerified, isFalse);
    // Only the masked last-4 is retained; the full number is gone.
    expect(payments.account!.bankLast4, '9012');
    expect(payments.account!.maskedBank, '•••• 9012');
    expect(payments.account!.bankLast4, isNot('123456789012'));
    expect(payments.account!.stakeholderPanMasked, 'XXXXXX234E');
    expect(payments.account!.settlementEnabled, isFalse);
    expect(payments.settlementEnabled, isFalse);
  });

  testWidgets('the app shows the status Razorpay returned, not "verified"', (
    tester,
  ) async {
    putResponse = {
      ...putResponse,
      'onboardingStatus': 'ACTION_REQUIRED',
      'onboarding': {
        'status': 'ACTION_REQUIRED',
        'settlementEnabled': false,
        'routeEnabled': true,
        'actionMessage':
            'Razorpay rejected the IFSC code. Check it and resubmit.',
        'requirements': <Map<String, dynamic>>[],
        'steps': {'linkedAccountCreated': true},
        'canRetry': true,
      },
    };
    final (_, payments) = await pump(tester);
    await fillValid(tester);
    await save(tester);

    expect(payments.account!.needsAction, isTrue);
    expect(payments.account!.isVerified, isFalse);
    // Shown on the form (status banner + snackbar); the form stays open so
    // the owner can correct the detail and resubmit.
    expect(
      find.text('Razorpay rejected the IFSC code. Check it and resubmit.'),
      findsWidgets,
    );
    expect(find.byKey(const Key('payment-provider-status')), findsOneWidget);
    expect(find.text('Razorpay verification: Action required'), findsOneWidget);
  });
}
