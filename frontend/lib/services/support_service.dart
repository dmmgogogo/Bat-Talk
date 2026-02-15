import 'dart:async';
import 'dart:convert';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'api_service.dart';

class SupportPurchaseException implements Exception {
  final String stage;
  final String message;

  const SupportPurchaseException(this.stage, this.message);

  @override
  String toString() => '[$stage] $message';
}

class SupportService {
  final InAppPurchase _iap = InAppPurchase.instance;
  final ApiService _apiService = ApiService();

  static const Map<String, double> _iosProductAmount = {
    'com.battalk.support.vip.1': 1,
    'com.battalk.support.vip.5': 5,
    'com.battalk.support.vip.10': 10,
    'com.battalk.support.vip.50': 50,
    'com.battalk.support.vip.100': 100,
    'com.battalk.support.vip.300': 300,
    'com.battalk.support.vip.500': 500,
    'com.battalk.support.vip.1000': 1000,
  };

  Future<void> purchaseIOSSupport({
    required double amount,
    void Function(String message)? onDebugEvent,
  }) async {
    void logStep(String message) {
      if (onDebugEvent != null) {
        onDebugEvent(message);
      }
    }

    logStep('start amount=\$${amount.toStringAsFixed(2)}');
    bool available;
    try {
      available = await _iap.isAvailable().timeout(
            const Duration(seconds: 12),
          );
    } catch (e) {
      logStep('iap_available_error=$e');
      throw SupportPurchaseException('availability', e.toString());
    }
    logStep('iap_available=$available');
    if (!available) {
      throw const SupportPurchaseException(
        'availability',
        'App Store payment is unavailable',
      );
    }

    final targetProductId = _pickNearestProduct(amount);
    logStep('target_product_id=$targetProductId');
    late final ProductDetailsResponse response;
    try {
      response = await _iap
          .queryProductDetails(_iosProductAmount.keys.toSet())
          .timeout(const Duration(seconds: 15));
    } catch (e) {
      logStep('query_product_error=$e');
      throw SupportPurchaseException('product_query', e.toString());
    }
    if (response.error != null) {
      logStep(
        'query_error code=${response.error?.code} message=${response.error?.message}',
      );
    }
    if (response.notFoundIDs.isNotEmpty) {
      logStep('not_found_ids=${response.notFoundIDs.join(",")}');
    }

    final product = response.productDetails
        .where((p) => p.id == targetProductId)
        .cast<ProductDetails?>()
        .firstWhere((p) => p != null, orElse: () => null);
    if (product == null) {
      throw SupportPurchaseException(
        'product_query',
        'Target product not found: $targetProductId',
      );
    }
    logStep('product_found id=${product.id} price=${product.price}');

    final completer = Completer<void>();
    late final StreamSubscription<List<PurchaseDetails>> sub;
    var hasRestoredEvent = false;

    Future<void> finishWithError(Object error) async {
      if (!completer.isCompleted) {
        completer.completeError(error);
      }
      await sub.cancel();
    }

    Future<void> finishSuccess() async {
      if (!completer.isCompleted) {
        completer.complete();
      }
      await sub.cancel();
    }

    sub = _iap.purchaseStream.listen((purchases) async {
      for (final purchase in purchases) {
        if (purchase.productID != targetProductId) continue;
        logStep(
          'purchase_update status=${purchase.status.name} product=${purchase.productID}',
        );

        switch (purchase.status) {
          case PurchaseStatus.pending:
            break;
          case PurchaseStatus.error:
            await finishWithError(
              SupportPurchaseException(
                'purchase_stream',
                purchase.error?.message ?? 'Purchase failed',
              ),
            );
            break;
          case PurchaseStatus.canceled:
            await finishWithError(
              const SupportPurchaseException(
                'purchase_stream',
                'Purchase canceled',
              ),
            );
            break;
          case PurchaseStatus.purchased:
            try {
              await _verifyIOSPurchase(purchase, onDebugEvent: onDebugEvent);
              await finishSuccess();
            } catch (e) {
              await finishWithError(e);
            } finally {
              if (purchase.pendingCompletePurchase) {
                await _iap.completePurchase(purchase);
              }
            }
            break;
          case PurchaseStatus.restored:
            // Restored event may come from queued historical transactions.
            // Do not fail immediately; keep waiting for a fresh purchased event.
            hasRestoredEvent = true;
            logStep('restored_event_ignored_waiting_for_purchased');
            if (purchase.pendingCompletePurchase) {
              await _iap.completePurchase(purchase);
            }
            break;
        }
      }
    });

    final param = PurchaseParam(productDetails: product);
    bool launched;
    try {
      launched = await _iap.buyConsumable(purchaseParam: param);
    } catch (e) {
      logStep('buy_launch_error=$e');
      throw SupportPurchaseException('buy_launch', e.toString());
    }
    logStep('buy_launched=$launched');
    if (!launched) {
      await sub.cancel();
      throw const SupportPurchaseException(
        'buy_launch',
        'Unable to launch purchase flow',
      );
    }

    return completer.future.timeout(
      const Duration(seconds: 75),
      onTimeout: () async {
        await sub.cancel();
        if (hasRestoredEvent) {
          throw const SupportPurchaseException(
            'timeout',
            'Only restored transactions were received. Clear StoreKit/Sandbox purchase history and retry.',
          );
        }
        throw const SupportPurchaseException(
          'timeout',
          'Purchase status timeout. No completed transaction was received.',
        );
      },
    );
  }

  String _pickNearestProduct(double amount) {
    final sorted = _iosProductAmount.entries.toList()
      ..sort((a, b) => a.value.compareTo(b.value));

    for (final e in sorted) {
      if (amount <= e.value) return e.key;
    }
    return sorted.last.key;
  }

  Future<void> _verifyIOSPurchase(
    PurchaseDetails purchase, {
    void Function(String message)? onDebugEvent,
  }) async {
    final receipt = purchase.verificationData.serverVerificationData;
    if (receipt.isEmpty) {
      throw const SupportPurchaseException('receipt', 'Missing receipt data');
    }

    final transactionID = _buildTransactionID(purchase, receipt);
    onDebugEvent?.call(
      'verify_request product=${purchase.productID} tx=$transactionID',
    );

    final response = await _apiService.post(
      '/auth/support/ios/verify',
      data: {
        'product_id': purchase.productID,
        'transaction_id': transactionID,
        'receipt_data': receipt,
      },
    );

    final data = response.data as Map<String, dynamic>;
    final code = data['code'] as int?;
    onDebugEvent?.call('verify_response code=$code msg=${data['msg']}');
    if (code != 200) {
      throw SupportPurchaseException(
        'receipt_verify',
        data['msg']?.toString() ?? 'Receipt verification failed',
      );
    }
  }

  String _buildTransactionID(PurchaseDetails purchase, String receipt) {
    if ((purchase.purchaseID ?? '').isNotEmpty) {
      return purchase.purchaseID!;
    }

    final normalized = receipt.length > 32 ? receipt.substring(0, 32) : receipt;
    final receiptHash = base64Url.encode(utf8.encode(normalized));
    return '${purchase.productID}_$receiptHash';
  }
}
