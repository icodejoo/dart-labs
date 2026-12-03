//! Native static raster scheduling and ownership. / 原生静态预渲染调度与所有权。

use crate::api::raster::{SvgRasterDelivery, SvgRasterMapping, SvgRasterPixels, SvgRasterSource};
use resvg::tiny_skia::{PixmapMut, Transform, BYTES_PER_PIXEL};
use std::collections::VecDeque;
use std::ops::Deref;
use std::sync::atomic::{AtomicBool, AtomicU8, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock, Weak};
use std::time::{Duration, Instant};

#[cfg(target_os = "android")]
mod android;
mod buffer;
pub(crate) mod deferred;
pub(crate) mod scratch;
#[cfg(any(target_os = "android", test))]
mod window_buffer;

use buffer::Buffer;

/// Output budget shared by work and outstanding pixel leases. / 作业与像素租约共享的输出预算。
const OUTPUT_BUDGET: usize = 24 << 20;
/// Upper bound for cached bitmap allocations. / 位图缓存的分配上限。
const BITMAP_CACHE_BUDGET: usize = 32 << 20;
/// Maximum side supported by the renderer and Android textures. / 渲染器及 Android 纹理支持的最大边长。
const MAX_SIDE: u32 = 8192;
/// Time allowed to claim a native result. / 领取原生结果的时间上限。
const CLAIM_TIMEOUT: Duration = Duration::from_secs(5);
/// Time to retain an unused, recyclable allocation. / 空闲可复用分配的保留时间。
const SPARE_TIMEOUT: Duration = Duration::from_secs(5);

/// Finds one raster thread and declines ambiguous engines. / 仅选择唯一光栅线程，多引擎时放弃绑核。
#[cfg(any(target_os = "android", test))]
fn unique_raster_thread<T: AsRef<str>>(threads: impl Iterator<Item = (i32, T)>) -> Option<i32> {
    let mut raster = threads.filter(|(_, name)| name.as_ref().trim().ends_with(".raster"));
    let tid = raster.next()?.0;
    raster.next().is_none().then_some(tid)
}

/// Drops an idle spare or takes it when its capacity covers the new request. / 释放到期缓冲，或在容量满足时复用。
fn take_spare(
    spare: &mut Option<(Instant, Buffer)>,
    requested: usize,
    now: Instant,
) -> Option<Buffer> {
    let (deadline, buffer) = spare.as_ref()?;
    if *deadline <= now {
        *spare = None;
    } else if buffer.capacity() >= requested {
        return spare.take().map(|(_, buffer)| buffer);
    }
    None
}
/// Work ended without a pixel lease or a Surface post. / 作业已结束，无像素租约或 Surface 提交。
const DISCARDED: u8 = 1;
/// An output lease is ready to claim. / 像素租约可以领取。
const READY: u8 = 1 << 1;
/// The worker posted all surfaces. / 工作线程已提交全部 Surface。
const POSTED: u8 = 1 << 2;
/// The worker reused cached pixels. / 工作线程复用了缓存像素。
const CACHE_HIT: u8 = 1 << 3;
/// The worker recorded a raster failure. / 工作线程记录了光栅化失败。
const FAILED: u8 = 1 << 4;

/// A lease awaiting synchronous claim. / 等待同步领取的租约。
type PendingPixels = (Instant, Pixels);

/// A tree registered with the worker until its last client leaves. / 保留在工作线程直到最后一个使用者离开的解析树。
pub(crate) struct RasterTree {
    /// Client reference to the worker's tree storage. / 指向工作线程树存储的使用者引用。
    storage: Option<Arc<TreeStorage>>,
    /// Shared worker, when it could be started. / 成功启动时复用的工作线程。
    owner: Option<&'static Worker>,
}

/// Owns the allocations traversed during tree destruction. / 持有析构时需要遍历的解析树分配。
struct TreeStorage {
    /// Parsed SVG allocations. / 已解析的 SVG 分配。
    tree: usvg::Tree,
    /// Observes destruction after the actual tree has been dropped. / 在解析树实际析构后观察释放。
    #[cfg(test)]
    _dropped: Option<DropWitness>,
}

impl RasterTree {
    /// Registers storage while the tree is live, before a release can be requested. / 在树存活期间注册存储，先于任何释放请求。
    pub(crate) fn new(tree: usvg::Tree) -> Self {
        Self::register(TreeStorage {
            tree,
            #[cfg(test)]
            _dropped: None,
        })
    }

    /// Gives the raster worker one independent storage reference. / 让光栅工作线程持有一份独立存储引用。
    fn register(storage: TreeStorage) -> Self {
        let storage = Arc::new(storage);
        let owner = worker().ok().map(Arc::as_ref);
        if let Some(owner) = owner {
            owner.state.lock().unwrap().new_trees.push(storage.clone());
        }
        Self {
            storage: Some(storage),
            owner,
        }
    }
}

impl Deref for RasterTree {
    type Target = usvg::Tree;

    /// Borrows the immutable tree while its client is alive. / 在使用者存活期间借用不可变解析树。
    fn deref(&self) -> &Self::Target {
        &self.storage.as_ref().unwrap().tree
    }
}

