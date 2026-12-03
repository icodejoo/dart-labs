---
title: CPU 预渲染门槛按机型分别测量 + 三星回归 0.4.1
branch: xvg
owner: jelon
state: 待用户决定
updated: 2026-12-03
---
## 目标
在三星和荣耀上**分别**测出 CPU 预渲染与 GPU 路径的主线程阻塞交叉点，判断现行统一门槛（路径 ≥ 100 或点 ≥ 15,000）要不要按机型分档；顺带补三星对 0.4.1 的回归。判据沿用用户定的标准：主线程不卡优先，首显慢可以接受。

## 进度
- 0.4.1 已发布（pub.dev 2026-12-03 03:09 UTC）：xvg 最后提交 `66c198ac`，main 合并 `12622147`，tag `xvg-v0.4.1`，均已推送；工作区无本任务的未提交改动。
- 门槛常量在 `lib/src/xvg_raster_cache.dart`（`xvgRasterMinPaths` / `xvgRasterMinPoints`），由 `lib/src/rust_static_svg.dart` 传给 Rust；只区分 Web 与原生，不区分机型。这组数沿用自早先位图缓存的自动门槛，**没有按"CPU 对 GPU 的主线程阻塞"校准过**。
- 0.4.1 的两处修复（解析树后台释放、jemalloc `M_PURGE`）荣耀、三星都已验证，数据见 `benchmark/cpu_raster_spike.md` 末两节。
- **三星回归 0.4.1 完成（12-03）**：6 档各 10 对，被测页主线程最大单段 4.43 ms，> 11.1 ms 0 次，像素逐字节一致，生命周期与交互检查通过。原写的"0.4.0 三星 ≤ 3.9 ms"查无出处，可查的上限是 ADR 0001 的 ≤ 5.6 ms。脚本与结果为 `patch041/s041-*`。
- **样本已选（12-03）**：`patch041/threshold-samples.csv`，10 档各 5 张共 50 张；口径与库的 `reaches_raster_threshold`（`rust/src/api/svg.rs`）一致，统计 crate `patch041/stats/`，全语料统计 `patch041/stats.csv`，选样脚本 `patch041/pick-samples.py`。已排除 image/text/动画/filter/mask/pattern。点 15k、30k 档多为单 path 巨型描摹图。

## 下一步
1. ~~三星回归 0.4.1~~（已完成）。
2. ~~选样本~~（已完成）。
3. ~~诊断开关~~（已完成，12-03）：新入口 `benchmark/bench_app/lib/threshold_main.dart`（未提交）；`thresh/build.ps1` 在 xvg 副本里把两个门槛改成可写变量、bench 副本用 `pubspec_overrides.yaml` 指向它，仓库 `lib/` 不动；运行时 GPU 臂门槛 `1<<30`、CPU 臂门槛 **1**（Rust `prepare_svg` 把 `min_paths == 0` 当作只出向量，不能用 0）。每试次清缓存并断言实际路径；`thresh/run.py <serial> --subset smoke|full`。GPU 臂的异步解码/录制可能落在帧阶段之外，只看帧 build 时长会漏掉，所以另记转圈最大间隔 `tickGapMaxUs`。三星冒烟 3 样本 × 2 组已通过。
4. ~~三星单独测~~（已完成 12-03，结果 `thresh/results/R5CY2359S7D-full-20261203-140046-*`，结论见 `benchmark/cpu_raster_spike.md`"门槛交叉点：三星"：UI 峰值两臂相同、由共同的同步解析主导，无 16.6 ms 交叉点；GPU 劣势是 360 dp 下光栅线程丢帧，与路径/点数只弱相关）。原计划：每个样本强制走 GPU 与强制走 CPU 各 ≥ 5 对（同尺寸 104/360 dp），记主线程最大单段、> 16.6 ms 次数、转圈掉帧、首显时间；对照为只有转圈的空页面。
5. ~~荣耀单独测~~（已完成 12-03，3 组 × 1.5 s 窗口，结果 `thresh/results/7NQBB23606003715-full-20261203-154310-*`）。原计划：（`7NQBB23606003715`，OpenGLES，小核弱）：同一批样本、同一流程。
6. ~~出结论~~（12-03）：**维持统一门槛，不分档**，ADR 0001 不改。两机的 GPU 劣势都是 360 dp 下路径 ≥ 100 或点 ≥ 15k 的光栅丢帧；UI 峰值两臂相同，由解析入口决定。详见 `benchmark/cpu_raster_spike.md`"门槛交叉点：荣耀"与"两机合看"。原计划：：画出两台机器上 GPU 最大单段随复杂度变化的曲线，找出 GPU 超过 16.6 ms（或明显劣于 CPU）的复杂度。两机交叉点接近就维持统一门槛；差得多再设计分档依据（例如大核最高频率），改动前先改 ADR 0001 并问用户。

