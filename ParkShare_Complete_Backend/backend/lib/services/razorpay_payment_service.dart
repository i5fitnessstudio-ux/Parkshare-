import 'dart:convert';

import 'package:parkshare_backend/config/config.dart';
import 'package:parkshare_backend/database/db.dart';
import 'package:parkshare_backend/middleware/middleware.dart';
import 'package:parkshare_backend/models/booking.dart';
import 'package:parkshare_backend/services/booking_service.dart';
import 'package:parkshare_backend/services/razorpay_service.dart';
import 'package:parkshare_backend/services/route_onboarding_service.dart';
import 'package:postgres/postgres.dart';

/// Payment provider key stored on `payments.provider` / `payments.payment_method`
/// for Razorpay orders.
const String kRazorpayProvider = 'RAZORPAY';

/// Marketplace settlement states for a single payment.
class TransferStatus {
  TransferStatus._();
  static const String pending = 'PENDING';
  static const String initiating = 'INITIATING';
  static const String initiated = 'INITIATED';
  static const String processed = 'PROCESSED';
  static const String failed = 'FAILED';
  static const String reversed = 'REVERSED';

  /// Written by an older build that marked the row on create (before the
  /// provider confirmed processing). Still readable; never written now.
  static const String transferredLegacy = 'TRANSFERRED';
  static const String transferred = transferredLegacy;
}

class SettlementStatus {
  SettlementStatus._();
  static const String pending = 'PENDING';
  static const String settled = 'SETTLED';
}

/// Orquestra o fluxo Razorpay do ParkShare.
///
/// This is a security-critical boundary: it is the ONLY place that may turn a
/// booking into PAID/CONFIRMED for an online payment, and it does so only after
/// a gateway HMAC has been verified (checkout signature or webhook signature).
/// It never trusts an amount or an owner/linked-account id supplied by Flutter.
class RazorpayPaymentService {
  RazorpayPaymentService({RazorpayService? razorpay})
    : _razorpay = razorpay ?? RazorpayService();

  final RazorpayService _razorpay;
  final BookingService _bookings = BookingService();

  /// Onboarding sync used by Route webhooks; a newly VERIFIED owner gets
  /// their pending earnings transferred.
  late final RouteOnboardingService _onboarding = RouteOnboardingService(
    razorpay: _razorpay,
    onVerified: (ownerId) async {
      await retryPendingTransfersForOwner(ownerId);
    },
  );

  // ---------------------------------------------------------------------
  // POST /api/payments/razorpay/order
  // ---------------------------------------------------------------------

  /// Creates a server-authoritative Razorpay order for [bookingId].
  ///
  /// The amount comes from `bookings.amount` (rupees) rounded to integer paise;
  /// any amount sent by the client is ignored. Returns only public data.
  Future<Map<String, dynamic>> createOrder({
    required String bookingId,
    required String userId,
  }) async {
    if (!_razorpay.isConfigured) {
      throw ApiError(
        503,
        'Online payment is not available right now. Please use Cash on '
        'Delivery or try again later.',
      );
    }

    // Persist the mode that created this order. A test-mode payment must stay
    // audit-only: settlement refuses it even after the backend is switched to
    // live keys. Production startup validates this value; this runtime check
    // also covers a development process started without that validation.
    final gatewayMode = Config.razorpayMode;
    if (gatewayMode != 'test' && gatewayMode != 'live') {
      throw ApiError(
        503,
        'Online payment is not available right now. Please use Cash on '
        'Delivery or try again later.',
      );
    }

    // Authorization: getById throws 404/403 unless this user may see it, and
    // also confirms the booking exists.
    final booking = await _bookings.getById(bookingId, viewerId: userId);

    final status = booking['status'].toString();
    if (status == BookingStatus.requested ||
        status == BookingStatus.rejected ||
        status == BookingStatus.cancelled) {
      throw ApiError.validation(
        'Payment requires owner approval first (booking is $status).',
      );
    }
    if (status == BookingStatus.codPending) {
      throw ApiError.conflict(
        'This booking is set up for Cash on Delivery. Contact the owner or '
        'start a new booking to pay online.',
      );
    }

    // Refuse to create a second order for an already-paid booking.
    final currentPayment = booking['paymentStatus'].toString();
    if (PaymentStatus.paid.contains(currentPayment)) {
      throw ApiError.conflict('This booking has already been paid.');
    }

    final amountRupees = (booking['amount'] as num?)?.toDouble();
    if (amountRupees == null || amountRupees <= 0) {
      throw ApiError.server('Booking amount is missing.');
    }
    final amountPaise = _rupeesToPaise(amountRupees);

    // Duplicate-payment guard: before opening a NEW order, ask Razorpay about
    // every earlier open order of this booking. A late capture is reconciled
    // (booking confirmed, no second charge); an in-flight authorization blocks
    // a new order until it settles.
    await _reconcileOpenOrders(bookingId);

    final ownerName = booking['ownerName']?.toString() ?? '';
    final parkingName =
        (booking['parking'] is Map
            ? (booking['parking'] as Map)['name']?.toString()
            : null) ??
        '';
    final bookingIdCompact = bookingId.replaceAll('-', '');
    final receipt = 'ps_$bookingIdCompact';

    final order = await _razorpay.createOrder(
      amountPaise: amountPaise,
      receipt: receipt.length > 40 ? receipt.substring(0, 40) : receipt,
      notes: {'bookingId': bookingId, 'userId': userId},
    );

    final String paymentId;
    try {
      paymentId = await Db.pool.withConnection((conn) async {
        return conn.runTx((tx) async {
          // One live attempt per booking: any earlier CREATED / PENDING
          // Razorpay row is retired so the ledger stays unambiguous.
          await tx.execute(
            Sql.named('''
            UPDATE payments
            SET payment_status = 'FAILED', updated_at = NOW()
            WHERE booking_id = @bookingId
              AND payment_method = @method
              AND payment_status IN ('CREATED', 'PENDING')
            '''),
            parameters: {'bookingId': bookingId, 'method': kRazorpayProvider},
          );

          final res = await tx.execute(
            Sql.named('''
            INSERT INTO payments (
              booking_id, user_id, owner_id, amount, amount_paise, currency,
              payment_method, provider, payment_status,
              razorpay_order_id, verification_status, razorpay_mode,
              reference, updated_at
            ) VALUES (
              @bookingId, @userId, @ownerId, @amount, @amountPaise, 'INR',
              @method, 'razorpay', 'CREATED',
              @orderId, 'UNVERIFIED', @razorpayMode, @reference, NOW()
            )
            RETURNING id
            '''),
            parameters: {
              'bookingId': bookingId,
              'userId': userId,
              'ownerId': booking['ownerId'].toString(),
              'amount': amountRupees,
              'amountPaise': amountPaise,
              'method': kRazorpayProvider,
              'orderId': order.id,
              'razorpayMode': gatewayMode,
              'reference': receipt,
            },
          );
          final id = res.first.toColumnMap()['id'].toString();

          await tx.execute(
            Sql.named('''
            UPDATE bookings
            SET payment_method = @method, payment_status = 'PENDING',
                payment_reference = @reference, updated_at = NOW()
            WHERE id = @id
            '''),
            parameters: {
              'id': bookingId,
              'method': kRazorpayProvider,
              'reference': receipt,
            },
          );
          return id;
        });
      });
    } on ServerException catch (e) {
      // A duplicate order/payment id (23505) means another request won the
      // race; the caller can simply reload.
      if (e.code == '23505') {
        throw ApiError.conflict(
          'A payment is already in progress for this booking. Please refresh.',
        );
      }
      rethrow;
    }

    return {
      'paymentId': paymentId,
      'bookingId': bookingId,
      // ONLY the public key id is returned — never the key secret.
      'razorpayOrderId': order.id,
      'razorpayKeyId': Config.razorpayKeyId,
      // Integer paise, as Checkout expects.
      'amount': amountPaise,
      'currency': order.currency.isEmpty ? 'INR' : order.currency,
      'ownerName': ownerName,
      'parkingName': parkingName,
    };
  }

