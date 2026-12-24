// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_storekit/in_app_purchase_storekit.dart';
import '../platform/desktop_caps.dart';
import 'api_service.dart';

class SupportPurchaseException implements Exception {
  final String stage;
  final String message;

  const SupportPurchaseException(this.stage, this.message);

  @override
  String toString() => '[$stage] $message';
}

class SupportService {
  SupportService() {
    // 取 instance 就会连接商店，不支持内购的平台不能碰
    if (DesktopCaps.iap) _iap = InAppPurchase.instance;
  }

  late final InAppPurchase _iap;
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
    if (!DesktopCaps.iap) {
      throw const SupportPurchaseException(
        'availability',
        'In-app purchase is not supported on this platform',
      );
    }
    final watch = Stopwatch()..start();

    void logStep(String message) {
      if (onDebugEvent != null) {
        onDebugEvent('[+${watch.elapsedMilliseconds}ms] $message');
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
    logStep(
      'query_result found=${response.productDetails.length} not_found=${response.notFoundIDs.length}',
    );
    if (response.productDetails.isNotEmpty) {
      logStep(
          'query_found_ids=${response.productDetails.map((p) => p.id).join(",")}');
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
          'purchase_update status=${purchase.status.name} product=${purchase.productID} pendingComplete=${purchase.pendingCompletePurchase} purchaseID=${purchase.purchaseID} txDate=${purchase.transactionDate}',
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
            await _handleCompletedPurchase(
              purchase,
              onDebugEvent: onDebugEvent,
              finishSuccess: finishSuccess,
              finishWithError: finishWithError,
            );
            break;
          case PurchaseStatus.restored:
            // Sandbox 环境下可能先收到/只收到 restored。
            // 这里按成功路径处理，避免一直等待 purchased 导致长时间 loading。
            hasRestoredEvent = true;
            logStep('restored_event_received_try_verify');
            await _handleCompletedPurchase(
              purchase,
              onDebugEvent: onDebugEvent,
              finishSuccess: finishSuccess,
              finishWithError: finishWithError,
            );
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
      await sub.cancel();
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
      const Duration(seconds: 30),
      onTimeout: () async {
        logStep('purchase_timeout hasRestoredEvent=$hasRestoredEvent');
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

  Future<void> _handleCompletedPurchase(
    PurchaseDetails purchase, {
    required void Function(String message)? onDebugEvent,
    required Future<void> Function() finishSuccess,
    required Future<void> Function(Object error) finishWithError,
  }) async {
    try {
      await _verifyIOSPurchase(purchase, onDebugEvent: onDebugEvent);
      await finishSuccess();
    } catch (e) {
      await finishWithError(e);
    } finally {
      if (purchase.pendingCompletePurchase) {
        onDebugEvent
            ?.call('complete_purchase start product=${purchase.productID}');
        await _iap.completePurchase(purchase);
        onDebugEvent
            ?.call('complete_purchase done product=${purchase.productID}');
      }
    }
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
    final localReceipt = purchase.verificationData.localVerificationData.trim();
    final serverReceipt =
        purchase.verificationData.serverVerificationData.trim();
    String receipt = localReceipt.isNotEmpty ? localReceipt : serverReceipt;
    String receiptSource = localReceipt.isNotEmpty
        ? 'localVerificationData'
        : 'serverVerificationData';

    // StoreKit2 下 localVerificationData 可能是 transaction JSON，而非 base64 receipt。
    // 这种情况主动刷新一次 App Store receipt（base64）再上传后端。
    if (_looksLikeJws(receipt) || _looksLikeJson(receipt)) {
      final refreshed = await _refreshIosReceipt(onDebugEvent: onDebugEvent);
      if (refreshed != null && refreshed.isNotEmpty) {
        receipt = refreshed;
        receiptSource = 'refreshPurchaseVerificationData';
      }
    }

    if (receipt.isEmpty) {
      throw const SupportPurchaseException('receipt', 'Missing receipt data');
    }

    onDebugEvent?.call(
      'receipt_source=$receiptSource',
    );
    onDebugEvent?.call(
      'receipt_format isJws=${_looksLikeJws(receipt)} isJson=${_looksLikeJson(receipt)}',
    );

    if (_looksLikeJws(receipt) || _looksLikeJson(receipt)) {
      throw const SupportPurchaseException(
        'receipt',
        'Receipt format is unsupported for verifyReceipt, missing base64 app receipt',
      );
    }

    final transactionID = _buildTransactionID(purchase, receipt);
    onDebugEvent?.call(
      'verify_request product=${purchase.productID} tx=$transactionID receipt_len=${receipt.length}',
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

  bool _looksLikeJws(String value) =>
      value.isNotEmpty && value.split('.').length == 3;

  bool _looksLikeJson(String value) {
    final trimmed = value.trimLeft();
    return trimmed.startsWith('{') || trimmed.startsWith('[');
  }

  Future<String?> _refreshIosReceipt({
    void Function(String message)? onDebugEvent,
  }) async {
    if (!Platform.isIOS) return null;
    try {
      final addition =
          _iap.getPlatformAddition<InAppPurchaseStoreKitPlatformAddition>();
      final refreshed = await addition.refreshPurchaseVerificationData();
      final receipt = refreshed?.localVerificationData.trim();
      onDebugEvent?.call(
        'refresh_receipt done len=${receipt?.length ?? 0}',
      );
      return receipt;
    } catch (e) {
      onDebugEvent?.call('refresh_receipt_error=$e');
      return null;
    }
  }
}
