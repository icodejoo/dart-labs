//! Defers large resvg frees until rasterization completes. / 将 resvg 的大块释放推迟到光栅化结束。

use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;
use std::ptr;

/// Small buffers follow the system allocator's normal path. / 小缓冲走系统分配器的常规路径。
const LARGE_BLOCK: usize = 1 << 20;
/// Maximum number of temporary allocations retained by the worker. / 工作线程最多暂留的大块缓冲数量。
const SLOTS: usize = 96;
/// Upper bound for retained scratch bytes. / 暂留临时缓冲的总字节上限。
const SCRATCH_LIMIT: usize = SLOTS * LARGE_BLOCK;

/// An exclusively owned allocation with its original layout. / 持有原始布局的独占分配。
#[derive(Clone, Copy)]
struct Block {
    /// Start of the user allocation. / 用户分配起始地址。
    address: *mut u8,
    /// Size and alignment requested from the system allocator. / 请求系统分配时使用的大小与对齐。
    layout: Layout,
}

/// The current render's deferred frees, kept off the heap. / 当前渲染推迟释放的缓冲，记录在栈上。
struct Scratch {
    /// Allocations in order of logical release. / 按逻辑释放顺序保存的分配。
    blocks: [Option<Block>; SLOTS],
    /// Occupied prefix of the block array. / 已使用的数组前缀。
    count: usize,
    /// Bytes currently held. / 当前暂留的字节数。
    bytes: usize,
}

thread_local! {
    /// Set only on the worker during resvg; never shared with other threads. / 只在 resvg 工作线程渲染期间设置。
    static ACTIVE: Cell<*mut Scratch> = const { Cell::new(ptr::null_mut()) };
}

/// Resets the thread-local pointer before scratch storage is dropped. / 释放临时缓冲前清空线程局部指针。
struct Reset;

impl Drop for Reset {
    /// Ends the deferral scope, including on unwind in debug builds. / 结束推迟释放的作用域，也涵盖调试版本的栈展开。
    fn drop(&mut self) {
        ACTIVE.with(|active| active.set(ptr::null_mut()));
    }
}

impl Drop for Scratch {
    /// Returns completed allocations to the system. / 将已结束使用的分配归还系统。
    fn drop(&mut self) {
        for block in self.blocks[..self.count].iter().flatten() {
            unsafe {
                System.dealloc(block.address, block.layout);
            }
        }
    }
}

/// Executes one rasterization before releasing its large temporary blocks. / 执行一次光栅化，结束后再归还大块临时缓冲。
pub(super) fn during<T>(render: impl FnOnce() -> T) -> T {
    let mut scratch = Scratch {
        blocks: [None; SLOTS],
        count: 0,
        bytes: 0,
    };
    ACTIVE.with(|active| {
        assert!(active.get().is_null());
        active.set(&mut scratch);
    });
    let _reset = Reset;
    render()
}

/// Forwards allocations to the system and intercepts scoped large frees. / 分配交由系统，仅截留作用域内的大块释放。
pub(crate) struct RasterAllocator;

/// Allocation forwarding shared by the library. / 库共用的分配转发器。
#[cfg_attr(not(test), global_allocator)]
pub(crate) static ALLOCATOR: RasterAllocator = RasterAllocator;

unsafe impl GlobalAlloc for RasterAllocator {
    /// Allocates uninitialized storage. / 分配未初始化的存储。
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        System.alloc(layout)
    }

    /// Allocates zeroed storage without touching its pages in Rust. / 由系统分配清零的存储。
    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        System.alloc_zeroed(layout)
    }

    /// Releases immediately unless this render can defer the whole allocation. / 当前渲染能暂留整块时推迟释放，否则即时释放。
    unsafe fn dealloc(&self, address: *mut u8, layout: Layout) {
        let held = layout.size() >= LARGE_BLOCK
            && ACTIVE
                .try_with(|active| {
                    let Some(scratch) = active.get().as_mut() else {
                        return false;
                    };
                    if scratch.count == SLOTS || layout.size() > SCRATCH_LIMIT - scratch.bytes {
                        return false;
                    }
                    scratch.blocks[scratch.count] = Some(Block { address, layout });
                    scratch.count += 1;
                    scratch.bytes += layout.size();
                    true
                })
                .unwrap_or(false);
        if !held {
            System.dealloc(address, layout);
        }
    }

    /// Keeps the normal realloc fast path outside a render scope. / 非渲染作用域沿用系统的快速重分配。
    unsafe fn realloc(&self, address: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        if layout.size() < LARGE_BLOCK
            || !ACTIVE
                .try_with(|active| !active.get().is_null())
                .unwrap_or(false)
        {
            return System.realloc(address, layout, size);
        }
        let new = System.alloc(Layout::from_size_align_unchecked(size, layout.align()));
        if !new.is_null() {
            ptr::copy_nonoverlapping(address, new, size.min(layout.size()));
            self.dealloc(address, layout);
        }
        new
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Verifies a large free is retained until the render boundary. / 验证大块缓冲推迟到渲染边界才释放。
    #[test]
    fn defers_only_large_allocations_inside_render() {
        let large = Layout::from_size_align(LARGE_BLOCK, 8).unwrap();
        let small = Layout::from_size_align(64, 8).unwrap();
        during(|| unsafe {
            let a = ALLOCATOR.alloc(large);
            let b = ALLOCATOR.alloc(small);
            assert!(!a.is_null() && !b.is_null());
            ALLOCATOR.dealloc(a, large);
            ALLOCATOR.dealloc(b, small);
            ACTIVE.with(|active| {
                let scratch = &*active.get();
                assert_eq!((scratch.count, scratch.bytes), (1, LARGE_BLOCK));
                assert_eq!(scratch.blocks[0].unwrap().address, a);
            });
        });
        ACTIVE.with(|active| assert!(active.get().is_null()));
    }
}
