//! Android surface delivery and Flutter raster affinity. / Android Surface 提交与 Flutter 光栅线程亲和性。

use super::{
    window_buffer::{with_locked_buffer, WindowBuffer},
    Geometry, BYTES_PER_PIXEL,
};
use std::collections::HashMap;
use std::ffi::c_void;
use std::fs;
use std::mem::size_of_val;
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

/// The NDK's RGBA8888 window buffer format. / NDK 的 RGBA8888 窗口缓冲格式。
const RGBA_8888: i32 = 1;

#[link(name = "android")]
extern "C" {
    fn ANativeWindow_fromSurface(env: *mut c_void, surface: *mut c_void) -> *mut c_void;
    fn ANativeWindow_release(window: *mut c_void);
    fn ANativeWindow_setBuffersGeometry(window: *mut c_void, w: i32, h: i32, format: i32) -> i32;
    fn ANativeWindow_lock(window: *mut c_void, out: *mut WindowBuffer, rect: *mut c_void) -> i32;
    fn ANativeWindow_unlockAndPost(window: *mut c_void) -> i32;
    fn sched_getaffinity(tid: i32, size: usize, mask: *mut usize) -> i32;
    fn sched_setaffinity(tid: i32, size: usize, mask: *const usize) -> i32;
}

/// NDK reference owned independently of the Java Surface. / 独立于 Java Surface 持有的 NDK 引用。
struct Window(ptr::NonNull<c_void>);

// ANativeWindow's reference-counting and producer methods are thread-safe.
// ANativeWindow 的引用计数与生产者方法允许跨线程调用。
unsafe impl Send for Window {}
unsafe impl Sync for Window {}

impl Drop for Window {
    /// Releases the NDK reference. / 释放 NDK 引用。
    fn drop(&mut self) {
        unsafe { ANativeWindow_release(self.0.as_ptr()) };
    }
}

impl Window {
    /// Copies premultiplied rows using the destination stride and posts one buffer. / 按目标跨度拷贝预乘像素并提交一块缓冲。
    fn post(&self, width: u32, rows: u32, bytes: &[u8]) -> bool {
        let window = self.0.as_ptr();
        let row_bytes = width as usize * BYTES_PER_PIXEL;
        if unsafe { ANativeWindow_setBuffersGeometry(window, width as i32, rows as i32, RGBA_8888) }
            != 0
        {
            return false;
        }
        with_locked_buffer(
            |buf| unsafe { ANativeWindow_lock(window, buf, ptr::null_mut()) == 0 },
            |buf| {
                let valid = buf.width == width as i32
                    && buf.height == rows as i32
                    && buf.stride >= buf.width
                    && buf.format == RGBA_8888
                    && !buf.bits.is_null();
                if valid {
                    for (row, pixels) in bytes.chunks_exact(row_bytes).enumerate() {
                        unsafe {
                            ptr::copy_nonoverlapping(
                                pixels.as_ptr(),
                                buf.bits.add(row * buf.stride as usize * BYTES_PER_PIXEL),
                                row_bytes,
                            )
                        };
                    }
                }
                valid
            },
            || unsafe { ANativeWindow_unlockAndPost(window) == 0 },
        )
    }
}

/// Windows currently installed in one Flutter texture group. / 同一 Flutter 纹理组当前已安装的窗口。
#[derive(Default)]
struct Surfaces {
    /// A slot for each band. / 每条带对应一个窗口槽。
    windows: Vec<Option<Arc<Window>>>,
    /// Increases whenever a window changes. / 窗口变化时递增。
    generation: u64,
}

/// Shared registration for a batch of horizontal surface bands. / 横向 Surface 条带的共享注册对象。
pub(super) struct SurfaceBatch {
    /// Mutable windows; locked only to snapshot or replace references. / 可变窗口，仅在读取或替换引用时加锁。
    surfaces: Mutex<Surfaces>,
}

