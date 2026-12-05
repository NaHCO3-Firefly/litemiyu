//! Windows 控制台 Ctrl+C / 关闭事件通知（供 `litemiyu ask` 使用）。

use std::sync::{Mutex, PoisonError, mpsc};

use windows_sys::Win32::System::Console::{
    CTRL_BREAK_EVENT, CTRL_C_EVENT, CTRL_CLOSE_EVENT, CTRL_LOGOFF_EVENT, CTRL_SHUTDOWN_EVENT,
    SetConsoleCtrlHandler,
};

static SENDER: Mutex<Option<mpsc::Sender<bool>>> = Mutex::new(None);

/// 注册全局控制台信号处理器，收到事件时向 `tx` 发送：
/// `Ctrl+C`/`Ctrl+Break` 发送 `false`，控制台关闭/注销/关机发送 `true`。
pub fn register(tx: mpsc::Sender<bool>) -> bool {
    let mut slot = SENDER.lock().unwrap_or_else(PoisonError::into_inner);
    let already = slot.is_some();
    *slot = Some(tx);
    drop(slot);
    if already {
        return true;
    }
    // SAFETY: `handler` 符合 Win32 `PHANDLER_ROUTINE` 调用约定且进程期内常驻。
    #[allow(unsafe_code, reason = "注册 Win32 SetConsoleCtrlHandler")]
    let ok = unsafe { SetConsoleCtrlHandler(Some(handler), 1) };
    ok != 0
}

#[allow(unsafe_code, reason = "Win32 SetConsoleCtrlHandler 回调函数")]
unsafe extern "system" fn handler(ctrl_type: u32) -> i32 {
    let term = match ctrl_type {
        x if x == CTRL_C_EVENT || x == CTRL_BREAK_EVENT => false,
        x if x == CTRL_CLOSE_EVENT || x == CTRL_LOGOFF_EVENT || x == CTRL_SHUTDOWN_EVENT => true,
        _ => return 0,
    };
    let tx = SENDER
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .clone();
    if let Some(tx) = tx {
        #[expect(clippy::let_underscore_must_use, reason = "接收端已退出时忽略发送结果")]
        let _ = tx.send(term);
        return 1;
    }
    0
}
