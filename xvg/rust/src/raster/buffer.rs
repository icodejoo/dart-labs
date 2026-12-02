//! Exclusively owned raster output storage. / 独占的光栅输出存储。

#[cfg(any(target_os = "android", target_os = "linux"))]
pub(super) use mapped::Buffer;
#[cfg(not(any(target_os = "android", target_os = "linux")))]
pub(super) use system::Buffer;

#[cfg(any(target_os = "android", target_os = "linux"))]
mod mapped {
    use std::ffi::c_void;
    use std::ptr::NonNull;

    extern "C" {
        fn mmap(
            address: *mut c_void,
            size: usize,
            protection: i32,
            flags: i32,
            fd: i32,
            offset: isize,
        ) -> *mut c_void;
        fn munmap(address: *mut c_void, size: usize) -> i32;
        fn madvise(address: *mut c_void, size: usize, advice: i32) -> i32;
    }

    /// RW and anonymous private mapping flags. / 可读写的匿名私有映射标记。
    const PROT_READ_WRITE: i32 = 3;
    const MAP_PRIVATE_ANONYMOUS: i32 = 0x22;
    const MADV_DONTNEED: i32 = 4;

    /// Page-aligned storage owned directly by the library. / 库直接持有的页对齐存储。
    pub(in crate::raster) struct Buffer {
        /// Address and length of the mapping. / 映射地址及长度。
        address: NonNull<u8>,
        capacity: usize,
    }

    // Only exclusive access exposes a mutable slice. / 仅独占访问会暴露可变切片。
    unsafe impl Send for Buffer {}
    unsafe impl Sync for Buffer {}

    impl Buffer {
        /// Reserves untagged anonymous memory. / 预留无标记匿名内存。
        pub(in crate::raster) fn new(capacity: usize) -> Result<Self, String> {
            let address = unsafe {
                mmap(
                    std::ptr::null_mut(),
                    capacity,
                    PROT_READ_WRITE,
                    MAP_PRIVATE_ANONYMOUS,
                    -1,
                    0,
                )
            };
            let address = NonNull::new(address.cast())
                .filter(|p| p.as_ptr() as usize != usize::MAX)
                .ok_or("Cannot map SVG output buffer")?;
            Ok(Self { address, capacity })
        }

        /// Returns bytes reserved by this mapping. / 返回此映射的预留字节数。
        pub(in crate::raster) fn capacity(&self) -> usize {
            self.capacity
        }

        /// Reads only the image prefix. / 仅读取图像前缀。
        pub(in crate::raster) fn bytes(&self, len: usize) -> &[u8] {
            assert!(len <= self.capacity);
            unsafe { std::slice::from_raw_parts(self.address.as_ptr(), len) }
        }

        /// Writes the image prefix with exclusive ownership. / 独占写入图像前缀。
        pub(in crate::raster) fn bytes_mut(&mut self, len: usize) -> &mut [u8] {
            assert!(len <= self.capacity);
            unsafe { std::slice::from_raw_parts_mut(self.address.as_ptr(), len) }
        }

        /// Returns pages of this owned anonymous mapping. / 归还自有匿名映射的物理页。
        pub(in crate::raster) fn discard(&mut self) {
            unsafe { madvise(self.address.as_ptr().cast(), self.capacity, MADV_DONTNEED) };
        }
    }

    impl Drop for Buffer {
        /// Unmaps this allocation. / 解除此分配的映射。
        fn drop(&mut self) {
            unsafe { munmap(self.address.as_ptr().cast(), self.capacity) };
        }
    }
}

#[cfg(not(any(target_os = "android", target_os = "linux")))]
mod system {
    /// Output storage backed by the system allocator. / 系统分配器提供的输出存储。
    pub(in crate::raster) struct Buffer(Vec<u8>);

    impl Buffer {
        /// Allocates initialized output storage. / 分配初始化的输出存储。
        pub(in crate::raster) fn new(capacity: usize) -> Result<Self, String> {
            let mut bytes = Vec::new();
            bytes
                .try_reserve_exact(capacity)
                .map_err(|e| format!("Cannot allocate SVG pixels: {e}"))?;
            bytes.resize(capacity, 0);
            Ok(Self(bytes))
        }

        /// Returns usable capacity. / 返回可用容量。
        pub(in crate::raster) fn capacity(&self) -> usize {
            self.0.len()
        }

        /// Reads the image prefix. / 读取图像前缀。
        pub(in crate::raster) fn bytes(&self, len: usize) -> &[u8] {
            &self.0[..len]
        }

        /// Writes the image prefix. / 写入图像前缀。
        pub(in crate::raster) fn bytes_mut(&mut self, len: usize) -> &mut [u8] {
            &mut self.0[..len]
        }

        /// Leaves system allocation pages to the allocator. / 由系统分配器管理其物理页。
        pub(in crate::raster) fn discard(&mut self) {}
    }
}