## 验证
- 构建与真机脚本在 `rust/target/xvg-validation/`（gitignore）：荣耀用 `patch041/device.py 7NQBB23606003715 matrix`（顺带跑生命周期和交互检查）；三星不要直接用它——其中的 `honor-life.py` 把设备号写死成荣耀——改用三星脚本 `final-matrix.py` / `final-life.py` / `final-review.py`，把 APK 与 so 路径换成 `patch041/production.apk` 和 `patch041/production-jni/`。`patch041/purge-ab.py` 可作 A/B 模板（断线重试、续跑）。
- 正式版 APK 用 `patch041/prod-build.ps1`（独立 `CARGO_TARGET_DIR=rust/target/prod041`），从 xvg 根目录运行，PATH 前加 `C:\Program Files\Git\usr\bin`（要用 gzip）。
- 强制走 GPU/CPU 需要在 bench 入口加诊断开关，只进 profile 构建，不进发布库。

## 坑与未决
- 真机纪律：测前 `input keyevent KEYCODE_WAKEUP; wm dismiss-keyguard`，临时 `stay_on_while_plugged_in 7`，结束恢复（荣耀 2、三星 0）；测完卸载 `com.example.bench_app.cpuverify`、删设备临时文件。在 Git Bash 里调 `adb shell` 带设备路径时先 `export MSYS_NO_PATHCONV=1`。
- 荣耀会弹"USB 连接方式"对话框挡住前台（`assert_foreground` 失败），点"取消"再跑；荣耀可能同时被其他会话占用，ADB 会重连，对照组噪声会翻倍——比较只用同一时段交替跑的数据。
- 同一个 target 目录先后编正式 crate 和探针副本 crate 时，正式构建会被误判为最新、拷走探针 so；正式版必须用独立 target 目录，打完 APK 核对 APK 内 `libxvg.so` 的 SHA-256。
- 本 worktree 的 `gh` 需加 `-R icodejoo/dart-labs`。
- 空闲检查（首次投递后 3 秒）有图约 17–23 次轮询后归零，0.4.0 起就有，0.4.1 未引入，来源未查。
- **新发现的主线程瓶颈（待用户决定是否立项）**：16–512 KiB 的源走 `prepareSvgAsync`，UI 侧耗时随文件大小线性增长（荣耀约 5.8 ms + 0.119 ms/KiB，100 KiB 约 20 ms、380 KiB 约 45–50 ms；三星约为其 1/3.5），两条路由都一样。≥ 512 KiB 走原生暂存（`_nativeInputStagingThreshold`）的样本只有 0.3–0.4 ms。候选做法：把暂存门槛降到 16 KiB，需 A/B 验证并实测暂存对中等源的额外开销。
- 待用户定：iOS 真机主线程数据（目前没有）是否排进来；CI 的 iOS 模拟器集成测试 20 分钟上限在慢 runner 上会超时，要不要放宽到 30 分钟（`.github/workflows/xvg-ci.yml`）。
