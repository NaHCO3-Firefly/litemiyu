//! Win32 UTF-16 剪贴板读写、文件列表（`CF_HDROP`）与图片（`PNG`/`JFIF`/`GIF`）读取。

use std::path::PathBuf;
use std::ptr;

use windows_sys::Win32::Foundation::{GlobalFree, HANDLE, HGLOBAL, HWND};
use windows_sys::Win32::System::DataExchange::{
    CloseClipboard, EmptyClipboard, GetClipboardData, IsClipboardFormatAvailable, OpenClipboard,
    RegisterClipboardFormatW, SetClipboardData,
};
use windows_sys::Win32::System::Memory::{
    GMEM_MOVEABLE, GlobalAlloc, GlobalLock, GlobalSize, GlobalUnlock,
};
use windows_sys::Win32::System::Ole::{CF_HDROP, CF_UNICODETEXT};
use windows_sys::Win32::UI::Shell::{DragQueryFileW, HDROP};

use crate::wide_null;

/// 读取剪贴板文字的结果。
#[derive(Debug)]
pub enum ReadText {
    /// 读取到的 UTF-8 文本（空串表示剪贴板为空）。
    Ok(String),
    /// 剪贴板里不是文本（例如图片或文件）。
    NotText,
    /// 打开或读取剪贴板失败。
    Failed,
}

struct ClipboardGuard;

impl ClipboardGuard {
    fn open() -> Option<Self> {
        // SAFETY: 传空 HWND 打开当前任务的剪贴板，配套 `Drop` 中的 `CloseClipboard`。
        #[allow(unsafe_code, reason = "打开 Windows 剪贴板")]
        let ok = unsafe { OpenClipboard(ptr::null_mut() as HWND) };
        (ok != 0).then_some(Self)
    }
}

impl Drop for ClipboardGuard {
    fn drop(&mut self) {
        // SAFETY: 仅在 `OpenClipboard` 成功后由 `ClipboardGuard` 关闭。
        #[allow(unsafe_code, reason = "关闭 Windows 剪贴板")]
        unsafe {
            let _ = CloseClipboard();
        }
    }
}

struct GlobalLockGuard {
    mem: HGLOBAL,
    ptr: *const u8,
}

impl GlobalLockGuard {
    fn lock(mem: HGLOBAL) -> Option<Self> {
        if mem.is_null() {
            return None;
        }
        // SAFETY: `mem` 为当前已打开剪贴板内有效的 `HGLOBAL`。
        #[allow(unsafe_code, reason = "锁定剪贴板全局内存块")]
        let ptr = unsafe { GlobalLock(mem) };
        if ptr.is_null() {
            return None;
        }
        Some(Self {
            mem,
            ptr: ptr.cast(),
        })
    }
}

impl Drop for GlobalLockGuard {
    fn drop(&mut self) {
        // SAFETY: 仅在 `GlobalLock` 成功后解锁一次。
        #[allow(unsafe_code, reason = "解锁剪贴板全局内存块")]
        unsafe {
            let _ = GlobalUnlock(self.mem);
        }
    }
}

