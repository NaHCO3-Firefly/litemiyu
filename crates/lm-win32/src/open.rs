//! 调用 Win32 `ShellExecuteW` 打开网址、文件或目录。

use std::ptr;

use windows_sys::Win32::Foundation::HWND;
use windows_sys::Win32::UI::Shell::ShellExecuteW;
use windows_sys::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;

use crate::wide_null;

/// 用系统默认关联程序打开 `target`（网址、本地文件或目录）；调用成功返回 `true`。
pub fn shell_open(target: &str) -> bool {
    let verb = wide_null("open");
    let file = wide_null(target);
    // SAFETY: `verb` 与 `file` 均是以 `\0` 结尾的合法 UTF-16 字符串，其余指针均为空。
    #[allow(unsafe_code, reason = "调用 Win32 ShellExecuteW 打开目标")]
    let instance = unsafe {
        ShellExecuteW(
            ptr::null_mut() as HWND,
            verb.as_ptr(),
            file.as_ptr(),
            ptr::null(),
            ptr::null(),
            SW_SHOWNORMAL,
        )
    };
    // Win32 文档约定：返回值大于 32 表示成功。
    (instance as usize) > 32
}
