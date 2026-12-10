import 'package:flutter/material.dart';

class Background extends StatelessWidget {
  final Widget child;
  final String imagePath;
  final double opacity;

  const Background({
    super.key,
    required this.child,
    this.imagePath = 'assets/images/antes_depois.jpg',
    this.opacity = 0.9,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      color: Colors.white,
      width: double.infinity,
      height: double.infinity,
      child: child,
    );
  }
}