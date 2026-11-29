import 'dart:async';

import 'package:flutter/foundation.dart';

import '../data/product_data.dart';
import '../services/order_api_service.dart';
import '../utils/page_memory_cache.dart';
import 'cart_provider.dart';

// 订单过滤器。注意 pending 是旧过滤器（待付款+待发货混在一起，保留兼容旧调用），
// 新入口请用 unpaid（待付款）/ toShip（待发货）分开数，服务端状态 pending 本身就是待付款、paid 才是待发货。
// review = 待评价（已完成且有未评价商品）；reviewed = 我的评价（已完成且有已评价商品）。
enum OrderFilter { all, pending, shipping, completed, cancelled, unpaid, toShip, review, reviewed }

class OrderProvider extends ChangeNotifier {
  OrderProvider({OrderApiService? api}) : _api = api ?? OrderApiService();

  final OrderApiService _api;
  final List<Order> _orders = [];
  bool _cloudSync = false;
  bool isLoading = false;
  String? lastError;

  List<Order> get orders => List.unmodifiable(_orders);

  int get shippingCount => filtered(OrderFilter.shipping).length;

  int get pendingCount => filtered(OrderFilter.pending).length;

  // 「我的」页订单行角标用：待付款 / 待发货 / 待评价各自的笔数（0 时页面不显示角标）。
  int get unpaidCount => filtered(OrderFilter.unpaid).length;

  int get toShipCount => filtered(OrderFilter.toShip).length;

  int get reviewCount => filtered(OrderFilter.review).length;

  bool get isCloudSync => _cloudSync;

  void setCloudSync(bool enabled) => _cloudSync = enabled;

  Future<void> loadFromRemote() async {
    final cached = PageMemoryCache.read<List<Order>>(PageMemoryCache.orders);
    if (cached != null && cached.isNotEmpty && _orders.isEmpty) {
      _orders
        ..clear()
        ..addAll(cached);
      notifyListeners();
    }

    isLoading = true;
    notifyListeners();
    try {
      final remote = await _api.fetchOrders();
      _orders
        ..clear()
        ..addAll(remote);
      _cloudSync = true;
      lastError = null;
      PageMemoryCache.write(PageMemoryCache.orders, List<Order>.from(remote));
      notifyListeners();
    } catch (e) {
      lastError = '$e';
      // 保留本地 mock / 已有数据
    } finally {
      isLoading = false;
      notifyListeners();
    }
  }

  List<Order> filtered(OrderFilter filter) {
    switch (filter) {
      case OrderFilter.all:
        return orders;
      case OrderFilter.pending:
        return orders.where((o) => o.status == OrderStatus.pending || o.status == OrderStatus.paid).toList();
      case OrderFilter.shipping:
        return orders.where((o) => o.status == OrderStatus.shipping).toList();
      case OrderFilter.completed:
        return orders.where((o) => o.status == OrderStatus.completed).toList();
      case OrderFilter.cancelled:
        return orders.where((o) => o.status == OrderStatus.cancelled).toList();
      case OrderFilter.unpaid:
        // 待付款：只认 pending（服务端下单未付款就是这个状态）
        return orders.where((o) => o.status == OrderStatus.pending).toList();
      case OrderFilter.toShip:
        // 待发货：已付款、商家还没发货，只认 paid
        return orders.where((o) => o.status == OrderStatus.paid).toList();
      case OrderFilter.review:
        // 待评价：订单已完成，且还有商品没写评价
        return orders.where((o) => o.status == OrderStatus.completed && o.unreviewedItems.isNotEmpty).toList();
      case OrderFilter.reviewed:
        // 我的评价：订单已完成，且至少有一件商品已评价
        return orders.where((o) => o.status == OrderStatus.completed && o.reviewedProductIds.isNotEmpty).toList();
    }
  }

  Order? findById(String id) {
    for (final order in _orders) {
      if (order.id == id) return order;
    }
    return null;
  }

  Future<List<Map<String, dynamic>>> fetchActiveThresholds() => _api.fetchActiveThresholds();

