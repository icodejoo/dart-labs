import 'dart:typed_data';

import 'package:xvg/src/xvg_raster_cache.dart';

/// Expected premultiplied red pixel. / 预期的预乘红色像素。
const rasterRedPixel = [255, 0, 0, 255];

/// Expected premultiplied blue pixel. / 预期的预乘蓝色像素。
const rasterBluePixel = [0, 0, 255, 255];

/// Views a single premultiplied pixel by its index. / 按序号读取一个预乘像素。
Uint8List rasterPixel(ByteData bytes, [int index = 0]) =>
    bytes.buffer.asUint8List(
      bytes.offsetInBytes + index * xvgRasterBytesPerPixel,
      xvgRasterBytesPerPixel,
    );
