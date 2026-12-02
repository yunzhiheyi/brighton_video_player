import 'package:flutter/widgets.dart';

/// Attach to the same Navigator that owns the Feed. Hosts with a nested
/// Navigator should pass their own observer to NativeFeedDemoPage.
final feedRouteObserver = RouteObserver<PageRoute<dynamic>>();
