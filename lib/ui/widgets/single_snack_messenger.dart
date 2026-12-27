import 'dart:async';

import 'package:flutter/material.dart';

/// App-wide snackbar behaviour, installed once above every screen:
///
/// * Only one snackbar at a time: a new one replaces whatever is showing
///   instead of queueing behind it (Flutter's default queues them, so
///   dismissing one just reveals the next, and the next).
/// * Snackbars with a button (Undo, WhatsApp, …) still close by themselves.
///   Flutter otherwise keeps those on screen until tapped away.
class SingleSnackMessenger extends ScaffoldMessenger {
  const SingleSnackMessenger({super.key, required super.child});

  @override
  ScaffoldMessengerState createState() => _SingleSnackMessengerState();
}

class _SingleSnackMessengerState extends ScaffoldMessengerState {
  Timer? _autoClose;

  /// Snackbars with a button get a little longer to reach it.
  static const Duration _minWithAction = Duration(seconds: 6);

  @override
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason> showSnackBar(
    SnackBar snackBar, {
    AnimationStyle? snackBarAnimationStyle,
  }) {
    _autoClose?.cancel();
    clearSnackBars();
    final controller = super.showSnackBar(
      snackBar,
      snackBarAnimationStyle: snackBarAnimationStyle,
    );
    if (snackBar.persist) {
      final wait = snackBar.duration < _minWithAction
          ? _minWithAction
          : snackBar.duration;
      // clearSnackBars lets the old one slide out first; allow for that.
      var closed = false;
      controller.closed.whenComplete(() => closed = true);
      _autoClose = Timer(wait + const Duration(milliseconds: 400), () {
        if (mounted && !closed) controller.close();
      });
    }
    return controller;
  }

  @override
  void dispose() {
    _autoClose?.cancel();
    super.dispose();
  }
}
