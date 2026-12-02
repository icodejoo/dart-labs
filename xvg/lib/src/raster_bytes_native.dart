import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'rust/api/raster.dart';

/// Whether the actual runtime supports the Android texture plugin. / 当前真实运行环境是否有 Android 纹理插件。
bool get xvgIsAndroidRasterPlatform => Platform.isAndroid;

/// Views Rust-owned bytes while the caller holds the pixel lease. / 在调用方持有像素租约期间读取 Rust 外部缓冲。
Uint8List xvgRasterBytes(BigInt address, int offset, int length) =>
    Pointer<Uint8>.fromAddress(_pointerAddress(address) + offset)
        .asTypedList(length);

/// Preserves all address bits, including Android's tagged pointer byte. / 保留全部地址位，包括 Android 的指针标记字节。
int _pointerAddress(BigInt address) => address.toSigned(64).toInt();

/// Stages a large source off the UI isolate and parses the Rust-owned UTF-8 bytes. / 在非 UI isolate 暂存大源，并解析 Rust 持有的 UTF-8 字节。
Future<PreparedSvg> xvgPrepareLargeSvg(
  String source,
  int? color,
  int minPaths,
  int minPoints,
) async {
  final input = await allocateSvgRasterInput(utf16Length: source.length);
  try {
    final memory = input.memory();
    final length = await _encodeInput(
      source,
      _pointerAddress(memory.address),
      memory.capacity,
    );
    return await input.prepare(
      length: length,
      currentColor: color,
      minPaths: minPaths,
      minPoints: minPoints,
    );
  } finally {
    input.dispose();
  }
}

/// Bounds the size of each temporary UTF-8 encoder chunk. / 限制 UTF-8 编码器每块临时缓冲的大小。
const _encodingChunk = 64 << 10;

/// Encodes into external storage while the originating isolate keeps its lease. / 原 isolate 保留租约时在后台编码到外部内存。
Future<int> _encodeInput(String source, int address, int capacity) =>
    Isolate.run(() {
      final target = _NativeInputSink(
        Pointer<Uint8>.fromAddress(address).asTypedList(capacity),
      );
      final encoder = utf8.encoder.startChunkedConversion(target);
      for (var start = 0; start < source.length; start += _encodingChunk) {
        final end = math.min(source.length, start + _encodingChunk);
        encoder.addSlice(source, start, end, end == source.length);
      }
      return target.length;
    });

/// Connects the standard UTF-8 streaming encoder to the Rust input allocation. / 将标准 UTF-8 流式编码器连接到 Rust 输入缓冲。
class _NativeInputSink implements Sink<List<int>> {
  /// Writes only into the given view. / 仅向给定视图写入。
  _NativeInputSink(this._target);

  /// Writable Rust storage, kept live by the caller. / 由调用方持有的可写 Rust 内存。
  final Uint8List _target;

  /// Number of UTF-8 bytes committed to the buffer. / 已写入缓冲的 UTF-8 字节数。
  int length = 0;

  /// Writes one encoder chunk with a bounded capacity check. / 校验容量后写入一块编码数据。
  @override
  void add(List<int> chunk) {
    final end = length + chunk.length;
    if (end > _target.length) {
      throw const FormatException('SVG input exceeds the 32 MiB limit');
    }
    _target.setRange(length, end, chunk);
    length = end;
  }

  /// Leaves storage ownership with the Rust handle. / 存储所有权仍由 Rust 句柄持有。
  @override
  void close() {}
}
