import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../data/product_data.dart';
import '../providers/cart_provider.dart';
import '../providers/order_provider.dart';
import '../providers/user_provider.dart';
import '../services/api_client.dart';
import '../theme/app_colors.dart';
import '../theme/app_scale.dart';
import '../theme/feature_page_style.dart';
import '../utils/coupon_utils.dart';
import '../utils/snackbar_utils.dart';
import '../widgets/feature_page_scaffold.dart';
import '../widgets/pay_panel.dart';
import '../widgets/product_thumbnail.dart';
import 'coupon_picker_page.dart';
import 'user_feature_sheets.dart';

import '../widgets/click_effect/app_pressable.dart';
class CheckoutPage extends StatefulWidget {
  const CheckoutPage({
    super.key,
    required this.items,
    this.fromCart = false,
  });

  final List<CartItem> items;
  final bool fromCart;

  static void openFromCart(BuildContext context) {
    final cart = context.read<CartProvider>();
    if (cart.items.isEmpty) return;
    Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => CheckoutPage(
          items: List<CartItem>.from(cart.items),
          fromCart: true,
        ),
      ),
    );
  }

  static void openBuyNow(BuildContext context, Product product, {int quantity = 1}) {
    Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => CheckoutPage(
          items: [
            CartItem(product: product, quantity: quantity < 1 ? 1 : quantity, spec: product.spec),
          ],
        ),
      ),
    );
  }

  @override
  State<CheckoutPage> createState() => _CheckoutPageState();
}

class _CheckoutPageState extends State<CheckoutPage> {
  bool _submitting = false;
  String? _selectedCouponId;
  String? _selectedAddressId;
  // 当前生效的满减档（服务端 /api/promotions/active）：只用于展示与
  // 预估合计，真正减额在下单时由服务端按同一口径复算。
  List<Map<String, dynamic>> _thresholds = const [];

  @override
  void initState() {
    super.initState();
    _loadThresholds();
  }

  Future<void> _loadThresholds() async {
    try {
      final rows = await context.read<OrderProvider>().fetchActiveThresholds();
      if (mounted) setState(() => _thresholds = rows);
    } catch (_) {
      // 拿不到活动就当没有：不挡下单，实付以服务端为准
    }
  }

  double get _subtotal =>
      widget.items.fold(0, (sum, item) => sum + item.product.effectivePrice * item.quantity);

  // 已享的最优满减：满足门槛的档里取减得最多的（与服务端同口径）
  Map<String, dynamic>? get _appliedPromo {
    Map<String, dynamic>? best;
    for (final t in _thresholds) {
      final threshold = (t['thresholdAmount'] as num?)?.toDouble() ?? 0;
      final discount = (t['discountAmount'] as num?)?.toDouble() ?? 0;
      if (_subtotal >= threshold && discount > 0) {
        if (best == null || discount > (best['discountAmount'] as num).toDouble()) best = t;
      }
    }
    return best;
  }

  double get _promoDiscount =>
      _appliedPromo == null ? 0 : (_appliedPromo!['discountAmount'] as num).toDouble();

  // 还差多少能享到更大一档（没有更大档时为 null，提示行不显示）
  ({double gap, double discount})? get _nextPromoGap {
    ({double gap, double discount})? result;
    for (final t in _thresholds) {
      final threshold = (t['thresholdAmount'] as num?)?.toDouble() ?? 0;
      final discount = (t['discountAmount'] as num?)?.toDouble() ?? 0;
      if (discount > _promoDiscount && _subtotal < threshold) {
        final gap = threshold - _subtotal;
        if (result == null || gap < result.gap) result = (gap: gap, discount: discount);
      }
    }
    return result;
  }

  Coupon? _selectedCoupon(UserProvider user) {
    if (_selectedCouponId == null) return null;
    for (final c in user.coupons) {
      if (c.id == _selectedCouponId) return c;
    }
    return null;
  }

  Address? _selectedAddress(UserProvider user) {
    if (_selectedAddressId != null) {
      for (final a in user.addresses) {
        if (a.id == _selectedAddressId) return a;
      }
    }
    return user.defaultAddress;
  }

  Future<void> _pickCoupon(UserProvider user) async {
    final eligible = eligibleCoupons(user.coupons, _subtotal);
    final selected = await Navigator.push<String?>(
      context,
      MaterialPageRoute(
        builder: (_) => CouponPickerPage(
          eligible: eligible,
          selectedCouponId: _selectedCouponId,
        ),
      ),
    );
    if (!mounted || selected == null) return;
    setState(() => _selectedCouponId = selected.isEmpty ? null : selected);
  }

