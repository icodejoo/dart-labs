//! Per-stage counters for the temporary Android arm64 probe crate. / 临时 Android arm64 探针 crate 的分段计数。

use std::cell::Cell;

/// Number of boundaries in one complete bridge call. / 一次完整桥接调用的边界数。
const POINTS: usize = 13;
/// Wall times before and after sampling, CPU times, and fault counters. / 采样前后墙钟、CPU 时间和缺页计数。
const FIELDS: usize = 6;
/// Android's per-thread resource counters. / Android 的线程级资源计数。
const RUSAGE_THREAD: i32 = 1;
/// Android's monotonic clock, also used by the benchmark. / 计量入口也使用的 Android 单调时钟。
const CLOCK_MONOTONIC: i32 = 1;
/// Nanoseconds in one microsecond. / 每微秒的纳秒数。
const NANOS_PER_MICRO: i64 = 1_000;
/// Microseconds in one second. / 每秒的微秒数。
const MICROS_PER_SECOND: i64 = 1_000_000;

extern "C" {
    /// Reads rusage using the Android arm64 C layout. / 按 Android arm64 C 布局读取 rusage。
    fn getrusage(who: i32, usage: *mut i64) -> i32;
    /// Reads a timespec using the Android arm64 C layout. / 按 Android arm64 C 布局读取 timespec。
    fn clock_gettime(clock: i32, time: *mut i64) -> i32;
}

thread_local! {
    /// Checkpoints of the active FFI call on this thread. / 当前线程正在执行的 FFI 调用检查点。
    static SAMPLES: [Cell<[i64; FIELDS]>; POINTS] =
        const { [const { Cell::new([0; FIELDS]) }; POINTS] };
}

/// Reads the benchmark's monotonic clock in microseconds. / 以微秒读取基准的单调时钟。
fn clock_us() -> i64 {
    let mut timespec = [0; 2];
    let ok = unsafe { clock_gettime(CLOCK_MONOTONIC, timespec.as_mut_ptr()) };
    assert_eq!(ok, 0);
    timespec[0] * MICROS_PER_SECOND + timespec[1] / NANOS_PER_MICRO
}

/// Samples one boundary without heap allocation or I/O. / 采样一个边界，不分配堆内存也不做 I/O。
#[no_mangle]
pub extern "C" fn xvg_poll_timing_point(point: usize) {
    let before = clock_us();
    let mut usage = [0; 18];
    let ok = unsafe { getrusage(RUSAGE_THREAD, usage.as_mut_ptr()) };
    assert_eq!(ok, 0);
    let after = clock_us();
    SAMPLES.with(|samples| {
        samples[point].set([
            before,
            after,
            usage[0] * MICROS_PER_SECOND + usage[1],
            usage[2] * MICROS_PER_SECOND + usage[3],
            usage[8],
            usage[9],
        ]);
    });
}

/// Copies the current call's counters to a caller-owned array of POINTS × FIELDS elements. / 将本次调用的计数复制到调用方的 POINTS × FIELDS 元素数组。
#[no_mangle]
pub unsafe extern "C" fn xvg_poll_timing_read(out: *mut i64) {
    SAMPLES.with(|samples| {
        for (i, sample) in samples.iter().enumerate() {
            unsafe {
                std::ptr::copy_nonoverlapping(sample.get().as_ptr(), out.add(i * FIELDS), FIELDS)
            };
        }
    });
}
