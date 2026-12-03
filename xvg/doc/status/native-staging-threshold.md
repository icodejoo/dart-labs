---
title: 原生暂存输入门槛 A/B（512 KiB → 16 KiB）
branch: xvg
owner: jelon
state: 待提交
updated: 2026-12-03
---
## 目标
验证把 `_nativeInputStagingThreshold`（`lib/src/rust_static_svg.dart`，现为 512 KiB）降到与 `staticSvgAsyncParseThreshold` 相同的 16 KiB，能否消掉 16–512 KiB 源在 UI 线程上的解析提交耗时（荣耀约 5.8 ms + 0.119 ms/KiB，380 KiB 约 45–50 ms；三星约其 1/3.5），且不引入新开销。判据沿用：主线程不卡优先，首显慢可以接受。

## 依据
- 门槛实测（`benchmark/cpu_raster_spike.md`"门槛交叉点：荣耀 / 两机合看"）：UI 峰值几乎全是一次 FRB 桥接调用，跟文件大小走；唯一 ≥ 512 KiB 的样本走 `xvgPrepareLargeSvg`（后台 isolate 分块 UTF-8 编码 → 原生缓冲 → `input.prepare`），桥接峰值两机 0.3–0.4 ms。该结论只靠一张样本推断，未逐段拆分。
- 暂存门槛有两处调用：组件冷加载 `_loadWidget`，以及 `getOrRenderAsync` 的 `_renderAsync`（ImageProvider 等）。

## 进度
- 12-03 立项。
- 12-03 三星全量完成（3 组 × 1.5 s，900 次断言 0 失败，结果 `thresh/results/R5CY2359S7D-staging-full-20261203-172554-*`）：16–512 KiB 段 UI 最大单段降到 1.8–2.5 ms，>11.1 ms 帧 85 → 0，首显 64–128 KiB 段慢约 7 ms、其余 ±10 ms。见 `benchmark/cpu_raster_spike.md`"原生暂存门槛 A/B：三星"。
- 12-03 测量工具完成（Codex）：`threshold_main.dart` 新增 `mode: staging`（臂 stagingA 512 KiB / stagingB 16 KiB / control，分流门槛保持正式值），`build.ps1` 在副本里把暂存门槛改成可写并给 `_loadWidget` 的 `xvgPrepareLargeSvg` 加计数，断言"源 UTF-16 码元 ≥ 臂门槛 ⇔ 走了暂存"；`run.py --mode gate|staging`，历史 gate CSV 离线重放逐字节一致。
- 12-03 荣耀冒烟（3 样本 × 2 组，断言 0 失败）：s20（181 KiB，CPU 路由）UI 最大单段 A 35.7 → B 4.4 ms，桥接峰值 35 → 0.6 ms，首显 340 → 359 ms；< 16 KiB 与 ≥ 512 KiB 的样本两臂相同。gate 模式冒烟仍通过。
- 12-03 荣耀全量完成（3 组 × 1.5 s，900 次断言 0 失败，结果 `thresh/results/7NQBB23606003715-staging-full-20261203-164712-*`）：16–512 KiB 段 UI 最大单段 9–46 → 3.4–5.7 ms，>16.6 ms 帧 327 → 0，首显不变；< 16 KiB 与 ≥ 512 KiB 两臂一致。详见 `benchmark/cpu_raster_spike.md`"原生暂存门槛 A/B：荣耀"。

## 下一步
- 提交并推送（推送触发 CI / Pages），之后视需要发补丁版本（发布需用户确认）。
1. ~~测量工具~~（已完成）：在 `threshold_main.dart` 基础上加"暂存门槛 A/B"模式，正式分流门槛不动，A 臂 512 KiB、B 臂 16 KiB、转圈对照；构建副本里把暂存门槛改成可写变量，并断言实际是否走了暂存路径。
2. ~~两机全量~~（荣耀、三星均完成）（同一批 50 张样本，16 KiB 以下的样本两臂应完全相同，可作内部对照）：UI 最大单段、桥接峰值、tick、丢帧、首显。
3. ~~改库~~（用户 12-03 同意先改、三星后补；Codex 落地、主会话终审，未提交）：`_nativeInputStagingThreshold = staticSvgAsyncParseThreshold`（16 KiB），`debugStaticSvgAsyncParseThreshold` 被覆盖时暂存沿用 512 KiB（`_overriddenStagingThreshold`），保证基准还能测字符串桥接；新增 5 项单测（`native input staging …`，带 `prebuilt/windows/x64` 实跑），全量 2,136 通过 / 9 跳过；能力清单与 CHANGELOG Unreleased 已改。注意本机 Flutter 为 3.50.1，`.fvmrc` 是 3.47.1。

## 验证
- 工具与脚本沿用 `rust/target/xvg-validation/thresh/`（`build.ps1`、`run.py`，荣耀要用 `--window-ms 1500 --triplets 3` 缩短时长）。真机纪律同 `doc/status/cpu-raster-threshold.md`。

## 坑与未决
- 暂存路径每次要起一次 `Isolate.run`，并分配原生缓冲；中等大小源上这部分固定开销和首显变化要实测。
- 16 KiB 以下走同步 `prepareSvg`，荣耀 5–11 ms，不在本任务范围。
