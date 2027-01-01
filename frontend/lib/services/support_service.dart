// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_storekit/in_app_purchase_storekit.dart'
    show SK2PurchaseDetails;
import 'package:in_app_purchase_storekit/store_kit_2_wrappers.dart'
    show SK2Product, SK2ProductPurchaseResult, SK2Transaction;
import '../platform/desktop_caps.dart';
import '../utils/debug_log_buffer.dart';
import 'api_service.dart';

enum PurchaseProblem {
  /// 没有付成，没扣钱。
  failed,

  /// 用户自己关了苹果的付款框。
  canceled,

  /// 等家长批准之类的，批准后苹果会再送来。
  pending,

  /// 服务器明确说这笔不算数，不是网络或苹果临时有问题。
  rejected,

  /// 苹果那边付了，但没记上，留着下次打开时补。
  unrecorded,
}

class SupportPurchaseException implements Exception {
  final String stage;
  final String message;

  final PurchaseProblem problem;

  const SupportPurchaseException(this.stage, this.message,
      {this.problem = PurchaseProblem.failed});

  bool get rejected => problem == PurchaseProblem.rejected;

  @override
  String toString() => '[$stage] $message';
}

/// 内购插件的通用接口没给、但付款要用的两样。
class AppleStore {
  const AppleStore();

  /// 付过、但还没告诉苹果处理完的。
  Future<List<PurchaseDetails>> unfinished() async => [
        for (final t in await SK2Transaction.unfinishedTransactions())
          SK2PurchaseDetails(
            productID: t.productId,
            purchaseID: t.id,
            verificationData: PurchaseVerificationData(
              localVerificationData: t.jsonRepresentation ?? '',
              serverVerificationData: t.receiptData ?? '',
              source: 'app_store',
            ),
            transactionDate: t.purchaseDate,
            status: PurchaseStatus.purchased,
          ),
      ];

  /// 弹出苹果的付款框。通用接口的 buyConsumable 不说用户是不是取消了。
  Future<SK2ProductPurchaseResult> buy(String productID) =>
      SK2Product.purchase(productID);
}

class SupportService {
  SupportService({
    @visibleForTesting InAppPurchase? iap,
    @visibleForTesting this.store = const AppleStore(),
    @visibleForTesting this.debugVerify,
  }) {
    // 取 instance 就会连接商店，不支持内购的平台不能碰
    if (iap != null || DesktopCaps.iap) _iap = iap ?? InAppPurchase.instance;
  }

  late final InAppPurchase _iap;
  final AppleStore store;
  final ApiService _apiService = ApiService();

  /// 测试时代替向服务器验单。
  final Future<void> Function(PurchaseDetails)? debugVerify;

  /// 正在付款页里处理的商品，[resumePurchases] 不碰它。
  static String? _buying;

  /// 补上付了款但没记上的赞助：付款后断网、等太久、App 被关掉，苹果会在下次打开时
  /// 再送来这一笔。记上之后调用 [onRecorded]。
  StreamSubscription<List<PurchaseDetails>> resumePurchases(
      void Function() onRecorded) {
    void log(String line) => DebugLogBuffer.instance.add('[IAP] 补单 $line');
    return _iap.purchaseStream.listen((purchases) async {
      for (final purchase in purchases) {
        if (purchase.productID == _buying ||
            !_iosProductAmount.containsKey(purchase.productID) ||
            (purchase.status != PurchaseStatus.purchased &&
                purchase.status != PurchaseStatus.restored)) {
          continue;
        }
        try {
          final recorded = await _verifyOrReject(purchase, log);
          if (recorded) onRecorded();
          await _complete(purchase, log);
        } catch (e) {
          log('没成功: $e');
        }
      }
    }, onError: (Object e) => log('出错: $e'));
  }

  /// 服务器记上了返回 true，明确不认返回 false，两种都可以结束了。其他错误照样抛出，
  /// 这笔要留着，下次再试。
  Future<bool> _verifyOrReject(
      PurchaseDetails purchase, void Function(String)? log) async {
    try {
      await _verifyIOSPurchase(purchase, onDebugEvent: log);
      return true;
    } on SupportPurchaseException catch (e) {
      if (!e.rejected) rethrow;
      log?.call('服务器不认: $e');
      return false;
    }
  }