impl SurfaceBatch {
    /// Posts all bands to the current surface generation. / 向同一代 Surface 提交全部条带。
    pub(super) fn post(
        &self,
        geometry: Geometry,
        band_rows: u32,
        bytes: &[u8],
        cancelled: &AtomicBool,
    ) -> Result<bool, String> {
        let (generation, windows) = {
            let surfaces = self.surfaces.lock().unwrap();
            let Some(windows) = surfaces.windows.iter().cloned().collect::<Option<Vec<_>>>() else {
                return Ok(false);
            };
            (surfaces.generation, windows)
        };
        let row_bytes = geometry.width as usize * BYTES_PER_PIXEL;
        let band_bytes = super::band_bytes(geometry.width, geometry.height, band_rows)?;
        let mut success = true;
        for (window, band) in windows.iter().zip(bytes.chunks(band_bytes)) {
            if cancelled.load(Ordering::Acquire)
                || self.surfaces.lock().unwrap().generation != generation
            {
                return Ok(false);
            }
            if !window.post(geometry.width, (band.len() / row_bytes) as u32, band) {
                success = false;
                break;
            }
        }
        if self.surfaces.lock().unwrap().generation != generation {
            return Ok(false);
        }
        if !success {
            return Err("Could not write the SVG pixels to the Android surface".into());
        }
        Ok(true)
    }
}

/// Process-wide batch identifiers shared by the Java plugin and the Rust worker. / Java 插件与 Rust 工作线程共用的进程内纹理组标识。
static NEXT_BATCH: AtomicU32 = AtomicU32::new(1);
/// Active batches across Flutter engines. / 各 Flutter 引擎的活动纹理组。
static BATCHES: Mutex<Option<HashMap<u32, Arc<SurfaceBatch>>>> = Mutex::new(None);

/// Looks up a batch and checks its geometry before enqueueing work. / 入队前查找并校验纹理组。
pub(super) fn batch(
    id: u32,
    geometry: Geometry,
    band_rows: u32,
) -> Result<Arc<SurfaceBatch>, String> {
    let batch = lookup(id).ok_or("SVG texture group was released")?;
    super::band_bytes(geometry.width, geometry.height, band_rows)?;
    if geometry.height.div_ceil(band_rows) as usize != batch.surfaces.lock().unwrap().windows.len()
    {
        return Err("Invalid SVG texture bands".into());
    }
    Ok(batch)
}

/// Retrieves a native batch by id. / 按编号查找原生纹理组。
fn lookup(id: u32) -> Option<Arc<SurfaceBatch>> {
    BATCHES.lock().unwrap().as_ref()?.get(&id).cloned()
}

/// Registers initially empty slots for the JVM plugin's texture group. / 为 JVM 插件的纹理组注册初始空窗口槽。
#[no_mangle]
pub extern "system" fn Java_com_flutter_1rust_1bridge_xvg_XvgPlugin_nativeCreate(
    _: *mut c_void,
    _: *mut c_void,
    count: i32,
) -> i64 {
    const MAX_BANDS: i32 = 128;
    if !(1..=MAX_BANDS).contains(&count) {
        return 0;
    }
    let id = NEXT_BATCH.fetch_add(1, Ordering::Relaxed);
    if id == 0 {
        return 0;
    }
    BATCHES
        .lock()
        .unwrap()
        .get_or_insert_with(HashMap::new)
        .insert(
            id,
            Arc::new(SurfaceBatch {
                surfaces: Mutex::new(Surfaces {
                    windows: vec![None; count as usize],
                    ..Surfaces::default()
                }),
            }),
        );
    i64::from(id)
}

/// Replaces or clears a window when Flutter changes its Surface. / Flutter 更换 Surface 时替换或清空窗口。
#[no_mangle]
pub unsafe extern "system" fn Java_com_flutter_1rust_1bridge_xvg_XvgPlugin_nativeSurface(
    env: *mut c_void,
    _: *mut c_void,
    id: i64,
    index: i32,
    surface: *mut c_void,
) {
    let Some(batch) = lookup(id as u32) else {
        return;
    };
    let window = if surface.is_null() {
        None
    } else {
        ptr::NonNull::new(ANativeWindow_fromSurface(env, surface))
            .map(|window| Arc::new(Window(window)))
    };
    let old = {
        let mut surfaces = batch.surfaces.lock().unwrap();
        let Some(slot) = surfaces.windows.get_mut(index as usize) else {
            return;
        };
        let old = std::mem::replace(slot, window);
        surfaces.generation = surfaces.generation.wrapping_add(1);
        old
    };
    drop(old);
}

/// Detaches all windows; an in-progress post may still release its own snapshot. / 解注册全部窗口，在途提交可自行释放持有的快照。
#[no_mangle]
pub extern "system" fn Java_com_flutter_1rust_1bridge_xvg_XvgPlugin_nativeRelease(
    _: *mut c_void,
    _: *mut c_void,
    id: i64,
) {
    let removed = BATCHES
        .lock()
        .unwrap()
        .as_mut()
        .and_then(|batches| batches.remove(&(id as u32)));
    if let Some(batch) = removed {
        let mut surfaces = batch.surfaces.lock().unwrap();
        surfaces.generation = surfaces.generation.wrapping_add(1);
        surfaces.windows.fill(None);
    }
}