impl Drop for RasterTree {
    /// Surrenders the client reference before waking the reclaimer. / 先交还使用者引用，再唤醒回收线程。
    fn drop(&mut self) {
        if let Some(owner) = self.owner {
            drop(self.storage.take());
            owner.request_reclaim();
        }
    }
}

/// Reports the thread that freed the tree. / 报告释放解析树的线程。
#[cfg(test)]
struct DropWitness(std::sync::mpsc::Sender<std::thread::ThreadId>);

#[cfg(test)]
impl Drop for DropWitness {
    /// Sends the destructor's thread ID. / 发送执行析构的线程编号。
    fn drop(&mut self) {
        let _ = self.0.send(std::thread::current().id());
    }
}

/// Cancellation and presentation state shared with the worker. / 与工作线程共享的取消和呈现状态。
#[derive(Default)]
struct Control {
    /// Set when the consumer is no longer interested. / 消费者不再需要结果时置位。
    cancelled: AtomicBool,
    /// Worker-owned output until Dart takes it. / Dart 领取前由原生作业持有的输出。
    pixels: Mutex<Option<PendingPixels>>,
    /// Status read by Dart without locking. / Dart 无锁读取的状态。
    status: AtomicU8,
    /// Error detail, accessed only after failure. / 仅在失败后读取的错误详情。
    error: Mutex<Option<String>>,
    /// Pin held until presentation or cancellation. / 持有至呈现或取消的绑核租约。
    #[cfg(target_os = "android")]
    affinity: Mutex<Option<android::AffinityLease>>,
}

/// Cancellable handle with an atomic completion status. / 持有原子完成状态的可取消句柄。
pub(crate) struct Job {
    /// Shared worker. / 共享工作线程。
    worker: Arc<Worker>,
    /// Associated request state. / 对应的请求状态。
    control: Arc<Control>,
}

impl Job {
    /// Reads completion without waiting, locking or taking the pixel lease. / 无需等待或加锁即可读取完成状态，像素租约仍由作业持有。
    pub(crate) fn poll(&self) -> Option<SvgRasterDelivery> {
        if self.control.cancelled.load(Ordering::Acquire) {
            return Some(discarded());
        }
        let status = self.control.status.load(Ordering::Acquire);
        (status != 0).then_some(SvgRasterDelivery {
            ready: status & READY == READY,
            posted: status & POSTED == POSTED,
            cache_hit: status & CACHE_HIT == CACHE_HIT,
            failed: status & FAILED == FAILED,
        })
    }

    /// Takes error details after a failed completion. / 领取失败作业的错误详情。
    pub(crate) fn take_error(&self) -> Option<String> {
        self.control.error.lock().unwrap().take()
    }

    /// Claims pixels while the job still owns a live lease. / 在作业仍持有有效租约时领取像素。
    pub(crate) fn claim(&self) -> Option<SvgRasterPixels> {
        let (deadline, pixels) = self.control.pixels.lock().unwrap().take()?;
        (Instant::now() < deadline && !self.control.cancelled.load(Ordering::Acquire))
            .then_some(SvgRasterPixels { buffer: pixels })
    }

    /// Discards queued work and any unclaimed output. / 丢弃排队作业和未领取的输出。
    pub(crate) fn cancel(&self) {
        self.control.cancelled.store(true, Ordering::Release);
        let removed = {
            let mut state = self.worker.state.lock().unwrap();
            let index = state
                .pending
                .iter()
                .position(|r| Arc::ptr_eq(&r.control, &self.control));
            index.and_then(|index| state.remove_pending(index))
        };
        drop(removed);
        let pixels = self.control.pixels.lock().unwrap().take();
        drop(pixels);
        self.control.error.lock().unwrap().take();
        self.worker.changed.notify_one();
        #[cfg(target_os = "android")]
        self.presented();
    }

    /// Releases this job's Android scheduling lease. / 归还此作业的 Android 调度租约。
    #[cfg(target_os = "android")]
    pub(crate) fn presented(&self) {
        self.control.affinity.lock().unwrap().take();
    }
}

impl Drop for Job {
    /// Releases native work even when the Dart owner is finalized. / Dart 句柄终结时同样释放原生作业。
    fn drop(&mut self) {
        self.cancel();
    }
}

/// Checks size and returns the output budget charge without integer overflow. / 校验尺寸并返回输出占用字节数，避免整数溢出。
fn output_bytes(width: u32, height: u32) -> Result<usize, String> {
    let bytes = u64::from(width) * u64::from(height.min(MAX_SIDE)) * BYTES_PER_PIXEL as u64;
    if width == 0
        || height == 0
        || width > MAX_SIDE
        || height > MAX_SIDE
        || bytes > OUTPUT_BUDGET as u64
    {
        return Err("SVG raster size exceeds the native output budget".into());
    }
    Ok(bytes as usize)
}

