//! `litemiyu ask`：不进全屏，说一句就回（照 Miyu `cli/ask.md`）。读参数、凑话（`input.rs`）、
//! 找会话（`sessions.rs`）、看有没有能用的模型，交给 `drive.rs` 跑；三种输出在 `text.rs`、`out.rs`。

mod drive;
mod ending;
mod follow;
mod input;
mod out;
mod remote;
pub mod sessions;
mod steps;
mod text;
mod wash;

use std::process::ExitCode;

use ending::Ending;
use out::Output;

use super::misuse;
use super::parse::{self, Misuse, Parsed};
use super::spec::{Cmd, Opt};
use super::words::Words;

/// 表里的这一条。
pub const CMD: Cmd = Cmd {
    name: "ask",
    usage: "u.ask",
    summary: "s.ask",
    about: "a.ask",
    extra: "x.ask",
    opts: &[
        Opt::flag("continue", Some('c'), "o.ask.continue"),
        Opt::value("session", Some('s'), "v.id", "o.ask.session"),
        Opt::value("cd", Some('C'), "v.dir", "o.ask.cd"),
        Opt::value("format", None, "v.format3", "o.ask.format"),
        Opt::value("preset", None, "v.preset", "o.ask.preset"),
        Opt::flag("bare", None, "o.ask.bare"),
        Opt::flag("yes", None, "o.ask.yes"),
        Opt::value("timeout", None, "v.time", "o.ask.timeout"),
        Opt::value("max-steps", None, "v.n", "o.ask.max_steps"),
        Opt::flag("rescue", None, "o.ask.rescue"),
        Opt::value("base-url", None, "v.url", "o.root.base_url"),
        Opt::value("model", None, "v.name", "o.ask.model"),
        Opt::value("file", None, "v.file", "o.ask.file"),
        Opt::value("api", None, "v.api", "o.root.api"),
    ],
    subs: &[],
    run: Some(ask),
};

/// 三种输出。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Format {
    Text,
    Json,
    Jsonl,
}

/// 办 `litemiyu ask`。
fn ask(parsed: Parsed, words: &Words) -> ExitCode {
    let format = match parsed.value("format") {
        None | Some("text") => Format::Text,
        Some("json") => Format::Json,
        Some("jsonl") => Format::Jsonl,
        Some(other) => {
            let bad = Misuse::BadValue("format", other.to_string(), vec!["text", "json", "jsonl"]);
            return early_misuse(Format::Text, words, &bad);
        }
    };
    let mut output: Box<dyn Output + '_> = match format {
        Format::Text => Box::new(text::Text::new(words)),
        Format::Json => Box::new(out::Json::new(words)),
        Format::Jsonl => Box::new(out::Jsonl::new(words)),
    };
    let plan = match plan(&parsed, words) {
        Ok(plan) => plan,
        Err(Early::Misuse(bad)) => return early_misuse(format, words, &bad),
        Err(Early::Ended(ending)) => {
            output.finish(&ending, &follow::Follow::new(words.code()), None);
            return ExitCode::from(ending.exit);
        }
    };
    let ending = match plan.elsewhere {
        true => remote::drive(plan, words, output.as_mut()),
        false => drive::drive(plan, words, output.as_mut()),
    };
    ExitCode::from(ending.exit)
}

/// 开好会话以前就办不下去的。
enum Early {
    /// 参数不对。
    Misuse(Misuse),
    /// 别的：话已经说过了。
    Ended(Ending),
}

/// 参数不对：照 Miyu 说话（退出码 2）；`json`、`jsonl` 另在标准输出上印收尾的那一行。
fn early_misuse(format: Format, words: &Words, bad: &Misuse) -> ExitCode {
    let code = misuse::tell(words, "sakana ask", bad);
    if format != Format::Text {
        let ending = Ending::early(misuse::USAGE, "usage");
        let follow = follow::Follow::new(words.code());
        match format {
            Format::Json => out::Json::new(words).finish(&ending, &follow, None),
            _ => out::Jsonl::new(words).finish(&ending, &follow, None),
        }
    }
    code
}

