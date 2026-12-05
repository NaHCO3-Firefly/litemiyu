//! 读取 Windows 本地时区偏移及夏令时规则，供 `lm-engine::zone` 构造本地 `TimeZone`。

use std::mem::MaybeUninit;

use windows_sys::Win32::Foundation::SYSTEMTIME;
use windows_sys::Win32::System::Time::{
    GetTimeZoneInformation, TIME_ZONE_ID_INVALID, TIME_ZONE_INFORMATION,
};

const TIME_ZONE_ID_DAYLIGHT: u32 = 2;

/// 从 Win32 获取的本地时区信息：支持按 POSIX TZ 规则构造（含夏令时），或仅固定分钟偏移。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LocalTz {
    /// 完整的 POSIX TZ 字符串（如 `"PST8PDT,M3.2.0/2,M11.1.0/2"`）。
    Posix(String),
    /// 固定 UTC 偏移秒数（如东八区为 `+28800`）。
    FixedSeconds(i32),
}

/// 读取当前 Windows 系统的本地时区规则；失败时返回 `None`（由调用方回退 UTC）。
pub fn local_tz() -> Option<LocalTz> {
    let mut info = MaybeUninit::<TIME_ZONE_INFORMATION>::uninit();
    // SAFETY: `info` 指向有效的未初始化 `TIME_ZONE_INFORMATION`，失败分支在下面立刻返回。
    #[allow(unsafe_code, reason = "调用 Win32 GetTimeZoneInformation 读取系统时区")]
    let state = unsafe { GetTimeZoneInformation(info.as_mut_ptr()) };
    if state == TIME_ZONE_ID_INVALID {
        return None;
    }
    // SAFETY: `GetTimeZoneInformation` 返回非 `TIME_ZONE_ID_INVALID`，`info` 已完整初始化。
    #[allow(unsafe_code, reason = "读取已初始化的 TIME_ZONE_INFORMATION")]
    let info = unsafe { info.assume_init() };
    let std_bias = info.Bias.saturating_add(info.StandardBias);
    let dst_bias = info.Bias.saturating_add(info.DaylightBias);
    if info.StandardDate.wMonth != 0
        && info.DaylightDate.wMonth != 0
        && info.StandardDate.wYear == 0
        && info.DaylightDate.wYear == 0
        && let (Some(dst_rule), Some(std_rule)) =
            (rule(&info.DaylightDate), rule(&info.StandardDate))
    {
        return Some(LocalTz::Posix(format!(
            "STD{}DST{},{dst_rule},{std_rule}",
            posix_offset(std_bias),
            posix_offset(dst_bias),
        )));
    }
    let active_bias = if state == TIME_ZONE_ID_DAYLIGHT {
        dst_bias
    } else {
        std_bias
    };
    Some(LocalTz::FixedSeconds(active_bias.saturating_mul(-60)))
}

fn posix_offset(bias_minutes: i32) -> String {
    let sign = if bias_minutes < 0 { "-" } else { "" };
    let abs = bias_minutes.unsigned_abs();
    let hours = abs / 60;
    let mins = abs % 60;
    if mins == 0 {
        format!("{sign}{hours}")
    } else {
        format!("{sign}{hours}:{mins:02}")
    }
}

fn rule(st: &SYSTEMTIME) -> Option<String> {
    if !(1..=12).contains(&st.wMonth)
        || !(1..=5).contains(&st.wDay)
        || st.wDayOfWeek > 6
        || st.wHour > 23
        || st.wMinute > 59
        || st.wSecond > 59
    {
        return None;
    }
    Some(format!(
        "M{}.{}.{}/{}:{:02}:{:02}",
        st.wMonth, st.wDay, st.wDayOfWeek, st.wHour, st.wMinute, st.wSecond
    ))
}