/// Computes a validated band length before Android accesses pixel memory. / Android 访问像素前计算已校验的条带字节数。
#[cfg(any(target_os = "android", test))]
fn band_bytes(width: u32, height: u32, rows: u32) -> Result<usize, String> {
    if rows == 0 || rows > height {
        return Err("Invalid SVG texture rows".into());
    }
    (width as usize)
        .checked_mul(rows as usize)
        .and_then(|v| v.checked_mul(BYTES_PER_PIXEL))
        .filter(|&bytes| bytes > 0 && bytes <= OUTPUT_BUDGET)
        .ok_or_else(|| "Invalid SVG texture bytes".into())
}

/// A queued raster or cache replay request. / 等待光栅化或缓存重放的请求。
struct Request {
    /// Shared parsed document and its intrinsic viewport. / 共享解析树及其固有视口。
    tree: Arc<RasterTree>,
    viewport: usvg::Size,
    /// Pixel mapping and validated byte count. / 像素映射及已校验的字节数。
    mapping: SvgRasterMapping,
    bytes: usize,
    /// Lifetime and completion state of the consumer. / 消费者生命周期及完成状态。
    control: Arc<Control>,
    /// Optional native surfaces, validated band length and affinity flag. / 可选原生 Surface、已校验的条带字节数与绑核开关。
    #[cfg(target_os = "android")]
    target: Option<(Arc<android::SurfaceBatch>, usize, bool)>,
}

/// The worker's shared accounting and work queue. / 工作线程的共享计量及请求队列。
#[derive(Default)]
struct Queue {
    /// FIFO rendering requests. / 先进先出的渲染请求。
    pending: VecDeque<Request>,
    /// Bytes reserved by admitted work. / 已准入作业预留的字节数。
    used: usize,
    /// Allocations returned by the last consumer. / 由最后一个消费者归还的分配。
    returned: Vec<Arc<Buffer>>,
    /// Releases retained storage on the worker. / 请求工作线程释放保留存储。
    trim: bool,
    /// Newly registered storage to move into the worker's registry. / 等待转入工作线程登记表的新树存储。
    new_trees: Vec<Arc<TreeStorage>>,
    /// Number of earlier requests ahead of the single pending sweep. / 单个待执行清扫之前还有多少既有请求。
    sweep_after: Option<usize>,
}

impl Queue {
    /// Removes a request and keeps the sweep behind the original requests. / 移除请求并保持清扫排在原有请求之后。
    fn remove_pending(&mut self, index: usize) -> Option<Request> {
        let request = self.pending.remove(index)?;
        if let Some(remaining) = &mut self.sweep_after {
            if index < *remaining {
                *remaining -= 1;
            }
        }
        Some(request)
    }

    /// Admits the first job whose turn and budget have arrived. / 队首获得预算后放行。
    fn take_ready(&mut self) -> Option<Request> {
        if self.pending.front()?.bytes > OUTPUT_BUDGET - self.used {
            return None;
        }
        let request = self.remove_pending(0)?;
        self.used += request.bytes;
        Some(request)
    }
}

/// One process-wide worker. / 进程唯一的工作线程。
#[derive(Default)]
struct Worker {
    /// Queue and in-flight accounting. / 队列及在途计量。
    state: Mutex<Queue>,
    /// Wakes the worker for new work or released leases. / 有新作业或租约归还时唤醒工作线程。
    changed: Condvar,
}

/// Immutable output shared by a replay cache and its consumers. / 重放缓存与消费者共用的不可变输出。
pub(crate) struct Pixels {
    /// Shared output storage, initialized for exactly reserved bytes. / 已初始化所需字节数的共享输出。
    buffer: Option<Arc<Buffer>>,
    /// Accounting owner and lease size. / 计量所有者及租约大小。
    worker: Arc<Worker>,
    reserved: usize,
}

impl Pixels {
    /// Reads the reserved image bytes. / 读取租约中的图像字节。
    pub(crate) fn bytes(&self) -> &[u8] {
        self.buffer.as_ref().unwrap().bytes(self.reserved)
    }
}

impl Drop for Pixels {
    /// Returns the reservation and exclusively owned storage. / 归还预算及独占分配。
    fn drop(&mut self) {
        let mut state = self.worker.state.lock().unwrap();
        state.used -= self.reserved;
        if let Some(buffer) = self.buffer.take() {
            state.returned.push(buffer);
        }
        self.worker.changed.notify_one();
    }
}

/// Holds recent output without retaining the parsed tree itself. / 保存近期输出且不延长解析树的生命周期。
struct CachedBitmap {
    /// Weak identity prevents reuse of the tree's address. / 弱引用标识防止树地址被复用。
    tree: Weak<RasterTree>,
    /// Exact window and physical mapping of this output. / 输出对应的准确窗口及物理映射。
    mapping: SvgRasterMapping,
    /// Immutable pixels until overwritten or evicted. / 不可变像素，直到替换或淘汰。
    buffer: Arc<Buffer>,
}

/// The ready worker or its startup failure. / 已启动的工作线程或启动错误。
static WORKER: OnceLock<Result<Arc<Worker>, String>> = OnceLock::new();

