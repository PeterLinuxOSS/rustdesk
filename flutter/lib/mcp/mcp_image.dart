import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'mcp_utils.dart';

/// A screenshot reduced to at most 320 pixels wide, for comparing.
typedef McpThumbnail = ({
  int width,
  int height,
  int sourceWidth,
  int sourceHeight,
  Uint8List rgba,
});

typedef McpRegion = ({int x, int y, int width, int height});

Future<McpThumbnail> mcpThumbnail(List<int> png) async {
  final size = pngSize(png);
  if (size == null || size.width < 1 || size.height < 1) {
    throw const FormatException('Invalid screenshot dimensions.');
  }
  final width = min(size.width, 320);
  final height = max(1, (size.height * width / size.width).round());
  final codec = await ui.instantiateImageCodec(Uint8List.fromList(png),
      targetWidth: width, targetHeight: height);
  try {
    final frame = await codec.getNextFrame();
    try {
      final data =
          await frame.image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) throw StateError('Could not decode screenshot.');
      return (
        width: width,
        height: height,
        sourceWidth: size.width,
        sourceHeight: size.height,
        rgba: data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      );
    } finally {
      frame.image.dispose();
    }
  } finally {
    codec.dispose();
  }
}

/// Whether [b] differs from [a] inside [region], given in screenshot pixels.
/// Changes of a few reduced pixels, such as a blinking caret or the clock,
/// do not count.
bool mcpScreenChanged(McpThumbnail a, McpThumbnail b, {McpRegion? region}) {
  if (a.width != b.width ||
      a.height != b.height ||
      a.sourceWidth != b.sourceWidth ||
      a.sourceHeight != b.sourceHeight) {
    return true;
  }
  var x0 = 0, y0 = 0, x1 = a.width, y1 = a.height;
  if (region != null) {
    final sx = a.width / a.sourceWidth, sy = a.height / a.sourceHeight;
    x0 = (region.x * sx).floor().clamp(0, a.width);
    y0 = (region.y * sy).floor().clamp(0, a.height);
    x1 = ((region.x + region.width) * sx).ceil().clamp(x0, a.width);
    y1 = ((region.y + region.height) * sy).ceil().clamp(y0, a.height);
  }
  final limit = max(3, (x1 - x0) * (y1 - y0) ~/ 2000);
  var changed = 0;
  for (var y = y0; y < y1; y++) {
    for (var x = x0; x < x1; x++) {
      final i = (y * a.width + x) * 4;
      if ((a.rgba[i] - b.rgba[i]).abs() > 24 ||
          (a.rgba[i + 1] - b.rgba[i + 1]).abs() > 24 ||
          (a.rgba[i + 2] - b.rgba[i + 2]).abs() > 24) {
        if (++changed > limit) return true;
      }
    }
  }
  return false;
}

Future<List<int>> scaleMcpPng(List<int> png, double scale) async {
  if (scale == 1) return png;
  final size = pngSize(png);
  if (size == null || size.width < 1 || size.height < 1) {
    throw const FormatException('Invalid screenshot dimensions.');
  }
  final width = (size.width * scale).round().clamp(1, size.width);
  final height = (size.height * scale).round().clamp(1, size.height);
  final codec = await ui.instantiateImageCodec(Uint8List.fromList(png),
      targetWidth: width, targetHeight: height);
  try {
    final frame = await codec.getNextFrame();
    try {
      final data = await frame.image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) throw StateError('Could not encode screenshot.');
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } finally {
      frame.image.dispose();
    }
  } finally {
    codec.dispose();
  }
}
