"""Stage disposable Android profile sources for xvg timing. / 为 xvg 计时准备一次性 Android profile 源文件。"""

import argparse
from pathlib import Path
import re
import shutil

TOOL = Path(__file__).resolve().parent
ROOT = TOOL.parents[2]


def once(text, before, after):
    """Requires exactly one known instrumentation point. / 确认每个打点位置恰好出现一次。"""
    if text.count(before) != 1:
        raise ValueError(f"Expected one probe boundary: {before[:100]}")
    return text.replace(before, after, 1)


def stage_rust(destination):
    """Copies the crate and adds probes solely inside the ignored staging directory. / 复制 crate 并仅在忽略的暂存目录内打点。"""
    destination = destination.resolve()
    if not destination.is_relative_to(ROOT / "rust/target"):
        raise ValueError("Stage the diagnostic crate under rust/target")
    target = ROOT / "rust"
    shutil.copytree(target / "src", destination / "src", dirs_exist_ok=True)
    for filename in ("Cargo.toml", "Cargo.lock"):
        shutil.copyfile(target / filename, destination / filename)
    src = destination / "src"
    shutil.copyfile(TOOL / "poll_timing.rs", src / "poll_timing.rs")
    lib = src / "lib.rs"
    lib.write_text(lib.read_text(encoding="utf-8") + "\nmod poll_timing;\n", encoding="utf-8")

    generated = src / "frb_generated.rs"
    text = generated.read_text(encoding="utf-8")
    start = text.index("fn wire__crate__api__raster__SvgRasterJob_poll_impl(")
    end = text.index("fn wire__crate__api__raster__SvgRasterJob_presented_impl(", start)
    wire = text[start:end]
    for before, after in (
        ("    FLUTTER_RUST_BRIDGE_HANDLER.wrap_sync",
         "    let encoded = FLUTTER_RUST_BRIDGE_HANDLER.wrap_sync"),
        ("        move || {\n            let message",
         "        move || {\n            crate::poll_timing::xvg_poll_timing_point(3);\n            let message"),
        ("                        0 => api_that_guard = Some(api_that.lockable_decode_sync_ref()),",
         """                        0 => {
                            crate::poll_timing::xvg_poll_timing_point(4);
                            api_that_guard = Some(api_that.lockable_decode_sync_ref());
                            crate::poll_timing::xvg_poll_timing_point(5);
                        }"""),
        ("                std::result::Result::Ok(output_ok)",
         """                crate::poll_timing::xvg_poll_timing_point(8);
                drop(api_that_guard);
                drop(api_that);
                crate::poll_timing::xvg_poll_timing_point(9);
                std::result::Result::Ok(output_ok)"""),
        ("    )\n}\n",
         "    );\n    crate::poll_timing::xvg_poll_timing_point(10);\n    encoded\n}\n"),
    ):
        wire = once(wire, before, after)
    text = text[:start] + wire + text[end:]
    text, replaced = re.subn(
        r"(\d+) => (wire__crate__api__raster__SvgRasterJob_poll_impl\(ptr, rust_vec_len, data_len\)),",
        r"\1 => { crate::poll_timing::xvg_poll_timing_point(2); \2 },",
        text,
    )
    if replaced != 1:
        raise ValueError("Expected one Rust poll dispatcher")
    generated.write_text(text, encoding="utf-8")

    raster = src / "raster.rs"
    text = raster.read_text(encoding="utf-8")
    signature = "pub(crate) fn poll(&self) -> Option<SvgRasterDelivery> {"
    start = text.index(signature) + len(signature)
    end = text.index("\n    }", start)
    text = (
        text[:start]
        + "\n        crate::poll_timing::xvg_poll_timing_point(6);"
        + "\n        let result = (|| {"
        + text[start:end]
        + "\n        })();\n        crate::poll_timing::xvg_poll_timing_point(7);\n        result"
        + text[end:]
    )
    raster.write_text(text, encoding="utf-8")