/// Starts the shared raster worker on first use. / 首次使用时启动共享光栅工作线程。
fn worker() -> Result<&'static Arc<Worker>, &'static String> {
    WORKER
        .get_or_init(|| {
            let worker = Arc::new(Worker::default());
            let run = worker.clone();
            std::thread::Builder::new()
                .name("xvg-raster".into())
                .stack_size(crate::api::svg::STYLESHEET_STACK_BYTES)
                .spawn(move || run.run())
                .map_err(|e| format!("Cannot start SVG raster worker: {e}"))?;
            Ok(worker)
        })
        .as_ref()
}

/// Requests immediate reclamation of idle buffers and the bitmap cache. / 请求立即回收空闲缓冲及位图缓存。
pub(crate) fn trim() {
    if let Some(Ok(worker)) = WORKER.get() {
        worker.state.lock().unwrap().trim = true;
        worker.changed.notify_one();
    }
}

/// Enqueues a validated image using the caller's precise pixel mapping. / 按调用方给出的准确像素映射提交有效图像。
pub(crate) fn submit(
    source: &SvgRasterSource,
    mapping: SvgRasterMapping,
    surface_batch: u32,
    band_rows: u32,
    pin_raster_thread: bool,
) -> Result<Job, String> {
    let bytes = output_bytes(mapping.width, mapping.height)?;
    mapping.validate()?;
    source.scratch.validate(mapping)?;
    #[cfg(target_os = "android")]
    let target = if surface_batch == 0 {
        None
    } else {
        let (batch, band_bytes) =
            android::batch(surface_batch, mapping.width, mapping.height, band_rows)?;
        Some((batch, band_bytes, pin_raster_thread))
    };
    #[cfg(not(target_os = "android"))]
    let _ = (surface_batch, band_rows, pin_raster_thread);
    let worker = worker().map_err(Clone::clone)?;
    let control = Arc::new(Control::default());
    worker.state.lock().unwrap().pending.push_back(Request {
        tree: source.tree.clone(),
        viewport: source.viewport,
        mapping,
        bytes,
        control: control.clone(),
        #[cfg(target_os = "android")]
        target,
    });
    worker.changed.notify_one();
    Ok(Job {
        worker: worker.clone(),
        control,
    })
}

impl Worker {
    /// Coalesces any number of released trees into one queued sweep. / 把任意数量的树释放合并成一次排队清扫。
    fn request_reclaim(&self) {
        let mut state = self.state.lock().unwrap();
        if state.sweep_after.is_none() {
            state.sweep_after = Some(state.pending.len());
            self.changed.notify_one();
        }
    }

    /// Schedules queued work, unclaimed-result expiration and idle eviction. / 调度排队作业、未领取结果到期及空闲淘汰。
    fn run(self: Arc<Self>) {
        lower_priority();
        let mut spare: Option<(Instant, Buffer)> = None;
        let mut cache = VecDeque::<CachedBitmap>::new();
        let mut trees = Vec::<Arc<TreeStorage>>::new();
        let mut expirations = VecDeque::<(Instant, Weak<Control>)>::new();
        loop {
            let now = Instant::now();
            while expirations
                .front()
                .is_some_and(|(deadline, _)| *deadline <= now)
            {
                let (_, control) = expirations.pop_front().unwrap();
                if let Some(control) = control.upgrade() {
                    let pixels = control.pixels.lock().unwrap().take();
                    drop(pixels);
                }
            }
            let _ = take_spare(&mut spare, usize::MAX, now);
            cache.retain(|entry| entry.tree.strong_count() != 0);
            let deadline = [
                spare.as_ref().map(|(d, _)| *d),
                expirations.front().map(|(d, _)| *d),
            ]
            .into_iter()
            .flatten()
            .min();
            let (request, returned, trim, sweep) = {
                let mut state = self.state.lock().unwrap();
                let request = if state.sweep_after == Some(0) {
                    None
                } else {
                    state.take_ready()
                };
                let sweep = if request.is_none() && state.sweep_after.take().is_some() {
                    Some(std::mem::take(&mut state.new_trees))
                } else {
                    None
                };
                if request.is_none() && state.returned.is_empty() && !state.trim && sweep.is_none()
                {
                    if let Some(deadline) = deadline {
                        drop(
                            self.changed
                                .wait_timeout(state, deadline.saturating_duration_since(now))
                                .unwrap(),
                        );
                    } else {
                        drop(self.changed.wait(state).unwrap());
                    }
                    continue;
                }
                (
                    request,
                    std::mem::take(&mut state.returned),
                    std::mem::take(&mut state.trim),
                    sweep,
                )
            };
            if let Some(new_trees) = sweep {
                trees.extend(new_trees);
                #[cfg(target_os = "android")]
                let registered = trees.len();
                // UI clients have surrendered their references before notifying us. / UI 使用者先交还引用，再通知工作线程。
                trees.retain(|tree| Arc::strong_count(tree) > 1);
                // The allocator would otherwise return these pages during a later UI-thread allocation. / 否则分配器会在之后 UI 线程分配时归还这些页。
                #[cfg(target_os = "android")]
                if trees.len() < registered {
                    android::purge_freed_heap();
                }
            }
            if trim {
                spare = None;
                cache.clear();
                drop(returned);
            } else {
                for mut buffer in returned.into_iter().filter_map(Arc::into_inner) {
                    if spare
                        .as_ref()
                        .is_none_or(|(_, old)| old.capacity() < buffer.capacity())
                    {
                        buffer.discard();
                        spare = Some((Instant::now() + SPARE_TIMEOUT, buffer));
                    }
                }
            }
            let Some(request) = request else { continue };
            let mut pixels = Pixels {
                buffer: None,
                worker: self.clone(),
                reserved: request.bytes,
            };
            let outcome = self.render(&request, &mut cache, &mut spare, &mut pixels);
            let status = match outcome {
                Ok((posted, cache_hit)) if !request.control.cancelled.load(Ordering::Acquire) => {
                    let cache = if cache_hit { CACHE_HIT } else { 0 };
                    if let Some(posted) = posted {
                        (if posted { POSTED } else { DISCARDED }) | cache
                    } else {
                        let mut result = request.control.pixels.lock().unwrap();
                        if request.control.cancelled.load(Ordering::Acquire) {
                            DISCARDED
                        } else {
                            let deadline = Instant::now() + CLAIM_TIMEOUT;
                            *result = Some((deadline, pixels));
                            expirations.push_back((deadline, Arc::downgrade(&request.control)));
                            READY | cache
                        }
                    }
                }
                _ if request.control.cancelled.load(Ordering::Acquire) => DISCARDED,
                Err(error) => {
                    *request.control.error.lock().unwrap() = Some(error);
                    FAILED
                }
                _ => DISCARDED,
            };
            request.control.status.store(status, Ordering::Release);
            // Rendering frees large layer pixmaps through the allocator as well. / 渲染同样会经分配器释放大块图层像素。
            #[cfg(target_os = "android")]
            android::purge_freed_heap();
        }
    }

