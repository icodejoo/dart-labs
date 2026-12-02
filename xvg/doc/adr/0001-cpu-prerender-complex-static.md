---
title: 原生平台复杂静态 SVG 改用 resvg CPU 预渲染
status: active
updated: 2026-12-02
summary: 为什么推翻"不引入 CPU 光栅器"，CPU 预渲染管哪些图、怎么接、删掉哪些 GPU 侧优化
keywords: CPU 预渲染, cpu prerender, resvg, tiny-skia, 外部纹理, SurfaceProducer, 主线程卡顿
---
## TL;DR

原生平台（Android / iOS / macOS / Windows / Linux）上，复杂静态 SVG（路径 ≥ 100 或点 ≥ 15,000）改由 Rust 后台线程用 resvg 光栅化成位图，Flutter 只负责显示。依据是用户定下的标准"主线程不能卡，首显慢可以接受"：GPU 路径在超重图上让主线程阻塞 290–650 ms，CPU 预渲染降到个位数毫秒。图标等简单图继续走现有 GPU 路径。路径合并整条线删除。Web 不在本决定范围内（交给浏览器渲染，另行处理）。

## 背景

- 原定论（CLAUDE.md）：渲染交给 Flutter GPU 管线，不引入 CPU 光栅器（resvg 体积 +~0.5 MB、CPU 慢于 GPU）。
- 实测（`benchmark/cpu_raster_spike.md`，三星 SM-A566B 与荣耀 STG-AL00）：
  - GPU 路径的主线程开销在 Dart 解码 + Picture 录制，web-543/544 在三星上 290–350 ms、荣耀上 540–660 ms，每次加载漏 15–90 帧；路径合并、位图缓存、分帧录制、渐进绘制都没能消掉这段。
  - CPU 预渲染最终版在三星 8 档样本上主线程最大单段 ≤ 5.6 ms，荣耀 90 Hz 下 55 对 0 轮超过 11.1 ms；像素与基线逐字节一致；resvg 8 档都比 GPU 路径更接近 Chrome。
  - 体积：arm64 so 约 +179 KB（`opt-level="z"`，关掉 resvg 全部可选 feature）。

## 决定

1. **分流**：原生平台的静态 SVG，复杂度达到现有门槛（`xvgRasterMinPaths` / `xvgRasterMinPoints`）的走 CPU 预渲染；其余走现有 GPU 路径。含内嵌位图等 CPU 路径暂不支持的内容时退回 GPU 路径（具体范围由实现时的体积实测决定）。
2. **CPU 预渲染的做法**（全部来自实测有效项）：
   - Rust 自有线程渲染，`nice 10`，单 worker、24 MiB 在途输出预算、超出排队；
   - 原生作业发布原子完成状态，Dart 只在应用前台且图层参与合成时每帧读取一次，像素租约到期无法领取时按当前尺寸重新提交。
   - 输出缓冲由 Rust 分配并复用，Dart 用外部指针读取，不进 Dart 堆（避免同 isolate group 的 GC 安全点停住主线程）；
   - 大块临时内存推迟到光栅化结束后再释放，释放时对整页 `MADV_DONTNEED`；
   - 上传：Android 用 `SurfaceProducer` 外部纹理，由 Rust 线程直接写 Surface，主线程不拷贝像素；其他平台按 256 KiB 条带、每帧最多上传一条；
   - 长图（多 Surface）渲染开始时就挂好 Texture 组件并固定布局，交接时只重绘；
   - 按物理像素整数对齐。
3. **光栅线程绑核**（加载窗口内把 Flutter 光栅线程限制到大核、呈现后恢复）：只在 Android、只在 CPU 预渲染加载期间生效、结束自动恢复，提供全局开关。它是一次系统调用，不阻塞主线程；侵入性在于临时改变引擎线程的 CPU 亲和性。
4. **删除路径合并**：合并只服务复杂图，复杂图改走 CPU 后在原生平台上不再被用到。删除 Rust 合并、GJK、合并自检探针及相关 FFI 参数。
5. 位图缓存保留给仍走 GPU 路径的场景（退回 GPU 的复杂图等），是否进一步精简在 simplify 时按实际调用情况决定。

## 后果

- arm64 正式库沿用 `opt-level="z"` 和 tiny-skia SIMD。与 `0686593d` 基线（570,272 B，`gzip -9 -n` 为 317,426 B）相比，正式库为 788,392 B（+218,120 B），压缩后为 439,418 B（+121,992 B）。
- 仅加入 PNG 和 JPEG 解码的同配置对照为 939,416 B（相对基线 +369,144 B），压缩后为 543,097 B（+225,671 B）。解码器本身增加 151,024 B（压缩后 +103,679 B），超过 120 KB 原始体积门槛，因此正式库关闭全部 resvg 可选 feature，含 `<image>` 的文档仍走 GPU。
- 新增 Android 插件类（取 `TextureRegistry`）与 JNI 交接 Surface，插件不再是纯 FFI 插件。
- 超重图首显变慢（荣耀长图约 3 s），用户已接受。
- 弱机 60 Hz 下仍观察到偶发 28–36 ms 的主线程长段（web-544），来源未查清，作为已知限制记录。
- iOS / 桌面的条带上传路径只在 Android 上验证过，需要在对应平台补测。

## 被否决的方案

- 降采样（0.5×/0.75×）：画质可见下降。
- ADPF、`uclamp_min`：荣耀不支持；提高主线程优先级、主线程绑大核：生效但无改善。
- 渐进回收、复用池、分帧提交 Surface：对整窗掉帧无改善。
- 带 `raster-images` 的完整 resvg：体积 +431 KB。