/// 读参数、凑话、找会话、看模型，排成 [`drive::Plan`]。
fn plan(parsed: &Parsed, words: &Words) -> Result<drive::Plan, Early> {
    parse::exclusive(parsed, &[&["session", "continue"]]).map_err(Early::Misuse)?;
    parse::only_new(parsed, &["cd", "bare", "preset", "rescue"]).map_err(Early::Misuse)?;
    // 用哪个预设（同全屏的 `--preset`、`--bare`）。
    let preset = super::preset(parsed).map_err(Early::Misuse)?;
    for rescue_only in ["base-url", "api"] {
        if parsed.has(rescue_only) && !parsed.has("rescue") {
            return Err(Early::Misuse(Misuse::Needs(rescue_only, "rescue")));
        }
    }
    let timeout = match parsed.value("timeout") {
        Some(text) => Some(parse::duration(text).ok_or_else(|| {
            Early::Misuse(Misuse::Invalid(
                "timeout",
                text.to_string(),
                "hint.duration",
            ))
        })?),
        None => None,
    };
    let max_steps = match parsed.value("max-steps") {
        Some(text) => Some(parse::positive(text).ok_or_else(|| {
            Early::Misuse(Misuse::Invalid(
                "max-steps",
                text.to_string(),
                "hint.positive",
            ))
        })?),
        None => None,
    };
    // `--file`：相对的照敲命令时的目录接成绝对的（不跟着 `-C` 换，同 Miyu），不在的说清；路径照全屏 `@` 选文件的写法接在话后面。
    let files = files(parsed, words)?;
    if let Some(dir) = parsed.value("cd") {
        let path = std::path::Path::new(dir);
        if !path.is_dir() || std::env::set_current_dir(path).is_err() {
            let bad = Misuse::Invalid("cd", dir.to_string(), "hint.dir");
            return Err(Early::Misuse(bad));
        }
    }
    let message = input::message(&parsed.words).map_err(|why| match why {
        NoMessage::Missing => Early::Misuse(Misuse::Missing("sakana ask".to_string())),
        NoMessage::NotUtf8 => early(words, misuse::USAGE, "usage", words.get("stdin_not_utf8")),
        NoMessage::TooLong => early(words, misuse::USAGE, "usage", words.get("too_long")),
        NoMessage::Unreadable(why) => early(
            words,
            1,
            "failed",
            &words.say("stdin_unreadable", &[("reason", &words.why(&why))]),
        ),
    })?;
    let mut message = message;
    for file in &files {
        message.push(' ');
        message.push_str(&crate::input::quoted(file));
    }
    // `--model`：应急模式的是应急的模型名；平常的照配置查过，开好会话先换成它（同 Miyu `ask --model`）。
    let (rescue, model) = match parsed.has("rescue") {
        true => (Some(rescued(parsed, words)?), None),
        false => (None, ready(words, parsed.value("model"))?),
    };
    let (session, elsewhere) = match (parsed.value("session"), parsed.has("continue")) {
        (None, false) => (None, false),
        (id, _) => {
            let (id, open) = sessions::pick_even_open(words, id)
                .map_err(|not| early(words, 1, not.reason, &not.message))?;
            (Some(id), open)
        }
    };
    Ok(drive::Plan {
        elsewhere,
        session,
        message,
        yes: parsed.has("yes"),
        preset,
        rescue,
        timeout,
        max_steps,
        model,
    })
}

/// `--file` 写的几个文件：接成绝对路径，照写的先后、不去重；不在的、不是文件的说清，退出码 1，不开会话。
fn files(parsed: &Parsed, words: &Words) -> Result<Vec<std::path::PathBuf>, Early> {
    let here = std::env::current_dir().unwrap_or_default();
    let mut files = Vec::new();
    for written in parsed.values("file") {
        let path = here.join(written);
        if !path.is_file() {
            return Err(early(
                words,
                1,
                "failed",
                &words.say("no_file", &[("path", written)]),
            ));
        }
        files.push(path);
    }
    Ok(files)
}

/// 说一句错，交回收尾。
fn early(words: &Words, exit: u8, reason: &str, message: &str) -> Early {
    words.error(message, None);
    Early::Ended(Ending::early(exit, reason))
}

/// 应急模式：照命令行、环境变量备好（同 `litemiyu --rescue`）；没有能用的模型的退出码 5。
fn rescued(parsed: &Parsed, words: &Words) -> Result<crate::rescue::Prepared, Early> {
    let value = |long| parsed.value(long).map(str::to_string);
    let args = crate::rescue::Args::given(true, value("base-url"), value("model"), value("api"));
    crate::rescue::prepare(&args, |name| std::env::var(name).ok()).map_err(|why| match why {
        crate::rescue::NotReady::Missing(names, _) => {
            let missing = names.join(", ");
            early(
                words,
                5,
                "no_model",
                &words.say("rescue_missing", &[("missing", &missing)]),
            )
        }
        crate::rescue::NotReady::Bad(name) => early(
            words,
            misuse::USAGE,
            "usage",
            &words.say("rescue_bad", &[("name", name)]),
        ),
    })
}

