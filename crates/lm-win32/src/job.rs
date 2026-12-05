//! Win32 作业对象（Job Object）与进程存活查询：替代 Unix 进程组与看门狗，确保主程序退出或崩溃时整棵子进程树一同结束。

use std::io;
use std::mem::{size_of, zeroed};
use std::os::windows::io::AsRawHandle;
use std::process::Child;
use std::ptr;

use windows_sys::Win32::Foundation::{
    CloseHandle, ERROR_ACCESS_DENIED, GetLastError, HANDLE, STILL_ACTIVE,
};
use windows_sys::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectExtendedLimitInformation,
    SetInformationJobObject, TerminateJobObject,
};
use windows_sys::Win32::System::Threading::{
    GetExitCodeProcess, OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION, PROCESS_SET_QUOTA,
    PROCESS_TERMINATE,
};

/// 绑定了 `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` 的 Win32 作业对象。
///
/// 主动调用 [`Job::terminate`] 或丢弃（包含主进程崩溃）时，内核自动结束作业内全部进程。
#[derive(Debug)]
pub struct Job {
    handle: HANDLE,
}

// SAFETY: Win32 Job Object 内核句柄可在线程间安全传递与共享，终止和关闭操作由内核同步，且仅在 `Drop` 时关闭一次。
#[allow(unsafe_code, reason = "Win32 Job Object 句柄线程安全")]
unsafe impl Send for Job {}
// SAFETY: 同上。
#[allow(unsafe_code, reason = "Win32 Job Object 句柄线程安全")]
unsafe impl Sync for Job {}

impl Job {
    /// 创建一个新的作业对象并启用「关闭句柄即杀死全部关联进程」。
    ///
    /// # Errors
    ///
    /// 无法创建或配置 Win32 Job Object。
    pub fn new() -> io::Result<Self> {
        // SAFETY: 匿名作业对象，无外部字符串或安全属性指针。
        #[allow(unsafe_code, reason = "调用 Win32 CreateJobObjectW")]
        let handle = unsafe { CreateJobObjectW(ptr::null(), ptr::null()) };
        if handle.is_null() {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: `JOBOBJECT_EXTENDED_LIMIT_INFORMATION` 为纯 POD C 结构体，零初始化合法。
        #[allow(unsafe_code, reason = "零初始化 JOBOBJECT_EXTENDED_LIMIT_INFORMATION")]
        let mut info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = unsafe { zeroed() };
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        let size = u32::try_from(size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>())
            .map_err(|_| io::Error::other("job info size overflow"))?;
        // SAFETY: `handle` 为刚创建的作业对象，`info` 指针与长度匹配 `JobObjectExtendedLimitInformation`。
        #[allow(unsafe_code, reason = "设置 JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE")]
        let ok = unsafe {
            SetInformationJobObject(
                handle,
                JobObjectExtendedLimitInformation,
                (&raw const info).cast(),
                size,
            )
        };
        if ok == 0 {
            let err = io::Error::last_os_error();
            // SAFETY: 创建成功但设置失败时关闭句柄防止泄漏。
            #[allow(unsafe_code, reason = "清理失败的 Job Object 句柄")]
            unsafe {
                let _ = CloseHandle(handle);
            }
            return Err(err);
        }
        Ok(Self { handle })
    }

    /// 把正在运行的子进程 `child` 加入此作业对象。
    ///
    /// # Errors
    ///
    /// 内核拒绝关联（例如父作业限制或进程已退出）。
    pub fn assign(&self, child: &Child) -> io::Result<()> {
        let process = child.as_raw_handle() as HANDLE;
        // SAFETY: `self.handle` 与 `child` 持有的进程句柄在调用期间均有效。
        #[allow(unsafe_code, reason = "将子进程加入 Win32 Job Object")]
        let ok = unsafe { AssignProcessToJobObject(self.handle, process) };
        if ok == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    /// 按进程号打开句柄并将进程加入此作业对象（用于 `tokio::process::Child` 等未直接暴露 `AsRawHandle` 的场景）。
    ///
    /// # Errors
    ///
    /// 无法打开进程句柄，或内核拒绝将该进程关联到作业对象。
    pub fn assign_pid(&self, pid: u32) -> io::Result<()> {
        if pid == 0 {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "zero pid"));
        }
        // SAFETY: 按 `AssignProcessToJobObject` 所需权限打开指定 PID 的进程句柄。
        #[allow(
            unsafe_code,
            reason = "调用 Win32 OpenProcess 打开目标进程以加入作业对象"
        )]
        let process = unsafe { OpenProcess(PROCESS_SET_QUOTA | PROCESS_TERMINATE, 0, pid) };
        if process.is_null() {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: `self.handle` 与刚打开的 `process` 句柄均有效，使用后立即关闭 `process` 句柄。
        #[allow(unsafe_code, reason = "将进程加入 Job Object 并释放临时句柄")]
        let res = unsafe {
            let ok = AssignProcessToJobObject(self.handle, process);
            let err = if ok == 0 {
                Some(io::Error::last_os_error())
            } else {
                None
            };
            let _ = CloseHandle(process);
            err
        };
        match res {
            Some(err) => Err(err),
            None => Ok(()),
        }
    }

    /// 立即终止该作业内的所有进程（含子进程派生出的全部后代进程）。
    pub fn terminate(&self) {
        // SAFETY: `self.handle` 在 `self` 存活期间有效。
        #[allow(unsafe_code, reason = "调用 Win32 TerminateJobObject 结束整棵子进程树")]
        unsafe {
            let _ = TerminateJobObject(self.handle, 1);
        }
    }
}

impl Drop for Job {
    fn drop(&mut self) {
        // SAFETY: `self.handle` 为 `CreateJobObjectW` 创建的有效句柄，仅在此关闭一次。
        #[allow(
            unsafe_code,
            reason = "关闭 Job Object 句柄（同时触发 KILL_ON_JOB_CLOSE）"
        )]
        unsafe {
            let _ = CloseHandle(self.handle);
        }
    }
}

/// 查询指定进程号 `pid` 是否仍在运行（无权打开时视为仍在运行，匹配 Unix `EPERM` 语义）。
pub fn process_alive(pid: u32) -> bool {
    if pid == 0 {
        return false;
    }
    // SAFETY: 按 `PROCESS_QUERY_LIMITED_INFORMATION` 打开句柄以查询退出码。
    #[allow(unsafe_code, reason = "调用 Win32 OpenProcess 检查进程存活状态")]
    let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
    if handle.is_null() {
        // SAFETY: 读取刚才 `OpenProcess` 的错误码。
        #[allow(unsafe_code, reason = "检查是否因权限不足导致无法打开进程")]
        let err = unsafe { GetLastError() };
        return err == ERROR_ACCESS_DENIED;
    }
    let mut code = 0u32;
    // SAFETY: `handle` 非空且有效，`code` 为有效可写指针。
    #[allow(unsafe_code, reason = "调用 Win32 GetExitCodeProcess 与 CloseHandle")]
    let alive = unsafe {
        let ok = GetExitCodeProcess(handle, &mut code);
        let _ = CloseHandle(handle);
        ok != 0 && code == STILL_ACTIVE as u32
    };
    alive
}