def instrument_poll_entry(entry):
    """Records paired trials through the benchmark's existing handler. / 通过现有基准 handler 记录配对试验。"""
    text = entry.read_text(encoding="utf-8")
    for before, after in (
        ("import 'dart:developer';", "import 'dart:developer';\nimport 'dart:ffi' as ffi;"),
        ("import 'gpu_review.dart';", "import 'poll_timing.dart';\nimport 'gpu_review.dart';"),
        ("class _SurfaceObserver extends BaseHandler {", """class _SurfaceObserver extends BaseHandler {
  late final timing = PollTiming(ffi.DynamicLibrary.open('libxvg.so'));"""),
        ("    final result = super.executeSync(task);",
         """    final result = task.constMeta.debugName == 'SvgRasterJob_poll'
        ? timing.measure(task, super.executeSync)
        : super.executeSync(task);"""),
        ("    widget.observer.pollPeakUs = 0;",
         "    widget.observer.pollPeakUs = 0;\n    widget.observer.timing.samples.clear();"),
        ("      'pollPeakUs': widget.observer.pollPeakUs,",
         """      'pollPeakUs': widget.observer.pollPeakUs,
      'pollTimingPoints': PollTiming.points,
      'pollTiming': widget.observer.timing.samples.toList(),"""),
    ):
        text = once(text, before, after)
    entry.write_text(text, encoding="utf-8")


def instrument_release_entry(entry, raster):
    """Times actual lease disposal in either widget unmount or LRU eviction. / 在组件卸载或 LRU 淘汰时实测租约销毁。"""
    lib = raster.read_text(encoding="utf-8")
    lib = once(lib, "import 'dart:async';", "import 'dart:async';\nimport 'dart:developer';")
    lib = once(lib, "class XvgRasterSourceLease {", """class XvgRasterSourceLease {
  /// Receives one native disposal interval in the profile probe. / 在 profile 探针中接收原生句柄销毁耗时。
  static void Function(int)? debugReleaseSample;
""")
    lib = once(lib, "    if (!_cached && _clients == 0 && !source.isDisposed) source.dispose();",
               """    if (!_cached && _clients == 0 && !source.isDisposed) {
      final start = Timeline.now;
      Timeline.timeSync('xvg.source.dispose', source.dispose);
      debugReleaseSample?.call(Timeline.now - start);
    }""")
    raster.write_text(lib, encoding="utf-8")

    app = entry.read_text(encoding="utf-8")
    for before, after in (
        ("import 'package:xvg/src/xvg_raster_cache.dart';",
         "import 'package:xvg/src/xvg_raster_cache.dart';\nimport 'package:xvg/src/xvg_cpu_raster.dart' show XvgRasterSourceLease;"),
        ("      if (widget.plan['checks'] == true) {", """      final release = widget.plan['release'] as String?;
      if (release != null) {
        await _runRelease(cases.single, release);
        return;
      }
      if (widget.plan['checks'] == true) {"""),
        ("  /// Compares Rust's full output", """  /// Exercises final lease drops on mounted views or real cache evictions. / 在卸载或真实淘汰时触发最后一个租约的销毁。
  Future<void> _runRelease(Map<String, dynamic> row, String mode) async {
    const cacheCapacity = 8;
    final releases = <int>[];
    final oldPosted = widget.observer.posted;
    XvgRasterSourceLease.debugReleaseSample = releases.add;
    try {
      final mounts = _pairs + (mode == 'lru' ? cacheCapacity : 0);
      for (var revision = 0; revision < mounts; ++revision) {
        final posted = Completer<void>();
        widget.observer.posted = (_) {
          if (!posted.isCompleted) posted.complete();
        };
        setState(() {
          _art = {...row, 'revision': revision};
          _showSvg = true;
        });
        await posted.future.timeout(const Duration(seconds: 15));
        if (mode == 'unmount') RustXvgPictureCache.instance.clear();
        setState(() => _art = null);
        await SchedulerBinding.instance.endOfFrame;
        await Future<void>.delayed(_reportDelay);
      }
      if (releases.length != _pairs) {
        throw StateError('Expected $_pairs releases, received ${releases.length}');
      }
      _write('release.json', {'mode': mode, 'microseconds': releases});
    } finally {
      XvgRasterSourceLease.debugReleaseSample = null;
      widget.observer.posted = oldPosted;
    }
  }

  /// Compares Rust's full output"""),
        ("      widget.sources[row['id']]!,",
         "      '${widget.sources[row['id']]!}<!-- repeat ${row['revision']} -->',"),
    ):
        app = once(app, before, after)
    entry.write_text(app, encoding="utf-8")


def main():
    """Selects staging of native or Dart diagnostic sources. / 选择暂存原生或 Dart 诊断源文件。"""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("rust", "poll", "release"))
    parser.add_argument("path", type=Path)
    parser.add_argument("raster", type=Path, nargs="?")
    args = parser.parse_args()
    if args.mode == "rust":
        stage_rust(args.path)
    elif args.mode == "poll":
        instrument_poll_entry(args.path)
    else:
        instrument_release_entry(args.path, args.raster)


if __name__ == "__main__":
    main()
