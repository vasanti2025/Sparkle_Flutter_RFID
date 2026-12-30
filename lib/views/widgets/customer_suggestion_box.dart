import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';

import '../../l10n/l10n_extension.dart';
import '../../models/customer.dart';

String customerDisplayName(CustomerModel customer) {
  return '${customer.firstName ?? ''} ${customer.lastName ?? ''}'.trim();
}

List<CustomerModel> filterCustomersByName(
  List<CustomerModel> customers,
  String query,
) {
  final q = query.toLowerCase().trim();
  return customers.where((c) {
    final fullName = customerDisplayName(c).toLowerCase();
    return q.isEmpty || fullName.contains(q);
  }).toList();
}

enum CustomerSuggestionDetail { none, mobile, mobileGst }

/// Paints the customer list above the rest of the add-screen so the table
/// cannot cover the names. Matches the quotation suggestion card.
class CustomerSuggestionBox extends StatefulWidget {
  const CustomerSuggestionBox({
    super.key,
    required this.show,
    required this.field,
    required this.customers,
    required this.onSelected,
    required this.onDismiss,
    this.markPending = false,
    this.detail = CustomerSuggestionDetail.none,
  });

  final bool show;
  final Widget field;
  final List<CustomerModel> customers;
  final ValueChanged<CustomerModel> onSelected;
  final VoidCallback onDismiss;
  final bool markPending;
  final CustomerSuggestionDetail detail;

  @override
  State<CustomerSuggestionBox> createState() => _CustomerSuggestionBoxState();
}

class _CustomerSuggestionBoxState extends State<CustomerSuggestionBox> {
  final LayerLink _link = LayerLink();
  final OverlayPortalController _portal = OverlayPortalController();
  final Object _tapGroup = Object();
  double _fieldWidth = 0;

  @override
  void initState() {
    super.initState();
    _syncPortal();
  }

  @override
  void didUpdateWidget(covariant CustomerSuggestionBox oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncPortal();
  }

  void _syncPortal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (widget.show) {
        if (!_portal.isShowing) _portal.show();
      } else if (_portal.isShowing) {
        _portal.hide();
      }
    });
  }

  String? _subtitle(CustomerModel customer) {
    final s = context.s;
    switch (widget.detail) {
      case CustomerSuggestionDetail.none:
        return null;
      case CustomerSuggestionDetail.mobile:
        return s.mobileLabel(customer.mobile ?? '-');
      case CustomerSuggestionDetail.mobileGst:
        return s.mobileGstLabel(customer.mobile ?? '-', customer.gstNo ?? '-');
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = context.s;
    return OverlayPortal(
      controller: _portal,
      overlayChildBuilder: (overlayContext) {
        final width = _fieldWidth > 0
            ? _fieldWidth
            : MediaQuery.sizeOf(overlayContext).width - 20;
        return TapRegion(
          groupId: _tapGroup,
          child: CompositedTransformFollower(
            link: _link,
            showWhenUnlinked: false,
            targetAnchor: Alignment.bottomLeft,
            followerAnchor: Alignment.topLeft,
            offset: const Offset(0, 6),
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                child: Material(
                  color: Colors.white,
                  elevation: 6,
                  borderRadius: BorderRadius.circular(12),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 260),
                    child: widget.customers.isEmpty
                        ? Padding(
                            padding: const EdgeInsets.all(12),
                            child: Text(
                              s.noItemsFound,
                              style: GoogleFonts.poppins(
                                color: Colors.grey,
                                fontSize: 13,
                              ),
                            ),
                          )
                        : ListView.separated(
                            shrinkWrap: true,
                            primary: false,
                            padding: EdgeInsets.zero,
                            itemCount: widget.customers.length,
                            separatorBuilder: (_, _) => const Divider(
                              height: 1,
                              color: Color(0xFFEAEAEA),
                            ),
                            itemBuilder: (context, i) {
                              final customer = widget.customers[i];
                              final fullName = customerDisplayName(customer);
                              final pending = widget.markPending &&
                                  (customer.id ?? 0) < 0;
                              final label = pending
                                  ? '${fullName.isEmpty ? s.unknown : fullName} *'
                                  : (fullName.isEmpty ? s.unknown : fullName);
                              final subtitle = _subtitle(customer);
                              return InkWell(
                                onTap: () => widget.onSelected(customer),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 10,
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        label,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: GoogleFonts.poppins(
                                          fontSize: 13,
                                          color: Colors.black,
                                          fontWeight: subtitle == null
                                              ? FontWeight.normal
                                              : FontWeight.w600,
                                        ),
                                      ),
                                      if (subtitle != null)
                                        Text(
                                          subtitle,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: GoogleFonts.poppins(
                                            fontSize: 11,
                                            color: Colors.grey,
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
      child: TapRegion(
        groupId: _tapGroup,
        onTapOutside: (_) {
          if (widget.show) widget.onDismiss();
        },
        child: CompositedTransformTarget(
          link: _link,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final width = constraints.maxWidth;
              if (width.isFinite && width > 0 && width != _fieldWidth) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted && _fieldWidth != width) {
                    setState(() => _fieldWidth = width);
                  }
                });
              }
              return widget.field;
            },
          ),
        ),
      ),
    );
  }
}