    /// Replays a cache hit or renders into fresh or recycled storage. / 重放缓存命中或渲染到新建或复用的缓冲。
    fn render(
        &self,
        request: &Request,
        cache: &mut VecDeque<CachedBitmap>,
        spare: &mut Option<(Instant, Buffer)>,
        pixels: &mut Pixels,
    ) -> Result<(Option<bool>, bool), String> {
        if request.control.cancelled.load(Ordering::Acquire) {
            return Ok((Some(false), false));
        }
        #[cfg(target_os = "android")]
        if let Some((_, _, true)) = &request.target {
            let affinity = android::AffinityLease::acquire();
            let mut lease = request.control.affinity.lock().unwrap();
            if !request.control.cancelled.load(Ordering::Acquire) {
                *lease = affinity;
            }
        }

        let identity = Arc::downgrade(&request.tree);
        let hit = cache
            .iter()
            .position(|item| item.tree.ptr_eq(&identity) && item.mapping == request.mapping);
        let buffer = if let Some(index) = hit {
            let item = cache.remove(index).unwrap();
            let buffer = item.buffer.clone();
            cache.push_back(item);
            buffer
        } else {
            let mut buffer = match take_spare(spare, pixels.reserved, Instant::now()) {
                Some(buffer) => buffer,
                None => Buffer::new(pixels.reserved)?,
            };
            let data = buffer.bytes_mut(pixels.reserved);
            data.fill(0);
            rasterize(&request.tree, request.viewport, request.mapping, data)?;
            let buffer = Arc::new(buffer);
            if !request.control.cancelled.load(Ordering::Acquire) {
                let mut total = cache
                    .iter()
                    .map(|item| item.buffer.capacity())
                    .sum::<usize>()
                    + buffer.capacity();
                while total > BITMAP_CACHE_BUDGET {
                    let item = cache.pop_front().unwrap();
                    total -= item.buffer.capacity();
                    if let Ok(mut reusable) = Arc::try_unwrap(item.buffer) {
                        reusable.discard();
                        *spare = Some((Instant::now() + SPARE_TIMEOUT, reusable));
                    }
                }
                cache.push_back(CachedBitmap {
                    tree: identity,
                    mapping: request.mapping,
                    buffer: buffer.clone(),
                });
            }
            buffer
        };
        pixels.buffer = Some(buffer);
        #[cfg(target_os = "android")]
        if let Some((surfaces, band_bytes, _)) = &request.target {
            return surfaces
                .post(
                    request.mapping.width,
                    *band_bytes,
                    pixels.bytes(),
                    &request.control.cancelled,
                )
                .map(|posted| (Some(posted), hit.is_some()));
        }
        Ok((None, hit.is_some()))
    }
}