  // payNow 透传给服务端：true = 下单即付（直接 paid）；false = 只生成
  // 待付款订单、留给支付面板确认（结算页提交订单走 false，2026-11-28 起）。
  Future<Order> checkoutFromCart(CartProvider cart, {String? couponTemplateId, String? addressId, bool payNow = true}) async {
    if (cart.items.isEmpty) throw StateError('empty cart');

    if (_cloudSync) {
      final order = await _api.createFromCart(
        couponTemplateId: couponTemplateId,
        addressId: addressId,
        payNow: payNow,
      );
      _orders.insert(0, order);
      notifyListeners();
      return order;
    }

    return addFromCart(cart.items, cart.totalPrice, status: payNow ? OrderStatus.paid : OrderStatus.pending);
  }

  Future<Order> checkoutDirect(
    List<CartItem> items, {
    String? couponTemplateId,
    String? addressId,
    bool payNow = true,
    bool autoCoupon = false,
  }) async {
    if (items.isEmpty) throw StateError('empty items');

    if (_cloudSync) {
      final order = await _api.createDirect(
        items: items,
        couponTemplateId: couponTemplateId,
        addressId: addressId,
        payNow: payNow,
        autoCoupon: autoCoupon,
      );
      _orders.insert(0, order);
      notifyListeners();
      return order;
    }

    final subtotal = items.fold(0.0, (sum, item) => sum + item.product.price * item.quantity);
    return addFromCart(items, subtotal, status: payNow ? OrderStatus.paid : OrderStatus.pending);
  }

  // 本地（未登录云同步）时的下单兜底：状态按调用方的 payNow 决定，
  // 待付款订单之后照样能被支付面板的 payOrder 翻成已付款。
  Order addFromCart(List<CartItem> items, double total, {OrderStatus status = OrderStatus.paid}) {
    if (items.isEmpty) throw StateError('empty cart');
    final now = DateTime.now();
    final orderNo = 'QW${now.millisecondsSinceEpoch.toString().substring(5)}';
    final order = Order(
      id: 'o_${now.millisecondsSinceEpoch}',
      orderNo: orderNo,
      items: items
          .map((i) => OrderItem(name: i.product.name, quantity: i.quantity, spec: i.spec, productId: i.product.id))
          .toList(),
      total: total,
      subtotal: total,
      status: status,
      time: _formatTime(now),
    );
    _orders.insert(0, order);
    notifyListeners();
    return order;
  }

  Future<void> cancelOrder(String id) async {
    if (_cloudSync) {
      final updated = await _api.cancelOrder(id);
      _replaceOrder(updated);
      return;
    }
    _updateStatus(id, OrderStatus.cancelled);
  }

  // 待付款订单去支付：云端走服务端支付接口（支付成功服务端才扣库存），
  // 用返回的订单整条替换本地记录（状态变待发货）；本地模式直接置为 paid。
  // 支付失败会抛异常，调用方（订单列表的去支付按钮）负责提示用户。
  Future<void> payOrder(String id) async {
    if (_cloudSync) {
      final updated = await _api.payOrder(id);
      _replaceOrder(updated);
      return;
    }
    _updateStatus(id, OrderStatus.paid);
  }

  Future<void> confirmReceive(String id) async {
    if (_cloudSync) {
      final updated = await _api.confirmOrder(id);
      _replaceOrder(updated);
      return;
    }
    _updateStatus(id, OrderStatus.completed);
  }

  void reorderToCart(Order order, CartProvider cart) {
    for (final item in order.items) {
      Product? product;
      if (item.productId != null) {
        product = productById(item.productId!);
      }
      if (product == null) {
        for (final p in products) {
          if (p.name == item.name) {
            product = p;
            break;
          }
        }
      }
      if (product == null) continue;
      for (var i = 0; i < item.quantity; i++) {
        cart.addItem(product);
      }
    }
  }

  void resetLocal() {
    _cloudSync = false;
    _orders.clear();
    notifyListeners();
  }

  void _replaceOrder(Order order) {
    final index = _orders.indexWhere((o) => o.id == order.id);
    if (index >= 0) {
      _orders[index] = order;
    } else {
      _orders.insert(0, order);
    }
    notifyListeners();
  }

  void _updateStatus(String id, OrderStatus status) {
    final index = _orders.indexWhere((o) => o.id == id);
    if (index < 0) return;
    _orders[index] = _orders[index].copyWith(status: status);
    notifyListeners();
  }

  String _formatTime(DateTime time) {
    final m = time.month.toString().padLeft(2, '0');
    final d = time.day.toString().padLeft(2, '0');
    final h = time.hour.toString().padLeft(2, '0');
    final min = time.minute.toString().padLeft(2, '0');
    return '${time.year}-$m-$d $h:$min';
  }
}
