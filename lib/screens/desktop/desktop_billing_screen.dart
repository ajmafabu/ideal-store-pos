import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:share_plus/share_plus.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../config/providers.dart';
import '../../config/desktop_billing_provider.dart';
import '../../models/sale.dart';
import '../../models/product.dart';
import '../../services/email_service.dart';
import '../../services/sale_service.dart';
import '../../utils/payment_methods.dart';
import '../../utils/validators.dart';

import '../../services/thermal_printer_service.dart';
import '../../utils/app_timezone.dart';
import '../../utils/invoice_generator.dart';
import '../../utils/logger.dart';
import '../../utils/thermal_invoice.dart';
import '../shared/product_form_screen.dart';
import '../admin/barcode_label_screen.dart';

import '../../utils/error_messages.dart';
import 'billing_shortcuts_mixin.dart';
import '../../widgets/billing/billing_shortcuts_help.dart';
import 'widgets/billing_bottom_bar.dart';
import 'widgets/billing_processing_overlay.dart';
import 'widgets/billing_sale_tabs.dart';
import '../../widgets/rate_picker_dialog.dart';
import 'dialogs/customer_picker_dialog.dart';
import 'dialogs/invoice_options_dialog.dart';
import 'dialogs/sales_history_dialog.dart';
import '../../utils/qty_format.dart';

/// ₹9 for whole rupees, ₹9.35 otherwise: the rate column showed "₹9" for
/// a ₹9.35 soap, so lines did not add up to the total (QA 12 Oct).
String _money(double v) =>
    '₹${v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2)}';

class DesktopBillingScreen extends ConsumerStatefulWidget {
  const DesktopBillingScreen({super.key});

  @override
  ConsumerState<DesktopBillingScreen> createState() =>
      _DesktopBillingScreenState();
}

class _DesktopBillingScreenState extends ConsumerState<DesktopBillingScreen> with BillingShortcutsMixin {
  final _searchController = TextEditingController();
  late final _searchFocusNode = FocusNode(onKeyEvent: _onSearchBoxKey);
  final _qtyController = TextEditingController(text: '1');
  final _priceController = TextEditingController();
  final _totalController = TextEditingController();
  final _qtyFocusNode = FocusNode();
  final _priceFocusNode = FocusNode();
  final _totalFocusNode = FocusNode();
  final _itemDiscountController = TextEditingController();
  final _costController = TextEditingController();
  final _costFocusNode = FocusNode();
  final _billDiscountController = TextEditingController();
  final _billDiscountFocusNode = FocusNode();
  final _extraChargesController = TextEditingController();
  final _extraChargesFocusNode = FocusNode();
  final _paidController = TextEditingController();
  final _paidFocusNode = FocusNode();
  final _resultsScrollController = ScrollController();
  final _cartScrollController = ScrollController();

  List<Product> _allProducts = [];
  List<Product> _searchResults = [];
  String _searchedQuery = ''; // the text _searchResults were built for
  ({int index, DesktopCartItem item, int session})? _lastRemoved; // for Ctrl+Z
  Product? _selectedProduct;
  int _selectedResultIndex = 0;
  bool _showResults = false;
  final _keyboardFocusNode = FocusNode();
  int _selectedCartIndex = -1;
  int _editingCartIndex = -1;
  bool _isSyncing = false;
  bool _isProcessing = false;
  double _customerCredit = 0;
  String _searchMode = 'products'; // 'code' or 'products'
  String _selectedUnitType = 'pieces';
  int _piecesPerUnit = 1;
  String? _selectedRateLabel;
  Timer? _searchDebounce;

  // Payment state
  String _selectedPayment = 'cash';
  bool _creditFull = true;
  bool _isSplitPayment = false;
  final _splitCashController = TextEditingController();
  final _splitUpiController = TextEditingController();

  // Session lock timer

  // Product list state
  String _selectedTier = 'normal';

  /// Wholesale / Bulk price tiers are hidden (owner, 30 Nov 2026): every
  /// bill uses the normal price. Set to true to bring the buttons and F5 back.
  static const _showPriceTiers = false;

  double get _billDiscount =>
      double.tryParse(_billDiscountController.text) ?? 0;

  // ── Mixin abstract method implementations ──
  @override
  bool get isProcessing => _isProcessing;

  bool get _isAdmin => ref.watch(profileProvider).value?.isAdmin ?? false;
  @override
  bool get hasActiveSessionItems {
    final session = ref.read(desktopBillingProvider).elementAt(
        ref.read(desktopBillingProvider.notifier).activeSessionIndex);
    return session.items.isNotEmpty;
  }
  @override
  bool get isSearchFocused => _searchFocusNode.hasFocus;
  @override
  bool get hasSearchText => _searchController.text.isNotEmpty;
  @override
  bool get hasSelectedProduct => _selectedProduct != null;
  @override
  bool get isQtyFocused => _qtyFocusNode.hasFocus;
  @override
  bool get isPriceFocused => _priceFocusNode.hasFocus;
  @override
  bool get isTotalFocused => _totalFocusNode.hasFocus;
  @override
  bool get isCostFocused => _costFocusNode.hasFocus;
  @override
  bool get hasSelectedCartIndex => _selectedCartIndex >= 0;
  @override
  bool get showResults => _showResults;

  @override
  void onF1() => BillingShortcutsHelp.show(context);

  @override
  void onF2() {
    if (_selectedCartIndex >= 0) _editCartItem(_selectedCartIndex);
  }

  @override
  void onF3() {
    setState(() {
      _searchMode = _searchMode == 'code' ? 'products' : 'code';
    });
  }

  @override
  void onF4() => _showCustomerPicker();

  @override
  void onF5() {
    if (!_showPriceTiers) return;
    const tiers = ['normal', 'wholesale', 'bulk'];
    final nextIndex = (tiers.indexOf(_selectedTier) + 1) % tiers.length;
    setState(() => _selectedTier = tiers[nextIndex]);
    ref
        .read(desktopBillingProvider.notifier)
        .updateAllItemPricesFromCurrent(_selectedTier);
  }

  @override
  void onF6() => _holdBill();

  @override
  void onF7() => _retrieveBill();

  @override
  void onF8() {
    setState(() {
      _selectedPayment = 'cash';
      _isSplitPayment = false;
    });
  }

  @override
  void onF9() {
    setState(() {
      _selectedPayment = 'upi';
      _isSplitPayment = false;
    });
  }

  @override
  void onF10() {
    setState(() {
      _selectedPayment = 'credit';
      _creditFull = true;
      _isSplitPayment = false;
    });
  }

  @override
  void onF11() {
    final session = ref.read(desktopBillingProvider).elementAt(
        ref.read(desktopBillingProvider.notifier).activeSessionIndex);
    setState(() {
      _isSplitPayment = !_isSplitPayment;
      if (_isSplitPayment) {
        _selectedPayment = 'split';
        _splitCashController.text = (session.total).toStringAsFixed(0);
        _splitUpiController.text = '0';
      } else {
        _selectedPayment = 'cash';
      }
    });
  }

  @override
  void onF12() {
    if (Platform.isWindows) {
      Process.run('calc', []);
    }
  }

  @override
  void onCtrlShiftN() => _addNewProduct();

  @override
  void onCtrlN() => _newBill();

  @override
  void onCtrlH() => _openSalesHistory();

  @override
  void onCtrlZ() => _undoRemove();

  @override
  void onCtrlD() => _addNewCustomer();

  @override
  void onCtrlDelete() => _confirmClearCart();

  @override
  void onShiftEnter() => _completeSale();

  @override
  void onEnter() {
    if (_searchFocusNode.hasFocus && _searchController.text.isNotEmpty) {
      _onSearchEnter();
    } else if (_selectedProduct != null && _qtyFocusNode.hasFocus) {
      _confirmQty();
    } else if (_selectedProduct != null && _priceFocusNode.hasFocus) {
      _confirmPrice();
    } else if (_selectedProduct != null && _totalFocusNode.hasFocus) {
      _confirmTotal();
    } else if (_selectedProduct != null && _costFocusNode.hasFocus) {
      _confirmTotal();
    } else if (_selectedCartIndex >= 0 && _selectedProduct == null) {
      _editCartItem(_selectedCartIndex);
    }
  }

  @override
  void onTab(bool isShift) {
    // Flutter's own Tab already moves to the next box. Moving here as well
    // made every Tab jump two boxes: Cash → Bill Discount → Extra Charges,
    // so the UPI amount landed in Extra Charges (QA 12 Oct). Only step in
    // when nothing has focus, to bring the cashier back to search.
    if (FocusManager.instance.primaryFocus == null ||
        FocusManager.instance.primaryFocus == _keyboardFocusNode) {
      _searchFocusNode.requestFocus();
    }
  }

  @override
  void onCtrlTab() => _billDiscountFocusNode.requestFocus();

  @override
  void onArrowDown() {
    if (_showResults && _selectedResultIndex < _searchResults.length - 1) {
      setState(() => _selectedResultIndex++);
      _scrollSelectedResultIntoView();
    } else if (!_showResults) {
      final session = ref.read(desktopBillingProvider).elementAt(
          ref.read(desktopBillingProvider.notifier).activeSessionIndex);
      if (_selectedCartIndex < session.items.length - 1) {
        setState(() {
          _selectedCartIndex++;
          _editingCartIndex = -1;
        });
      }
    }
  }

  @override
  void onArrowUp() {
    if (_showResults && _selectedResultIndex > 0) {
      setState(() => _selectedResultIndex--);
      _scrollSelectedResultIntoView();
    } else if (!_showResults && _selectedCartIndex > 0) {
      setState(() {
        _selectedCartIndex--;
        _editingCartIndex = -1;
      });
    }
  }

  @override
  void onDelete() => _deleteSelectedCartItem();

  @override
  void onPlus() => _adjustCartQty(_selectedCartIndex, 1);

  @override
  void onMinus() => _adjustCartQty(_selectedCartIndex, -1);

  @override
  void onEscape() {
    if (_editingCartIndex >= 0) {
      _cancelEdit();
    } else if (_selectedProduct != null) {
      setState(() {
        _selectedProduct = null;
        _editingCartIndex = -1;
      });
      _searchController.clear();
      _searchFocusNode.requestFocus();
    } else if (_selectedCartIndex >= 0) {
      setState(() {
        _selectedCartIndex = -1;
      });
      _searchFocusNode.requestFocus();
    } else if (_showResults) {
      setState(() {
        _showResults = false;
        _selectedResultIndex = 0;
      });
      _searchFocusNode.requestFocus();
    } else {
      _searchController.clear();
      _searchFocusNode.requestFocus();
    }
  }

