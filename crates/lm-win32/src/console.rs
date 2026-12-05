//! Windows 控制台 UTF-8 代码页保护与无轮询等待唤醒。

use std::io;
use std::ptr;
use std::time::Duration;

use windows_sys::Win32::Foundation::{
    CloseHandle, HANDLE, INVALID_HANDLE_VALUE, WAIT_FAILED, WAIT_OBJECT_0, WAIT_TIMEOUT,
};
use windows_sys::Win32::Storage::FileSystem::{FILE_TYPE_CHAR, GetFileType};
use windows_sys::Win32::System::Console::{
    GetConsoleCP, GetConsoleMode, GetConsoleOutputCP, GetNumberOfConsoleInputEvents, GetStdHandle,
    STD_INPUT_HANDLE, SetConsoleCP, SetConsoleOutputCP,
};
use windows_sys::Win32::System::Threading::{
    CreateEventW, INFINITE, SetEvent, WaitForMultipleObjects,
};

use crate::codepage::CP_UTF8;

/// 全屏期间把控制台输入/输出代码页暂设为 UTF-8（65001），退出或崩溃还原时恢复原代码页。
pub struct ConsoleUtf8Guard {
    prev_out: u32,
    prev_in: u32,
}

impl ConsoleUtf8Guard {
    /// 进入 UTF-8 控制台模式；原代码页非 0 且非 65001 时才会切换并在 `Drop` 时恢复。
    pub fn enter() -> Self {
        // SAFETY: 仅读取并设置当前进程所连控制台的代码页，不涉及外部指针。
        #[allow(unsafe_code, reason = "保存并切换 Windows 控制台代码页为 UTF-8")]
        unsafe {
            let prev_out = GetConsoleOutputCP();
            let prev_in = GetConsoleCP();
            if prev_out != 0 && prev_out != CP_UTF8 {
                let _ = SetConsoleOutputCP(CP_UTF8);
            }
            if prev_in != 0 && prev_in != CP_UTF8 {
                let _ = SetConsoleCP(CP_UTF8);
            }
            Self { prev_out, prev_in }
        }
    }
}

impl Drop for ConsoleUtf8Guard {
    fn drop(&mut self) {
        // SAFETY: 恢复进入全屏前记录的控制台代码页。
        #[allow(unsafe_code, reason = "退出全屏时恢复原 Windows 控制台代码页")]
        unsafe {
            if self.prev_out != 0 && self.prev_out != CP_UTF8 {
                let _ = SetConsoleOutputCP(self.prev_out);
            }
            if self.prev_in != 0 && self.prev_in != CP_UTF8 {
                let _ = SetConsoleCP(self.prev_in);
            }
        }
    }
}

/// 等待唤醒原因。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WaitResult {
    /// 标准输入句柄有事件到达。
    Terminal,
    /// 主线程通过 [`ConsoleWake::wake`] 敲门叫醒。
    Door,
    /// 等到了超时时间。
    Timeout,
}

/// 基于 Win32 内核事件对象的控制台等待/叫醒器：空闲时不唤醒，收到输入或叫醒信号时立即返回。
pub struct ConsoleWake {
    event: HANDLE,
}

// SAFETY: `event` 是 `CreateEventW` 创建的 Win32 内核事件对象句柄，`SetEvent`/`WaitForMultipleObjects`
// 在多线程间调用是线程安全的，且仅在 `Drop` 时由唯一拥有者调用一次 `CloseHandle`。
#[allow(unsafe_code, reason = "Win32 内核 Event 句柄可安全跨线程发送与共享")]
unsafe impl Send for ConsoleWake {}
// SAFETY: 同上。
#[allow(unsafe_code, reason = "Win32 内核 Event 句柄可安全跨线程发送与共享")]
unsafe impl Sync for ConsoleWake {}

impl ConsoleWake {
    /// 创建一个自动重置的 Win32 事件对象。
    ///
    /// # Errors
    ///
    /// 系统无法创建事件对象。
    pub fn new() -> io::Result<Self> {
        // SAFETY: 所有指针参数为空，创建匿名自动重置未触发事件。
        #[allow(unsafe_code, reason = "调用 Win32 CreateEventW")]
        let event = unsafe { CreateEventW(ptr::null(), 0, 0, ptr::null()) };
        if event.is_null() {
            return Err(io::Error::last_os_error());
        }
        Ok(Self { event })
    }

