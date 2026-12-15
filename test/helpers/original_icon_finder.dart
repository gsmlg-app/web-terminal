import 'package:duskmoon_icons/duskmoon_icons.dart';
import 'package:flutter_test/flutter_test.dart';

Finder findDmIcon(DmIconRef reference) => find.byWidgetPredicate(
  (widget) =>
      widget is DmIcon &&
      widget.icon.id == reference.id &&
      widget.icon.variant == reference.variant,
  description: '${reference.id}/${reference.variant}',
);
