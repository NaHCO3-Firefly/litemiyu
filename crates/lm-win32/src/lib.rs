//! Windows 平台系统接口的安全封装；非 Windows 目标上为空 crate，供工作区统一检查与测试。

#[cfg(target_os = "windows")]
pub mod clipboard;
#[cfg(target_os = "windows")]
pub mod codepage;
#[cfg(target_os = "windows")]
pub mod console;
#[cfg(target_os = "windows")]
pub mod ctrl_c;
#[cfg(target_os = "windows")]
pub mod job;
#[cfg(target_os = "windows")]
pub mod open;
#[cfg(target_os = "windows")]
pub mod tz;

/// 把 `text` 编成带结尾 `\0` 的 UTF-16，供宽字符 Win32 API 使用。
#[cfg(target_os = "windows")]
pub(crate) fn wide_null(text: &str) -> Vec<u16> {
    text.encode_utf16().chain(std::iter::once(0)).collect()
}