  @override
  void initState() {
    super.initState();
    _loadProducts();
    _loadHeldBills();
    HardwareKeyboard.instance.addHandler(_rescueKeyboard);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _searchFocusNode.requestFocus();
    });
  }

  /// With a bill line selected and nothing typed, + and − change that
  /// line's quantity. The search box used to swallow them as text ("=" in
  /// the box, qty unchanged — QA 12 Oct).
  KeyEventResult _onSearchBoxKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
    if (_searchController.text.isNotEmpty || _selectedCartIndex < 0 || _selectedProduct != null) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.equal || key == LogicalKeyboardKey.numpadAdd) {
      _adjustCartQty(_selectedCartIndex, 1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.minus || key == LogicalKeyboardKey.numpadSubtract) {
      _adjustCartQty(_selectedCartIndex, -1);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// After a pop-up closed (sale done, customer picked, PDF opened…) the
  /// till sometimes had no keyboard focus, so F-keys and typing did nothing
  /// until the cashier clicked the search box (QA 12 Oct, K8). When a key
  /// arrives and the till is on top but nothing in it has focus, put the
  /// cursor back in search and still act on that key.
  bool _rescueKeyboard(KeyEvent event) {
    if (!mounted || event is! KeyDownEvent) return false;
    if (_keyboardFocusNode.hasFocus) return false; // the till has the keys
    if (ModalRoute.of(context)?.isCurrent != true) return false; // a pop-up is open
    _searchFocusNode.requestFocus();
    final key = event.logicalKey;
    final printable = event.character != null &&
        event.character!.isNotEmpty &&
        !HardwareKeyboard.instance.isControlPressed &&
        !HardwareKeyboard.instance.isAltPressed;
    if (printable && key != LogicalKeyboardKey.enter && key != LogicalKeyboardKey.tab) {
      // the letter would be lost: type it into search ourselves
      _searchController.text += event.character!;
      _searchController.selection =
          TextSelection.collapsed(offset: _searchController.text.length);
      _searchDebounce?.cancel();
      _searchDebounce = Timer(const Duration(milliseconds: 200),
          () => _searchProducts(_searchController.text));
      return true;
    }
    handleKeyEvent(event);
    return true;
  }

  Future<void> _loadProducts() async {
    try {
      final products = await ref.read(productServiceProvider).getAllProducts();
      Logger.info('Loaded ${products.length} products');
      if (mounted) {
        setState(() {
          _allProducts = products;
        });
      }
    } catch (e) {
      Logger.error('Failed to load products', e);
    }
  }

  Future<void> _loadHeldBills() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final data = prefs.getString('desktop_held_bills');
      if (data == null || data.isEmpty) return;
      final list = (jsonDecode(data) as List);
      final notifier = ref.read(desktopBillingProvider.notifier);
      notifier.heldBills.clear();
      for (final e in list) {
        notifier.heldBills.add(HeldBill.fromJson(Map<String, dynamic>.from(e as Map)));
      }
    } catch (e) {
      Logger.warning('Failed to load held bills: $e');
    }
  }

  Future<void> _saveHeldBills() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final heldBills = ref.read(desktopBillingProvider.notifier).heldBills;
      final data = heldBills.map((bill) => bill.toJson()).toList();
      await prefs.setString('desktop_held_bills', jsonEncode(data));
    } catch (e) {
      Logger.warning('Failed to save held bills: $e');
    }
  }

  Future<void> _addNewProduct() async {
    await Navigator.push<bool>(
      context,
      MaterialPageRoute(builder: (_) => const ProductFormScreen()),
    );

    // ProductFormScreen closes without a result in some flows, so always reload.
    ref.invalidate(productsProvider);
    await _loadProducts();
    if (mounted) {
      setState(() {
        _searchController.clear();
        _searchResults = [];
        _showResults = false;
        _selectedProduct = null;
      });
      _searchFocusNode.requestFocus();
    }
  }

  Future<void> _loadCustomerCredit(String customerId) async {
    try {
      final res = await Supabase.instance.client
          .from('customers')
          .select('total_credit')
          .eq('id', customerId)
          .maybeSingle();
      if (res != null && mounted) {
        setState(
          () =>
              _customerCredit = (res['total_credit'] as num?)?.toDouble() ?? 0,
        );
      }
    } catch (e) {
      Logger.warning('Failed to fetch customer credit: $e');
    }
  }

  // ── SEARCH ──
  Future<void> _searchProducts(String query) async {
    Logger.info(
      'Search called with: "$query", products count: ${_allProducts.length}',
    );
    if (query.isEmpty) {
      setState(() {
        _searchedQuery = '';
        _searchResults = [];
        _showResults = false;
        _selectedProduct = null;
      });
      return;
    }

    // If products not loaded yet, load them first
    if (_allProducts.isEmpty) {
      Logger.info('Products empty, loading...');
      _loadProducts().then((_) {
        if (mounted) _searchProducts(query);
      });
      return;
    }

    final q = query.toLowerCase().replaceAll(RegExp(r'\broses?\b'), 'rose');
    final results = _allProducts.where((p) {
      if (_searchMode == 'code') {
        // Code mode: search against code field
        final code = (p.sfw ?? '').toLowerCase();
        return code.contains(q);
      } else {
        // Products mode: search against name and barcode
        final pName = p.name.toLowerCase().replaceAll(
          RegExp(r'\broses?\b'),
          'rose',
        );
        return pName.contains(q) ||
            (p.barcode?.toLowerCase().contains(query.toLowerCase()) ?? false);
      }
    }).toList();

    Logger.info('Search "$q" found ${results.length} matches');
    if (results.isNotEmpty) {
      Logger.info('First 3: ${results.take(3).map((p) => p.name).join(", ")}');
    }

    results.sort((a, b) {
      final aName = a.name.toLowerCase();
      final bName = b.name.toLowerCase();
      if (aName == q && bName != q) return -1;
      if (aName != q && bName == q) return 1;
      if (aName.startsWith(q) && !bName.startsWith(q)) return -1;
      if (!aName.startsWith(q) && bName.startsWith(q)) return 1;
      final aStart = a.name.codeUnitAt(0);
      final bStart = b.name.codeUnitAt(0);
      final aIsLetter = (aStart >= 65 && aStart <= 90) || (aStart >= 97 && aStart <= 122);
      final bIsLetter = (bStart >= 65 && bStart <= 90) || (bStart >= 97 && bStart <= 122);
      if (aIsLetter && !bIsLetter) return -1;
      if (!aIsLetter && bIsLetter) return 1;
      return aName.compareTo(bName);
    });

    // A scanned barcode goes first, so the scanner's Enter picks it.
    final exactCode = query.trim().toLowerCase();
    final codeHit = results.indexWhere(
        (p) => (p.barcode ?? '').toLowerCase() == exactCode && exactCode.isNotEmpty);
    if (codeHit > 0) results.insert(0, results.removeAt(codeHit));

    // Never pick a product on its own: a lone match used to jump to Qty
    // while the cashier was still typing, so their Enter skipped Qty and
    // the quantity they typed became the price (QA 12 Oct: 6 Lifebuoy
    // billed as 1 × ₹6). Enter always picks the highlighted row.
    setState(() {
      _searchResults = results;
      _searchedQuery = query;
      _selectedResultIndex = 0;
      _showResults = results.isNotEmpty;
      _selectedProduct = null;
    });
    _scrollSelectedResultIntoView();
  }

  void _scrollSelectedResultIntoView() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_resultsScrollController.hasClients || _searchResults.isEmpty)
        return;
      const rowHeight = 80.0;
      final targetTop = _selectedResultIndex * rowHeight;
      final targetBottom = targetTop + rowHeight;
      final viewportTop = _resultsScrollController.offset;
      final viewportBottom =
          viewportTop + _resultsScrollController.position.viewportDimension;

      if (targetTop < viewportTop) {
        _resultsScrollController.animateTo(
          targetTop,
          duration: const Duration(milliseconds: 120),
          curve: Curves.easeOut,
        );
      } else if (targetBottom > viewportBottom) {
        _resultsScrollController.animateTo(
          targetBottom - _resultsScrollController.position.viewportDimension,
          duration: const Duration(milliseconds: 120),
          curve: Curves.easeOut,
        );
      }
    });
  }

  Future<void> _onSearchEnter() async {
    // A barcode scanner (or a fast cashier) presses Enter before the
    // 200 ms search delay has run: search the current text now.
    if (_searchedQuery != _searchController.text) {
      _searchDebounce?.cancel();
      await _searchProducts(_searchController.text);
    }
    if (_searchResults.isNotEmpty) {
      _selectSearchResult();
    } else if (_searchController.text.isNotEmpty) {
      final q = _searchController.text.toLowerCase();
      final match = _allProducts
          .where((p) => p.name.toLowerCase() == q)
          .firstOrNull;
      if (match != null) {
        setState(() {
          _selectedProduct = match;
          final price = (match.sellingPrice as num).toDouble();
          _priceController.text = price.toStringAsFixed(2);
          _totalController.text = (price * 1).toStringAsFixed(2);
          _searchController.clear();
          _showResults = false;
          _itemDiscountController.clear();
          final cost = (match.purchasePrice > 0)
              ? match.purchasePrice
              : (match.variants.isNotEmpty
                  ? match.variants.first.purchasePrice
                  : 0.0);
          _costController.text = cost.toStringAsFixed(2);
        });
        _qtyFocusNode.requestFocus();
      }
    }
  }

  Future<void> _selectSearchResult() async {
    if (_searchResults.isEmpty) return;
    final product = _searchResults[_selectedResultIndex];

    _selectedProduct = product;

    final cost = (product.purchasePrice > 0)
        ? product.purchasePrice
        : (product.variants.isNotEmpty
            ? product.variants.first.purchasePrice
            : 0.0);
    final qty = double.tryParse(_qtyController.text) ?? 1;

    void applyPrice(double price, String? rateLabel) {
      _selectedRateLabel = rateLabel;
      _priceController.text = price.toStringAsFixed(2);
      _totalController.text = (price * qty).toStringAsFixed(2);
    }

    setState(() {
      _selectedUnitType = product.unitType;
      _piecesPerUnit = product.piecesPerUnit;
      _qtyController.text = formatQty(qty);
      _costController.text = cost.toStringAsFixed(2);
      _searchController.clear();
      _searchedQuery = '';
      _searchResults = [];
      _showResults = false;
      _itemDiscountController.clear();
      if (!product.hasDualRates) applyPrice(product.sellingPrice, null);
    });
    // Qty takes the keys at once: the next digit typed is the quantity.
    _focusQty();

    if (product.hasDualRates) {
      final picked = await RatePickerDialog.show(context, product);
      if (!mounted || _selectedProduct != product) return;
      setState(() => applyPrice(picked?.price ?? product.sellingPrice, picked?.label));
      _focusQty();
    }
  }

  void _focusQty() {
    _qtyFocusNode.requestFocus();
    _qtyController.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _qtyController.text.length,
    );
  }

  // ── TWO-WAY PRICE/TOTAL SYNC ──
  void _syncTotalFromPrice() {
    if (_isSyncing) return;
    _isSyncing = true;
    final qty = double.tryParse(_qtyController.text) ?? 1;
    final price = double.tryParse(_priceController.text) ?? 0;
    _totalController.text = (price * qty).toStringAsFixed(2);
    _isSyncing = false;
  }

  void _syncPriceFromTotal() {
    if (_isSyncing) return;
    _isSyncing = true;
    final qty = double.tryParse(_qtyController.text) ?? 1;
    final total = double.tryParse(_totalController.text) ?? 0;
    if (qty > 0) {
      _priceController.text = (total / qty).toStringAsFixed(2);
    }
    _isSyncing = false;
  }

  // ── ENTRY PROGRESSION ──
  void _confirmQty() {
    _syncTotalFromPrice();
    _priceFocusNode.requestFocus();
    _priceController.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _priceController.text.length,
    );
  }

  void _confirmPrice() {
    _syncTotalFromPrice();
    _totalFocusNode.requestFocus();
    _totalController.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _totalController.text.length,
    );
  }

  /// The bill now takes more of a product than the shop has: warn, but let
  /// the sale go on (the shelf count is sometimes behind). QA 12 Oct: 10
  /// billed with 3 in stock and no word.
  void _warnIfOverStock(String productId) {
    final product = _allProducts.where((p) => p.id == productId).firstOrNull;
    if (product == null) return;
    final session = ref.read(desktopBillingProvider).elementAt(
        ref.read(desktopBillingProvider.notifier).activeSessionIndex);
    final used = session.items
        .where((i) => i.productId == productId)
        .fold<double>(0, (sum, i) => sum + i.qty * i.stockFactor);
    if (used <= product.stock) return;
    _warn(
      'Only ${formatQty(product.stock)} ${product.name} in stock — this bill takes ${formatQty(used)}',
      color: Colors.deepOrange,
    );
  }

  void _confirmTotal() {
    if (_selectedProduct == null && _editingCartIndex < 0) return;

    final qty = double.tryParse(_qtyController.text) ?? 1;
    final total = double.tryParse(_totalController.text) ?? 0;
    final double effectivePrice = qty > 0 ? total / qty : 0;
    final itemDiscount = double.tryParse(_itemDiscountController.text) ?? 0;
    final costPrice = double.tryParse(_costController.text) ?? 0;

    // Validate price and qty
    if (qty <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Quantity must be at least 1'),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }
    if (effectivePrice <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Price must be greater than 0'),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }

    final session = ref
        .read(desktopBillingProvider)
        .elementAt(
          ref.read(desktopBillingProvider.notifier).activeSessionIndex,
        );

    if (_editingCartIndex >= 0) {
      // UPDATE existing cart item
      final oldItem = session.items[_editingCartIndex];
        ref
            .read(desktopBillingProvider.notifier)
            .updateItem(
              _editingCartIndex,
              // keep the line's unit, tier and stock factor (#22)
              oldItem.copyWith(
                price: effectivePrice,
                qty: qty,
                purchasePrice: costPrice,
                discount: itemDiscount,
                rateLabel: _selectedRateLabel,
              ),
            );
    } else {
      // ADD new item
      final product = _selectedProduct!;
      // stock is counted in the product's own unit; a box line of a
      // piece-counted product consumes pieces_per_unit pieces (#22)
      final stockFactor = CartItem.stockFactorFor(
        lineUnitType: _selectedUnitType,
        linePiecesPerUnit: _piecesPerUnit,
        productUnitType: product.unitType,
        productPiecesPerUnit: product.piecesPerUnit,
      );
      final existingIndex = session.items.indexWhere(
        (i) => i.productId == product.id && i.unitType == _selectedUnitType && i.stockFactor == stockFactor,
      );
      if (existingIndex >= 0) {
        final existingItem = session.items[existingIndex];
        ref
            .read(desktopBillingProvider.notifier)
            .updateItemQty(existingIndex, existingItem.qty + qty);
      } else {
        ref
            .read(desktopBillingProvider.notifier)
            .addItem(
              DesktopCartItem(
                productId: _selectedProduct!.id,
                name: _selectedProduct!.name,
                price: effectivePrice,
                qty: qty,
                unit: _selectedProduct!.unit,
                purchasePrice: costPrice,
                gstRate: _selectedProduct!.gstRate,
                hsnCode: _selectedProduct!.hsnCode,
                tamilName: _selectedProduct!.tamilName,
                discount: itemDiscount,
                unitType: _selectedUnitType,
                piecesPerUnit: _piecesPerUnit,
                rateLabel: _selectedRateLabel,
                stockFactor: stockFactor,
              ),
            );
      }
    }

    _warnIfOverStock(_editingCartIndex >= 0
        ? session.items[_editingCartIndex].productId
        : _selectedProduct!.id);

    setState(() {
      _selectedProduct = null;
      _editingCartIndex = -1;
      _selectedCartIndex = -1;
      _selectedUnitType = 'pieces';
      _piecesPerUnit = 1;
      _selectedRateLabel = null;
      _qtyController.text = '1';
      _priceController.clear();
      _totalController.clear();
      _itemDiscountController.clear();
      _costController.clear();
    });

    _scrollCartToBottom();
    _searchFocusNode.requestFocus();
  }

  // ── CART ──
  void _editCartItem(int index) {
    final session = ref
        .read(desktopBillingProvider)
        .elementAt(
          ref.read(desktopBillingProvider.notifier).activeSessionIndex,
        );
    if (index < 0 || index >= session.items.length) return;

    final item = session.items[index];
    final product = _allProducts
        .where((p) => p.id == item.productId)
        .firstOrNull;

    setState(() {
      _editingCartIndex = index;
      _selectedCartIndex = index;
      _selectedProduct = product;
      _selectedRateLabel = item.rateLabel;
      _searchController.clear();
      _searchResults = [];
      _showResults = false;
      _qtyController.text = formatQty(item.qty);
      _priceController.text = item.price.toStringAsFixed(2);
      _totalController.text = (item.qty * item.price).toStringAsFixed(2);
      _itemDiscountController.text = item.discount > 0
          ? item.discount.toStringAsFixed(0)
          : '';
      _costController.text = item.purchasePrice.toStringAsFixed(2);
    });

    _qtyFocusNode.requestFocus();
    _qtyController.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _qtyController.text.length,
    );
  }

  void _cancelEdit() {
    setState(() {
      _editingCartIndex = -1;
      _selectedProduct = null;
      _selectedCartIndex = -1;
      _qtyController.text = '1';
      _priceController.clear();
      _totalController.clear();
      _itemDiscountController.clear();
      _costController.clear();
      _selectedUnitType = 'pieces';
      _piecesPerUnit = 1;
    });
    _searchFocusNode.requestFocus();
  }

  void _showPiecesPerUnitDialog(String unitType) {
    final ctrl = TextEditingController(text: '$_piecesPerUnit');
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('How many pieces per $unitType?'),
        content: TextField(
          controller: ctrl,
          keyboardType: TextInputType.number,
          autofocus: true,
          decoration: InputDecoration(
            labelText: 'Pieces per $unitType',
            border: const OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              final val = int.tryParse(ctrl.text) ?? 1;
              setState(() => _piecesPerUnit = val > 0 ? val : 1);
              Navigator.pop(ctx);
              _qtyFocusNode.requestFocus();
            },
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  void _deleteSelectedCartItem() {
    final notifier = ref.read(desktopBillingProvider.notifier);
    final session = ref.read(desktopBillingProvider).elementAt(notifier.activeSessionIndex);
    if (_selectedCartIndex < 0 || _selectedCartIndex >= session.items.length) return;
    final index = _selectedCartIndex;
    final removed = session.items[index];
    final sessionIndex = notifier.activeSessionIndex;
    notifier.removeItem(index);
    _lastRemoved = (index: index, item: removed, session: sessionIndex);
    setState(() {
      final updated = ref.read(desktopBillingProvider).elementAt(notifier.activeSessionIndex);
      if (_selectedCartIndex >= updated.items.length) {
        _selectedCartIndex = updated.items.length - 1;
      }
    });
    // A stray Backspace must not silently lose a line (#28)
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Removed ${removed.name} — Ctrl+Z to undo'),
        duration: const Duration(seconds: 5),
        persist: false, // with an action it otherwise stays until tapped (QA #65)
        action: SnackBarAction(
          label: 'UNDO',
          onPressed: () {
            if (mounted) _undoRemove();
          },
        ),
      ),
    );
  }

  void _adjustCartQty(int index, int delta) {
    final session = ref
        .read(desktopBillingProvider)
        .elementAt(
          ref.read(desktopBillingProvider.notifier).activeSessionIndex,
        );
    if (index < 0 || index >= session.items.length) return;
    final item = session.items[index];
    final newQty = item.qty + delta;
    if (newQty < 1) return;
    ref.read(desktopBillingProvider.notifier).updateItemQty(index, newQty);
    setState(() {});
  }

  // ── HOLD / RETRIEVE ──
  void _holdBill() {
    final session = ref
        .read(desktopBillingProvider)
        .elementAt(
          ref.read(desktopBillingProvider.notifier).activeSessionIndex,
        );
    if (session.items.isEmpty) return;

    // BUG 3 FIX: Warn user if holding during edit mode
    if (ref.read(desktopBillingProvider.notifier).editingSale != null) {
      showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Hold Edit?'),
          content: const Text(
            'You are editing a sale. Holding will pause the edit. '
            'When you retrieve it, the edit will continue.\n\nProceed?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () {
                Navigator.pop(ctx, true);
                _doHoldBill();
              },
              child: const Text('Hold'),
            ),
          ],
        ),
      );
      return;
    }

    _doHoldBill();
  }

  void _doHoldBill() {
    final notifier = ref.read(desktopBillingProvider.notifier);
    final session = ref
        .read(desktopBillingProvider)
        .elementAt(notifier.activeSessionIndex);
    if (session.items.isEmpty) return;

    notifier.heldBills.add(HeldBill(
      session: SaleSession(
        id: session.id,
        items: List<DesktopCartItem>.from(session.items),
        customerId: session.customerId,
        customerName: session.customerName,
        totalDiscount: session.totalDiscount,
        paymentMethod: session.paymentMethod,
        isCredit: session.isCredit,
        amountPaid: session.amountPaid,
      ),
      time: DateTime.now(),
      editingSale: notifier.editingSale,
    ));

    notifier.clearSession(notifier.activeSessionIndex);
    notifier.clearEditingSale();
    setState(() {});
    _saveHeldBills();

    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Sale paused'),
        backgroundColor: Colors.orange,
      ),
    );
  }

  void _restoreHeldBill(int index) {
    final notifier = ref.read(desktopBillingProvider.notifier);
    final bill = notifier.heldBills[index];
    final session = bill.session;
    notifier.clearSession(notifier.activeSessionIndex);
    for (final item in session.items) {
      notifier.addItem(item);
    }
    notifier.setCustomer(session.customerId, session.customerName);
    final activeSession =
        ref.read(desktopBillingProvider)[notifier.activeSessionIndex];
    activeSession.totalDiscount = session.totalDiscount;
    activeSession.paymentMethod = session.paymentMethod;
    activeSession.isCredit = session.isCredit;
    activeSession.amountPaid = session.amountPaid;
    final savedEditingSale = bill.editingSale;
    if (savedEditingSale != null) {
      setState(() {
        notifier.setEditingSale(savedEditingSale);
        _billDiscountController.text = savedEditingSale.discount > 0 ? savedEditingSale.discount.toStringAsFixed(0) : '';
        _extraChargesController.text = savedEditingSale.extraCharges > 0 ? savedEditingSale.extraCharges.toStringAsFixed(0) : '';
        _applySalePaymentToForm(savedEditingSale);
      });
    }
    notifier.heldBills.removeAt(index);
    setState(() {});
    _saveHeldBills();
  }

  /// Put a saved sale's payment back into the form when it is edited, so a
  /// split or part-paid sale is not silently turned into a credit sale.
  void _applySalePaymentToForm(Sale sale) {
    final method = PaymentMethods.normalize(sale.paymentMethod);
    _splitCashController.clear();
    _splitUpiController.clear();
    _paidController.clear();
    if (method == PaymentMethods.split) {
      _selectedPayment = 'split';
      _isSplitPayment = true;
      _splitCashController.text = sale.cashAmount > 0 ? sale.cashAmount.toStringAsFixed(0) : '';
      _splitUpiController.text = sale.digitalAmount > 0 ? sale.digitalAmount.toStringAsFixed(0) : '';
    } else if (sale.isCredit || method == PaymentMethods.credit) {
      _selectedPayment = 'credit';
      _creditFull = sale.amountPaid <= 0;
      if (sale.amountPaid > 0) _paidController.text = sale.amountPaid.toStringAsFixed(0);
    } else if (method == PaymentMethods.upi || method == PaymentMethods.bank) {
      _selectedPayment = 'upi';
    } else {
      _selectedPayment = 'cash';
    }
  }

  void _resetSaleState() {
    setState(() {
      _selectedPayment = 'cash';
      _creditFull = true;
      _isSplitPayment = false;
      _selectedTier = 'normal';
      _billDiscountController.clear();
      _extraChargesController.clear();
      _paidController.clear();
      _splitCashController.clear();
      _splitUpiController.clear();
      _selectedProduct = null;
      _selectedCartIndex = -1;
      _qtyController.text = '1';
      _priceController.clear();
      _totalController.clear();
      _customerCredit = 0;
      _itemDiscountController.clear();
      _costController.clear();
    });
  }

  void _confirmClearCart() {
    final session = ref
        .read(desktopBillingProvider)
        .elementAt(
          ref.read(desktopBillingProvider.notifier).activeSessionIndex,
        );
    final itemCount = session.items.length;
    final total = session.total;
    final editing = ref.read(desktopBillingProvider.notifier).editingSale;

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(editing != null ? 'Stop editing bill #${editing.invoiceLabel}?' : 'Clear Cart?'),
        content: Text(
          editing != null
              ? 'Bill #${editing.invoiceLabel} stays as it was saved. This tab becomes a new, empty bill.'
              : 'Remove all $itemCount item(s) worth ₹${total.toStringAsFixed(2)}?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(ctx);
              final notifier = ref.read(desktopBillingProvider.notifier);
              // also ends an edit: the next customer must never land on the old bill
              notifier.clearCart(notifier.activeSessionIndex);
              setState(() {
                _selectedCartIndex = -1;
                _editingCartIndex = -1;
                _selectedProduct = null;
                _searchController.clear();
                _showResults = false;
                _selectedPayment = 'cash';
                _creditFull = true;
                _billDiscountController.clear();
                _extraChargesController.clear();
                _paidController.clear();
              });
              _searchFocusNode.requestFocus();
            },
            child: const Text('Clear', style: TextStyle(color: Color(0xFFC62828))),
          ),
        ],
      ),
    );
  }

  void _retrieveBill() {
    final notifier = ref.read(desktopBillingProvider.notifier);
    if (notifier.heldBills.isEmpty) return;
    int heldSelectedIndex = 0;

    final heldFocusNode = FocusNode();
    showDialog(
      context: context,
      builder: (ctx) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          heldFocusNode.requestFocus();
        });
        return StatefulBuilder(
          builder: (ctx, setDialogState) => AlertDialog(
            title: const Text('Paused Sales'),
            content: SizedBox(
              width: 400,
              child: KeyboardListener(
                focusNode: heldFocusNode,
                onKeyEvent: (event) {
                  if (event is! KeyDownEvent) return;
                  if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
                    if (heldSelectedIndex < notifier.heldBills.length - 1) {
                      setDialogState(() => heldSelectedIndex++);
                    }
                  } else if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
                    if (heldSelectedIndex > 0) {
                      setDialogState(() => heldSelectedIndex--);
                    }
                  } else if (event.logicalKey == LogicalKeyboardKey.enter) {
                    if (notifier.heldBills.isNotEmpty && heldSelectedIndex < notifier.heldBills.length) {
                      _restoreHeldBill(heldSelectedIndex);
                      Navigator.pop(ctx);
                    }
                  } else if (event.logicalKey == LogicalKeyboardKey.escape) {
                    Navigator.pop(ctx);
                  }
                },
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: notifier.heldBills.length,
                  itemBuilder: (context, index) {
                    final bill = notifier.heldBills[index];
                    final session = bill.session;
                    final time = bill.time;
                    final isSelected = index == heldSelectedIndex;
                    return ListTile(
                      selected: isSelected,
                      selectedTileColor: Colors.blue.shade50,
                      title: Text(
                        '₹${session.total.toStringAsFixed(0)} — ${session.customerName ?? "Walk-in"}',
                      ),
                      subtitle: Text(
                        '${session.itemCount} items • ${AppTimezone.formatTime(time)}',
                      ),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () {
                        _restoreHeldBill(index);
                        Navigator.pop(ctx);
                      },
                    );
                  },
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancel'),
              ),
            ],
          ),
        );
      },
    );
  }

  // ── SALE COMPLETION ──
  void _warn(String message, {Color color = Colors.orange}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: color),
    );
  }

  /// Validates and saves the active bill. `_isProcessing` is always reset in
  /// `finally`, so a validation message can never freeze the till (#4).
  Future<void> _completeSale() async {
    final notifier = ref.read(desktopBillingProvider.notifier);
    final session = ref.read(desktopBillingProvider).elementAt(notifier.activeSessionIndex);
    if (session.items.isEmpty || _isProcessing) return;
    setState(() => _isProcessing = true);
    try {
      await _validateAndSave(session);
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }

  Future<void> _validateAndSave(SaleSession session) async {
    // No separate "are we online?" check first: it was a server round trip
    // (up to 5 s) before every bill. The save itself goes offline on a
    // network error and says so (18 Oct 2026).
    final hasCustomer = session.customerId != null && session.customerId!.isNotEmpty;
    if (_selectedPayment == 'credit' && !hasCustomer) {
      _warn('Select a customer for credit sale');
      return;
    }

    final discount = _billDiscount;
    final extraCharges = double.tryParse(_extraChargesController.text) ?? 0;
    if (discount < 0 || extraCharges < 0) {
      _warn('Discount and extra charges cannot be negative');
      return;
    }
    final rawTotal = session.total - discount + extraCharges;
    if (rawTotal < 0) {
      _warn('Discount is more than the bill total');
      return;
    }
    // Half-up rounding (not banker's rounding)
    final total = (rawTotal + 0.5).floorToDouble();
    final roundOffAmount = total - rawTotal;

    double amountPaid = total;
    double creditAmount = 0;
    bool isCredit = false;
    double cashAmt = 0;
    double digitalAmt = 0;

    switch (_selectedPayment) {
      case 'credit':
        isCredit = true;
        amountPaid = _creditFull ? 0 : (double.tryParse(_paidController.text) ?? -1);
        if (amountPaid < 0 || amountPaid >= total) {
          _warn('Paid amount must be between 0 and the bill total');
          return;
        }
        creditAmount = total - amountPaid;
        cashAmt = amountPaid; // money taken at the till on a credit bill
        break;
      case 'split':
        final splitCash = double.tryParse(_splitCashController.text) ?? 0;
        final splitUpi = double.tryParse(_splitUpiController.text) ?? 0;
        if (splitCash < 0 || splitUpi < 0) {
          _warn('Split amounts cannot be negative');
          return;
        }
        final splitTotal = splitCash + splitUpi;
        if (splitTotal > total + 0.5) {
          _warn('Split amounts (₹${splitCash.toStringAsFixed(0)} + ₹${splitUpi.toStringAsFixed(0)} = '
              '₹${splitTotal.toStringAsFixed(0)}) exceed total ₹${total.toStringAsFixed(0)}');
          return;
        }
        cashAmt = splitCash;
        digitalAmt = splitUpi;
        amountPaid = splitTotal;
        // remainder goes to the customer's credit
        if ((total - splitTotal) > 0.5) {
          if (!hasCustomer) {
            _warn('Select a customer — the remaining balance goes to credit');
            return;
          }
          isCredit = true;
          creditAmount = total - splitTotal;
        } else {
          amountPaid = total;
        }
        break;
      case 'upi':
        digitalAmt = total;
        break;
      default:
        cashAmt = total;
    }

    // Credit limit
    if (isCredit && hasCustomer) {
      try {
        final custRes = await Supabase.instance.client
            .from('customers')
            .select('total_credit, credit_limit')
            .eq('id', session.customerId!)
            .maybeSingle();
        if (custRes != null) {
          final currentCredit = (custRes['total_credit'] as num?)?.toDouble() ?? 0;
          final creditLimit = (custRes['credit_limit'] as num?)?.toDouble() ?? 0;
          final newTotalCredit = currentCredit + creditAmount;
          if (creditLimit > 0 && newTotalCredit > creditLimit) {
            _warn(
              'Credit limit exceeded! Limit: ₹${creditLimit.toStringAsFixed(0)}, '
              'Current: ₹${currentCredit.toStringAsFixed(0)}, New total: ₹${newTotalCredit.toStringAsFixed(0)}',
              color: Colors.red,
            );
            return;
          }
        }
      } catch (e) {
        Logger.warning('Credit limit validation failed: $e');
      }
    }

    // A split that doesn't cover the bill puts the rest on credit: say so
    // and wait for a yes (QA 12 Oct: ₹56 went on credit without a word).
    if (_selectedPayment == 'split' && isCredit) {
      final ok = await _confirmSplitCredit(
        customer: session.customerName ?? 'this customer',
        total: total,
        cash: cashAmt,
        upi: digitalAmt,
        credit: creditAmount,
        extraCharges: extraCharges,
      );
      if (!ok || !mounted) return;
    }

    // Every line must still be a known product
    for (final item in session.items) {
      if (!_allProducts.any((p) => p.id == item.productId)) {
        _warn('${item.name} no longer exists', color: Colors.red);
        return;
      }
    }

    await _saveSale(
      paymentMethod: _selectedPayment,
      amountPaid: amountPaid,
      isCredit: isCredit,
      creditAmount: creditAmount,
      cashAmount: cashAmt,
      digitalAmount: digitalAmt,
      roundOffAmount: roundOffAmount,
      finalAmount: total,
      discount: discount,
      extraCharges: extraCharges,
    );
  }

  Future<bool> _confirmSplitCredit({
    required String customer,
    required double total,
    required double cash,
    required double upi,
    required double credit,
    required double extraCharges,
  }) async {
    String rs(double v) => '₹${v.toStringAsFixed(0)}';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Balance goes on credit'),
        content: Text(
          'Bill total: ${rs(total)}'
          '${extraCharges > 0 ? ' (includes extra charges ${rs(extraCharges)})' : ''}\n'
          'Cash ${rs(cash)} + UPI ${rs(upi)}\n\n'
          '${rs(credit)} will be added to $customer\'s credit.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Go back (Esc)'),
          ),
          FilledButton(
            autofocus: true,
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Save, put on credit (Enter)'),
          ),
        ],
      ),
    );
    _searchFocusNode.requestFocus();
    return ok == true;
  }

  Future<void> _saveSale({
    required String paymentMethod,
    required double amountPaid,
    required bool isCredit,
    required double creditAmount,
    required double cashAmount,
    required double digitalAmount,
    required double roundOffAmount,
    required double finalAmount,
    required double discount,
    required double extraCharges,
  }) async {
    final notifier = ref.read(desktopBillingProvider.notifier);
    final sessionIndex = notifier.activeSessionIndex;
    final session = ref.read(desktopBillingProvider).elementAt(sessionIndex);
    if (session.items.isEmpty) return;

    final user = ref.read(authServiceProvider).currentUser;
    final totalItemDiscount = session.items.fold<double>(0, (sum, i) => sum + i.discountAmount);
    var editing = notifier.editingSale;

    // an edit that removes most of a saved bill is usually a new customer's
    // sale typed into the old bill (#3603, 1 Nov 2026): ask first
    if (editing != null &&
        looksLikeReplacingBill(
          oldTotal: editing.finalAmount,
          oldLines: editing.items.length,
          newTotal: finalAmount,
          newLines: session.items.length,
        )) {
      final choice = await _askReplaceOrNew(editing, finalAmount, session.items.length);
      if (choice == null) return;
      if (choice == _EditChoice.newBill) {
        notifier.clearEditingSale();
        editing = null;
      }
    }

    final sale = Sale(
      // one id for online, offline and retries: a timed-out save that did
      // reach the server is recognised instead of billed twice (#5)
      id: editing?.id ?? newDocumentId(),
      items: session.items.map((item) => item.toCartItem(tier: _selectedTier)).toList(),
      totalAmount: session.subtotal,
      totalDiscount: totalItemDiscount,
      discount: discount,
      finalAmount: finalAmount,
      roundOff: roundOffAmount,
      paymentMethod: PaymentMethods.normalize(paymentMethod),
      createdBy: user?.id ?? '',
      createdAt: DateTime.now(),
      customerId: session.customerId,
      customerName: session.customerName,
      isCredit: isCredit,
      amountPaid: amountPaid,
      dueAmount: creditAmount,
      cashAmount: cashAmount,
      digitalAmount: digitalAmount,
      extraCharges: extraCharges,
      dueDate: isCredit ? DateTime.now().add(const Duration(days: 30)) : null,
    );

    if (editing != null) {
      await _saveEdit(sale, sessionIndex);
      return;
    }

    try {
      final saved = await ref.read(saleServiceProvider).createSale(sale);
      notifier.resetAfterSale(sessionIndex);
      ref.invalidate(salesHistoryProvider);
      ref.invalidate(productsProvider);
      if (mounted) {
        _resetSaleState();
        // print what the database stored (invoice number, GST) (#19)
        _showInvoiceOptions(saved);
      }
    } on SaleSavedOffline catch (offline) {
      notifier.resetAfterSale(sessionIndex);
      ref.invalidate(salesHistoryProvider);
      ref.invalidate(productsProvider);
      if (mounted) {
        _resetSaleState();
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No connection — sale saved on this computer and will sync automatically'),
            backgroundColor: Colors.orange,
            duration: Duration(seconds: 3),
          ),
        );
        // the customer still gets a bill (marked provisional until it syncs)
        _showInvoiceOptions(offline.sale);
      }
    } catch (e) {
      // The server refused the sale (e.g. account inactive). Keep the bill
      // on screen so nothing is lost, and say why.
      Logger.error('Sale save failed', e);
      _warn('Sale NOT saved: ${ErrorMessages.parse(e)}', color: Colors.red);
    }
  }

  /// Replace the saved bill, or save what is on screen as a new bill?
  Future<_EditChoice?> _askReplaceOrNew(Sale old, double newTotal, int newLines) {
    return showDialog<_EditChoice>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.warning_amber_rounded, color: Color(0xFFC2410C), size: 40),
        title: Text('Replace bill #${old.invoiceLabel}?'),
        content: Text(
          'Bill #${old.invoiceLabel} was saved as ₹${old.finalAmount.toStringAsFixed(0)} with '
          '${old.items.length} item(s).\n\n'
          'Saving now replaces it with ₹${newTotal.toStringAsFixed(0)} and $newLines item(s).\n\n'
          'Is this a new customer? Then save it as a NEW bill.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          OutlinedButton(
            onPressed: () => Navigator.pop(ctx, _EditChoice.replace),
            child: Text('Replace #${old.invoiceLabel}'),
          ),
          FilledButton(
            autofocus: true,
            onPressed: () => Navigator.pop(ctx, _EditChoice.newBill),
            child: const Text('Save as new bill'),
          ),
        ],
      ),
    );
  }

  Future<void> _saveEdit(Sale sale, int sessionIndex) async {
    final notifier = ref.read(desktopBillingProvider.notifier);
    final reasonCtrl = TextEditingController();
    final reason = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Reason for Edit'),
        content: TextField(
          controller: reasonCtrl,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Reason *', border: OutlineInputBorder()),
          onSubmitted: (v) {
            if (v.trim().isNotEmpty) Navigator.pop(ctx, v.trim());
          },
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          TextButton(
            onPressed: () {
              if (reasonCtrl.text.trim().isEmpty) return;
              Navigator.pop(ctx, reasonCtrl.text.trim());
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (reason == null || reason.isEmpty) return;

    try {
      final outcome = await ref.read(saleServiceProvider).editSaleAtomic(
        saleId: sale.id,
        items: sale.items,
        totalAmount: sale.totalAmount,
        discount: sale.discount,
        finalAmount: sale.finalAmount,
        customerId: sale.customerId,
        isCredit: sale.isCredit,
        amountPaid: sale.amountPaid,
        dueAmount: sale.dueAmount,
        paymentMethod: sale.paymentMethod,
        cashAmount: sale.cashAmount,
        digitalAmount: sale.digitalAmount,
        reason: reason,
        extraCharges: sale.extraCharges,
        roundOff: sale.roundOff,
      );
      notifier.resetAfterSale(sessionIndex);
      notifier.clearEditingSale();
      ref.invalidate(salesHistoryProvider);
      ref.invalidate(productsProvider);
      if (mounted) {
        _resetSaleState();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(outcome == EditOutcome.saved
                ? 'Sale updated'
                : 'No connection — the edit will be applied when you are back online'),
            backgroundColor: outcome == EditOutcome.saved ? Colors.green : Colors.orange,
          ),
        );
      }
    } catch (e) {
      // Server refused (e.g. "Admin permission required", "This sale has
      // returns"). Nothing changed: keep the cart so the user can fix it (#7).
      Logger.error('Sale edit failed', e);
      _warn('Edit NOT saved: ${ErrorMessages.parse(e)}', color: Colors.red);
    }
  }

  Future<void> _showInvoiceOptions(Sale sale) async {
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => InvoiceOptionsDialog(sale: sale),
    );
    _backToSearch();

    if (action == 'skip' || action == null) return;

    final prefs = await SharedPreferences.getInstance();
    final printLang = prefs.getString('print_language') ?? 'english';
    final useTamil = printLang == 'tamil' || printLang == 'bilingual';

    Map<String, String>? tamilNames;
    if (useTamil) {
      tamilNames = {};
      for (final item in sale.items) {
        final product = _allProducts
            .where((p) => p.id == item.productId)
            .firstOrNull;
        if (product?.tamilName != null && product!.tamilName!.isNotEmpty) {
          tamilNames[item.productId] = product.tamilName!;
        }
      }
    }

    final profile = ref.read(profileProvider).value;
    final shopName = profile?.shopName ?? 'IDEAL STORE';
    final shopAddress = profile?.shopAddress;
    final shopNameTamil =
        profile?.shopName; // TODO: Add Tamil shop name field to profile
    final gstin = profile?.gstin;

    try {
      if (action == 'print_usb') {
        final receiptData = ThermalInvoice.generate(
          sale: sale,
          shopName: shopName,
          shopTagline: 'Smart Store - Smart Business',
          shopAddress: shopAddress,
          // the bill's customer (it was left out, so till bills had no name)
          customerName: sale.customerName,
          gstin: gstin,
          useTamil: useTamil,
          tamilNames: tamilNames,
          shopNameTamil: shopNameTamil,
        );
        final success = await ThermalPrinterService().printStructured(
          receiptData,
          title: 'Receipt',
        );
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(success ? 'Sent to printer' : 'Print cancelled'),
              backgroundColor: success ? Colors.green : Colors.orange,
            ),
          );
        }
      } else if (action == 'print') {
        await InvoiceGenerator.generateAndPrint(
          sale,
          shopName: shopName,
          shopAddress: shopAddress,
          useTamil: useTamil,
          tamilNames: tamilNames,
        );
      } else if (action == 'pdf') {
        await InvoiceGenerator.shareInvoice(
          sale,
          shopName: shopName,
          shopAddress: shopAddress,
          useTamil: useTamil,
          tamilNames: tamilNames,
        );
      } else if (action == 'whatsapp') {
        final receiptData = ThermalInvoice.generate(
          sale: sale,
          shopName: shopName,
          shopTagline: 'Smart Store - Smart Business',
          shopAddress: shopAddress,
          customerName: sale.customerName,
          useTamil: useTamil,
          tamilNames: tamilNames,
        );
        await Share.share(receiptData.toText());
      } else if (action == 'email') {
        String? custName;
        if (sale.customerId != null) {
          try {
            final custRes = await Supabase.instance.client
                .from('customers')
                .select('name')
                .eq('id', sale.customerId!)
                .maybeSingle();
            custName = custRes?['name'] as String?;
          } catch (e) {
            Logger.warning('Failed to fetch customer name for email: $e');
          }
        }
        if (mounted) {
          await _showEmailDialog(
            sale,
            shopName: shopName,
            customerName: custName,
          );
        }
      } else if (action == 'barcode') {
        if (mounted) {
          Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => BarcodeLabelScreen()),
          );
        }
      }
    } catch (e) {
      final msg = e.toString();
      String userMsg = 'Action failed';
      if (msg.contains('SocketException') || msg.contains('Connection')) {
        userMsg = 'Network error — check internet connection';
      } else if (msg.contains('TimeoutException')) {
        userMsg = 'Connection timed out — try again';
      } else if (msg.contains('Printer') || msg.contains('bluetooth')) {
        userMsg = 'Printer error — check connection';
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('$userMsg: ${msg.length > 80 ? msg.substring(0, 80) : msg}'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  Future<void> _showEmailDialog(
    Sale sale, {
    String? shopName,
    String? customerName,
  }) async {
    final emailController = TextEditingController();
    final email = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Email Invoice'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Enter customer email to send invoice:'),
            const SizedBox(height: 12),
            TextField(
              controller: emailController,
              keyboardType: TextInputType.emailAddress,
              decoration: const InputDecoration(
                labelText: 'Email',
                border: OutlineInputBorder(),
                prefixIcon: Icon(Icons.email),
              ),
              autofocus: true,
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, emailController.text.trim()),
            child: const Text('Send'),
          ),
        ],
      ),
    );

    if (email == null || email.isEmpty || !email.contains('@')) return;

    try {
      final pdf = await _buildPdf(sale, shopName: shopName);
      final emailService = EmailService();
      await emailService.sendInvoiceEmail(
        context: context,
        toEmail: email,
        sale: sale,
        pdfBytes: pdf,
        shopName: shopName ?? 'IDEAL STORE',
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Email failed: ${ErrorMessages.parse(e)}'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  Future<List<int>> _buildPdf(Sale sale, {String? shopName}) async {
    final font = await InvoiceGenerator.getNotoSans();
    final fontBold = await InvoiceGenerator.getNotoSansBold();
    final pdf = pw.Document();
    pdf.addPage(
      pw.MultiPage(
        pageFormat: PdfPageFormat.a5,
        build: (context) => [
          InvoiceGenerator.buildInvoice(
            sale,
            shopName: shopName,
            shopAddress: null,
            font: font,
            fontBold: fontBold,
          ),
        ],
      ),
    );
    return pdf.save();
  }

  // ── CUSTOMER ──
  Future<void> _showCustomerPicker() async {
    await showDialog(
      context: context,
      builder: (ctx) => CustomerPickerDialog(
        onSelect: (id, name) {
          ref.read(desktopBillingProvider.notifier).setCustomer(id, name);
          setState(() {
            if (id.isEmpty) _customerCredit = 0;
          });
          if (id.isNotEmpty) _loadCustomerCredit(id);
        },
      ),
    );
    _backToSearch();
  }

  /// Ctrl+H: Sales History without the mouse.
  Future<void> _openSalesHistory() async {
    await showDialog(
      context: context,
      builder: (_) => DesktopSalesHistoryDialog(
        onEditSale: _loadSaleForEdit,
        notifier: ref.read(desktopBillingProvider.notifier),
      ),
    );
    _backToSearch();
  }

  /// Ctrl+N: a fresh bill; a bill in progress is held (F7 brings it back),
  /// the same as the NEW button.
  void _newBill() {
    final ntf = ref.read(desktopBillingProvider.notifier);
    bool held = false;
    if (ntf.editingSale != null || ntf.activeSession.items.isNotEmpty) {
      held = ntf.autoHoldCurrentSession();
      _saveHeldBills();
    }
    ntf.createQuickSale();
    setState(() => _selectedCartIndex = -1);
    _searchFocusNode.requestFocus();
    if (held) _warn('Previous sale held — retrieve from F7');
  }

  /// Ctrl+Z: put back the line removed last (the UNDO button needed the mouse).
  void _undoRemove() {
    final last = _lastRemoved;
    final notifier = ref.read(desktopBillingProvider.notifier);
    if (last == null || notifier.activeSessionIndex != last.session) return;
    _lastRemoved = null;
    notifier.insertItem(last.index, last.item);
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    setState(() => _selectedCartIndex = last.index);
  }

  /// Loads a saved bill into the till for editing (Sales History → Edit).
  void _loadSaleForEdit(Sale sale) {
    final ntf = ref.read(desktopBillingProvider.notifier);
    bool held = false;
    if (ntf.activeSession.items.isNotEmpty) {
      held = ntf.autoHoldCurrentSession();
      _saveHeldBills();
    }
    ntf.setEditingSale(sale);
    for (final item in sale.items) {
      ntf.addItem(DesktopCartItem.fromCartItem(item));
    }
    if (sale.customerId != null && sale.customerId!.isNotEmpty) {
      ntf.setCustomer(sale.customerId, sale.customerName);
    }
    setState(() {
      _billDiscountController.text = sale.discount > 0 ? sale.discount.toStringAsFixed(0) : '';
      _extraChargesController.text = sale.extraCharges > 0 ? sale.extraCharges.toStringAsFixed(0) : '';
      _applySalePaymentToForm(sale);
      _editingCartIndex = -1;
      _selectedCartIndex = -1;
      _selectedProduct = null;
      _searchController.clear();
      _searchResults = [];
      _showResults = false;
    });
    if (sale.customerId != null && sale.customerId!.isNotEmpty) {
      _loadCustomerCredit(sale.customerId!);
    } else {
      setState(() => _customerCredit = 0);
    }
    if (held && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Previous sale held — retrieve from F7'),
          backgroundColor: Colors.orange,
          duration: Duration(seconds: 2),
        ),
      );
    }
  }

  /// Cursor back in the search box once a pop-up has closed.
  void _backToSearch() {
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _selectedProduct == null) _searchFocusNode.requestFocus();
    });
  }

  Future<void> _addNewCustomer() async {
    final nameController = TextEditingController();
    final phoneController = TextEditingController();
    final addressController = TextEditingController();

    // Keyboard first (QA 12 Oct): the cursor starts in Name, Enter in any
    // box saves, and the phone is checked like everywhere else.
    String? nameError;
    String? phoneError;
    final result = await showDialog<Map<String, String>>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          void save() {
            final name = nameController.text.trim();
            final phone = phoneController.text.trim();
            setDialogState(() {
              nameError = name.isEmpty ? 'Name is required' : null;
              phoneError = Validators.phone(phone);
            });
            if (nameError != null || phoneError != null) return;
            Navigator.pop(ctx, {
              'name': name,
              'phone': phone,
              'address': addressController.text.trim(),
            });
          }

          return AlertDialog(
            title: const Text('Add New Customer'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameController,
                  autofocus: true,
                  textInputAction: TextInputAction.next,
                  decoration: InputDecoration(
                    labelText: 'Name *',
                    border: const OutlineInputBorder(),
                    errorText: nameError,
                  ),
                  // keep the cursor in the box, so a wrong value can be fixed by keyboard
                  onEditingComplete: () {},
                  onSubmitted: (_) => save(),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: phoneController,
                  keyboardType: TextInputType.phone,
                  decoration: InputDecoration(
                    labelText: 'Phone',
                    border: const OutlineInputBorder(),
                    errorText: phoneError,
                  ),
                  // keep the cursor in the box, so a wrong value can be fixed by keyboard
                  onEditingComplete: () {},
                  onSubmitted: (_) => save(),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: addressController,
                  decoration: const InputDecoration(
                    labelText: 'Address',
                    border: OutlineInputBorder(),
                  ),
                  // keep the cursor in the box, so a wrong value can be fixed by keyboard
                  onEditingComplete: () {},
                  onSubmitted: (_) => save(),
                ),
                const SizedBox(height: 8),
                const Text('Enter = Save   ·   Esc = Cancel',
                    style: TextStyle(fontSize: 12, color: Color(0xFF64748B))),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: save,
                child: const Text('Save'),
              ),
            ],
          );
        },
      ),
    );
    _backToSearch();

    if (result != null) {
      try {
        final response = await Supabase.instance.client
            .from('customers')
            .insert({
              'name': result['name'],
              'phone': result['phone'],
              'address': result['address'] ?? '',
            })
            .select()
            .single();
        ref
            .read(desktopBillingProvider.notifier)
            .setCustomer(response['id'], response['name']);
        if (mounted) {
          setState(() {});
          _loadCustomerCredit(response['id']);
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Customer added'),
              backgroundColor: Colors.green,
            ),
          );
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(ErrorMessages.parse(e)), backgroundColor: Colors.red),
          );
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // follow price/stock changes made on other devices while the till is open
    // (the list used to be loaded once, when the screen opened)
    ref.listen<AsyncValue<List<Product>>>(productsProvider, (_, next) {
      final products = next.value;
      if (products != null && products.isNotEmpty && mounted) {
        setState(() => _allProducts = products);
      }
    });
    final sessions = ref.watch(desktopBillingProvider);
    final notifier = ref.read(desktopBillingProvider.notifier);
    ref.watch(desktopBillingProvider.notifier.select((n) => n.heldBillVersion));
    final activeSession = sessions[notifier.activeSessionIndex];
    final total = activeSession.total;

    return KeyboardListener(
      focusNode: _keyboardFocusNode,
      onKeyEvent: handleKeyEvent,
      child: Material(
        color: const Color(0xFFF8FAFC),
        child: Stack(
          children: [
            Column(
              children: [
                BillingSaleTabs(
                  sessions: sessions,
                  notifier: notifier,
                  selectedCartIndex: _selectedCartIndex,
                  onCartIndexChanged: (index) => setState(() => _selectedCartIndex = index),
                  onSearchFocusRequested: () => _searchFocusNode.requestFocus(),
                  editingSale: ref.read(desktopBillingProvider.notifier).editingSale,
                  onHeldBillsChanged: () {
                    _saveHeldBills();
                    setState(() {});
                  },
                  onEditSale: _loadSaleForEdit,
                ),
                Expanded(
                  child: Row(
                    children: [
                      Expanded(
                        flex: 3,
                        child: Column(
                          children: [
                            _buildSearchBar(),
                            _buildActionShortcutsRow(activeSession),
                            if (_showResults && _searchResults.isNotEmpty)
                              Expanded(child: _buildSearchResults()),
                            if (!(_showResults &&
                                _searchResults.isNotEmpty)) ...[
                              Expanded(child: _buildCartTable(activeSession)),
                              BillingBottomBar(
                                session: activeSession,
                                billDiscount: _billDiscount,
                                extraCharges: double.tryParse(_extraChargesController.text) ?? 0,
                                selectedTier: _selectedTier,
                              ),
                            ],
                          ],
                        ),
                      ),
                      Container(
                        width: 1,
                        color: const Color(0xFFE2E8F0),
                      ),
                      SizedBox(
                        width: 320,
                        child: Column(
                          children: [
                            Expanded(
                              child: SingleChildScrollView(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: _buildPaymentPanel(activeSession, total),
                              ),
                            ),
                            const Divider(height: 1, color: Color(0xFFE2E8F0)),
                            _buildPanelActions(activeSession),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            BillingProcessingOverlay(isProcessing: _isProcessing),
          ],
        ),
      ),
    );
  }

  // ── ACTION SHORTCUTS ROW ──
  Widget _buildActionShortcutsRow(SaleSession activeSession) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      color: const Color(0xFFF1F5F9),
      child: Row(
        children: [
          _actionPill(Icons.pause_circle_outline, 'F6', 'Hold', activeSession.items.isEmpty ? null : _holdBill),
          const SizedBox(width: 8),
          _actionPill(Icons.play_circle_outline, 'F7', 'Retrieve', _retrieveBill),
          const SizedBox(width: 8),
          _actionPill(Icons.person_outline, 'F4', 'Customer', _showCustomerPicker),
          const SizedBox(width: 8),
          _actionPill(Icons.calculate_outlined, 'F12', 'Calculator', () {
            if (Platform.isWindows) Process.run('calc', []);
          }),
        ],
      ),
    );
  }

  Widget _actionPill(IconData icon, String shortcut, String label, VoidCallback? onTap) {
    final enabled = onTap != null;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: enabled ? Colors.white : const Color(0xFFF8FAFC),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: enabled ? const Color(0xFFE2E8F0) : const Color(0xFFF1F5F9),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 16, color: enabled ? const Color(0xFF2563EB) : const Color(0xFF94A3B8)),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: enabled ? const Color(0xFF334155) : Color(0xFF64748B),
              ),
            ),
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
              decoration: BoxDecoration(
                color: enabled ? const Color(0xFFF1F5F9) : const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(3),
              ),
              child: Text(
                shortcut,
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  fontFamily: 'monospace',
                  color: enabled ? const Color(0xFF64748B) : Color(0xFF64748B),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ── SEARCH BAR ──
  Widget _buildSearchBar() {
    return Container(
      padding: const EdgeInsets.all(12),
      color: Colors.white,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_selectedProduct == null && _editingCartIndex < 0) ...[
            Row(
              children: [
                GestureDetector(
                  onTap: () => setState(() {
                    _searchMode = _searchMode == 'code' ? 'products' : 'code';
                    _searchController.clear();
                    _searchResults = [];
                    _showResults = false;
                  }),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    decoration: BoxDecoration(
                      color: _searchMode == 'code'
                          ? const Color(0xFF2563EB)
                          : const Color(0xFF059669),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      _searchMode == 'code' ? 'CODE' : 'NAME',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: Colors.white,
                        letterSpacing: 0.5,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: TextField(
                    controller: _searchController,
                    focusNode: _searchFocusNode,
                    decoration: InputDecoration(
                      hintText: _searchMode == 'code'
                          ? 'Search by SFW code...'
                          : 'Search by product name...',
                      prefixIcon: const Icon(Icons.search, size: 22, color: Color(0xFF94A3B8)),
                      filled: true,
                      fillColor: const Color(0xFFF1F5F9),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide.none,
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: const BorderSide(color: Color(0xFF2563EB), width: 1.5),
                      ),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 14,
                      ),
                    ),
                    style: const TextStyle(fontSize: 15),
                    onChanged: (value) {
                      _searchDebounce?.cancel();
                      _searchDebounce = Timer(
                        const Duration(milliseconds: 200),
                        () => _searchProducts(value),
                      );
                    },
                  ),
                ),
                const SizedBox(width: 10),
                TextButton.icon(
                  onPressed: _addNewProduct,
                  icon: const Icon(Icons.add, size: 18, color: Color(0xFF2563EB)),
                  label: const Text(
                    'New Product',
                    style: TextStyle(
                      color: Color(0xFF2563EB),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ] else ...[
            Row(
              children: [
                if (_editingCartIndex >= 0) ...[
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF97316),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: const Text(
                      'EDIT',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                ],
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    decoration: BoxDecoration(
                      color: (_editingCartIndex >= 0
                              ? const Color(0xFFF97316)
                              : const Color(0xFF2563EB))
                          .withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      _selectedProduct?.name ?? '',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.bold,
                        color: _editingCartIndex >= 0
                            ? Color(0xFFC2410C)
                            : const Color(0xFF2563EB),
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  decoration: BoxDecoration(
                    border: Border.all(color: const Color(0xFFE2E8F0)),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: DropdownButton<String>(
                    value: _selectedUnitType,
                    isDense: true,
                    underline: const SizedBox(),
                    style: const TextStyle(fontSize: 11, color: Colors.black),
                    items: const [
                      DropdownMenuItem(value: 'pieces', child: Text('Pcs')),
                      DropdownMenuItem(value: 'pack', child: Text('Pack')),
                      DropdownMenuItem(value: 'saram', child: Text('Saram')),
                      DropdownMenuItem(value: 'box', child: Text('Box')),
                    ],
                    onChanged: (v) {
                      if (v != null) {
                        setState(() => _selectedUnitType = v);
                        if (v != 'pieces') {
                          _showPiecesPerUnitDialog(v);
                        }
                      }
                    },
                  ),
                ),
                const SizedBox(width: 6),
                SizedBox(
                  width: 70,
                  child: TextField(
                    controller: _qtyController,
                    focusNode: _qtyFocusNode,
                    // decimal for loose goods (1.5 kg)
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    textAlign: TextAlign.center,
                    decoration: InputDecoration(
                      labelText: 'Qty',
                      filled: true,
                      fillColor: const Color(0xFFF8FAFC),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: Color(0xFF2563EB), width: 1.5),
                      ),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
                      isDense: true,
                    ),
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
                    onSubmitted: (_) => _confirmQty(),
                    onChanged: (_) => _syncTotalFromPrice(),
                  ),
                ),
                const SizedBox(width: 6),
                SizedBox(
                  width: 110,
                  child: TextField(
                    controller: _priceController,
                    focusNode: _priceFocusNode,
                    keyboardType: TextInputType.number,
                    textAlign: TextAlign.right,
                    decoration: InputDecoration(
                      labelText: 'Price',
                      filled: true,
                      fillColor: const Color(0xFFF8FAFC),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: Color(0xFF2563EB), width: 1.5),
                      ),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
                      isDense: true,
                    ),
                    style: const TextStyle(fontSize: 14),
                    onSubmitted: (_) => _confirmPrice(),
                    onChanged: (_) => _syncTotalFromPrice(),
                  ),
                ),
                const SizedBox(width: 6),
                SizedBox(
                  width: 110,
                  child: TextField(
                    controller: _totalController,
                    focusNode: _totalFocusNode,
                    keyboardType: TextInputType.number,
                    textAlign: TextAlign.right,
                    decoration: InputDecoration(
                      labelText: 'Total',
                      filled: true,
                      fillColor: const Color(0xFFF8FAFC),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: Color(0xFF2563EB), width: 1.5),
                      ),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
                      isDense: true,
                    ),
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
                    onSubmitted: (_) => _confirmTotal(),
                    onChanged: (_) => _syncPriceFromTotal(),
                  ),
                ),
                // cost price is admin-only (#28)
                if (_isAdmin) ...[
                const SizedBox(width: 6),
                SizedBox(
                  width: 90,
                  child: TextField(
                    controller: _costController,
                    focusNode: _costFocusNode,
                    keyboardType: TextInputType.number,
                    textAlign: TextAlign.right,
                    decoration: InputDecoration(
                      labelText: 'Cost',
                      filled: true,
                      fillColor: const Color(0xFFF8FAFC),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: Color(0xFF2563EB), width: 1.5),
                      ),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
                      isDense: true,
                    ),
                    style: const TextStyle(fontSize: 14),
                    onSubmitted: (_) => _confirmTotal(),
                  ),
                ),
                ],
                if (_editingCartIndex >= 0) ...[
                  const SizedBox(width: 6),
                  IconButton(
                    onPressed: _cancelEdit,
                    icon: const Icon(Icons.close, size: 18, color: Colors.red),
                    tooltip: 'Cancel edit (ESC)',
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }

  // ── SEARCH RESULTS (full height list) ──
  Widget _buildSearchResults() {
    return Container(
      margin: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(color: Colors.black.withValues(alpha: 0.05), blurRadius: 4),
        ],
      ),
      child: Column(
        children: [
          // Header
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: const BoxDecoration(
              color: Color(0xFF667eea),
              borderRadius: BorderRadius.vertical(top: Radius.circular(12)),
            ),
            child: Row(
              children: [
                Text(
                  '${_searchResults.length} products found',
                  style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                    color: Colors.white,
                  ),
                ),
                const Spacer(),
                GestureDetector(
                  onTap: () => setState(() {
                    _showResults = false;
                    _searchController.clear();
                    _searchResults = [];
                    _selectedProduct = null;
                  }),
                  child: const Icon(Icons.close, size: 16, color: Colors.white),
                ),
              ],
            ),
          ),
          // Product list
          Expanded(
            child: RawScrollbar(
              controller: _resultsScrollController,
              thumbVisibility: true,
              thickness: 10,
              radius: const Radius.circular(8),
              child: ListView.builder(
                controller: _resultsScrollController,
                itemCount: _searchResults.length,
                itemBuilder: (context, index) {
                  final product = _searchResults[index];
                  final isSelected = index == _selectedResultIndex;
                  return Container(
                    color: isSelected
                        ? const Color(0xFF667eea).withValues(alpha: 0.1)
                        : null,
                    child: ListTile(
                      dense: true,
                      leading: Container(
                        padding: const EdgeInsets.all(6),
                        decoration: BoxDecoration(
                          color: isSelected
                              ? const Color(0xFF667eea).withValues(alpha: 0.2)
                              : Colors.grey.withValues(alpha: 0.1),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          '${index + 1}',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: isSelected
                                ? Color(0xFF4C51BF)
                                : Color(0xFF757575),
                          ),
                        ),
                      ),
                      title: Text(
                        product.name,
                        style: TextStyle(
                          fontWeight: isSelected
                              ? FontWeight.bold
                              : FontWeight.normal,
                          fontSize: 14,
                        ),
                      ),
                      subtitle: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (product.tamilName != null &&
                              product.tamilName!.isNotEmpty)
                            Text(
                              product.tamilName!,
                              style: TextStyle(
                                fontSize: 11,
                                color: Colors.grey[600],
                              ),
                            ),
                          Text(
                            '${_money(product.sellingPrice)} | Stock: ${formatQty(product.stock)}',
                          ),
                        ],
                      ),
                      trailing: isSelected
                          ? const Icon(
                              Icons.check_circle,
                              color: Color(0xFF667eea),
                            )
                          : null,
                      onTap: () {
                        setState(() => _selectedResultIndex = index);
                        _selectSearchResult();
                      },
                    ),
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ── CART TABLE ──
  Widget _buildCartTable(SaleSession session) {
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 0),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: const BoxDecoration(
              color: Color(0xFF0F172A),
              borderRadius: BorderRadius.vertical(top: Radius.circular(10)),
            ),
            child: const Row(
              children: [
                SizedBox(
                  width: 36,
                  child: Text(
                    '#',
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 12,
                    ),
                  ),
                ),
                Expanded(
                  flex: 4,
                  child: Text(
                    'PRODUCT',
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 12,
                    ),
                  ),
                ),
                SizedBox(
                  width: 60,
                  child: Text(
                    'QTY',
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 12,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ),
                SizedBox(
                  width: 80,
                  child: Text(
                    'RATE',
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 12,
                    ),
                    textAlign: TextAlign.right,
                  ),
                ),
                SizedBox(
                  width: 80,
                  child: Text(
                    'AMOUNT',
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 12,
                    ),
                    textAlign: TextAlign.right,
                  ),
                ),
                SizedBox(width: 56),
              ],
            ),
          ),
          Expanded(
            child: session.items.isEmpty
                ? const Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.shopping_cart_outlined,
                          size: 56,
                          color: Color(0xFFCBD5E1),
                        ),
                        SizedBox(height: 16),
                        Text(
                          'CART IS EMPTY',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFF64748B),
                            letterSpacing: 0.5,
                          ),
                        ),
                        SizedBox(height: 8),
                        Text(
                          'Scan barcode or search for a product',
                          style: TextStyle(
                            fontSize: 13,
                            color: Color(0xFF64748B),
                          ),
                        ),
                        SizedBox(height: 20),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            _EmptyHint(label: 'F2', action: 'Search Product'),
                            SizedBox(width: 24),
                            _EmptyHint(label: 'F12', action: 'Calculator'),
                          ],
                        ),
                      ],
                    ),
                  )
                : ListView.builder(
                    controller: _cartScrollController,
                    itemCount: session.items.length,
                    itemBuilder: (context, index) {
                      final item = session.items[index];
                      final isSelected = index == _selectedCartIndex;
                      return Container(
                        key: ValueKey('cart_${item.productId}_$index'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: isSelected
                              ? const Color(0xFFEFF6FF)
                              : index.isOdd
                                  ? const Color(0xFFFAFAFA)
                                  : Colors.white,
                          border: Border(
                            left: BorderSide(
                              color: isSelected
                                  ? const Color(0xFF2563EB)
                                  : Colors.transparent,
                              width: 3,
                            ),
                          ),
                        ),
                        child: Row(
                          children: [
                            SizedBox(
                              width: 36,
                              child: Text(
                                '${index + 1}',
                                style: const TextStyle(
                                  fontSize: 13,
                                  color: Color(0xFF64748B),
                                ),
                              ),
                            ),
                            Expanded(
                              flex: 4,
                              child: GestureDetector(
                                onTap: () =>
                                    setState(() => _selectedCartIndex = index),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      item.name,
                                      style: const TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w500,
                                      ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    Row(
                                      children: [
                                        Text(
                                          'Code: ${item.productId.substring(0, item.productId.length > 8 ? 8 : item.productId.length)}',
                                          style: const TextStyle(
                                            fontSize: 10,
                                            color: Color(0xFF64748B),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        const Text(
                                          '',
                                          style: TextStyle(
                                            fontSize: 10,
                                            color: Color(0xFF64748B),
                                          ),
                                        ),
                                        if (item.tamilName != null &&
                                            item.tamilName!.isNotEmpty) ...[
                                          const SizedBox(width: 8),
                                          Expanded(
                                            child: Text(
                                              item.tamilName!,
                                              style: TextStyle(
                                                fontSize: 10,
                                                color: Color(0xFF757575),
                                              ),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                    if (item.rateLabel != null &&
                                        item.rateLabel!.isNotEmpty)
                                      Text(
                                        item.rateLabel!,
                                        style: TextStyle(
                                          fontSize: 10,
                                          color: Color(0xFFC2410C),
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                            SizedBox(
                              width: 60,
                              child: Text(
                                formatQty(item.qty),
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                            SizedBox(
                              width: 80,
                              child: Text(
                                _money(item.price),
                                textAlign: TextAlign.right,
                                style: const TextStyle(fontSize: 13),
                              ),
                            ),
                            SizedBox(
                              width: 80,
                              child: Text(
                                _money(item.total),
                                textAlign: TextAlign.right,
                                style: const TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                            SizedBox(
                              width: 28,
                              child: GestureDetector(
                                onTap: () => _editCartItem(index),
                                child: const Icon(
                                  Icons.edit_outlined,
                                  size: 15,
                                  color: Color(0xFF94A3B8),
                                ),
                              ),
                            ),
                            SizedBox(
                              width: 28,
                              child: IconButton(
                                icon: const Icon(
                                  Icons.close,
                                  size: 15,
                                  color: Color(0xFFEF4444),
                                ),
                                padding: EdgeInsets.zero,
                                onPressed: () {
                                  ref
                                      .read(desktopBillingProvider.notifier)
                                      .removeItem(index);
                                  setState(() {
                                    if (_selectedCartIndex >=
                                        session.items.length) {
                                      _selectedCartIndex =
                                          session.items.length - 1;
                                    }
                                  });
                                },
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  /// Edit banner, Complete Sale and Hold/Retrieve stay pinned under the
  /// scrolling payment panel: opening Partial or Split pushed Complete Sale
  /// (and the "Editing" banner) off the bottom of the screen (QA 12 Oct).
  Widget _buildPanelActions(SaleSession session) {
    return Container(
      color: Colors.white,
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          // Edit mode banner
          if (ref.read(desktopBillingProvider.notifier).editingSale != null)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              margin: const EdgeInsets.only(bottom: 10),
              decoration: BoxDecoration(
                color: const Color(0xFFFFF7ED),
                border: Border.all(color: const Color(0xFFF97316)),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  const Icon(Icons.edit, size: 16, color: Color(0xFFF97316)),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'Editing bill #${ref.read(desktopBillingProvider.notifier).editingSale!.invoiceLabel} · ₹${ref.read(desktopBillingProvider.notifier).editingSale!.finalAmount.toStringAsFixed(0)} (${ref.read(desktopBillingProvider.notifier).editingSale!.items.length} items)',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: Color(0xFFC2410C),
                      ),
                    ),
                  ),
                  GestureDetector(
                    onTap: () {
                      setState(() {
                        ref.read(desktopBillingProvider.notifier).clearEditingSale();
                      });
                      final idx = ref
                          .read(desktopBillingProvider.notifier)
                          .activeSessionIndex;
                      ref
                          .read(desktopBillingProvider.notifier)
                          .resetAfterSale(idx);
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('Edit cancelled'),
                          backgroundColor: Colors.orange,
                        ),
                      );
                    },
                    child: const Text(
                      'CANCEL',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                        color: Color(0xFFB91C1C),
                      ),
                    ),
                  ),
                ],
              ),
            ),

          // Complete Sale
          SizedBox(
            height: 52,
            child: ElevatedButton(
              onPressed: (session.items.isEmpty || _isProcessing)
                  ? null
                  : _completeSale,
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF059669),
                foregroundColor: Colors.white,
                disabledBackgroundColor: const Color(0xFFCBD5E1),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                elevation: 0,
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      const Icon(Icons.check, size: 18),
                      const SizedBox(width: 8),
                      Text(
                        ref.read(desktopBillingProvider.notifier).editingSale != null
                            ? 'UPDATE SALE'
                            : 'COMPLETE SALE',
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 14,
                          letterSpacing: 0.5,
                        ),
                      ),
                    ],
                  ),
                  Text(
                    'SHIFT+ENTER',
                    style: TextStyle(
                      fontSize: 10,
                      color: Colors.white.withValues(alpha: 0.7),
                      fontFamily: 'monospace',
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),

          // Hold/Retrieve
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: session.items.isEmpty ? null : _holdBill,
                  icon: const Icon(Icons.pause, size: 14),
                  label: const Text('F6 Hold Sale', style: TextStyle(fontSize: 11)),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    side: const BorderSide(color: Color(0xFFE2E8F0)),
                    foregroundColor: const Color(0xFF64748B),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: ref.read(desktopBillingProvider.notifier).heldBills.isEmpty ? null : _retrieveBill,
                  icon: const Icon(Icons.play_arrow, size: 14),
                  label: Text(
                    'F7 Retrieve${ref.read(desktopBillingProvider.notifier).heldBills.isNotEmpty ? ' (${ref.read(desktopBillingProvider.notifier).heldBills.length})' : ''}',
                    style: const TextStyle(fontSize: 11),
                  ),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    side: const BorderSide(color: Color(0xFFE2E8F0)),
                    foregroundColor: const Color(0xFF64748B),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// The customer's due before this bill. While a bill is being edited its
  /// own due is already inside total_credit, so it was counted twice
  /// ("Previous Due ₹71" = 15 + this bill's 56, QA 12 Oct).
  double _previousDue(SaleSession session) {
    final editing = ref.read(desktopBillingProvider.notifier).editingSale;
    final own = (editing != null && editing.customerId == session.customerId)
        ? editing.dueAmount
        : 0.0;
    return (_customerCredit - own).clamp(0.0, double.infinity);
  }

  // ── PAYMENT PANEL ──
  Widget _buildPaymentPanel(SaleSession session, double total) {
    final discount = _billDiscount;
    final extraCharges = double.tryParse(_extraChargesController.text) ?? 0;
    final rawTotal = (total - discount + extraCharges).clamp(
      0.0,
      double.infinity,
    );
    final roundedTotal = (rawTotal + 0.5).floorToDouble();
    final roundOffAmount = roundedTotal - rawTotal;
    final finalTotal = roundedTotal;
    final dueAmount = _selectedPayment == 'credit'
        ? (_creditFull
              ? finalTotal
              : finalTotal - (double.tryParse(_paidController.text) ?? 0))
        : 0.0;

    return Container(
      color: Colors.white,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // GRAND TOTAL
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: const Color(0xFF059669),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Column(
              children: [
                const Text(
                  'GRAND TOTAL',
                  style: TextStyle(
                    color: Colors.white70,
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    letterSpacing: 0.5,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '₹${finalTotal.toStringAsFixed(2)}',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 28,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                if (discount > 0)
                  Text(
                    'Discount: -₹${discount.toStringAsFixed(0)}',
                    style: const TextStyle(color: Colors.white70, fontSize: 11),
                  ),
                if (extraCharges > 0)
                  Text(
                    'Extra Charges: +₹${extraCharges.toStringAsFixed(0)}',
                    style: const TextStyle(color: Colors.white70, fontSize: 11),
                  ),
                if (roundOffAmount != 0)
                  Text(
                    'Round Off: ${roundOffAmount > 0 ? '+' : ''}₹${roundOffAmount.toStringAsFixed(2)}',
                    style: const TextStyle(color: Colors.white70, fontSize: 11),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 14),

          // PRICING TIER (hidden, see _showPriceTiers)
          if (_showPriceTiers) ...[
            const Text(
              'PRICING TIER',
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w600,
                color: Color(0xFF64748B),
                letterSpacing: 0.5,
              ),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                _tierButton('Normal', 'normal', const Color(0xFF2563EB), session),
                const SizedBox(width: 4),
                _tierButton('Wholesale', 'wholesale', const Color(0xFFF97316), session),
                const SizedBox(width: 4),
                _tierButton('Bulk', 'bulk', const Color(0xFF8B5CF6), session),
              ],
            ),
            const SizedBox(height: 14),
          ],

          // PAYMENT METHOD
          const Text(
            'PAYMENT METHOD',
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              color: Color(0xFF64748B),
              letterSpacing: 0.5,
            ),
          ),
          const SizedBox(height: 6),
          _paymentOption('CASH', const Color(0xFF059669), Icons.money, 'cash', session),
          const SizedBox(height: 4),
          _paymentOption('UPI', const Color(0xFF8B5CF6), Icons.phone_android, 'upi', session),
          const SizedBox(height: 4),
          _paymentOption('CREDIT', const Color(0xFFF97316), Icons.person, 'credit', session),
          const SizedBox(height: 4),
          _paymentOption('SPLIT', const Color(0xFF0891B2), Icons.call_split, 'split', session),

          // Credit options
          if (_selectedPayment == 'credit') ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFFFFF7ED),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFFFED7AA)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Text('Full Credit', style: TextStyle(fontSize: 12)),
                      Radio<bool>(
                        value: true,
                        groupValue: _creditFull,
                        onChanged: (v) => setState(() => _creditFull = v!),
                      ),
                      const SizedBox(width: 8),
                      const Text('Partial', style: TextStyle(fontSize: 12)),
                      Radio<bool>(
                        value: false,
                        groupValue: _creditFull,
                        onChanged: (v) => setState(() => _creditFull = v!),
                      ),
                    ],
                  ),
                  if (!_creditFull) ...[
                    TextField(
                      controller: _paidController,
                      focusNode: _paidFocusNode,
                      keyboardType: TextInputType.number,
                      decoration: InputDecoration(
                        labelText: 'Paid Amount',
                        prefixText: '₹ ',
                        filled: true,
                        fillColor: Colors.white,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(6),
                          borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(6),
                          borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
                        ),
                        isDense: true,
                      ),
                      onChanged: (_) => setState(() {}),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 4,
                      runSpacing: 4,
                      // only amounts below the bill make sense as "paid now"
                      children: [100, 200, 500, 1000, 2000]
                          .where((amt) => amt < finalTotal)
                          .map((amt) {
                        return ActionChip(
                          label: Text('₹$amt', style: const TextStyle(fontSize: 11)),
                          onPressed: () {
                            _paidController.text = amt.toString();
                            setState(() {});
                          },
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        );
                      }).toList(),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      dueAmount < 0
                          ? 'Paid is more than the bill (₹${finalTotal.toStringAsFixed(2)})'
                          : 'Due: ₹${dueAmount.toStringAsFixed(2)}',
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.bold,
                        color: Color(0xFFC2410C),
                      ),
                    ),
                  ] else ...[
                    const SizedBox(height: 4),
                    Text(
                      'Due: ₹${finalTotal.toStringAsFixed(2)}',
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.bold,
                        color: Color(0xFFC2410C),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],

          // Split Payment options
          if (_selectedPayment == 'split') ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFFECFEFF),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFFA5F3FC)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Split Payment — Total: ₹${finalTotal.toStringAsFixed(0)}',
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      color: Color(0xFF0891B2),
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _splitCashController,
                    keyboardType: TextInputType.number,
                    decoration: InputDecoration(
                      labelText: 'Cash Amount',
                      prefixText: '₹ ',
                      filled: true,
                      fillColor: Colors.white,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
                      ),
                      isDense: true,
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                  const SizedBox(height: 6),
                  TextField(
                    controller: _splitUpiController,
                    keyboardType: TextInputType.number,
                    decoration: InputDecoration(
                      labelText: 'UPI Amount',
                      prefixText: '₹ ',
                      filled: true,
                      fillColor: Colors.white,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
                      ),
                      isDense: true,
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                  const SizedBox(height: 6),
                  Builder(builder: (ctx) {
                    final cash = double.tryParse(_splitCashController.text) ?? 0;
                    final upi = double.tryParse(_splitUpiController.text) ?? 0;
                    final sum = cash + upi;
                    final remaining = finalTotal - sum;
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (remaining > 0.5)
                          Text(
                            'Remaining: ₹${remaining.toStringAsFixed(0)} → Credit',
                            style: const TextStyle(
                              fontSize: 11,
                              color: Color(0xFFC2410C),
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        if (remaining < -0.5)
                          Text(
                            'Excess: ₹${(-remaining).toStringAsFixed(0)}',
                            style: const TextStyle(
                              fontSize: 11,
                              color: Color(0xFFB91C1C),
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        if (remaining.abs() <= 0.5)
                          const Text(
                            'Full amount covered',
                            style: TextStyle(
                              fontSize: 11,
                              color: Color(0xFF047857),
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                      ],
                    );
                  }),
                ],
              ),
            ),
          ],
          const SizedBox(height: 14),

          // Customer
          const Text(
            'CUSTOMER',
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              color: Color(0xFF64748B),
              letterSpacing: 0.5,
            ),
          ),
          const SizedBox(height: 6),
          GestureDetector(
            onTap: _showCustomerPicker,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                border: Border.all(color: const Color(0xFFE2E8F0)),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.person,
                    size: 16,
                    color: session.customerName != null
                        ? const Color(0xFF2563EB)
                        : const Color(0xFF94A3B8),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      session.customerName ?? 'Walk-in Customer',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: session.customerName != null
                            ? const Color(0xFF0F172A)
                            : Color(0xFF64748B),
                      ),
                    ),
                  ),
                  const Icon(Icons.chevron_right, size: 16, color: Color(0xFF94A3B8)),
                ],
              ),
            ),
          ),
          TextButton.icon(
            onPressed: _addNewCustomer,
            icon: const Icon(Icons.person_add, size: 16, color: Color(0xFF2563EB)),
            label: const Text(
              '+ Add New Customer',
              style: TextStyle(fontSize: 12, color: Color(0xFF2563EB)),
            ),
          ),
          if (session.customerId != null &&
              session.customerId!.isNotEmpty &&
              _previousDue(session) > 0.5) ...[
            const SizedBox(height: 6),
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: const Color(0xFFFFF7ED),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: const Color(0xFFFED7AA)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.warning_amber_rounded, size: 16, color: Color(0xFFF97316)),
                  const SizedBox(width: 8),
                  Text(
                    'Previous Due: ₹${_previousDue(session).toStringAsFixed(2)}',
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFFC2410C),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 10),

          // Bill Discount & Extra Charges (compact)
          Row(
            children: [
              const Icon(Icons.discount, size: 14, color: Color(0xFF94A3B8)),
              const SizedBox(width: 6),
              Expanded(
                child: TextField(
                  controller: _billDiscountController,
                  focusNode: _billDiscountFocusNode,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: 'Bill Discount',
                    prefixText: '₹ ',
                    filled: true,
                    fillColor: const Color(0xFFF8FAFC),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(6),
                      borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(6),
                      borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(6),
                      borderSide: const BorderSide(color: Color(0xFF2563EB)),
                    ),
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              const Icon(Icons.local_shipping, size: 14, color: Color(0xFF94A3B8)),
              const SizedBox(width: 6),
              Expanded(
                child: TextField(
                  controller: _extraChargesController,
                  focusNode: _extraChargesFocusNode,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: 'Extra Charges',
                    prefixText: '₹ ',
                    filled: true,
                    fillColor: const Color(0xFFF8FAFC),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(6),
                      borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(6),
                      borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(6),
                      borderSide: const BorderSide(color: Color(0xFF2563EB)),
                    ),
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),

        ],
      ),
    );
  }

  Widget _tierButton(
    String label,
    String tier,
    Color color,
    SaleSession session,
  ) {
    final isSelected = _selectedTier == tier;
    return Expanded(
      child: SizedBox(
        height: 34,
        child: Material(
          color: isSelected ? color : Colors.white,
          borderRadius: BorderRadius.circular(8),
          child: InkWell(
            onTap: session.items.isEmpty
                ? null
                : () {
                    setState(() => _selectedTier = tier);
                    ref
                        .read(desktopBillingProvider.notifier)
                        .updateAllItemPricesFromCurrent(tier);
                  },
            borderRadius: BorderRadius.circular(8),
            child: Container(
              decoration: BoxDecoration(
                border: Border.all(
                  color: isSelected ? color : const Color(0xFFE2E8F0),
                ),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Center(
                child: Text(
                  label,
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 11,
                    color: isSelected ? Colors.white : const Color(0xFF64748B),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _paymentOption(
    String label,
    Color color,
    IconData icon,
    String value,
    SaleSession session,
  ) {
    final isSelected = _selectedPayment == value;
    return SizedBox(
      height: 40,
      child: Material(
        color: isSelected ? color.withValues(alpha: 0.08) : const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          onTap: session.items.isEmpty
              ? null
              : () => setState(() {
                  _selectedPayment = value;
                  if (value == 'credit') _creditFull = true;
                }),
          borderRadius: BorderRadius.circular(8),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              border: Border.all(
                color: isSelected ? color : const Color(0xFFE2E8F0),
                width: isSelected ? 1.5 : 1,
              ),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              children: [
                Icon(
                  icon,
                  size: 16,
                  color: isSelected ? color : const Color(0xFF94A3B8),
                ),
                const SizedBox(width: 10),
                Text(
                  label,
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 12,
                    color: isSelected ? color : const Color(0xFF64748B),
                  ),
                ),
                const Spacer(),
                if (isSelected)
                  Icon(Icons.check_circle, size: 16, color: color),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _scrollCartToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_cartScrollController.hasClients) {
        _cartScrollController.animateTo(
          _cartScrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
    });
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_rescueKeyboard);
    _searchDebounce?.cancel();
    _searchController.dispose();
    _searchFocusNode.dispose();
    _qtyController.dispose();
    _priceController.dispose();
    _totalController.dispose();
    _qtyFocusNode.dispose();
    _priceFocusNode.dispose();
    _totalFocusNode.dispose();
    _itemDiscountController.dispose();
    _costController.dispose();
    _costFocusNode.dispose();
    _billDiscountController.dispose();
    _billDiscountFocusNode.dispose();
    _extraChargesController.dispose();
    _extraChargesFocusNode.dispose();
    _paidController.dispose();
    _paidFocusNode.dispose();
    _resultsScrollController.dispose();
    _cartScrollController.dispose();
    _keyboardFocusNode.dispose();
    _splitCashController.dispose();
    _splitUpiController.dispose();
    super.dispose();
  }
}

class _EmptyHint extends StatelessWidget {
  final String label;
  final String action;

  const _EmptyHint({required this.label, required this.action});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: const Color(0xFFF1F5F9),
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: const Color(0xFFE2E8F0)),
          ),
          child: Text(
            label,
            style: const TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              fontFamily: 'monospace',
              color: Color(0xFF64748B),
            ),
          ),
        ),
        const SizedBox(width: 6),
        Text(
          action,
          style: const TextStyle(fontSize: 12, color: Color(0xFF64748B)),
        ),
      ],
    );
  }
}

enum _EditChoice { replace, newBill }

/// An edit that keeps less than half of a saved bill's lines or amount
/// (bills of 3+ lines) is more likely a new sale typed over the old bill.
bool looksLikeReplacingBill({
  required double oldTotal,
  required int oldLines,
  required double newTotal,
  required int newLines,
}) {
  if (oldLines < 3) return false;
  return newLines * 2 < oldLines || newTotal * 2 < oldTotal;
}