/// Rasterizes the mapped window and clears pixels outside the intrinsic SVG viewport. / 光栅化指定窗口并清除固有视口之外的像素。
fn rasterize(
    tree: &usvg::Tree,
    viewport: usvg::Size,
    mapping: SvgRasterMapping,
    data: &mut [u8],
) -> Result<(), String> {
    let mut pixmap = PixmapMut::from_bytes(data, mapping.width, mapping.height)
        .ok_or("Invalid SVG raster output geometry")?;
    let transform = Transform::from_row(
        mapping.scale_x as f32,
        0.0,
        0.0,
        mapping.scale_y as f32,
        mapping.translate_x as f32,
        mapping.translate_y as f32,
    );
    deferred::during(|| resvg::render(tree, transform, &mut pixmap));
    let (left, right) = pixel_limits(
        mapping.translate_x,
        mapping.scale_x * f64::from(viewport.width()),
        mapping.width,
    );
    let (top, bottom) = pixel_limits(
        mapping.translate_y,
        mapping.scale_y * f64::from(viewport.height()),
        mapping.height,
    );
    if left != 0 || right != mapping.width as usize || top != 0 || bottom != mapping.height as usize
    {
        for (y, row) in data
            .chunks_exact_mut(mapping.width as usize * BYTES_PER_PIXEL)
            .enumerate()
        {
            if (top..bottom).contains(&y) {
                row[..left * BYTES_PER_PIXEL].fill(0);
                row[right * BYTES_PER_PIXEL..].fill(0);
            } else {
                row.fill(0);
            }
        }
    }
    Ok(())
}

/// Keeps only pixel centres inside a clipped axis. / 只保留中心位于裁剪轴区间内的像素。
fn pixel_limits(origin: f64, span: f64, extent: u32) -> (usize, usize) {
    let limit = |value: f64| (value - 0.5).ceil().clamp(0.0, f64::from(extent)) as usize;
    (limit(origin), limit(origin + span))
}

/// Completion status after cancellation. / 作业取消后的完成状态。
fn discarded() -> SvgRasterDelivery {
    SvgRasterDelivery {
        ready: false,
        posted: false,
        cache_hit: false,
        failed: false,
    }
}

