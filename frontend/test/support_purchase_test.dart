// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// iPhone 赞助：付了款没记上的下次补上；处理完的都告诉苹果，同一档才能再付。
import 'dart:async';

import 'package:bat_talk/services/support_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_storekit/in_app_purchase_storekit.dart';
import 'package:in_app_purchase_storekit/store_kit_2_wrappers.dart';

/// 照苹果的规矩：有没结束的付款时，再买拿到的还是它，不弹付款框。
class _Store extends Fake implements InAppPurchase, AppleStore {
  final updates = StreamController<List<PurchaseDetails>>.broadcast();
  final completed = <String>[];
  final pending = <PurchaseDetails>[];
  var result = SK2ProductPurchaseResult.success;
  var sheets = 0;

  /// 苹果那边找不到交易时，插件永远不返回。
  bool hang = false;

  @override
  Stream<List<PurchaseDetails>> get purchaseStream => updates.stream;

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<ProductDetailsResponse> queryProductDetails(Set<String> ids) async =>
      ProductDetailsResponse(notFoundIDs: const [], productDetails: [
        for (final id in ids)
          ProductDetails(
              id: id,
              title: '',
              description: '',
              price: '',
              rawPrice: 1,
              currencyCode: 'USD'),
      ]);

  @override
  Future<List<PurchaseDetails>> unfinished() async => [...pending];

  @override
  Future<SK2ProductPurchaseResult> buy(String productID) async {
    if (pending.isEmpty) {
      sheets++;
      if (result != SK2ProductPurchaseResult.success) return result;
      pending.add(_paid(productID, 'bought'));
    }
    updates.add([pending.first]);
    return SK2ProductPurchaseResult.success;
  }

  @override
  Future<void> completePurchase(PurchaseDetails purchase) {
    if (hang) return Completer<void>().future;
    completed.add(purchase.purchaseID!);
    pending.removeWhere((p) => p.purchaseID == purchase.purchaseID);
    return Future.value();
  }
}

/// 和真的插件一样：带签名的交易都标成 restored，pendingCompletePurchase 是 false。
PurchaseDetails _paid(String product, String id) => SK2PurchaseDetails(
      purchaseID: id,
      productID: product,
      verificationData: PurchaseVerificationData(
          localVerificationData: '',
          serverVerificationData: 'a.b.c',
          source: ''),
      transactionDate: null,
      status: PurchaseStatus.restored,
    );

const _rejected = SupportPurchaseException('v', '这笔付款已经记在另一个账号上',
    problem: PurchaseProblem.rejected);

const _one = 'com.battalk.support.vip.1';

void main() {
  late _Store store;
  setUp(() => store = _Store());
  tearDown(() => store.updates.close());

  test('没记上就不告诉苹果处理完了，下次打开补上', () async {
    final failing = SupportService(
        iap: store,
        store: store,
        debugVerify: (_) async => throw Exception('断网'));
    await expectLater(failing.purchaseIOSSupport(amount: 1), throwsException);
    expect(store.completed, isEmpty);

    var recorded = 0;
    final sub =
        SupportService(iap: store, store: store, debugVerify: (_) async {})
            .resumePurchases(() => recorded++);
    addTearDown(sub.cancel);
    store.updates.add([_paid(_one, 'bought')]);
    await pumpEventQueue();
    expect(store.completed, ['bought']);
    expect(recorded, 1);
  });

  test('付款页上服务器不认的也结束掉，下次才能付新的', () async {
    final service = SupportService(
        iap: store, store: store, debugVerify: (_) async => throw _rejected);
    await expectLater(service.purchaseIOSSupport(amount: 1), throwsException);
    await pumpEventQueue();
    expect(store.completed, ['bought']);
  });

  test('记上了就算成功，不等苹果结束交易', () async {
    store.hang = true;
    await SupportService(iap: store, store: store, debugVerify: (_) async {})
        .purchaseIOSSupport(amount: 1)
        .timeout(const Duration(seconds: 2));
  });

  test('服务器不认的结束掉，别的错误留着', () async {
    Object error = _rejected;
    var recorded = 0;
    final sub = SupportService(
            iap: store, store: store, debugVerify: (_) async => throw error)
        .resumePurchases(() => recorded++);
    addTearDown(sub.cancel);
    store.updates.add([_paid(_one, 'refunded')]);
    await pumpEventQueue();
    error = const SupportPurchaseException('v', '');
    store.updates.add([_paid(_one, 'server_down')]);
    await pumpEventQueue();
    expect(store.completed, ['refunded']);
    expect(recorded, 0);
  });

  test('有旧账没结束：不认的先清掉，再弹出付款框付新的', () async {
    store.pending.add(_paid(_one, 'old'));
    await SupportService(
        iap: store,
        store: store,
        debugVerify: (p) async {
          if (p.purchaseID == 'old') throw _rejected;
        }).purchaseIOSSupport(amount: 1);
    await pumpEventQueue();
    expect(store.completed, ['old', 'bought']);
    expect(store.sheets, 1);
  });

  test('旧账补记上了就不再让人付一次', () async {
    store.pending.add(_paid(_one, 'old'));
    await SupportService(iap: store, store: store, debugVerify: (_) async {})
        .purchaseIOSSupport(amount: 1);
    expect(store.completed, ['old']);
    expect(store.sheets, 0);
  });

  test('取消付款马上结束，不干等', () async {
    store.result = SK2ProductPurchaseResult.userCancelled;
    await expectLater(
        SupportService(iap: store, store: store, debugVerify: (_) async {})
            .purchaseIOSSupport(amount: 1)
            .timeout(const Duration(seconds: 2)),
        throwsA(isA<SupportPurchaseException>()
            .having((e) => e.problem, 'problem', PurchaseProblem.canceled)));
  });

  test('付款页正在处理的那笔不重复处理', () async {
    var verified = 0;
    final service = SupportService(
        iap: store, store: store, debugVerify: (_) async => verified++);
    final sub = service.resumePurchases(() => fail('不该补单'));
    addTearDown(sub.cancel);
    await service.purchaseIOSSupport(amount: 1);
    await pumpEventQueue();
    expect(verified, 1);
    expect(store.completed, ['bought']);
  });
}