/// 读取剪贴板中的 UTF-16 文本并转换为 UTF-8。
pub fn read_text() -> ReadText {
    let Some(_clip) = ClipboardGuard::open() else {
        return ReadText::Failed;
    };
    // SAFETY: 剪贴板已打开，查询 `CF_UNICODETEXT` 格式是否可用。
    #[allow(unsafe_code, reason = "检查剪贴板文本格式")]
    let has_text = unsafe { IsClipboardFormatAvailable(u32::from(CF_UNICODETEXT)) };
    if has_text == 0 {
        // 既不是文本，看是否根本没有任何格式（剪贴板为空）。
        let formats = [u32::from(CF_HDROP), register_format("PNG")];
        // SAFETY: 仅查询格式是否可用。
        #[allow(unsafe_code, reason = "检查剪贴板是否包含非文本内容")]
        let has_other = unsafe {
            formats
                .iter()
                .any(|&fmt| fmt != 0 && IsClipboardFormatAvailable(fmt) != 0)
        };
        return if has_other {
            ReadText::NotText
        } else {
            ReadText::Ok(String::new())
        };
    }
    // SAFETY: `CF_UNICODETEXT` 格式存在且剪贴板当前打开。
    #[allow(unsafe_code, reason = "读取剪贴板 CF_UNICODETEXT 句柄")]
    let mem = unsafe { GetClipboardData(u32::from(CF_UNICODETEXT)) };
    let Some(lock) = GlobalLockGuard::lock(mem.cast()) else {
        return ReadText::Failed;
    };
    // SAFETY: `lock.mem` 有效，`GlobalSize` 返回字节大小。
    #[allow(unsafe_code, reason = "查询剪贴板文本缓冲区字节数")]
    let bytes = unsafe { GlobalSize(lock.mem) };
    let max_u16 = bytes / 2;
    if max_u16 == 0 {
        return ReadText::Ok(String::new());
    }
    let mut wide = Vec::with_capacity(max_u16);
    for i in 0..max_u16 {
        // SAFETY: `i * 2 + 1 < bytes`，用 `read_unaligned` 读取两个字节拼成 `u16`。
        #[allow(unsafe_code, reason = "安全读取剪贴板 UTF-16 代码单元")]
        let unit = unsafe { lock.ptr.cast::<u16>().add(i).read_unaligned() };
        if unit == 0 {
            break;
        }
        wide.push(unit);
    }
    match String::from_utf16(&wide) {
        Ok(text) => ReadText::Ok(text),
        Err(_) => ReadText::NotText,
    }
}

/// 将 `text` 以 UTF-16（`CF_UNICODETEXT`）写入系统剪贴板。
pub fn write_text(text: &str) -> bool {
    let Some(_clip) = ClipboardGuard::open() else {
        return false;
    };
    // SAFETY: 剪贴板已打开，清空旧内容以获取所有权。
    #[allow(unsafe_code, reason = "清空剪贴板")]
    if unsafe { EmptyClipboard() } == 0 {
        return false;
    }
    let wide = wide_null(text);
    let byte_len = wide.len().saturating_mul(2);
    // SAFETY: 按 `GMEM_MOVEABLE` 分配 `byte_len` 字节的全局内存块。
    #[allow(unsafe_code, reason = "为剪贴板文本分配全局内存")]
    let mem = unsafe { GlobalAlloc(GMEM_MOVEABLE, byte_len) };
    if mem.is_null() {
        return false;
    }
    {
        let Some(lock) = GlobalLockGuard::lock(mem) else {
            // SAFETY: 锁定失败，`mem` 尚未交给系统，需自行释放。
            #[allow(unsafe_code, reason = "释放未移交的剪贴板内存块")]
            unsafe {
                let _ = GlobalFree(mem);
            }
            return false;
        };
        // SAFETY: `lock.ptr` 指向刚分配的 `byte_len` 字节空间，与 `wide` 字节长度一致且不重叠。
        #[allow(unsafe_code, reason = "复制 UTF-16 文本到剪贴板内存块")]
        unsafe {
            ptr::copy_nonoverlapping(wide.as_ptr().cast::<u8>(), lock.ptr.cast_mut(), byte_len);
        }
    }
    // SAFETY: `mem` 已解锁；若 `SetClipboardData` 成功则系统接管所有权，失败则由我们释放。
    #[allow(unsafe_code, reason = "将 UTF-16 内存块写入系统剪贴板")]
    let placed = unsafe { SetClipboardData(u32::from(CF_UNICODETEXT), mem as HANDLE) };
    if placed.is_null() {
        // SAFETY: 写入失败，释放刚分配的内存块。
        #[allow(unsafe_code, reason = "SetClipboardData 失败后释放内存块")]
        unsafe {
            let _ = GlobalFree(mem);
        }
        return false;
    }
    true
}

