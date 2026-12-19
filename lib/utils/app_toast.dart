import 'dart:async';

import 'package:flutter/material.dart';

const Duration kAppToastDuration = Duration(seconds: 3);

/// Displays a floating toast that is guaranteed to auto-dismiss after
/// [duration] (default 3 seconds), including toasts with action buttons
/// (overrides Flutter Material 3's default `persist: true` for action SnackBars).
void showAppToast(
  BuildContext context, {
  required Widget content,
  SnackBarAction? action,
  Duration duration = kAppToastDuration,
}) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  showAppToastWithMessenger(
    messenger,
    content: content,
    action: action,
    duration: duration,
  );
}

/// Same as [showAppToast], accepting a pre-captured [ScaffoldMessengerState]
/// so async methods in [StatelessWidget]s stay safe across `await` boundaries.
void showAppToastWithMessenger(
  ScaffoldMessengerState messenger, {
  required Widget content,
  SnackBarAction? action,
  Duration duration = kAppToastDuration,
}) {
  messenger.clearSnackBars();
  final controller = messenger.showSnackBar(
    SnackBar(
      behavior: SnackBarBehavior.floating,
      duration: duration,
      persist: false,
      content: content,
      action: action,
    ),
  );

  Timer(duration, () {
    try {
      controller.close();
    } catch (_) {}
  });
}