  /// 同一个商品有没结束的付款时，苹果不弹付款框，直接把旧的那笔再送来，所以付款前先处理掉。
  /// 里面有补记上的返回 true：钱已经付过，不用再付。
  Future<bool> _settleUnfinished(
      String productID, void Function(String) log) async {
    var recorded = false;
    final unfinished =
        await store.unfinished().timeout(const Duration(seconds: 15));
    for (final purchase in unfinished) {
      if (purchase.productID != productID) continue;
      log('unfinished tx=${purchase.purchaseID}');
      final bool ok;
      try {
        ok = await _verifyOrReject(purchase, log);
      } catch (e) {
        throw SupportPurchaseException('unfinished', _reason(e),
            problem: PurchaseProblem.unrecorded);
      }
      if (ok) {
        recorded = true;
        await _tryComplete(purchase, log);
      } else {
        // 结束不掉的话，接着付款拿到的还是它
        await _complete(purchase, log);
      }
    }
    return recorded;
  }

  static String _reason(Object error) =>
      error is SupportPurchaseException ? error.message : error.toString();

  /// 没结束掉的，苹果下次会再送来，服务器按交易编号去重。
  Future<void> _tryComplete(
      PurchaseDetails purchase, void Function(String)? log) async {
    try {
      await _complete(purchase, log);
    } catch (e) {
      log?.call('complete_purchase error=$e');
    }
  }

  Future<void> _complete(
      PurchaseDetails purchase, void Function(String)? log) async {
    // 不能看 pendingCompletePurchase：插件把带签名的交易都标成 restored，它就一直是 false
    log?.call('complete_purchase start product=${purchase.productID}');
    // 苹果那边找不到这笔交易时，插件永远不返回
    await _iap.completePurchase(purchase).timeout(const Duration(seconds: 10));
    log?.call('complete_purchase done product=${purchase.productID}');
  }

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
    _buying = _pickNearestProduct(amount);
    try {
      await _purchaseIOSSupport(amount: amount, onDebugEvent: onDebugEvent);
    } finally {
      _buying = null;
    }
  }

  Future<void> _purchaseIOSSupport({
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

    if (await _settleUnfinished(targetProductId, logStep)) {
      logStep('unfinished_recorded');
      return;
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
                problem: PurchaseProblem.canceled,
              ),
            );
            break;
          case PurchaseStatus.purchased:
          case PurchaseStatus.restored:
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

    final SK2ProductPurchaseResult result;
    try {
      result = await store.buy(targetProductId);
    } catch (e) {
      logStep('buy_launch_error=$e');
      await sub.cancel();
      throw SupportPurchaseException('buy_launch', e.toString());
    }
    logStep('buy_result=${result.name}');
    final problem = switch (result) {
      SK2ProductPurchaseResult.userCancelled => PurchaseProblem.canceled,
      SK2ProductPurchaseResult.pending => PurchaseProblem.pending,
      _ => null,
    };
    if (problem != null) {
      await sub.cancel();
      throw SupportPurchaseException('buy_launch', result.name,
          problem: problem);
    }

    return completer.future.timeout(
      const Duration(seconds: 30),
      onTimeout: () async {
        logStep('purchase_timeout');
        await sub.cancel();
        throw const SupportPurchaseException('timeout', '',
            problem: PurchaseProblem.unrecorded);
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
    } catch (e) {
      final rejected = e is SupportPurchaseException && e.rejected;
      await finishWithError(rejected
          ? e
          : SupportPurchaseException('verify', _reason(e),
              problem: PurchaseProblem.unrecorded));
      // 服务器不认的要结束掉，否则下次付款苹果还会拿这一笔来顶。其他错误是钱付了没记上，
      // 不能告诉苹果处理完了，留给 resumePurchases 下次打开时补
      if (!rejected) return;
      await _tryComplete(purchase, onDebugEvent);
      return;
    }
    // 已经记上了，先告诉用户，结束交易慢或失败都不影响
    await finishSuccess();
    await _tryComplete(purchase, onDebugEvent);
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
    if (debugVerify case final verify?) return verify(purchase);
    // StoreKit 2 给的是苹果签过名的交易，服务器自己就能核对。不要再去刷新收据：那一步要
    // 联网、可能弹出登录框，不是从 App Store 装的包经常拿不到，付了钱却卡在这里
    final signed = purchase.verificationData.serverVerificationData.trim();
    final receipt = signed.isNotEmpty
        ? signed
        : purchase.verificationData.localVerificationData.trim();
    if (receipt.isEmpty) {
      throw const SupportPurchaseException('receipt', 'Missing receipt data');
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
        problem:
            code == 400 ? PurchaseProblem.rejected : PurchaseProblem.unrecorded,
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