  Future<void> _reconcileOpenOrders(String bookingId) async {
    final open = await Db.pool.withConnection((conn) async {
      final res = await conn.execute(
        Sql.named('''
        SELECT * FROM payments
        WHERE booking_id = @bookingId
          AND payment_method = 'RAZORPAY'
          AND razorpay_order_id IS NOT NULL
          AND payment_status IN ('CREATED', 'PENDING')
        ORDER BY created_at DESC
        LIMIT 5
        '''),
        parameters: {'bookingId': bookingId},
      );
      return res.map((r) => r.toColumnMap()).toList();
    });
    for (final payment in open) {
      final orderId = payment['razorpay_order_id'].toString();
      final List<Map<String, dynamic>> attempts;
      try {
        attempts = await _razorpay.fetchOrderPayments(orderId);
      } on RazorpayException catch (e) {
        throw ApiError(
          503,
          e.userMessage.isEmpty
              ? 'Could not confirm an earlier payment attempt. Please retry.'
              : e.userMessage,
        );
      }
      for (final attempt in attempts) {
        final status = attempt['status']?.toString().toLowerCase() ?? '';
        if (status == 'captured' &&
            capturedPaymentProblem(
                  payment: attempt,
                  expectedOrderId: orderId,
                  expectedAmountPaise: _storedPaise(payment),
                ) ==
                null) {
          await _markPaid(
            payment: payment,
            razorpayPaymentId: attempt['id'].toString(),
            source: 'webhook',
          );
          throw ApiError.conflict('This booking has already been paid.');
        }
        if (status == 'authorized') {
          throw ApiError.conflict(
            'An earlier payment for this booking is still being processed by '
            'Razorpay. Please wait a few minutes before trying again.',
          );
        }
      }
    }
  }

  // ---------------------------------------------------------------------
  // POST /api/payments/razorpay/verify
  // ---------------------------------------------------------------------

  /// Verifies a Checkout callback signature and, when valid, marks the booking
  /// paid. Idempotent: repeating the same valid callback is a no-op.
  Future<Map<String, dynamic>> verifyCheckout({
    required String bookingId,
    required String userId,
    required String razorpayOrderId,
    required String razorpayPaymentId,
    required String razorpaySignature,
  }) async {
    if (razorpayOrderId.isEmpty ||
        razorpayPaymentId.isEmpty ||
        razorpaySignature.isEmpty) {
      throw ApiError.validation(
        'razorpayOrderId, razorpayPaymentId and razorpaySignature are required.',
      );
    }

    // Authorization + existence.
    await _bookings.getById(bookingId, viewerId: userId);

    final payment = await _paymentByOrder(bookingId, razorpayOrderId);
    if (payment == null) {
      throw ApiError.validation('Unknown payment order for this booking.');
    }

    final ok = RazorpayService.verifyCheckoutSignature(
      orderId: razorpayOrderId,
      paymentId: razorpayPaymentId,
      signature: razorpaySignature,
      secret: Config.razorpayKeySecret,
    );
    if (!ok) {
      throw ApiError.validation('Invalid payment signature.');
    }

    // Idempotency: a repeated, valid callback for an already-paid payment must
    // not hit the gateway again, and must never attach a DIFFERENT payment id
    // to the same order/payment row.
    if (payment['payment_status']?.toString() == PaymentStatus.success) {
      final storedPaymentId = payment['razorpay_payment_id']?.toString() ?? '';
      if (storedPaymentId.isNotEmpty && storedPaymentId != razorpayPaymentId) {
        throw ApiError.conflict(
          'This order was already settled by a different Razorpay payment.',
        );
      }
      // Heal a payment left SUCCESS without its booking/ledger writes by an
      // older non-atomic workflow. _markPaid is idempotent; if the booking is
      // genuinely no longer payable it throws instead of pretending it paid.
      await _markPaid(
        payment: payment,
        razorpayPaymentId: storedPaymentId.isEmpty
            ? razorpayPaymentId
            : storedPaymentId,
        source: 'checkout',
      );
      return _bookings.getById(bookingId, viewerId: userId);
    }

    // SECURITY: the HMAC proves the Checkout callback was not forged, but it
    // does NOT prove the payment was actually captured. Independently fetch the
    // payment from Razorpay and require:
    //   * it belongs to THIS order,
    //   * it is `captured` (not merely `authorized`),
    //   * its amount/currency match the server-stored order exactly.
    // A forged/tampered amount or a reused order can therefore never confirm a
    // booking, even if the client somehow obtains a valid signature for one.
    final Map<String, dynamic> entity;
    try {
      entity = await _razorpay.fetchPayment(razorpayPaymentId);
    } on RazorpayException catch (e) {
      if (e.statusCode == 400 || e.statusCode == 404) {
        throw ApiError.validation(
          'The payment could not be found at the payment gateway.',
        );
      }
      // Transient/transport failure: report it as unavailable so the client
      // keeps the attempt in "pending verification" and never calls it paid.
      throw ApiError(503, e.userMessage);
    }

    final problem = capturedPaymentProblem(
      payment: entity,
      expectedOrderId: razorpayOrderId,
      expectedAmountPaise: _storedPaise(payment),
    );
    if (problem != null) {
      if (problem.startsWith('not-captured:')) {
        final gatewayStatus = problem.substring('not-captured:'.length);
        if (gatewayStatus == 'failed') {
          // The signature was valid, so this is a known failure for this
          // order. Mirror it onto the booking before telling the client, so
          // the UI does not remain stuck on PENDING.
          await _markOrderFailed(razorpayOrderId);
          throw ApiError.validation(
            'Razorpay did not capture this payment. Please try again.',
          );
        }
        // `created` / `authorized` are not settled yet. Return the booking
        // unchanged so the client shows "pending verification"; a later
        // captured webhook (or a retry of this endpoint) can still complete it.
        return _bookings.getById(bookingId, viewerId: userId);
      }
      throw ApiError.validation(
        'The Razorpay payment does not match this booking ($problem).',
      );
    }

    await _markPaid(
      payment: payment,
      razorpayPaymentId: razorpayPaymentId,
      source: 'checkout',
    );

    return _bookings.getById(bookingId, viewerId: userId);
  }

  /// Returns `null` when [payment] is the captured gateway payment for
  /// [expectedOrderId] at [expectedAmountPaise]; otherwise a stable reason.
  ///
  /// Pure and public so the money-critical checks can be unit-tested without a
  /// database or network. The "not-captured:" prefix tells the caller the
  /// payment is merely not settled yet (retry later) rather than fraudulent.
  static String? capturedPaymentProblem({
    required Map<String, dynamic> payment,
    required String expectedOrderId,
    required int expectedAmountPaise,
  }) {
    final orderId = payment['order_id']?.toString() ?? '';
    if (orderId.isEmpty || orderId != expectedOrderId) {
      return 'order-mismatch';
    }

    final status = payment['status']?.toString().toLowerCase() ?? '';
    if (status != 'captured') {
      return 'not-captured:$status';
    }

    final rawAmount = payment['amount'];
    final amountPaise = rawAmount is num
        ? rawAmount.toInt()
        : int.tryParse('$rawAmount');
    if (expectedAmountPaise <= 0) return 'stored-amount-missing';
    if (amountPaise == null || amountPaise != expectedAmountPaise) {
      return 'amount-mismatch';
    }

    final currency = payment['currency']?.toString().toUpperCase() ?? '';
    if (currency.isNotEmpty && currency != 'INR') {
      return 'currency-mismatch';
    }
    return null;
  }