/// Applies a background scheduling priority to this worker only. / 仅降低当前工作线程的调度优先级。
fn lower_priority() {
    #[cfg(any(target_os = "android", target_os = "linux"))]
    {
        extern "C" {
            fn setpriority(which: i32, who: u32, priority: i32) -> i32;
        }
        const PRIO_PROCESS: i32 = 0;
        const WORKER_NICE: i32 = 10;
        // Linux applies nice to the calling thread when who == 0. / Linux 只降低调用线程的优先级。
        unsafe { setpriority(PRIO_PROCESS, 0, WORKER_NICE) };
    }
    #[cfg(target_vendor = "apple")]
    {
        extern "C" {
            fn pthread_set_qos_class_self_np(class: u32, relative: i32) -> i32;
        }
        const QOS_CLASS_UTILITY: u32 = 0x11;
        unsafe { pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0) };
    }
    #[cfg(windows)]
    {
        #[link(name = "kernel32")]
        extern "system" {
            fn GetCurrentThread() -> *mut std::ffi::c_void;
            fn SetThreadPriority(thread: *mut std::ffi::c_void, priority: i32) -> i32;
        }
        const THREAD_PRIORITY_BELOW_NORMAL: i32 = -1;
        unsafe { SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_BELOW_NORMAL) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Serializes tests of the process-wide worker. / 串行运行进程级工作线程用例。
    static SERIAL: Mutex<()> = Mutex::new(());

    /// Simple filled document that produces known nonzero RGBA. / 生成已知非零 RGBA 的简单图。
    const SOURCE: &str = "<svg xmlns='http://www.w3.org/2000/svg' width='2' height='1'><rect width='2' height='1' fill='red'/></svg>";
    /// Largest square job that makes a second identical job wait. / 会使第二个同尺寸作业排队的正方形尺寸。
    const LARGE_SIDE: u32 = 2048;

    /// Creates a source using the renderer's own tree type. / 使用渲染器的树类型创建源。
    fn source(xml: &str) -> SvgRasterSource {
        let tree = usvg::Tree::from_str(xml, &usvg::Options::default()).unwrap();
        let size = tree.size();
        SvgRasterSource::new(tree, size, false)
    }

    /// Keeps a large tree alive until the last client leaves and frees it on the raster worker. / 大树随最后一个使用者离开才由光栅工作线程释放。
    #[test]
    fn last_tree_owner_reclaims_storage_on_raster_worker() {
        let _serial = SERIAL.lock().unwrap();
        const NODES: usize = 4096;
        const SVG_START: &str = "<svg xmlns='http://www.w3.org/2000/svg' width='8' height='8'>";
        const RECT: &str = "<rect width='8' height='8'/>";
        let svg = format!("{SVG_START}{}</svg>", RECT.repeat(NODES));
        let tree = usvg::Tree::from_str(&svg, &usvg::Options::default()).unwrap();
        assert_eq!(tree.root().children().len(), NODES);
        let (sender, dropped) = std::sync::mpsc::channel();
        let tree = Arc::new(RasterTree::register(TreeStorage {
            tree,
            _dropped: Some(DropWitness(sender)),
        }));
        let client = tree.clone();
        drop(tree);
        assert_eq!(
            dropped.try_recv(),
            Err(std::sync::mpsc::TryRecvError::Empty)
        );
        assert_eq!(client.root().children().len(), NODES);

        let caller = std::thread::current().id();
        drop(client);
        let destructor = dropped.recv_timeout(Duration::from_secs(3)).unwrap();
        assert_ne!(destructor, caller);
    }

    /// Produces a direct pixel mapping with no offset. / 构造无偏移的直接像素映射。
    fn mapping(width: u32, height: u32) -> SvgRasterMapping {
        SvgRasterMapping {
            width,
            height,
            scale_x: 1.0,
            scale_y: 1.0,
            translate_x: 0.0,
            translate_y: 0.0,
        }
    }

    /// Observes completion with a bounded wait in native tests. / 在原生单测中限时等待完成状态。
    fn wait_for_delivery(job: &Job) -> SvgRasterDelivery {
        let deadline = Instant::now() + Duration::from_secs(15);
        loop {
            if let Some(delivery) = job.poll() {
                assert!(!delivery.failed, "{:?}", job.take_error());
                return delivery;
            }
            assert!(Instant::now() < deadline, "SVG raster job did not finish");
            std::thread::sleep(Duration::from_millis(1));
        }
    }

    /// Completes a request and claims the actual native output. / 完成请求并领取真实的原生输出。
    fn pixels(job: &Job) -> SvgRasterPixels {
        assert!(wait_for_delivery(job).ready);
        job.claim().unwrap()
    }

    /// Checks one-time claims and that dropped or expired results unblock later jobs. / 检查单次领取，以及未领结果到期或释放后放行后续作业。
    #[test]
    fn unclaimed_output_expires_and_releases_budget() {
        let _lock = SERIAL.lock().unwrap();
        let svg = source(SOURCE);
        let big = mapping(LARGE_SIDE, LARGE_SIDE);
        let abandoned = submit(&svg, big, 0, 0, false).unwrap();
        assert!(wait_for_delivery(&abandoned).ready);
        let following = submit(&svg, big, 0, 0, false).unwrap();
        assert_eq!(following.worker.state.lock().unwrap().pending.len(), 1);
        let next = pixels(&following);
        assert!(abandoned.claim().is_none());
        assert!(following.claim().is_none());
        drop(next);
        let cancelled = submit(&svg, big, 0, 0, false).unwrap();
        assert!(wait_for_delivery(&cancelled).ready);
        drop(cancelled);
        assert_eq!(following.worker.state.lock().unwrap().used, 0);
    }

    /// A waiting request completes once the first consumer disposes its lease. / 首个消费者释放租约后，后续排队请求可完成。
    #[test]
    fn disposing_claimed_output_resumes_waiting_job() {
        let _lock = SERIAL.lock().unwrap();
        let svg = source(SOURCE);
        let extent = mapping(LARGE_SIDE, LARGE_SIDE);
        let first = submit(&svg, extent, 0, 0, false).unwrap();
        let lease = pixels(&first);
        let next = submit(&svg, extent, 0, 0, false).unwrap();
        assert_eq!(first.worker.state.lock().unwrap().pending.len(), 1);
        assert!(next.poll().is_none());
        drop(lease);
        assert!(!pixels(&next).buffer.bytes().is_empty());
    }

    /// Reports a queued cancellation while the output budget is still occupied. / 输出预算仍被占用时立即报告排队作业已取消。
    #[test]
    fn poll_reports_queued_cancellation_without_waiting_for_pixels() {
        let _lock = SERIAL.lock().unwrap();
        let svg = source(SOURCE);
        let extent = mapping(LARGE_SIDE, LARGE_SIDE);
        let first = submit(&svg, extent, 0, 0, false).unwrap();
        let lease = pixels(&first);
        let queued = submit(&svg, extent, 0, 0, false).unwrap();
        assert!(queued.poll().is_none());
        queued.cancel();
        let cancelled = queued.poll().unwrap();
        assert!(!cancelled.ready && !cancelled.posted && !cancelled.failed);
        assert!(queued.claim().is_none());
        assert!(queued.worker.state.lock().unwrap().pending.is_empty());
        drop(lease);
    }

    /// Verifies cache identity, byte content and trim invalidation. / 核验缓存标识、字节内容以及低内存失效。
    #[test]
    fn same_tree_replays_pixels_then_trim_invalidates() {
        let _lock = SERIAL.lock().unwrap();
        let svg = source(SOURCE);
        let extent = mapping(2, 1);
        let first = submit(&svg, extent, 0, 0, false).unwrap();
        assert!(!wait_for_delivery(&first).cache_hit);
        let first = first.claim().unwrap();
        let second = submit(&svg, extent, 0, 0, false).unwrap();
        assert!(wait_for_delivery(&second).cache_hit);
        assert!(second.poll().unwrap().ready);
        let second = second.claim().unwrap();
        assert_eq!(first.buffer.bytes(), second.buffer.bytes());
        assert_eq!(
            first.buffer.bytes().as_ptr(),
            second.buffer.bytes().as_ptr()
        );
        trim();
        let third = submit(&svg, extent, 0, 0, false).unwrap();
        assert!(!wait_for_delivery(&third).cache_hit);
        assert_ne!(
            first.buffer.bytes().as_ptr(),
            third.claim().unwrap().buffer.bytes().as_ptr()
        );
    }

    /// Exercises exclusive reuse of a larger allocation without retaining previous pixels. / 验证更大缓冲的独占复用且没有遗留像素。
    #[test]
    fn output_storage_can_clear_and_reuse_owned_pages() {
        let size = 64 * 1024;
        let mut storage = Buffer::new(size).unwrap();
        storage.bytes_mut(size).fill(0xcc);
        storage.discard();
        let smaller = size / 2;
        storage.bytes_mut(smaller).fill(0);
        assert_eq!(storage.capacity(), size);
        assert!(storage.bytes(smaller).iter().all(|&value| value == 0));
        #[cfg(any(target_os = "android", target_os = "linux"))]
        assert!(storage.bytes(size)[smaller..]
            .iter()
            .all(|&value| value == 0));
    }

    /// Rejects impossible row counts before multiplication or surface lookup. / 在乘法或查找 Surface 前拒绝不合规的行数。
    #[test]
    fn native_band_length_rejects_oversized_rows() {
        assert_eq!(band_bytes(64, 64, 63).unwrap(), 64 * 63 * BYTES_PER_PIXEL);
        assert!(band_bytes(8192, 8192, u32::MAX).is_err());
        assert!(band_bytes(64, 64, 0).is_err());
        assert!(band_bytes(u32::MAX, u32::MAX, u32::MAX).is_err());
    }

    /// Reuses larger buffers before their deadline and drops them at the deadline. / 到期前复用较大缓冲，到期时释放。
    #[test]
    fn spare_reuses_larger_capacity_and_expires_when_idle() {
        const LARGE: usize = 32;
        const SMALL: usize = 16;
        let now = Instant::now();
        let deadline = now + SPARE_TIMEOUT;
        let mut slot = Some((deadline, Buffer::new(LARGE).unwrap()));
        let buffer = take_spare(&mut slot, SMALL, now).unwrap();
        assert_eq!(buffer.capacity(), LARGE);
        slot = Some((deadline, buffer));
        assert!(take_spare(&mut slot, SMALL, deadline).is_none());
        assert!(slot.is_none());
    }

    /// Declines to pin when several engines advertise raster threads. / 多个引擎都有光栅线程时放弃绑核。
    #[test]
    fn affinity_declines_multiple_raster_threads() {
        assert_eq!(
            unique_raster_thread([(1, "main"), (2, "5.raster\n")].into_iter()),
            Some(2)
        );
        assert_eq!(
            unique_raster_thread([(1, "1.raster"), (2, "5.raster")].into_iter()),
            None
        );
    }

    /// Blocks a filter with huge scratch space despite a valid output budget. / 即使输出合法也拒绝超大滤镜临时内存。
    #[test]
    fn large_filter_is_rejected_before_work_is_enqueued() {
        let svg = source("<svg xmlns='http://www.w3.org/2000/svg' width='1536' height='1536'><defs><filter id='f' x='-200%' y='-200%' width='500%' height='500%'><feGaussianBlur stdDeviation='20'/></filter></defs><rect width='1536' height='1536' filter='url(#f)'/></svg>");
        let extent = mapping(1536, 1536);
        assert!(output_bytes(extent.width, extent.height).is_ok());
        assert!(submit(&svg, extent, 0, 0, false)
            .err()
            .unwrap()
            .contains("scratch"));
        assert!(svg
            .scratch
            .validate(SvgRasterMapping {
                scale_x: 0.1,
                scale_y: 0.1,
                ..extent
            })
            .is_ok());
    }

    /// Checks independent axes, visible offsets and clipping of overflowing geometry. / 核对独立轴缩放、可见区偏移及外溢几何裁剪。
    #[test]
    fn mapped_pixels_use_independent_axes_and_intrinsic_clip() {
        let svg = source("<svg xmlns='http://www.w3.org/2000/svg' width='2' height='1'><rect x='-1' width='2' height='1' fill='red'/><rect x='1' width='2' height='1' fill='blue'/></svg>");
        let extent = SvgRasterMapping {
            scale_x: 2.0,
            translate_x: 1.0,
            ..mapping(6, 1)
        };
        let mut bytes = [0; 24];
        rasterize(&svg.tree, svg.viewport, extent, &mut bytes).unwrap();
        assert_eq!(
            bytes,
            [
                0, 0, 0, 0, 255, 0, 0, 255, 255, 0, 0, 255, 0, 0, 255, 255, 0, 0, 255, 255, 0, 0,
                0, 0
            ]
        );
        let crop = SvgRasterMapping {
            translate_x: -2.0,
            ..mapping(2, 1)
        };
        rasterize(
            &svg.tree,
            svg.viewport,
            SvgRasterMapping {
                scale_x: 2.0,
                ..crop
            },
            &mut bytes[..8],
        )
        .unwrap();
        assert_eq!(&bytes[..8], &[0, 0, 255, 255, 0, 0, 255, 255]);
    }
}