/// Linux CPU mask with room for Android's available cores and kernel alignment. / 为 Android CPU 与内核对齐预留空间的 Linux 掩码。
type CpuMask = [usize; 16];

/// Reference-counted pin state and the exact mask to restore. / 引用计数式绑核状态与待恢复的原掩码。
struct Affinity {
    /// ID of Flutter's raster thread. / Flutter 光栅线程 ID。
    tid: i32,
    /// Mask before the first lease. / 首次租用前的掩码。
    previous: CpuMask,
    /// Number of overlapping render/present windows. / 重叠的渲染与呈现窗口数。
    leases: usize,
}

/// Flutter's raster affinity while any CPU raster job is presenting. / 存在待呈现的 CPU 作业时 Flutter 光栅线程的亲和性。
static AFFINITY: Mutex<Option<Affinity>> = Mutex::new(None);
/// Cached hardware CPU frequency classes. / 缓存硬件 CPU 频率分组。
static BIG_CORES: OnceLock<Option<CpuMask>> = OnceLock::new();
/// Owns one request's interval of raster affinity. / 持有一个请求的光栅线程绑核窗口。
pub(super) struct AffinityLease;

impl AffinityLease {
    /// Pins the unique Flutter raster thread, or silently leaves scheduling unchanged. / 绑核唯一 Flutter 光栅线程，失败时静默沿用系统调度。
    pub(super) fn acquire() -> Option<Self> {
        let mut state = AFFINITY.lock().unwrap();
        let big = BIG_CORES.get_or_init(big_cores).as_ref()?;
        let threads = fs::read_dir("/proc/self/task")
            .ok()?
            .flatten()
            .filter_map(|entry| {
                let tid = entry.file_name().to_str()?.parse().ok()?;
                let name = fs::read_to_string(entry.path().join("comm")).ok()?;
                Some((tid, name))
            });
        let tid = super::unique_raster_thread(threads)?;
        if let Some(active) = state.as_mut() {
            if active.tid != tid {
                return None;
            }
            active.leases += 1;
            return Some(Self);
        }
        let mut previous: CpuMask = [0; 16];
        let size = size_of_val(&previous);
        if unsafe { sched_getaffinity(tid, size, previous.as_mut_ptr()) } != 0 {
            return None;
        }
        let desired = std::array::from_fn::<_, 16, _>(|i| previous[i] & big[i]);
        if desired == previous
            || desired.iter().all(|&word| word == 0)
            || unsafe { sched_setaffinity(tid, size, desired.as_ptr()) } != 0
        {
            return None;
        }
        *state = Some(Affinity {
            tid,
            previous,
            leases: 1,
        });
        Some(Self)
    }
}

impl Drop for AffinityLease {
    /// Restores the original mask on release of the final lease. / 最后一个租约释放时恢复原掩码。
    fn drop(&mut self) {
        let mut state = AFFINITY.lock().unwrap();
        let Some(active) = state.as_mut() else { return };
        active.leases -= 1;
        if active.leases == 0 {
            let active = state.take().unwrap();
            unsafe {
                sched_setaffinity(
                    active.tid,
                    size_of_val(&active.previous),
                    active.previous.as_ptr(),
                )
            };
        }
    }
}

/// Selects hardware CPU groups faster than the slowest reported cluster. / 选择硬件最大频率高于最慢簇的核心。
fn big_cores() -> Option<CpuMask> {
    let frequencies = fs::read_dir("/sys/devices/system/cpu")
        .ok()?
        .flatten()
        .filter_map(|entry| {
            let name = entry.file_name();
            let cpu: usize = name.to_str()?.strip_prefix("cpu")?.parse().ok()?;
            let freq: u32 = fs::read_to_string(entry.path().join("cpufreq/cpuinfo_max_freq"))
                .ok()?
                .trim()
                .parse()
                .ok()?;
            Some((cpu, freq))
        })
        .collect::<Vec<_>>();
    let min = frequencies.iter().map(|&(_, freq)| freq).min()?;
    let mut mask: CpuMask = [0; 16];
    let bits = usize::BITS as usize;
    for (cpu, _) in frequencies.into_iter().filter(|&(_, freq)| freq > min) {
        if let Some(word) = mask.get_mut(cpu / bits) {
            *word |= 1 << (cpu % bits);
        }
    }
    Some(mask)
}