  /// True only for an event that proves the money was CAPTURED.
  ///
  /// `payment.authorized` is deliberately excluded: authorization is not
  /// settlement. Pure so the event classification is regression-tested.
  static bool isCapturedEvent(String event, String? entityStatus) {
    if (event != 'payment.captured' && event != 'order.paid') return false;
    return (entityStatus ?? '').toLowerCase() == 'captured';
  }

  // ---------------------------------------------------------------------
  // POST /api/webhooks/razorpay
  // ---------------------------------------------------------------------

  /// Verifies and processes a Razorpay webhook.
  ///
  /// [rawBody] MUST be the exact bytes Razorpay signed (never a re-encoded
  /// JSON). Returns a small status map so the webhook caller can answer 200.
  Future<Map<String, dynamic>> processWebhook({
    required String rawBody,
    required String signature,
    String eventIdFromHeader = '',
  }) async {
    if (!Config.razorpayWebhookConfigured) {
      throw ApiError(503, 'Webhook is not configured on this server.');
    }
    if (!RazorpayService.verifyWebhookSignature(
      rawBody: rawBody,
      signature: signature,
      secret: Config.razorpayWebhookSecret,
    )) {
      throw ApiError.validation('Invalid webhook signature.');
    }

    Map<String, dynamic> body;
    try {
      final decoded = jsonDecode(rawBody);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('not an object');
      }
      body = decoded;
    } catch (_) {
      throw ApiError.validation('Malformed webhook payload.');
    }

    final event = body['event']?.toString() ?? '';
    final entity = _paymentEntity(body);
    final transferEntity = _payloadEntity(body, 'transfer');
    final razorpayOrderId = entity?['order_id']?.toString() ?? '';
    final razorpayPaymentId = entity?['id']?.toString() ?? '';
    final entityStatus = entity?['status']?.toString() ?? '';
    final entityId = webhookEntityId(body);
    final eventKey = eventIdFromHeader.isNotEmpty
        ? eventIdFromHeader
        : _deterministicEventKey(
            event,
            entityId,
            entityStatus.isNotEmpty
                ? entityStatus
                : (transferEntity?['status']?.toString() ??
                      _productStatus(body) ??
                      ''),
          );
    final createdAt = body['created_at'];

    // Idempotency: a fully processed event_key is a no-op, but an event that
    // was inserted by an earlier attempt and then FAILED to process must be
    // allowed to retry. `ON CONFLICT DO NOTHING` made that impossible: the row
    // existed with `processed_at IS NULL`, so every Razorpay retry looked like a
    // duplicate and the payment was never applied.
    final claimed = await Db.pool.withConnection((conn) async {
      final res = await conn.execute(
        Sql.named('''
        INSERT INTO razorpay_webhook_events (
          event_key, event_type, razorpay_order_id, razorpay_payment_id,
          payload, entity_id, attempts, event_created_at
        ) VALUES (
          @key, @type, NULLIF(@orderId, ''), NULLIF(@paymentId, ''),
          @payload, NULLIF(@entityId, ''), 1, @createdAt
        )
        ON CONFLICT (event_key) DO UPDATE
        SET event_type = EXCLUDED.event_type,
            razorpay_order_id = EXCLUDED.razorpay_order_id,
            razorpay_payment_id = EXCLUDED.razorpay_payment_id,
            payload = EXCLUDED.payload,
            entity_id = EXCLUDED.entity_id,
            attempts = razorpay_webhook_events.attempts + 1
        WHERE razorpay_webhook_events.processed_at IS NULL
        RETURNING id
        '''),
        parameters: {
          'key': eventKey,
          'type': event,
          'orderId': razorpayOrderId,
          'paymentId': razorpayPaymentId,
          'payload': jsonEncode(_sanitiseEvent(body)),
          'entityId': entityId,
          'createdAt': createdAt is num
              ? DateTime.fromMillisecondsSinceEpoch(
                  createdAt.toInt() * 1000,
                  isUtc: true,
                )
              : null,
        },
      );
      return res.isNotEmpty;
    });

    if (!claimed) {
      return {'duplicate': true, 'event': event};
    }

    var handled = 'ignored';
    try {
      switch (event) {
        case 'payment.captured':
        case 'order.paid':
          handled = await _handleSuccessfulPayment(
            razorpayOrderId: razorpayOrderId,
            razorpayPaymentId: razorpayPaymentId,
            entity: entity,
          );
          break;
        case 'payment.authorized':
          // An authorization only reserves funds; it does NOT settle them.
          // Only `payment.captured` / `order.paid` with a captured entity may
          // settle a booking.
          handled = 'ignored:not-captured';
          break;
        case 'payment.failed':
          handled = await _handleFailedPayment(
            razorpayOrderId: razorpayOrderId,
          );
          break;
        case 'transfer.processed':
        case 'transfer.failed':
        case 'transfer.reversed':
          handled = await _handleTransferEvent(transferEntity);
          break;
        default:
          if (event.startsWith('product.route.') ||
              event.startsWith('account.')) {
            handled = await _handleAccountEvent(event, body);
          }
          break;
      }
    } catch (e) {
      // Leave processed_at NULL so Razorpay's retry re-runs the handler, and
      // record only the error TYPE (never a message that could carry data).
      await Db.pool.withConnection((conn) async {
        await conn.execute(
          Sql.named('''
          UPDATE razorpay_webhook_events
          SET processing_error = @err
          WHERE event_key = @key
          '''),
          parameters: {'key': eventKey, 'err': e.runtimeType.toString()},
        );
      });
      rethrow;
    }

    await Db.pool.withConnection((conn) async {
      await conn.execute(
        Sql.named('''
        UPDATE razorpay_webhook_events
        SET processed_at = NOW(), handled_as = @handled,
            processing_error = NULL
        WHERE event_key = @key
        '''),
        parameters: {'key': eventKey, 'handled': handled},
      );
    });

