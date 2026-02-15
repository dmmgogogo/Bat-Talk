import 'dart:async';
import 'dart:convert';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'api_service.dart';

class SupportService {
  final InAppPurchase _iap = InAppPurchase.instance;
  final ApiService _apiService = ApiService();

  static const Map<String, double> _iosProductAmount = {
    'com.battalk.support.1': 1,
    'com.battalk.support.5': 5,
    'com.battalk.support.10': 10,
    'com.battalk.support.50': 50,
    'com.battalk.support.100': 100,
    'com.battalk.support.300': 300,
    'com.battalk.support.500': 500,
    'com.battalk.support.1000': 1000,
  };

  Future<void> purchaseIOSSupport({
    required double amount,
  }) async {
    final available = await _iap.isAvailable();
    if (!available) {
      throw Exception('App Store payment is unavailable');
    }

    final targetProductId = _pickNearestProduct(amount);
    final response =
        await _iap.queryProductDetails(_iosProductAmount.keys.toSet());

    final product = response.productDetails
        .where((p) => p.id == targetProductId)
        .cast<ProductDetails?>()
        .firstWhere((p) => p != null, orElse: () => null);
    if (product == null) {
      throw Exception('Target product not found');
    }

    final completer = Completer<void>();
    late final StreamSubscription<List<PurchaseDetails>> sub;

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

        switch (purchase.status) {
          case PurchaseStatus.pending:
            break;
          case PurchaseStatus.error:
            await finishWithError(
              Exception(purchase.error?.message ?? 'Purchase failed'),
            );
            break;
          case PurchaseStatus.canceled:
            await finishWithError(Exception('Purchase canceled'));
            break;
          case PurchaseStatus.purchased:
            try {
              await _verifyIOSPurchase(purchase);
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
            // Support donations are consumables; restored transactions are ignored.
            if (purchase.pendingCompletePurchase) {
              await _iap.completePurchase(purchase);
            }
            break;
        }
      }
    });

    final param = PurchaseParam(productDetails: product);
    final launched = await _iap.buyConsumable(purchaseParam: param);
    if (!launched) {
      await sub.cancel();
      throw Exception('Unable to launch purchase flow');
    }

    return completer.future.timeout(
      const Duration(minutes: 3),
      onTimeout: () async {
        await sub.cancel();
        throw Exception('Purchase timeout');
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

  Future<void> _verifyIOSPurchase(PurchaseDetails purchase) async {
    final receipt = purchase.verificationData.serverVerificationData;
    if (receipt.isEmpty) {
      throw Exception('Missing receipt data');
    }

    final transactionID = _buildTransactionID(purchase, receipt);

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
    if (code != 200) {
      throw Exception(data['msg']?.toString() ?? 'Receipt verification failed');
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