    /// 叫醒正在等待的读按键线程。
    pub fn wake(&self) {
        // SAFETY: `self.event` 在 `self` 存活期间始终有效。
        #[allow(unsafe_code, reason = "调用 Win32 SetEvent 唤醒等待线程")]
        unsafe {
            let _ = SetEvent(self.event);
        }
    }

    /// 阻塞等待标准输入（控制台句柄）或 [`Self::wake`] 触发，最多等待 `limit`。
    ///
    /// # Errors
    ///
    /// 标准输入无效、已挂断，或等待失败。
    pub fn wait(&self, limit: Option<Duration>) -> io::Result<WaitResult> {
        let stdin = stdin_console_handle()?;
        let handles = [stdin, self.event];
        let millis = limit.map_or(INFINITE, |d| {
            u32::try_from(d.as_millis()).unwrap_or(u32::MAX - 1)
        });
        // SAFETY: `handles` 包含两个有效句柄，长度为 2，`bWaitAll` 为 0（任一就绪即返回）。
        #[allow(
            unsafe_code,
            reason = "调用 Win32 WaitForMultipleObjects 同时等待控制台输入与唤醒事件"
        )]
        let rc = unsafe { WaitForMultipleObjects(2, handles.as_ptr(), 0, millis) };
        match rc {
            x if x == WAIT_OBJECT_0 => Ok(WaitResult::Terminal),
            x if x == WAIT_OBJECT_0 + 1 => Ok(WaitResult::Door),
            x if x == WAIT_TIMEOUT => Ok(WaitResult::Timeout),
            x if x == WAIT_FAILED => Err(io::Error::last_os_error()),
            _ => Err(io::Error::new(
                io::ErrorKind::BrokenPipe,
                "terminal wait ended unexpectedly",
            )),
        }
    }
}

impl Drop for ConsoleWake {
    fn drop(&mut self) {
        // SAFETY: `self.event` 由 `CreateEventW` 创建，仅在此处关闭一次。
        #[allow(unsafe_code, reason = "关闭 Win32 Event 句柄")]
        unsafe {
            let _ = CloseHandle(self.event);
        }
    }
}

/// 标准输入当前还有多少未读的控制台输入记录；若不是控制台句柄则返回 `None`。
pub fn pending_console_events() -> Option<u32> {
    let stdin = stdin_console_handle().ok()?;
    let mut count = 0u32;
    // SAFETY: `stdin` 为有效控制台输入句柄，`count` 为有效可写指针。
    #[allow(unsafe_code, reason = "查询 Win32 控制台缓冲区剩余事件数")]
    let ok = unsafe { GetNumberOfConsoleInputEvents(stdin, &mut count) };
    (ok != 0).then_some(count)
}

/// 检查标准输入控制台是否仍然可用（未挂断/未失效）。
pub fn console_hung() -> bool {
    let Ok(stdin) = stdin_console_handle() else {
        return true;
    };
    let mut mode = 0u32;
    // SAFETY: `stdin` 为 `GetStdHandle` 返回的字符设备句柄，`mode` 为有效输出指针。
    #[allow(
        unsafe_code,
        reason = "调用 Win32 GetConsoleMode 检查控制台句柄是否失效"
    )]
    let ok = unsafe { GetConsoleMode(stdin, &mut mode) };
    ok == 0
}

fn stdin_console_handle() -> io::Result<HANDLE> {
    // SAFETY: `GetStdHandle(STD_INPUT_HANDLE)` 无指针参数，返回值不归调用方关闭。
    #[allow(unsafe_code, reason = "获取标准输入句柄")]
    let handle = unsafe { GetStdHandle(STD_INPUT_HANDLE) };
    if handle.is_null() || handle == INVALID_HANDLE_VALUE {
        return Err(io::Error::new(
            io::ErrorKind::BrokenPipe,
            "terminal hung up",
        ));
    }
    // SAFETY: `handle` 非空且有效。
    #[allow(unsafe_code, reason = "检查标准输入句柄类型")]
    let kind = unsafe { GetFileType(handle) };
    if kind != FILE_TYPE_CHAR {
        return Err(io::Error::new(
            io::ErrorKind::BrokenPipe,
            "stdin is not a console",
        ));
    }
    Ok(handle)
}