    return {'duplicate': false, 'event': event, 'handled': handled};
  }

  // ---------------------------------------------------------------------
  // Internals
  // ---------------------------------------------------------------------

  /// Marks a payment authoritatively paid and cascades exactly once.
  ///
  /// Re-runnable: if the payment is already SUCCESS it still ensures the
  /// booking is confirmed and the owner earning exists, so a webhook arriving
  /// after the checkout callback (or vice-versa) cannot double anything.
  Future<void> _markPaid({
    required Map<String, dynamic> payment,
    required String razorpayPaymentId,
    required String source,
  }) async {
    final paymentId = payment['id'].toString();
    final verification = source == 'webhook'
        ? 'WEBHOOK_VERIFIED'
        : 'SIGNATURE_VERIFIED';
    late String bookingId;
    late String ownerId;
    late int grossPaise;
    var duplicate = false;

    await Db.pool.withConnection((conn) async {
      await conn.runTx((tx) async {
        // Lock the payment first. All three writes below are in this one
        // transaction: payment + booking + owner ledger. If the booking can no
        // longer be confirmed (for example it was cancelled while Checkout was
        // open), the transaction rolls back instead of recording money against
        // a booking that does not exist in a payable state.
        final res = await tx.execute(
          Sql.named('''
          SELECT booking_id, owner_id, payment_status, razorpay_payment_id,
                 amount_paise, amount
          FROM payments
          WHERE id = @id
          FOR UPDATE
          '''),
          parameters: {'id': paymentId},
        );
        if (res.isEmpty) {
          throw ApiError.conflict(
            'The local payment record no longer exists. No payment was '
            'recorded; the gateway payment needs manual review or refund.',
          );
        }
        final row = res.first.toColumnMap();
        bookingId = row['booking_id']?.toString() ?? '';
        ownerId = row['owner_id']?.toString() ?? '';
        if (bookingId.isEmpty || ownerId.isEmpty) {
          throw ApiError.conflict(
            'The local payment record is incomplete. No payment was recorded; '
            'the gateway payment needs manual review or refund.',
          );
        }

        final storedPaymentId = row['razorpay_payment_id']?.toString() ?? '';
        if (storedPaymentId.isNotEmpty &&
            storedPaymentId != razorpayPaymentId) {
          throw ApiError.conflict(
            'This order was already settled by a different Razorpay payment.',
          );
        }

        grossPaise = _intOr(row['amount_paise'], 0);
        if (grossPaise <= 0) {
          grossPaise = _amountColumnToPaise(row['amount']);
        }

        // Duplicate-payment guard: if ANOTHER Razorpay payment already paid
        // this booking, record this capture for refund and stop. It must not
        // create a second owner earning or a second transfer. The booking row
        // is locked first so two captures on two different orders of the same
        // booking are serialised and the second one sees the first.
        await tx.execute(
          Sql.named('SELECT id FROM bookings WHERE id = @bookingId FOR UPDATE'),
          parameters: {'bookingId': bookingId},
        );
        final otherPaid = await tx.execute(
          Sql.named('''
          SELECT 1 FROM payments
          WHERE booking_id = @bookingId
            AND id <> @id
            AND payment_method = 'RAZORPAY'
            AND payment_status = 'SUCCESS'
            AND COALESCE(verification_status, '') <> 'DUPLICATE_REFUND_REQUIRED'
          LIMIT 1
          '''),
          parameters: {'bookingId': bookingId, 'id': paymentId},
        );
        if (otherPaid.isNotEmpty) {
          duplicate = true;
          await tx.execute(
            Sql.named('''
            UPDATE payments
            SET payment_status = 'SUCCESS',
                razorpay_payment_id = @paymentId,
                razorpay_status = 'captured',
                verification_status = 'DUPLICATE_REFUND_REQUIRED',
                paid_at = COALESCE(paid_at, NOW()),
                updated_at = NOW()
            WHERE id = @id
            '''),
            parameters: {'id': paymentId, 'paymentId': razorpayPaymentId},
          );
          return;
        }

        // Re-running is safe. A repeat may fill a missing gateway payment id
        // on an older row, but never replaces a different one.
        await tx.execute(
          Sql.named('''
          UPDATE payments
          SET payment_status = 'SUCCESS',
              razorpay_payment_id = @paymentId,
              razorpay_status = 'captured',
              verification_status = @verification,
              transaction_id = COALESCE(transaction_id, @paymentId),
              paid_at = COALESCE(paid_at, NOW()),
              verified_at = COALESCE(verified_at, NOW()),
              updated_at = NOW()
          WHERE id = @id
          '''),
          parameters: {
            'id': paymentId,
            'paymentId': razorpayPaymentId,
            'verification': verification,
          },
        );

        // Throws and rolls back everything above when the booking is no longer
        // payable. It is idempotent for an already-confirmed booking.
        await _bookings.confirmOnlinePaymentInTransaction(
          tx,
          bookingId: bookingId,
        );

        await _recordOwnerEarningInTransaction(
          tx,
          paymentId: paymentId,
          bookingId: bookingId,
          ownerId: ownerId,
          amountPaise: grossPaise,
        );
      });
    });

    if (duplicate) return;

    // Record Razorpay's ACTUAL fee for this payment on the earning (and, when
    // RAZORPAY_FEE_BORNE_BY=owner, deduct it from the owner share). Best
    // effort here; transferForPayment re-checks before any money moves.
    try {
      await _applyGatewayFee(paymentId: paymentId, razorpayPaymentId: razorpayPaymentId);
    } catch (_) {
      // Retried before the transfer.
    }

    // Route is opt-in and happens after the money state is committed. When it
    // is disabled NOTHING is transferred and the earning stays PENDING until
    // manual settlement. A Route failure is recorded on the ledger row and
    // never turns a verified payment into an error for the customer.
    if (Config.razorpayRouteEnabled) {
      try {
        await transferForPayment(paymentId);
      } catch (_) {
        // Recorded on the ledger where possible; retried by webhook /
        // owner activation / admin retry.
      }
    }
  }

  /// Persists the owner-earning / transfer row inside the caller's transaction.
  ///
  /// UNIQUE(payment_id) plus DO NOTHING makes a webhook/Checkout replay safe.
  Future<void> _recordOwnerEarningInTransaction(
    dynamic tx, {
    required String paymentId,
    required String bookingId,
    required String ownerId,
    required int amountPaise,
  }) async {
    final gross = amountPaise < 0 ? 0 : amountPaise;
    // Integer paise only; commission comes from backend configuration.
    final split = splitPaise(gross, Config.parkShareCommissionBasisPoints);
    final fee = split.fee;
    final ownerAmount = split.owner;

    await tx.execute(
      Sql.named('''
      INSERT INTO payment_transfers (
        payment_id, booking_id, owner_id,
        gross_amount_paise, platform_fee_paise, owner_amount_paise,
        currency, transfer_status, settlement_status, transfer_mode
      ) VALUES (
        @paymentId, @bookingId, @ownerId,
        @gross, @fee, @ownerAmount,
        'INR', 'PENDING', @settlement,
        (SELECT razorpay_mode FROM payments WHERE id = @paymentId)
      )
      ON CONFLICT (payment_id) DO NOTHING
      '''),
      parameters: {
        'paymentId': paymentId,
        'bookingId': bookingId,
        'ownerId': ownerId,
        'gross': gross,
        'fee': fee,
        'ownerAmount': ownerAmount,
        'settlement': SettlementStatus.pending,
      },
    );
  }

  static int _amountColumnToPaise(Object? value) {
    final rupees = value is num
        ? value.toDouble()
        : double.tryParse(value?.toString() ?? '') ?? 0;
    if (rupees <= 0) return 0;
    return (rupees * 100).round();
  }

  // ---------------------------------------------------------------------
  // Razorpay Route transfers (owner payouts)
  // ---------------------------------------------------------------------

  /// Minimum Route transfer amount documented by Razorpay (₹1).
  static const int minTransferPaise = 100;

  /// A claimed transfer whose worker died is reclaimed after this long; the
  /// reclaim first lists the payment's transfers so nothing is sent twice.
  static const Duration staleClaim = Duration(minutes: 5);

  /// Owner share in paise for [grossPaise] at [basisPoints] commission.
  /// Integer-only (round half up on the fee). Pure; unit-tested.
  static ({int fee, int owner}) splitPaise(int grossPaise, int basisPoints) {
    final gross = grossPaise < 0 ? 0 : grossPaise;
    final bp = basisPoints.clamp(0, 10000);
    final fee = (gross * bp + 5000) ~/ 10000;
    return (fee: fee, owner: gross - fee);
  }

  /// Owner share after commission and (optionally) Razorpay's fee, in paise.
  /// The fee is capped so the owner share never goes below zero. Pure;
  /// unit-tested.
  static ({int gatewayFee, int owner}) ownerShareAfterGatewayFee({
    required int grossPaise,
    required int platformFeePaise,
    required int gatewayFeePaise,
    required bool ownerBearsFee,
  }) {
    final base = grossPaise - platformFeePaise;
    final fee = gatewayFeePaise < 0 ? 0 : gatewayFeePaise;
    if (!ownerBearsFee) return (gatewayFee: fee, owner: base < 0 ? 0 : base);
    final charged = fee > base ? (base < 0 ? 0 : base) : fee;
    return (gatewayFee: charged, owner: base - charged);
  }

  /// Reads `payment.fee` (GST included) from Razorpay and writes it on the
  /// earning row exactly once, adjusting the owner share when the owner bears
  /// the fee. Returns the owner amount now on the row, or null when the fee is
  /// not available yet (nothing is changed then).
  Future<int?> _applyGatewayFee({
    required String paymentId,
    required String razorpayPaymentId,
  }) async {
    if (razorpayPaymentId.isEmpty || !_razorpay.isConfigured) return null;
    final remote = await _razorpay.fetchPayment(razorpayPaymentId);
    final fee = remote['fee'];
    if (fee is! num) return null;
    final ownerBears = Config.gatewayFeeBorneByOwner;
    return Db.pool.withConnection((conn) async {
      return conn.runTx((tx) async {
        final res = await tx.execute(
          Sql.named('''
          SELECT id, gross_amount_paise, platform_fee_paise,
                 owner_amount_paise, gateway_fee_paise
          FROM payment_transfers
          WHERE payment_id = @paymentId
          FOR UPDATE
          '''),
          parameters: {'paymentId': paymentId},
        );
        if (res.isEmpty) return null;
        final row = res.first.toColumnMap();
        if (row['gateway_fee_paise'] != null) {
          return _intOr(row['owner_amount_paise'], 0);
        }
        final split = ownerShareAfterGatewayFee(
          grossPaise: _intOr(row['gross_amount_paise'], 0),
          platformFeePaise: _intOr(row['platform_fee_paise'], 0),
          gatewayFeePaise: fee.toInt(),
          ownerBearsFee: ownerBears,
        );
        // Only an earning that has not started moving may change amount.
        final updated = await tx.execute(
          Sql.named('''
          UPDATE payment_transfers
          SET gateway_fee_paise = @fee,
              gateway_fee_borne_by = @by,
              owner_amount_paise = @owner,
              updated_at = NOW()
          WHERE id = @id
            AND gateway_fee_paise IS NULL
            AND razorpay_transfer_id IS NULL
            AND manual_payout_reference IS NULL
            AND settlement_status = 'PENDING'
            AND transfer_status IN ('PENDING', 'FAILED')
          RETURNING owner_amount_paise
          '''),
          parameters: {
            'id': row['id'].toString(),
            'fee': split.gatewayFee,
            'by': ownerBears ? 'owner' : 'platform',
            'owner': split.owner,
          },
        );
        if (updated.isEmpty) return _intOr(row['owner_amount_paise'], 0);
        return _intOr(updated.first.toColumnMap()['owner_amount_paise'], 0);
      });
    });
  }

  /// Maps a Razorpay transfer status to the ParkShare ledger status.
  /// Pure; unit-tested.
  static String ledgerStatusFor(String? providerStatus) {
    switch ((providerStatus ?? '').toLowerCase()) {
      case 'processed':
        return TransferStatus.processed;
      case 'failed':
        return TransferStatus.failed;
      case 'reversed':
      case 'partially_reversed':
        return TransferStatus.reversed;
      default:
        return TransferStatus.initiated;
    }
  }

  /// Ordering used to ignore out-of-order transfer events: a lower rank never
  /// overwrites a higher one.
  static int transferRank(String status) => switch (status) {
    TransferStatus.pending => 0,
    TransferStatus.initiating => 1,
    TransferStatus.initiated => 2,
    TransferStatus.processed => 3,
    TransferStatus.transferredLegacy => 3,
    TransferStatus.failed => 3,
    TransferStatus.reversed => 4,
    _ => 0,
  };

  /// Creates (or reconciles) the Route transfer of the owner share for ONE
  /// local payment. Safe to call repeatedly from any trigger (checkout
  /// verify, webhook, owner activation, admin retry).
  ///
  /// Eligibility is decided ONLY from the database: the payment must be a
  /// captured Razorpay payment of the server's current mode, and the owner's
  /// Linked Account for that mode must be VERIFIED by Razorpay. No owner id
  /// or account id is ever taken from a client.
  Future<String> transferForPayment(String paymentId) async {
    if (!Config.razorpayRouteEnabled || !_razorpay.isConfigured) {
      return 'skipped:route-disabled';
    }
    final mode = Config.razorpayMode;

    final row = await Db.pool.withConnection((conn) async {
      final res = await conn.execute(
        Sql.named('''
        SELECT pt.id, pt.owner_id, pt.booking_id, pt.owner_amount_paise,
               pt.gateway_fee_paise,
               pt.razorpay_transfer_id, pt.transfer_status,
               pt.settlement_status, pt.manual_payout_reference,
               p.payment_method, p.payment_status, p.razorpay_payment_id,
               p.razorpay_mode
        FROM payment_transfers pt
        JOIN payments p ON p.id = pt.payment_id
        WHERE pt.payment_id = @paymentId
        '''),
        parameters: {'paymentId': paymentId},
      );
      return res.isEmpty ? null : res.first.toColumnMap();
    });
    if (row == null) return 'skipped:no-ledger-row';

    final rzpPaymentId = row['razorpay_payment_id']?.toString() ?? '';
    if (row['payment_method']?.toString() != kRazorpayProvider ||
        row['payment_status']?.toString() != PaymentStatus.success ||
        rzpPaymentId.isEmpty) {
      return 'skipped:payment-not-captured';
    }
    // The transfer must be created with the same keys (mode) that captured
    // the payment. A test-mode payment is never paid out with live keys and
    // vice versa.
    if (row['razorpay_mode']?.toString() != mode) {
      return 'skipped:mode-mismatch';
    }
    if (row['settlement_status']?.toString() == SettlementStatus.settled ||
        (row['manual_payout_reference']?.toString() ?? '').isNotEmpty) {
      return 'skipped:already-settled';
    }
    var amount = _intOr(row['owner_amount_paise'], 0);
    final ledgerId = row['id'].toString();
    // The owner may only be paid once Razorpay's real fee is known when the
    // owner bears it; never transfer an amount that ignores the fee.
    if (row['gateway_fee_paise'] == null && Config.gatewayFeeBorneByOwner) {
      final applied = await _applyGatewayFee(
        paymentId: paymentId,
        razorpayPaymentId: rzpPaymentId,
      );
      if (applied == null) {
        await _setTransferError(ledgerId, 'GATEWAY_FEE_UNKNOWN');
        return 'skipped:gateway-fee-unknown';
      }
      amount = applied;
    }
    final ownerId = row['owner_id'].toString();
    if (amount < minTransferPaise) {
      await _setTransferError(ledgerId, 'BELOW_MINIMUM_AMOUNT');
      return 'skipped:below-minimum';
    }

    final linkedAccountId = await RouteOnboardingService.eligibleLinkedAccount(
      ownerId: ownerId,
      mode: mode,
    );
    if (linkedAccountId == null) return 'skipped:owner-not-verified';

    // ---- claim (exactly one worker may call Razorpay for this row) -------
    final claim = await Db.pool.withConnection((conn) async {
      final res = await conn.execute(
        Sql.named('''
        UPDATE payment_transfers
        SET transfer_status = 'INITIATING',
            transfer_attempts = transfer_attempts + 1,
            last_attempt_at = NOW(),
            razorpay_linked_account_id = @acc,
            transfer_mode = @mode,
            failure_reason = CASE
              WHEN transfer_status = 'FAILED' AND razorpay_transfer_id IS NOT NULL
              THEN 'previous transfer ' || razorpay_transfer_id || ' failed'
              ELSE failure_reason END,
            razorpay_transfer_id = CASE
              WHEN transfer_status = 'FAILED' THEN NULL
              ELSE razorpay_transfer_id END,
            transfer_error_code = NULL,
            updated_at = NOW()
        WHERE id = @id
          AND settlement_status <> 'SETTLED'
          AND manual_payout_reference IS NULL
          AND (
            (transfer_status = 'PENDING' AND razorpay_transfer_id IS NULL)
            OR transfer_status = 'FAILED'
            OR (transfer_status = 'INITIATING'
                AND last_attempt_at < NOW() - (@stale * INTERVAL '1 second'))
          )
        RETURNING transfer_attempts
        '''),
        parameters: {
          'id': ledgerId,
          'acc': linkedAccountId,
          'mode': mode,
          'stale': staleClaim.inSeconds,
        },
      );
      return res.isEmpty ? null : res.first.toColumnMap();
    });
    if (claim == null) return 'skipped:in-progress-or-done';
    final attempts = _intOr(claim['transfer_attempts'], 1);

    try {
      // ---- reconcile a possibly-lost earlier create ---------------------
      Map<String, dynamic>? transfer;
      if (attempts > 1) {
        final existing = await _razorpay.fetchPaymentTransfers(rzpPaymentId);
        transfer = findLedgerTransfer(
          existing,
          ledgerId: ledgerId,
          linkedAccountId: linkedAccountId,
        );
      }

      // ---- create -------------------------------------------------------
      if (transfer == null) {
        final result = await _razorpay.createTransfer(
          razorpayPaymentId: rzpPaymentId,
          amountPaise: amount,
          linkedAccountId: linkedAccountId,
          notes: {
            'parkshare_payment_transfer_id': ledgerId,
            'parkshare_booking_id': row['booking_id']?.toString() ?? '',
          },
        );
        final items = RazorpayService.collectionItems(result);
        transfer = findLedgerTransfer(
          items,
          ledgerId: ledgerId,
          linkedAccountId: linkedAccountId,
        );
        transfer ??= items.length == 1 ? items.first : null;
      }

      final transferId = transfer?['id']?.toString() ?? '';
      if (!transferId.startsWith('trf_')) {
        // Never claim success without a provider id. Leave INITIATING so the
        // next attempt reconciles by listing the payment's transfers.
        await _setTransferError(ledgerId, 'MALFORMED_RESPONSE');
        return 'uncertain:no-transfer-id';
      }
      await _applyTransferState(
        ledgerId: ledgerId,
        transferId: transferId,
        providerStatus: transfer!['status']?.toString(),
        errorCode: _transferErrorCode(transfer),
        authoritative: true,
      );
      return 'initiated:${ledgerStatusFor(transfer['status']?.toString())}';
    } on RazorpayException catch (e) {
      if (e.isUncertain) {
        // The request may have reached Razorpay: stay INITIATING; a reclaim
        // after [staleClaim] lists the payment's transfers before retrying.
        await _setTransferError(ledgerId, e.code ?? 'TIMEOUT');
        return 'uncertain:${e.code}';
      }
      await Db.pool.withConnection((conn) async {
        await conn.execute(
          Sql.named('''
          UPDATE payment_transfers
          SET transfer_status = 'FAILED',
              transfer_error_code = @code,
              failure_reason = @reason,
              updated_at = NOW()
          WHERE id = @id AND transfer_status = 'INITIATING'
          '''),
          parameters: {
            'id': ledgerId,
            'code': e.hint ?? e.code ?? 'HTTP_${e.statusCode}',
            'reason': '${e.code ?? 'ERROR'} (${e.statusCode})',
          },
        );
      });
      return 'failed:${e.hint ?? e.code}';
    }
  }

  /// The transfer in [items] created for ledger row [ledgerId], matched by
  /// the ParkShare note (and recipient). Pure; unit-tested.
  static Map<String, dynamic>? findLedgerTransfer(
    List<Map<String, dynamic>> items, {
    required String ledgerId,
    required String linkedAccountId,
  }) {
    for (final t in items) {
      final notes = t['notes'];
      final note = notes is Map
          ? notes['parkshare_payment_transfer_id']?.toString()
          : null;
      final recipient = t['recipient']?.toString() ?? '';
      if (note == ledgerId &&
          (recipient.isEmpty || recipient == linkedAccountId)) {
        return t;
      }
    }
    return null;
  }

  /// Retries every eligible, not-yet-transferred earning of [ownerId]. Called
  /// when an owner's Linked Account becomes VERIFIED.
  Future<Map<String, int>> retryPendingTransfersForOwner(String ownerId) =>
      _retryTransfers(ownerId: ownerId);

  /// ADMIN: retries pending / failed / stale transfers (current mode only).
  Future<Map<String, int>> retryTransfers({int limit = 50}) =>
      _retryTransfers(limit: limit);

  Future<Map<String, int>> _retryTransfers({
    String? ownerId,
    int limit = 50,
  }) async {
    final outcome = <String, int>{};
    if (!Config.razorpayRouteEnabled || !_razorpay.isConfigured) {
      outcome['skipped:route-disabled'] = 1;
      return outcome;
    }
    final ids = await Db.pool.withConnection((conn) async {
      final res = await conn.execute(
        Sql.named('''
        SELECT pt.payment_id
        FROM payment_transfers pt
        JOIN payments p ON p.id = pt.payment_id
        WHERE p.payment_method = 'RAZORPAY'
          AND p.payment_status = 'SUCCESS'
          AND p.razorpay_mode = @mode
          AND pt.settlement_status <> 'SETTLED'
          AND pt.manual_payout_reference IS NULL
          AND (@ownerId = '' OR pt.owner_id::text = @ownerId)
          AND (
            pt.transfer_status IN ('PENDING', 'FAILED')
            OR (pt.transfer_status = 'INITIATING'
                AND pt.last_attempt_at < NOW() - (@stale * INTERVAL '1 second'))
          )
        ORDER BY pt.created_at ASC
        LIMIT @limit
        '''),
        parameters: {
          'mode': Config.razorpayMode,
          'ownerId': ownerId ?? '',
          'stale': staleClaim.inSeconds,
          'limit': limit.clamp(1, 500),
        },
      );
      return res.map((r) => r.toColumnMap()['payment_id'].toString()).toList();
    });
    for (final id in ids) {
      String result;
      try {
        result = await transferForPayment(id);
      } catch (_) {
        result = 'error';
      }
      final key = result.split(':').first;
      outcome[key] = (outcome[key] ?? 0) + 1;
    }
    return outcome;
  }

  /// Writes a provider transfer state onto the ledger row, never moving it
  /// backwards (out-of-order webhooks are harmless).
  Future<void> _applyTransferState({
    required String ledgerId,
    required String transferId,
    required String? providerStatus,
    required String? errorCode,
    required bool authoritative,
  }) async {
    final next = ledgerStatusFor(providerStatus);
    await Db.pool.withConnection((conn) async {
      await conn.runTx((tx) async {
        final cur = await tx.execute(
          Sql.named('''
          SELECT transfer_status, razorpay_transfer_id
          FROM payment_transfers WHERE id = @id FOR UPDATE
          '''),
          parameters: {'id': ledgerId},
        );
        if (cur.isEmpty) return;
        final current = cur.first.toColumnMap();
        final currentStatus = current['transfer_status']?.toString() ?? '';
        final currentId = current['razorpay_transfer_id']?.toString() ?? '';
        if (currentId.isNotEmpty && currentId != transferId) return;
        final rankNow = transferRank(currentStatus);
        final rankNext = transferRank(next);
        if (rankNext < rankNow) return;
        if (rankNext == rankNow && currentStatus != next && !authoritative) {
          return;
        }
        await tx.execute(
          Sql.named('''
          UPDATE payment_transfers
          SET razorpay_transfer_id = @tid,
              razorpay_transfer_status = @provider,
              transfer_status = @status,
              transfer_initiated_at = COALESCE(transfer_initiated_at, NOW()),
              transfer_processed_at = CASE WHEN @status = 'PROCESSED'
                THEN COALESCE(transfer_processed_at, NOW())
                ELSE transfer_processed_at END,
              settlement_status = CASE WHEN @status = 'PROCESSED'
                THEN 'SETTLED'
                WHEN @status = 'REVERSED' THEN 'PENDING'
                ELSE settlement_status END,
              settled_at = CASE WHEN @status = 'PROCESSED'
                THEN COALESCE(settled_at, NOW())
                WHEN @status = 'REVERSED' THEN NULL
                ELSE settled_at END,
              transfer_error_code = @error,
              provider_status_at = NOW(),
              updated_at = NOW()
          WHERE id = @id
          '''),
          parameters: {
            'id': ledgerId,
            'tid': transferId,
            'provider': providerStatus,
            'status': next,
            'error': errorCode,
          },
        );
      });
    });
  }

  Future<void> _setTransferError(String ledgerId, String code) async {
    await Db.pool.withConnection((conn) async {
      await conn.execute(
        Sql.named('''
        UPDATE payment_transfers
        SET transfer_error_code = @code, updated_at = NOW()
        WHERE id = @id
        '''),
        parameters: {'id': ledgerId, 'code': code},
      );
    });
  }

  static String? _transferErrorCode(Map<String, dynamic>? transfer) {
    final error = transfer?['error'];
    if (error is! Map) return null;
    final code = error['code']?.toString() ?? '';
    final reason = error['reason']?.toString() ?? '';
    final pick = reason.isNotEmpty ? reason : code;
    if (pick.isEmpty) return null;
    return RegExp(r'^[A-Za-z0-9_.]{1,80}$').hasMatch(pick) ? pick : null;
  }

  /// `transfer.processed` / `transfer.failed` / `transfer.reversed`.
  ///
  /// The transfer is re-fetched from Razorpay (authoritative) when possible;
  /// the signed event payload is the fallback and can never move a row
  /// backwards. Transfers that are not ParkShare's (e.g. another project on
  /// the same merchant) are ignored.
  Future<String> _handleTransferEvent(Map<String, dynamic>? entity) async {
    final transferId = entity?['id']?.toString() ?? '';
    if (!transferId.startsWith('trf_')) return 'ignored:no-transfer';
    final notes = entity?['notes'];
    final ledgerNote = notes is Map
        ? notes['parkshare_payment_transfer_id']?.toString() ?? ''
        : '';

    final ledger = await Db.pool.withConnection((conn) async {
      final res = await conn.execute(
        Sql.named('''
        SELECT id FROM payment_transfers
        WHERE razorpay_transfer_id = @tid
           OR (@note <> '' AND id::text = @note
               AND razorpay_transfer_id IS NULL
               AND transfer_status = 'INITIATING')
        LIMIT 1
        '''),
        parameters: {'tid': transferId, 'note': ledgerNote},
      );
      return res.isEmpty ? null : res.first.toColumnMap();
    });
    if (ledger == null) return 'ignored:unknown-transfer';

    Map<String, dynamic> state = entity!;
    var authoritative = false;
    try {
      state = await _razorpay.fetchTransfer(transferId);
      authoritative = true;
    } on RazorpayException {
      // Fall back to the signed payload.
    }
    await _applyTransferState(
      ledgerId: ledger['id'].toString(),
      transferId: transferId,
      providerStatus: state['status']?.toString(),
      errorCode: _transferErrorCode(state),
      authoritative: authoritative,
    );
    return 'transfer:${ledgerStatusFor(state['status']?.toString())}';
  }

  /// `product.route.*` / `account.*`: re-sync the owner's onboarding.
  Future<String> _handleAccountEvent(
    String event,
    Map<String, dynamic> body,
  ) async {
    final payload = body['payload'];
    String accountId = '';
    String? productStatus;
    var requirements = <Map<String, dynamic>>[];
    if (payload is Map) {
      final product = payload['merchant_product'];
      if (product is Map) {
        final entity = product['entity'];
        if (entity is Map) {
          accountId = entity['merchant_id']?.toString() ?? '';
          productStatus = entity['activation_status']?.toString();
        }
        final data = product['data'];
        if (data is Map && data['requirements'] is List) {
          requirements = [
            for (final r in data['requirements'] as List)
              if (r is Map) r.cast<String, dynamic>(),
          ];
        }
      }
      final account = payload['account'];
      if (accountId.isEmpty && account is Map) {
        final entity = account['entity'];
        if (entity is Map) accountId = entity['id']?.toString() ?? '';
      }
    }
    if (!accountId.startsWith('acc_')) return 'ignored:no-account';
    final createdAt = body['created_at'];
    return _onboarding.syncByLinkedAccount(
      accountId,
      fallbackProductStatus: productStatus,
      fallbackRequirements: requirements,
      eventAt: createdAt is num
          ? DateTime.fromMillisecondsSinceEpoch(
              createdAt.toInt() * 1000,
              isUtc: true,
            )
          : null,
    );
  }

  Future<String> _handleSuccessfulPayment({
    required String razorpayOrderId,
    required String razorpayPaymentId,
    required Map<String, dynamic>? entity,
  }) async {
    if (razorpayOrderId.isEmpty) return 'ignored:no-order';
    if (razorpayPaymentId.isEmpty) return 'ignored:no-payment';

    // Only a captured entity proves settlement. An `authorized` payment can
    // still fail or expire, so it must never confirm a booking.
    if (!isCapturedEvent('payment.captured', entity?['status']?.toString())) {
      return 'ignored:not-captured';
    }

    final payment = await _paymentByOrderIdOnly(razorpayOrderId);
    if (payment == null) return 'ignored:unknown-order';

    // The payment id must belong to this order (the gateway entity carries
    // both, and we only look up by that order id).
    final eventOrderId = entity?['order_id']?.toString() ?? '';
    if (eventOrderId.isNotEmpty && eventOrderId != razorpayOrderId) {
      return 'ignored:order-mismatch';
    }

    // Strict amount check: Razorpay signs the amount, but a server-side amount
    // that is missing or different must never be marked paid.
    final storedPaise = _storedPaise(payment);
    final eventPaise = _intOr(entity?['amount'], 0);
    if (storedPaise <= 0 || eventPaise != storedPaise) {
      return 'ignored:amount-mismatch';
    }
    final currency = entity?['currency']?.toString().toUpperCase() ?? '';
    if (currency.isNotEmpty && currency != 'INR') {
      return 'ignored:currency-mismatch';
    }

    await _markPaid(
      payment: payment,
      razorpayPaymentId: razorpayPaymentId,
      source: 'webhook',
    );
    return 'paid';
  }

  Future<String> _handleFailedPayment({required String razorpayOrderId}) async {
    if (razorpayOrderId.isEmpty) return 'ignored:no-order';
    await _markOrderFailed(razorpayOrderId);
    return 'failed';
  }

  /// Mirrors a gateway failure onto both the payment and the booking row.
  ///
  /// The original code updated only `payments`. The Flutter payment screen
  /// reads `bookings.paymentStatus`, so a failed online attempt kept showing
  /// `PENDING` and could not be distinguished from an attempt in progress.
  ///
  /// Both writes are in one transaction, and neither can overwrite a SUCCESS
  /// row. A late `payment.failed` event therefore cannot erase a captured
  /// payment.
  Future<void> _markOrderFailed(String razorpayOrderId) async {
    await Db.pool.withConnection((conn) async {
      await conn.runTx((tx) async {
        await tx.execute(
          Sql.named('''
          UPDATE payments
          SET payment_status = 'FAILED', razorpay_status = 'failed',
              verification_status = 'GATEWAY_FAILED', updated_at = NOW()
          WHERE razorpay_order_id = @orderId
            AND payment_status <> 'SUCCESS'
          '''),
          parameters: {'orderId': razorpayOrderId},
        );
        await tx.execute(
          Sql.named('''
          UPDATE bookings b
          SET payment_status = 'FAILED', updated_at = NOW()
          WHERE b.id IN (
            SELECT p.booking_id
            FROM payments p
            WHERE p.razorpay_order_id = @orderId
              AND p.payment_status = 'FAILED'
          )
            AND b.payment_method = 'RAZORPAY'
            AND b.payment_status <> 'SUCCESS'
            AND b.status IN ('ACCEPTED', 'PAYMENT_PENDING')
          '''),
          parameters: {'orderId': razorpayOrderId},
        );
      });
    });
  }

  Future<Map<String, dynamic>?> _paymentByOrder(
    String bookingId,
    String orderId,
  ) async {
    final res = await Db.pool.withConnection((conn) async {
      return conn.execute(
        Sql.named('''
        SELECT * FROM payments
        WHERE booking_id = @bookingId
          AND razorpay_order_id = @orderId
          AND payment_method = @method
        ORDER BY created_at DESC
        LIMIT 1
        '''),
        parameters: {
          'bookingId': bookingId,
          'orderId': orderId,
          'method': kRazorpayProvider,
        },
      );
    });
    if (res.isEmpty) return null;
    return res.first.toColumnMap();
  }

  Future<Map<String, dynamic>?> _paymentByOrderIdOnly(String orderId) async {
    final res = await Db.pool.withConnection((conn) async {
      return conn.execute(
        Sql.named('''
        SELECT * FROM payments
        WHERE razorpay_order_id = @orderId
        ORDER BY created_at DESC
        LIMIT 1
        '''),
        parameters: {'orderId': orderId},
      );
    });
    if (res.isEmpty) return null;
    return res.first.toColumnMap();
  }

  /// Integer paise for a payment row (never derived unsafely elsewhere).
  static int _storedPaise(Map<String, dynamic> payment) {
    final paise = payment['amount_paise'];
    if (paise is num) return paise.toInt();
    final parsed = int.tryParse('$paise');
    if (parsed != null && parsed > 0) return parsed;
    final rupees = (payment['amount'] as num?)?.toDouble() ?? 0;
    if (rupees <= 0) return 0;
    return rupeesToPaise(rupees);
  }

  /// Razorpay payment entity from a webhook body.
  static Map<String, dynamic>? _paymentEntity(Map<String, dynamic> body) {
    final payload = body['payload'];
    if (payload is! Map) return null;
    final payment = payload['payment'];
    if (payment is! Map) return null;
    final entity = payment['entity'];
    if (entity is! Map) return null;
    return entity.cast<String, dynamic>();
  }

  /// Generic `payload.<name>.entity` accessor.
  static Map<String, dynamic>? _payloadEntity(
    Map<String, dynamic> body,
    String name,
  ) {
    final payload = body['payload'];
    if (payload is! Map) return null;
    final holder = payload[name];
    if (holder is! Map) return null;
    final entity = holder['entity'];
    if (entity is! Map) return null;
    return entity.cast<String, dynamic>();
  }

  static String? _productStatus(Map<String, dynamic> body) =>
      _payloadEntity(body, 'merchant_product')?['activation_status']
          ?.toString();

  /// The primary entity id of a webhook (payment, transfer, product or
  /// account). Pure; unit-tested.
  static String webhookEntityId(Map<String, dynamic> body) {
    for (final name in const [
      'transfer',
      'payment',
      'merchant_product',
      'account',
      'order',
    ]) {
      final id = _payloadEntity(body, name)?['id']?.toString() ?? '';
      if (id.isNotEmpty) return id;
    }
    return '';
  }

  /// Keeps only ids, statuses and amounts before the payload is persisted.
  /// Notes, emails, contacts, card/VPA details and bank data are dropped.
  static Map<String, dynamic> sanitiseEvent(Map<String, dynamic> body) =>
      _sanitiseEvent(body);

  static Map<String, dynamic> _sanitiseEvent(Map<String, dynamic> body) {
    const keep = {
      'id',
      'entity',
      'status',
      'order_id',
      'amount',
      'currency',
      'method',
      'captured',
      'source',
      'recipient',
      'merchant_id',
      'activation_status',
      'settlement_status',
      'created_at',
      'processed_at',
    };
    Map<String, dynamic>? slim(Map<String, dynamic>? e) => e == null
        ? null
        : {
            for (final k in keep)
              if (e.containsKey(k)) k: e[k],
          };
    return {
      'event': body['event'],
      'created_at': body['created_at'],
      'payment': slim(_paymentEntity(body)),
      'transfer': slim(_payloadEntity(body, 'transfer')),
      'merchant_product': slim(_payloadEntity(body, 'merchant_product')),
      'account': slim(_payloadEntity(body, 'account')),
    }..removeWhere((_, v) => v == null);
  }

  static String _deterministicEventKey(
    String event,
    String entityId,
    String status,
  ) {
    final stable = entityId.isNotEmpty ? entityId : 'unknown';
    return '$event:$stable:$status';
  }

  /// ₹ → integer paise without floating-point drift.
  static int _rupeesToPaise(double rupees) => rupeesToPaise(rupees);

  static int _intOr(Object? value, int fallback) =>
      value is num ? value.toInt() : int.tryParse('$value') ?? fallback;
}

/// ₹ → integer paise, rounded to the nearest paise.
///
/// Public so it can be unit-tested directly: authoritative money in this
/// service is always integer paise, never a double.
int rupeesToPaise(double rupees) => (rupees * 100).round();

/// Public helper used by internals above (kept outside the class to stay
/// readable next to the row they read).
int rowPaise(Map<String, dynamic> payment) => payment['amount_paise'] is num
    ? (payment['amount_paise'] as num).toInt()
    : 0;