/// 有没有能用的模型（Miyu `ask` 说话之前先看 `models.chat`）：配置读不了的退出码 1，没配模型的 5；写了 `--model` 的照配置查
/// （`lm_kernel::models::reference::record`），查不过的退出码 1，交回记下的写法。
fn ready(words: &Words, model: Option<&str>) -> Result<Option<String>, Early> {
    match checked(words, model, true) {
        Ok(recorded) => Ok(recorded),
        Err(Unready::Early(early)) => Err(early),
        Err(Unready::Lacking(_)) => Err(no_model(words, None)),
    }
}

/// 没有能用的模型时缺的是什么。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Lacking {
    /// 一家供应商都没有（自动导入也没有导到）。
    Providers,
    /// 有供应商，没有选主对话的模型（从 Miyu 导进来的主对话模型指到池的就是这样）。
    Chat,
}

/// [`checked`] 没过：已经说过了的（照它的退出码走），或者缺模型、还没说（怎么说由调的一方定）。
enum Unready {
    Early(Early),
    #[cfg_attr(
        not(unix),
        allow(dead_code, reason = "非 Unix 没有 shellhook，不区分 Providers/Chat")
    )]
    Lacking(Lacking),
}

/// 说一句「没有可用的模型」，交回退出码 5 的那个了结。`hint` 是另写的建议（没有的照 `litemiyu config`）。
fn no_model(words: &Words, hint: Option<&str>) -> Early {
    let hint = hint.unwrap_or_else(|| words.get("no_model.hint"));
    words.error(words.get("no_model"), Some(hint));
    Early::Ended(Ending::early(5, "no_model"))
}

/// 读配置看有没有能用的模型（[`ready`] 的底子）。`import` 是没有主对话的模型时要不要先试一次从 Miyu 自动导入（项目
/// 主人 2026-11-23 定：一家都没配、电脑上有 Miyu 的配置时不问，直接导，`lm_engine::providers::import::auto`）：导了的在
/// 标准错误上说一声导了哪几家，再照导完的配置看。只检查的（`shellhook doctor`）不导。
fn checked(words: &Words, model: Option<&str>, import: bool) -> Result<Option<String>, Unready> {
    use lm_engine::store::paths::{Env, Paths};
    let var = |name: &str| std::env::var(name).ok();
    let paths = Paths::locate(&Env::current()).map_err(|error| {
        Unready::Early(early(words, 1, "failed", &words.why(&error.to_string())))
    })?;
    let load = || {
        lm_engine::configured::load(&paths, var)
            .map(|loaded| loaded.resolved.values())
            .map_err(|error| {
                let reason = words.why(&error.to_string());
                let message = words.say("config_unreadable", &[("reason", &reason)]);
                Unready::Early(early(words, 1, "failed", &message))
            })
    };
    let values = load()?;
    if let Some(model) = model {
        return lm_kernel::models::reference::record(&values, model)
            .map(Some)
            .map_err(|why| {
                let message = words.say("unknown_model", &[("model", model), ("reason", &why.0)]);
                Unready::Early(early(words, 1, "unknown_model", &message))
            });
    }
    if lm_kernel::models::provider::chat(&values).is_some() {
        return Ok(None);
    }
    let service = lm_engine::settings::Settings::new(paths.clone(), var);
    if import {
        match lm_engine::providers::import::auto(&service, &var) {
            Ok(Some(plan)) => {
                let names = plan.import.join(words.get("comma"));
                let count = plan.import.len().to_string();
                let said = words.say("miyu_imported", &[("n", &count), ("names", &names)]);
                words.error(&said, None);
                if lm_kernel::models::provider::chat(&load()?).is_some() {
                    return Ok(None);
                }
                return Err(Unready::Lacking(Lacking::Chat));
            }
            Ok(None) => {}
            // 导不了（LiteMiyu 自己的配置、密钥写不进）：说一声，照没有模型往下走。
            Err(error) => {
                let reason = words.why(&error.to_string());
                words.warn(
                    &words.say("miyu_import_failed", &[("reason", &reason)]),
                    None,
                );
            }
        }
    }
    let none = service
        .read()
        .map(|read| lm_engine::providers::configured(&read.written).is_empty())
        .unwrap_or(true);
    Err(Unready::Lacking(match none {
        true => Lacking::Providers,
        false => Lacking::Chat,
    }))
}

pub use follow::Turn;

// shell 集成的 `say` 借用的几样（`cli/shellhook/`）：读那句话、看有没有能用的模型。
#[cfg(not(unix))]
use input::NoMessage;
#[cfg(unix)]
pub(super) use input::{NoMessage, message};
// `litemiyu acp` 借用的记账的那一套（`cli/acp/`）。
pub(super) use follow::{Failure, Follow, Out, Sink};
pub(super) use steps::Step;

