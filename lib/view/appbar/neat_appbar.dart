import 'package:flutter/material.dart';
import 'package:neatly/neatly.dart';

PreferredSizeWidget simpleAppBar({
  BuildContext? context,
  String title = '',
  dynamic actions,
}) => NeatlyAppBar(
  title: title,
  actions: actions is List<Widget> ? actions : null,
);
