import 'dart:convert';

import 'package:parkshare_backend/middleware/auth_middleware.dart';
import 'package:parkshare_backend/middleware/middleware.dart';
import 'package:parkshare_backend/models/user.dart';
import 'package:parkshare_backend/services/admin_settlement_service.dart';
import 'package:parkshare_backend/services/razorpay_payment_service.dart';
import 'package:parkshare_backend/services/route_onboarding_service.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

/// Back-office (admin-only) routes. No Flutter surface reaches these.
///
///   GET  /api/admin/settlements/pending
///   GET  /api/admin/settlements/{paymentTransferId}/payout-destination
///   POST /api/admin/settlements/{paymentTransferId}/mark-settled
///   GET  /api/admin/route-accounts?status=ACTION_REQUIRED
///   POST /api/admin/route-accounts/{ownerId}/sync
///   POST /api/admin/route-accounts/{ownerId}/attach   {linkedAccountId}
///   POST /api/admin/transfers/retry                     {limit}
///   GET  /api/admin/payments/refunds-required
///
/// AUTHORITY: the acting admin id comes from the verified JWT only
/// ([requireUserIdOfRole] with role `admin`). The owner being paid is derived
/// by the service from the `payment_transfers` row itself — the request body
/// can neither name an owner nor a payout amount.
///
/// This is the TEMPORARY manual settlement path used while Razorpay Route is
/// not activated. It records a payout ParkShare already made outside Razorpay;
/// it never calls Razorpay and never creates a transfer id.
class AdminRoutes {
  final AdminSettlementService _settlements = AdminSettlementService();
  final RazorpayPaymentService _payments = RazorpayPaymentService();
  late final RouteOnboardingService _onboarding = RouteOnboardingService(
    onVerified: (ownerId) async {
      await _payments.retryPendingTransfersForOwner(ownerId);
    },
  );

  Handler get handler {
    final router = Router(
      notFoundHandler: (Request req) {
        return ApiResponse.notFound('Admin route not found.');
      },
    );

    // Queue of live earnings that still need a manual payout. Test-mode rows
    // are excluded by the service, not by the caller.
    router.get('/settlements/pending', (Request req) async {
      await requireUserIdOfRole(req, allowedRoles: [UserRole.admin]);
      final limit = int.tryParse(req.url.queryParameters['limit'] ?? '');
      final rows = await _settlements.listPending(limit: limit ?? 100);
      return ApiResponse.ok(rows, 'Pending settlements loaded.');
    });

    // Full destination for exactly one earning. This is the only endpoint that
    // returns the decrypted account number/IFSC; it is ADMIN-only and must not
    // be logged or cached. Pay first, then record the reference with the POST
    // below.
    router.get('/settlements/<paymentTransferId>/payout-destination', (
      Request req,
      String paymentTransferId,
    ) async {
      final adminId = await requireUserIdOfRole(
        req,
        allowedRoles: [UserRole.admin],
      );
      final payload = await _settlements.getPayoutDestination(
        transferId: paymentTransferId,
        adminUserId: adminId,
      );
      // This response contains a full account number + IFSC. Keep it out of
      // every shared/proxy/browser cache; it is meant for one admin action.
      return Response.ok(
        jsonEncode({
          'success': true,
          'message': 'Payout destination loaded.',
          'data': payload,
        }),
        headers: const {
          'content-type': 'application/json',
          'cache-control': 'no-store, no-cache, must-revalidate',
          'pragma': 'no-cache',
        },
      );
    });

    // Mark one owner earning as settled after a real, out-of-band payout.
    // `{paymentTransferId}` is the `payment_transfers.id`.
    router.post('/settlements/<paymentTransferId>/mark-settled', (
      Request req,
      String paymentTransferId,
    ) async {
      final adminId = await requireUserIdOfRole(
        req,
        allowedRoles: [UserRole.admin],
      );
      final body = await readJsonBody(req) ?? {};
      final payload = await _settlements.markSettled(
        transferId: paymentTransferId,
        adminUserId: adminId,
        reference:
            body['manualPayoutReference']?.toString() ??
            body['reference']?.toString() ??
            '',
        note: body['note']?.toString() ?? '',
      );
      final already = payload['alreadySettled'] == true;
      return ApiResponse.ok(
        payload,
        already
            ? 'Settlement was already recorded; no change made.'
            : 'Settlement marked as settled.',
      );
    });

    // ---- Razorpay Route onboarding (current RAZORPAY_MODE only) ---------
    router.get('/route-accounts', (Request req) async {
      await requireUserIdOfRole(req, allowedRoles: [UserRole.admin]);
      final status = req.url.queryParameters['status']?.trim().toUpperCase();
      final rows = await _onboarding.adminList(
        status: (status == null || status.isEmpty) ? null : status,
      );
      return ApiResponse.ok(rows, 'Route onboarding records loaded.');
    });

    router.post('/route-accounts/<ownerId>/sync', (
      Request req,
      String ownerId,
    ) async {
      await requireUserIdOfRole(req, allowedRoles: [UserRole.admin]);
      final view = await _onboarding.sync(ownerId: ownerId, force: true);
      return ApiResponse.ok(view, 'Owner onboarding status refreshed.');
    });

    // Recovery only: attach a Linked Account that a timed-out create made at
    // Razorpay. The service verifies it with Razorpay (type route + same
    // email as the owner's saved business email) before storing it, so an
    // account of another project can never be attached.
    router.post('/route-accounts/<ownerId>/attach', (
      Request req,
      String ownerId,
    ) async {
      await requireUserIdOfRole(req, allowedRoles: [UserRole.admin]);
      final body = await readJsonBody(req) ?? {};
      final view = await _onboarding.adminAttachLinkedAccount(
        ownerId: ownerId,
        linkedAccountId: body['linkedAccountId']?.toString() ?? '',
      );
      return ApiResponse.ok(view, 'Linked Account verified and attached.');
    });

    // ---- Route transfers -------------------------------------------------
    router.post('/transfers/retry', (Request req) async {
      await requireUserIdOfRole(req, allowedRoles: [UserRole.admin]);
      final body = await readJsonBody(req) ?? {};
      final limit = int.tryParse(body['limit']?.toString() ?? '') ?? 50;
      final outcome = await _payments.retryTransfers(limit: limit);
      return ApiResponse.ok(outcome, 'Transfer retry finished.');
    });

    // Captures that arrived for an already-paid booking. They never create an
    // earning or a transfer; an admin refunds them from the Razorpay Dashboard.
    router.get('/payments/refunds-required', (Request req) async {
      await requireUserIdOfRole(req, allowedRoles: [UserRole.admin]);
      final rows = await _settlements.listDuplicateCaptures();
      return ApiResponse.ok(rows, 'Duplicate captures loaded.');
    });

    return router.call;
  }
}