  Future<void> _submit(BuildContext context, UserProvider user) async {
    if (_submitting || widget.items.isEmpty) return;

    final addressId = _selectedAddressId ?? user.defaultAddress?.id;
    if (user.isCloudSync && (addressId == null || addressId.isEmpty)) {
      showTopSnackBar(
        context,
        content: Text('请先添加收货地址', style: FeaturePageStyle.bodyBold()),
      );
      return;
    }

    setState(() => _submitting = true);
    final cart = context.read<CartProvider>();
    final orderProvider = context.read<OrderProvider>();

    try {
      // 提交订单只生成待付款订单（payNow: false），付款必须走紧接着弹起的
      // 统一支付面板让用户选微信/支付宝再确认——以前这里默认 payNow=true，
      // 点提交就直接 paid，hx 2026-11-28 真机点名：说好的支付界面没出现。
      final Order order;
      if (widget.fromCart) {
        order = await orderProvider.checkoutFromCart(
          cart,
          couponTemplateId: _selectedCouponId,
          addressId: addressId,
          payNow: false,
        );
        cart.clearCart();
      } else {
        order = await orderProvider.checkoutDirect(
          widget.items,
          couponTemplateId: _selectedCouponId,
          addressId: addressId,
          payNow: false,
        );
        for (final item in widget.items) {
          if (cart.quantityFor(item.product.id) > 0) {
            cart.removeItem(item.product.id);
          }
        }
      }

      if (user.isCloudSync) {
        await user.loadFromRemote();
        await cart.loadFromRemote();
      } else {
        user.recordOrder(order.total);
      }

      if (!mounted) return;
      setState(() => _selectedCouponId = null);

      // 订单已生成（待付款）：原地弹统一支付面板，用户选微信/支付宝
      // 点「确认支付」才算付；关掉面板不付，订单留在待付款里、之后
      // 在订单列表照样能付，两种收尾都要给用户一句明确的话。
      Order? paidOrder;
      await showPayPanel(
        context,
        order: order,
        onPaid: (updated) => paidOrder = updated,
      );
      if (!mounted) return;
      final paid = paidOrder != null;
      showTopSnackBar(
        context,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              paid ? '支付成功！预计2-3天送达' : '订单已提交，待付款',
              style: FeaturePageStyle.bodyBold(),
            ),
            Text('订单号：${order.orderNo}', style: FeaturePageStyle.secondary()),
            if (!paid)
              Text('可在「我的订单」里继续支付', style: FeaturePageStyle.secondary()),
            if (order.discount > 0)
              Text('优惠券已优惠 ¥${order.discount.toStringAsFixed(2)}', style: FeaturePageStyle.secondary()),
            if (order.promotionDiscount > 0)
              Text('满减已优惠 ¥${order.promotionDiscount.toStringAsFixed(2)}', style: FeaturePageStyle.secondary()),
            if (order.memberDiscount > 0)
              Text('会员95折已优惠 ¥${order.memberDiscount.toStringAsFixed(2)}', style: FeaturePageStyle.secondary()),
          ],
        ),
      );
      Navigator.pop(context);
    } on ApiException catch (e) {
      if (!mounted) return;
      showTopSnackBar(
        context,
        content: Text(e.message, style: FeaturePageStyle.bodyBold()),
      );
    } catch (_) {
      if (!mounted) return;
      showTopSnackBar(
        context,
        content: Text('下单失败，请稍后重试', style: FeaturePageStyle.bodyBold()),
      );
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final user = context.watch<UserProvider>();
    final coupon = _selectedCoupon(user);
    if (coupon != null && !eligibleCoupons(user.coupons, _subtotal).any((c) => c.id == coupon.id)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _selectedCouponId = null);
      });
    }
    final payable = (estimatedPayable(_subtotal, coupon) - _promoDiscount).clamp(0.0, double.infinity).toDouble();
    final address = _selectedAddress(user);

    return FeaturePageScaffold(
      title: '确认订单',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('商品清单', style: FeaturePageStyle.sectionTitle()),
          SizedBox(height: FeaturePageStyle.s(10)),
          ...widget.items.map(
            (item) => Padding(
              padding: EdgeInsets.only(bottom: AppScale.s(10)),
              child: _CheckoutItemTile(item: item),
            ),
          ),
          SizedBox(height: AppScale.s(8)),
          _CheckoutOptionTile(
            icon: Icons.location_on_outlined,
            title: address?.detail ?? '请添加收货地址',
            subtitle: address != null ? '${address.name} ${address.phone}' : '点击管理地址',
            onTap: () => UserFeatureSheets.showAddresses(context),
          ),
          SizedBox(height: AppScale.s(8)),
          _CheckoutOptionTile(
            icon: Icons.local_offer_outlined,
            title: coupon?.title ?? '选择优惠券',
            subtitle: coupon != null
                ? '减 ¥${coupon.discount.toStringAsFixed(0)}'
                : '${eligibleCoupons(user.coupons, _subtotal).length} 张可用',
            onTap: () => _pickCoupon(user),
          ),
          if (_appliedPromo != null || _nextPromoGap != null) ...[
            SizedBox(height: AppScale.s(8)),
            _CheckoutOptionTile(
              icon: Icons.discount_outlined,
              title: '满减活动',
              subtitle: _appliedPromo != null
                  ? '已享「${_appliedPromo!['name']}」减 ¥${_promoDiscount.toStringAsFixed(0)}'
                  : '再买 ¥${_nextPromoGap!.gap.toStringAsFixed(2)} 可减 ¥${_nextPromoGap!.discount.toStringAsFixed(0)}',
              onTap: () {},
            ),
          ],
          SizedBox(height: AppScale.s(16)),
          Row(
            children: [
              Text('合计', style: FeaturePageStyle.secondary()),
              SizedBox(width: FeaturePageStyle.s(4)),
              if (coupon != null || _promoDiscount > 0) ...[
                Text(
                  '¥${_subtotal.toStringAsFixed(2)}',
                  style: FeaturePageStyle.secondary().copyWith(decoration: TextDecoration.lineThrough),
                ),
                SizedBox(width: FeaturePageStyle.s(6)),
              ],
              Text('¥${payable.toStringAsFixed(2)}', style: FeaturePageStyle.priceLarge()),
            ],
          ),
          SizedBox(height: FeaturePageStyle.s(16)),
          SizedBox(
            width: double.infinity,
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: AppColors.primaryGradient,
                borderRadius: BorderRadius.circular(FeaturePageStyle.s(999)),
              ),
              child: Material(
                color: Colors.transparent,
                child: AppInkWell(
                  onTap: _submitting ? null : () => _submit(context, user),
                  borderRadius: BorderRadius.circular(FeaturePageStyle.s(999)),
                  child: Padding(
                    padding: EdgeInsets.symmetric(vertical: FeaturePageStyle.s(14)),
                    child: Text(
                      _submitting ? '提交中...' : '提交订单',
                      textAlign: TextAlign.center,
                      style: FeaturePageStyle.buttonLabel(color: Colors.white),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _CheckoutItemTile extends StatelessWidget {
  const _CheckoutItemTile({required this.item});

  final CartItem item;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: FeaturePageStyle.cardPadding,
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(FeaturePageStyle.cardRadius),
        border: Border.all(color: AppColors.border.withValues(alpha: 0.6)),
      ),
      child: Row(
        children: [
          ProductThumbnail(product: item.product, width: FeaturePageStyle.thumbSize, height: FeaturePageStyle.thumbSize),
          SizedBox(width: FeaturePageStyle.s(10)),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  item.product.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: FeaturePageStyle.bodyBold(),
                ),
                if (item.spec != null) Text(item.spec!, style: FeaturePageStyle.secondary()),
                SizedBox(height: FeaturePageStyle.s(6)),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text('¥${item.product.effectivePrice.toStringAsFixed(2)}', style: FeaturePageStyle.price()),
                    Text('x${item.quantity}', style: FeaturePageStyle.secondary()),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _CheckoutOptionTile extends StatelessWidget {
  const _CheckoutOptionTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.muted,
      borderRadius: BorderRadius.circular(FeaturePageStyle.cardRadius),
      child: AppInkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(FeaturePageStyle.cardRadius),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: FeaturePageStyle.s(14), vertical: FeaturePageStyle.s(12)),
          child: Row(
            children: [
              Icon(icon, size: FeaturePageStyle.iconSize, color: AppColors.primary),
              SizedBox(width: FeaturePageStyle.s(10)),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: FeaturePageStyle.bodyBold()),
                    Text(subtitle, style: FeaturePageStyle.secondary()),
                  ],
                ),
              ),
              Icon(Icons.chevron_right, size: FeaturePageStyle.chevronSize, color: AppColors.mutedForeground),
            ],
          ),
        ),
      ),
    );
  }
}
