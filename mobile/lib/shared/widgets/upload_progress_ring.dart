import 'dart:math' as math;

import 'package:flutter/material.dart';

/// A light ring over a photo whose upload is in flight, filling with the
/// bytes sent (0 to 1). Drawn on a translucent disc so it reads on any photo
/// without hiding it, and announced as "Uploading, N%".
class UploadProgressRing extends StatelessWidget {
  /// Bytes sent so far, 0 to 1.
  final double progress;

  /// The disc diameter.
  final double size;

  /// Creates an upload ring.
  const UploadProgressRing({super.key, required this.progress, this.size = 32});

  @override
  Widget build(BuildContext context) {
    final target = progress.clamp(0.0, 1.0);
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    return Semantics(
      label: 'Uploading',
      value: '${(target * 100).round()}%',
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: target),
        duration: reducedMotion
            ? Duration.zero
            : const Duration(milliseconds: 220),
        curve: Curves.easeOut,
        builder: (context, value, _) =>
            CustomPaint(size: Size.square(size), painter: _RingPainter(value)),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  final double progress;

  _RingPainter(this.progress);

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.shortestSide / 2;
    canvas.drawCircle(
      center,
      radius,
      Paint()..color = Colors.black.withValues(alpha: 0.38),
    );
    final stroke = math.max(2.0, size.shortestSide / 12);
    final ringRect = Rect.fromCircle(
      center: center,
      radius: radius - stroke * 1.5,
    );
    canvas.drawArc(
      ringRect,
      0,
      math.pi * 2,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..color = Colors.white.withValues(alpha: 0.3),
    );
    // A sliver shows even at 0%, so a queued upload reads as started.
    final sweep = math.max(progress, 0.03) * math.pi * 2;
    canvas.drawArc(
      ringRect,
      -math.pi / 2,
      sweep,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.round
        ..color = Colors.white,
    );
  }

  @override
  bool shouldRepaint(_RingPainter oldDelegate) =>
      oldDelegate.progress != progress;
}