/// 配置里默认的聊天模型（`models.chat`）：`litemiyu acp` 报给编辑器「现在用的是哪个模型」时的起点（会话自己换过的照
/// 它推来的）。读不了配置、没配的是 `None`。
pub(super) fn default_model() -> Option<String> {
    use lm_engine::store::paths::{Env, Paths};
    let paths = Paths::locate(&Env::current()).ok()?;
    let loaded = lm_engine::configured::load(&paths, |name| std::env::var(name).ok()).ok()?;
    lm_kernel::models::provider::chat(&loaded.resolved.values())
}

/// `litemiyu acp` 开会话以前看的：没有主对话的模型时先试自动导入（同 [`ready`]）。还是没有的不在标准错误上说，交回给
/// 编辑器看的那一句（连同怎么办）；配置读不了的已经在标准错误上说过了，交回同一句。
pub(super) fn model_or_why(words: &Words) -> Result<(), String> {
    let lacking = || {
        let fields = [
            ("message", words.get("no_model")),
            ("hint", words.get("no_model.hint")),
        ];
        words.say("acp.no_model", &fields)
    };
    match checked(words, None, true) {
        Ok(_) => Ok(()),
        Err(Unready::Lacking(_)) => Err(lacking()),
        Err(Unready::Early(Early::Ended(ending))) => Err(ending.said.unwrap_or_else(lacking)),
        Err(Unready::Early(Early::Misuse(_))) => Err(lacking()),
    }
}

/// 有没有能用的模型（同 `ask` 说话以前看的，只看、不自动导入：`shellhook doctor` 用）：没有的话已经说过了，交回退出码。
#[cfg(unix)]
pub(super) fn model_ready(words: &Words) -> Result<(), u8> {
    match checked(words, None, false) {
        Ok(_) => Ok(()),
        Err(Unready::Lacking(_)) => Err(exit_of(&no_model(words, None))),
        Err(Unready::Early(early)) => Err(exit_of(&early)),
    }
}

/// shell 集成说话以前看的：没有主对话的模型时先试自动导入（同 [`ready`]）。一家供应商都没有的不在这里说（交回
/// [`Lacking::Providers`]，`shellhook worker` 另有问法）；有供应商、没选模型的说了，建议写 `hint`；别的也说过了。
/// 交回的另一样是退出码。
#[cfg(unix)]
pub(super) fn model_for_shell(words: &Words, hint: &str) -> Result<(), (u8, Option<Lacking>)> {
    match checked(words, None, true) {
        Ok(_) => Ok(()),
        Err(Unready::Lacking(Lacking::Providers)) => Err((5, Some(Lacking::Providers))),
        Err(Unready::Lacking(Lacking::Chat)) => {
            Err((exit_of(&no_model(words, Some(hint))), Some(Lacking::Chat)))
        }
        Err(Unready::Early(early)) => Err((exit_of(&early), None)),
    }
}

/// 说过了的那个了结的退出码。
#[cfg(unix)]
fn exit_of(early: &Early) -> u8 {
    match early {
        Early::Ended(ending) => ending.exit,
        Early::Misuse(_) => misuse::USAGE,
    }
}

/// 从日志读出的一个会话（`/export`）：编号、标题、几轮。
pub struct Replayed {
    /// 编号。
    pub id: String,
    /// 标题：没起的是空的。
    pub title: String,
    /// 读出的几轮，照先后。
    pub turns: Vec<Turn>,
}

/// 读会话 `id` 的日志（只读，开着的也读得了），照打开旧会话时补发的那一套读成推送（`core::push::replay`），再照 `ask` 的账
/// 记成一轮轮；给人看的字照 `language`。
///
/// # Errors
///
/// 数据目录找不到、日志读不了：原话。
pub fn replay(id: &str, title: String, language: &str) -> Result<Replayed, String> {
    use lm_engine::store::paths::{Env, Paths};
    struct Quiet;
    impl follow::Sink for Quiet {
        fn put(&mut self, _out: follow::Out<'_>) {}
    }
    let paths = Paths::locate(&Env::current()).map_err(|error| error.to_string())?;
    let events = lm_engine::store::log::read_events(&paths.sessions().join(id))
        .map_err(|error| error.to_string())?;
    let mut replay = crate::core::push::replay::Replay::default();
    let mut follow = follow::Follow::new(language);
    for event in events {
        for push in replay.read(event) {
            follow.push(push, &mut Quiet);
        }
    }
    for push in replay.finish() {
        follow.push(push, &mut Quiet);
    }
    Ok(Replayed {
        id: id.to_string(),
        title,
        turns: follow.turns,
    })
}
