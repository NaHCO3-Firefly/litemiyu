//! 在这个终端里用编辑器写字（Miyu 终端 `editor.rs`）：`Ctrl+G` 写输入框，配置界面里改提示词（`prompt.md`）。用哪个编辑器、
//! 怎么跑；让出、收回屏幕在 `main.rs`。

use std::io;
use std::path::{Path, PathBuf};
use std::process::Command;

/// 用哪个编辑器：`$VISUAL`，没有的用 `$EDITOR`，都没有、都是空的 Unix 用 `vi`、Windows 用 `notepad`。
pub fn command(var: impl Fn(&str) -> Option<String>) -> String {
    ["VISUAL", "EDITOR"]
        .into_iter()
        .filter_map(var)
        .map(|v| v.trim().to_string())
        .find(|v| !v.is_empty())
        .unwrap_or_else(|| {
            if cfg!(windows) {
                "notepad".to_string()
            } else {
                "vi".to_string()
            }
        })
}

/// 用 `editor` 打开 `file`，等它退出。`editor` 可以带参数（`code --wait`），照 shell 的样子拆。
///
/// # Errors
///
/// 起不来编辑器或 `sh`。
#[cfg(unix)]
pub fn run(editor: &str, file: &Path) -> io::Result<()> {
    Command::new("sh")
        .env_remove(crate::rescue::API_KEY)
        .arg("-c")
        .arg(format!("{editor} \"$1\""))
        .arg("sakana-edit")
        .arg(file)
        .status()
        .map(|_| ())
}

/// Windows 下用 `editor` 打开 `file` 并等待退出；支持带引号的可执行路径和附加参数。
///
/// # Errors
///
/// 命令为空或起不来编辑器。
#[cfg(not(unix))]
pub fn run(editor: &str, file: &Path) -> io::Result<()> {
    let parts = split_args(editor);
    let Some((prog, args)) = parts.split_first() else {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "empty editor command",
        ));
    };
    let direct = Command::new(prog)
        .env_remove(crate::rescue::API_KEY)
        .args(args)
        .arg(file)
        .status();
    match direct {
        Ok(_) => Ok(()),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Command::new("cmd")
            .env_remove(crate::rescue::API_KEY)
            .arg("/C")
            .arg(prog)
            .args(args)
            .arg(file)
            .status()
            .map(|_| ()),
        Err(err) => Err(err),
    }
}

#[cfg(not(unix))]
fn split_args(command: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut quote: Option<char> = None;
    let mut active = false;
    for ch in command.chars() {
        match quote {
            Some(q) if ch == q => quote = None,
            Some(_) => cur.push(ch),
            None if ch == '"' || ch == '\'' => {
                quote = Some(ch);
                active = true;
            }
            None if ch.is_whitespace() => {
                if active || !cur.is_empty() {
                    out.push(std::mem::take(&mut cur));
                }
                active = false;
            }
            None => {
                cur.push(ch);
                active = true;
            }
        }
    }
    if active || !cur.is_empty() {
        out.push(cur);
    }
    out
}

/// 主循环要让出终端去开的编辑器：用哪个、开哪个文件、开完以后做什么。
#[derive(Debug)]
pub struct Edit {
    /// 编辑器的命令。
    pub editor: String,
    /// 开的文件。
    pub file: PathBuf,
    /// 编辑器退出以后。
    pub then: Then,
}

/// 编辑器退出以后做什么。
#[derive(Debug)]
pub enum Then {
    /// 读回来放进输入框（`Ctrl+G`），临时文件删掉：写之前输入框里的样子（块照它接回去）。
    Compose(crate::input::Draft),
    /// 改的是提示词（配置界面）：新开的会话照它（设计第五节第 15 条），配置界面的状态行说一句。
    Prompt,
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;

    use super::command;

    #[test]
    fn visual_comes_before_editor_and_blanks_do_not_count() {
        let env = |pairs: &[(&str, &str)]| {
            let map: HashMap<String, String> = pairs
                .iter()
                .map(|(k, v)| (k.to_string(), v.to_string()))
                .collect();
            move |name: &str| map.get(name).cloned()
        };
        assert_eq!(command(env(&[("EDITOR", "vim")])), "vim");
        let both = env(&[("VISUAL", "nvim"), ("EDITOR", "vim")]);
        assert_eq!(command(both), "nvim");
        assert_eq!(command(env(&[("VISUAL", "  "), ("EDITOR", "vim")])), "vim");
        let expected = if cfg!(windows) { "notepad" } else { "vi" };
        assert_eq!(command(env(&[])), expected, "都没有的用系统默认编辑器");
    }
}
