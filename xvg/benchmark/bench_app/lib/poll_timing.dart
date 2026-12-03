import 'dart:developer';
import 'dart:ffi' as ffi;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';

/// Measures the diagnostic-only bridge calls and retains slow samples. / 记录仅用于诊断的桥接调用并保留慢样本。
class PollTiming {
  /// Binds the counters exported by the temporary arm64 library. / 绑定临时 arm64 库导出的计数器。
  PollTiming(ffi.DynamicLibrary library)
    : _point = library
          .lookupFunction<ffi.Void Function(ffi.UintPtr), void Function(int)>(
            'xvg_poll_timing_point',
          ),
      _read = library
          .lookupFunction<
            ffi.Void Function(ffi.Pointer<ffi.Int64>),
            void Function(ffi.Pointer<ffi.Int64>)
          >('xvg_poll_timing_read');

  /// Counter names in the order exported by the Rust probe. / 按 Rust 探针导出顺序排列的计数器名称。
  static const points = [
    'Dart entry',
    'wire start',
    'Rust dispatcher',
    'FRB sync closure',
    'before opaque lock',
    'opaque lock acquired',
    'native poll entry',
    'native poll exit',
    'result before dropping handles',
    'handles dropped',
    'Rust encoded return',
    'wire returned',
    'Dart decode and wire free completed',
  ];

  /// Benchmarks only calls exceeding this many microseconds. / 仅保留超过此微秒数的调用。
  static const _reportThresholdUs = 1000;

  /// Six timestamps and counters per boundary. / 每个边界的六个时间戳及计数器。
  static const _fields = 6;

  /// Samples one boundary on the current thread. / 在当前线程采样一个边界。
  final void Function(int) _point;

  /// Copies the current call's counters outside the measured interval. / 在计量窗口外复制本次调用的计数。
  final void Function(ffi.Pointer<ffi.Int64>) _read;

  /// Owns a single scratch record for the lifetime of the benchmark process. / 为基准进程持有一份临时计数记录。
  final _record = ffi.DynamicLibrary.open('libc.so')
      .lookupFunction<
        ffi.Pointer<ffi.Int64> Function(ffi.UintPtr, ffi.UintPtr),
        ffi.Pointer<ffi.Int64> Function(int, int)
      >('calloc')(points.length * _fields, ffi.sizeOf<ffi.Int64>());

  /// Samples since the last observation window. / 自上一个观察窗口以来的慢样本。
  final samples = <Map<String, Object>>[];

  /// Wraps a synchronous bridge call while using its original handler. / 沿用原 handler 包裹同步桥接调用。
  S measure<S, E extends Object, W>(
    SyncTask<S, E, W> task,
    S Function(SyncTask<S, E, W>) execute,
  ) {
    final wrapped = SyncTask<S, E, W>(
      callFfi: () {
        _point(1);
        final wire = task.callFfi();
        _point(11);
        return wire;
      },
      codec: task.codec,
      constMeta: task.constMeta,
      argValues: task.argValues,
      apiImpl: task.apiImpl,
    );
    final start = Timeline.now;
    _point(0);
    final value = execute(wrapped);
    final elapsed = Timeline.now - start;
    _point(12);
    if (elapsed >= _reportThresholdUs) {
      _read(_record);
      samples.add({
        'startUs': start,
        'elapsedUs': elapsed,
        'points': List<int>.of(_record.asTypedList(points.length * _fields)),
      });
    }
    return value;
  }
}
