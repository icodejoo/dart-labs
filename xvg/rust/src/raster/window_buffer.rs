//! Native window lock contract shared with host tests. / 与主机测试共享的原生窗口锁契约。

/// NDK ANativeWindow_Buffer layout. / NDK ANativeWindow_Buffer 布局。
#[repr(C)]
pub(super) struct WindowBuffer {
    /// Buffer width and height. / 缓冲宽高。
    pub(super) width: i32,
    pub(super) height: i32,
    /// Row stride in pixels. / 单位为像素的行跨度。
    pub(super) stride: i32,
    /// Native pixel format. / 原生像素格式。
    pub(super) format: i32,
    /// Pixel storage valid until unlock. / 解锁前有效的像素存储。
    pub(super) bits: *mut u8,
    /// Fields that Android is not required to write. / Android 无需写入的保留字段。
    reserved: [u32; 6],
}

/// Initializes all fields before locking and always unlocks a successful lock. / 加锁前初始化全部字段，成功加锁后始终解锁。
pub(super) fn with_locked_buffer(
    lock: impl FnOnce(&mut WindowBuffer) -> bool,
    fill: impl FnOnce(&WindowBuffer) -> bool,
    unlock: impl FnOnce() -> bool,
) -> bool {
    let mut buffer = WindowBuffer {
        width: 0,
        height: 0,
        stride: 0,
        format: 0,
        bits: std::ptr::null_mut(),
        reserved: [0; 6],
    };
    if !lock(&mut buffer) {
        return false;
    }
    let valid = fill(&buffer);
    unlock() && valid
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Simulates Android writing only public fields and verifies unlock on invalid output. / 模拟 Android 只写公开字段并验证无效结果也会解锁。
    #[test]
    fn partial_ndk_write_keeps_reserved_zero_and_unlocks_on_rejection() {
        let mut unlocked = false;
        let ok = with_locked_buffer(
            |buffer| {
                buffer.width = 4;
                true
            },
            |buffer| {
                assert_eq!(buffer.width, 4);
                assert_eq!(buffer.reserved, [0; 6]);
                assert!(buffer.bits.is_null());
                false
            },
            || {
                unlocked = true;
                true
            },
        );
        assert!(!ok);
        assert!(unlocked);
    }
}
