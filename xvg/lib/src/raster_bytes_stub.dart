import 'dart:typed_data';

import 'rust/api/raster.dart';

/// Web cannot use the Android texture plugin. / Web 环境不使用 Android 纹理插件。
bool get xvgIsAndroidRasterPlatform => false;

/// Native pixel buffers are unavailable on this target. / 当前平台不提供原生像素缓冲。
Uint8List xvgRasterBytes(BigInt address, int offset, int length) =>
    throw UnsupportedError('Native raster pixels are unavailable');

/// Native UTF-8 staging is unavailable on this target. / 当前平台不提供原生 UTF-8 暂存。
Future<PreparedSvg> xvgPrepareLargeSvg(
  String source,
  int? color,
  int minPaths,
  int minPoints,
) => throw UnsupportedError('Native raster input is unavailable');
