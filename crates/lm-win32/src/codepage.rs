//! Windows 代码页查询与多字节解码（CP936/GBK、CP950、CP932、CP949 等）。

use std::ptr;

use windows_sys::Win32::Foundation::{ERROR_INVALID_FLAGS, GetLastError};
use windows_sys::Win32::Globalization::{
    GetACP, GetOEMCP, MB_ERR_INVALID_CHARS, MultiByteToWideChar,
};
use windows_sys::Win32::System::Console::GetConsoleOutputCP;

/// UTF-8 代码页编号。
pub const CP_UTF8: u32 = 65001;

/// 返回按优先级去重后的系统非 UTF-8 候选代码页（控制台输出代码页、OEM 代码页、ANSI 代码页）。
///
/// 在简体中文 Windows（`zh_CN`）上，通常返回 `[936]`（GBK）。
pub fn system_codepages() -> Vec<u32> {
    // SAFETY: 三个 Win32 查询函数不接收指针参数，仅读取进程/系统的代码页设置。
    #[allow(unsafe_code, reason = "查询当前 Windows 控制台、OEM 与 ANSI 代码页")]
    let raw = unsafe { [GetConsoleOutputCP(), GetOEMCP(), GetACP()] };
    let mut out = Vec::with_capacity(3);
    for cp in raw {
        if cp != 0 && cp != CP_UTF8 && !out.contains(&cp) {
            out.push(cp);
        }
    }
    out
}

/// 用指定 Windows 代码页 `cp` 将 `bytes` 解码为 UTF-8 `String`。
///
/// 当 `strict` 为 `true` 时，遇到非法字节序列返回 `None`（若该代码页不支持 `MB_ERR_INVALID_CHARS` 则回退到非严格模式）。
pub fn decode(cp: u32, bytes: &[u8], strict: bool) -> Option<String> {
    if bytes.is_empty() {
        return Some(String::new());
    }
    if cp == 0 || cp == CP_UTF8 {
        return if strict {
            std::str::from_utf8(bytes).ok().map(str::to_owned)
        } else {
            Some(String::from_utf8_lossy(bytes).into_owned())
        };
    }
    let len = i32::try_from(bytes.len()).ok()?;
    let flags = if strict { MB_ERR_INVALID_CHARS } else { 0 };
    if let Some(decoded) = multi_byte_to_string(cp, flags, bytes, len) {
        return Some(decoded);
    }
    if strict {
        // SAFETY: `GetLastError` 仅读取本线程最近一次 Win32 调用错误码。
        #[allow(unsafe_code, reason = "检查代码页是否拒绝 MB_ERR_INVALID_CHARS")]
        let err = unsafe { GetLastError() };
        if err == ERROR_INVALID_FLAGS {
            return multi_byte_to_string(cp, 0, bytes, len);
        }
    }
    None
}

/// 尝试从 `bytes` 开头解出一个指定代码页 `cp` 的字符及其消耗的字节数（用于同一行内混杂 UTF-8 与 GBK 的场景）。
pub fn decode_prefix_char(cp: u32, bytes: &[u8]) -> Option<(char, usize)> {
    if bytes.is_empty() {
        return None;
    }
    if bytes[0] < 0x80 {
        return Some((char::from(bytes[0]), 1));
    }
    // DBCS 代码页（如 936 GBK、950 Big5、932 Shift-JIS、949 UHC）优先试 2 字节，再试 1 字节；GB18030（54936）另试 4 字节。
    let candidates: &[usize] = if cp == 54936 { &[4, 2, 1] } else { &[2, 1] };
    for &take in candidates {
        if bytes.len() < take {
            continue;
        }
        if let Some(text) = decode(cp, &bytes[..take], true) {
            let mut chars = text.chars();
            if let (Some(ch), None) = (chars.next(), chars.next())
                && ch != '\u{FFFD}'
            {
                return Some((ch, take));
            }
        }
    }
    None
}

fn multi_byte_to_string(cp: u32, flags: u32, bytes: &[u8], len: i32) -> Option<String> {
    // SAFETY: `bytes` 长度与 `len` 匹配，`lpwidecharstr` 为空且 `cchwidechar` 为 0 时仅查询所需 UTF-16 长度。
    #[allow(unsafe_code, reason = "调用 Win32 MultiByteToWideChar 计算缓冲区长度")]
    let needed = unsafe { MultiByteToWideChar(cp, flags, bytes.as_ptr(), len, ptr::null_mut(), 0) };
    if needed <= 0 {
        return None;
    }
    let mut wide = vec![0u16; needed as usize];
    // SAFETY: `wide` 已按查询到的 `needed` 分配足够空间，指针与长度一致。
    #[allow(unsafe_code, reason = "调用 Win32 MultiByteToWideChar 执行代码页转码")]
    let written =
        unsafe { MultiByteToWideChar(cp, flags, bytes.as_ptr(), len, wide.as_mut_ptr(), needed) };
    if written <= 0 {
        return None;
    }
    wide.truncate(written as usize);
    String::from_utf16(&wide).ok()
}