/// 读取剪贴板里复制的文件路径列表（`CF_HDROP`）。
pub fn read_files() -> Option<Vec<PathBuf>> {
    let _clip = ClipboardGuard::open()?;
    // SAFETY: 剪贴板已打开，检查 `CF_HDROP`。
    #[allow(unsafe_code, reason = "检查剪贴板是否包含复制的文件")]
    if unsafe { IsClipboardFormatAvailable(u32::from(CF_HDROP)) } == 0 {
        return None;
    }
    // SAFETY: `CF_HDROP` 格式存在且剪贴板当前打开。
    #[allow(unsafe_code, reason = "获取剪贴板 CF_HDROP 句柄")]
    let hdrop = unsafe { GetClipboardData(u32::from(CF_HDROP)) } as HDROP;
    if hdrop.is_null() {
        return None;
    }
    // SAFETY: `iFile = u32::MAX` 查询文件总数。
    #[allow(unsafe_code, reason = "查询 CF_HDROP 文件数量")]
    let count = unsafe { DragQueryFileW(hdrop, u32::MAX, ptr::null_mut(), 0) };
    if count == 0 {
        return None;
    }
    let mut files = Vec::with_capacity(count as usize);
    for idx in 0..count {
        // SAFETY: 传入空缓冲区查询第 `idx` 个路径的 UTF-16 字符数（不含结尾 `\0`）。
        #[allow(unsafe_code, reason = "查询文件路径长度")]
        let len = unsafe { DragQueryFileW(hdrop, idx, ptr::null_mut(), 0) };
        if len == 0 {
            continue;
        }
        let mut buf = vec![0u16; len as usize + 1];
        // SAFETY: `buf` 长度为 `len + 1`，足以容纳路径和结尾 `\0`。
        #[allow(unsafe_code, reason = "读取 CF_HDROP 文件路径")]
        let written = unsafe { DragQueryFileW(hdrop, idx, buf.as_mut_ptr(), len + 1) };
        if written > 0
            && let Ok(text) = String::from_utf16(&buf[..written as usize])
        {
            files.push(PathBuf::from(text));
        }
    }
    (!files.is_empty()).then_some(files)
}

/// 读取剪贴板中的图片原始字节（优先 `PNG`，其次 `JFIF` / `GIF`）。
pub fn read_image() -> Option<Vec<u8>> {
    let _clip = ClipboardGuard::open()?;
    for name in ["PNG", "image/png", "JFIF", "image/jpeg", "GIF", "image/gif"] {
        let fmt = register_format(name);
        if fmt == 0 {
            continue;
        }
        // SAFETY: 剪贴板已打开，`fmt` 为有效的已注册剪贴板格式。
        #[allow(unsafe_code, reason = "检查并读取剪贴板图片格式")]
        let available = unsafe { IsClipboardFormatAvailable(fmt) };
        if available == 0 {
            continue;
        }
        // SAFETY: 已确认 `fmt` 可用且剪贴板当前打开。
        #[allow(unsafe_code, reason = "读取剪贴板图片数据句柄")]
        let mem = unsafe { GetClipboardData(fmt) };
        let Some(lock) = GlobalLockGuard::lock(mem.cast()) else {
            continue;
        };
        // SAFETY: `lock.mem` 有效，查询实际分配字节长度。
        #[allow(unsafe_code, reason = "读取剪贴板图片数据长度")]
        let len = unsafe { GlobalSize(lock.mem) };
        if len == 0 {
            continue;
        }
        // SAFETY: `lock.ptr` 在 `len` 字节内可读。
        #[allow(unsafe_code, reason = "拷贝剪贴板图片字节")]
        let bytes = unsafe { std::slice::from_raw_parts(lock.ptr, len) }.to_vec();
        if !bytes.is_empty() {
            return Some(bytes);
        }
    }
    None
}

fn register_format(name: &str) -> u32 {
    let wide = wide_null(name);
    // SAFETY: `wide` 为合法 `\0` 结尾 UTF-16 字符串。
    #[allow(unsafe_code, reason = "注册或查询自定义剪贴板格式名称")]
    unsafe {
        RegisterClipboardFormatW(wide.as_ptr())
    }
}
