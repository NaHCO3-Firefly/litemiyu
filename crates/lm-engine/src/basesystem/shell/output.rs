//! 命令的输出（施工 4-8）：内存里只留头尾，边读边解成字推给头，结束以后截成头尾两段交给她。
//!
//! 给她看的最多 [`LIMIT`] 个字（照 Claude Code）。多了留头尾各一半：开头多半是它在做什么，结尾多半是出了什么错。
//! 能截在行尾就截在行尾。照 UTF-8 优先解码，Windows 上遇到非 UTF-8（如中文系统 CP936 / GBK 命令行输出或 UTF-16LE BOM）
//! 自动按系统 OEM/ANSI 代码页转码，解不开的字节再换成 U+FFFD；`\r\n` 换成 `\n`。

use std::collections::VecDeque;

#[cfg(test)]
mod tests;

/// 给她看的最多多少个字。
pub(super) const LIMIT: usize = 30_000;

/// 内存里留的头、尾各多少字节：头尾各给她看 [`LIMIT`] 的一半个字，一个字最多 4 个字节，留得下。
const KEEP: usize = 64 * 1024;

/// 非 UTF-8 字节的代码页回退策略。
#[derive(Debug, Clone, Default)]
enum Fallback {
    /// 纯粹 UTF-8。
    #[default]
    None,
    /// Windows 运行时使用系统代码页候选列表（控制台输出代码页、OEM CP、ANSI CP，zh_CN 上即 `[936]` GBK）。
    #[cfg(windows)]
    Codepages(Vec<u32>),
    /// 单元测试用样本表，可在非 Windows 上直接验证 CP936/GBK 与混合编码逻辑。
    #[cfg(test)]
    Table(&'static [(&'static [u8], char)]),
}

impl Fallback {
    fn system() -> Self {
        #[cfg(windows)]
        {
            let cps = lm_win32::codepage::system_codepages();
            if cps.is_empty() {
                Self::None
            } else {
                Self::Codepages(cps)
            }
        }
        #[cfg(not(windows))]
        {
            Self::None
        }
    }

    fn is_empty(&self) -> bool {
        match self {
            Self::None => true,
            #[cfg(windows)]
            Self::Codepages(cps) => cps.is_empty(),
            #[cfg(test)]
            Self::Table(rows) => rows.is_empty(),
        }
    }

    fn decode_strict(&self, bytes: &[u8]) -> Option<String> {
        let _ = bytes;
        match self {
            Self::None => None,
            #[cfg(windows)]
            Self::Codepages(cps) => cps
                .iter()
                .find_map(|&cp| lm_win32::codepage::decode(cp, bytes, true)),
            #[cfg(test)]
            Self::Table(rows) => table_decode_strict(rows, bytes),
        }
    }

    fn decode_prefix_char(&self, bytes: &[u8]) -> Option<(char, usize)> {
        let _ = bytes;
        match self {
            Self::None => None,
            #[cfg(windows)]
            Self::Codepages(cps) => cps
                .iter()
                .find_map(|&cp| lm_win32::codepage::decode_prefix_char(cp, bytes)),
            #[cfg(test)]
            Self::Table(rows) => table_prefix_char(rows, bytes),
        }
    }
}

#[cfg(test)]
fn table_prefix_char(rows: &[(&[u8], char)], bytes: &[u8]) -> Option<(char, usize)> {
    if bytes.is_empty() {
        return None;
    }
    if bytes[0] < 0x80 {
        return Some((char::from(bytes[0]), 1));
    }
    rows.iter()
        .filter(|(pat, _)| bytes.starts_with(pat))
        .max_by_key(|(pat, _)| pat.len())
        .map(|(pat, ch)| (*ch, pat.len()))
}

#[cfg(test)]
fn table_decode_strict(rows: &[(&[u8], char)], bytes: &[u8]) -> Option<String> {
    let mut out = String::with_capacity(bytes.len());
    let mut rest = bytes;
    while !rest.is_empty() {
        let (ch, len) = table_prefix_char(rows, rest)?;
        out.push(ch);
        rest = &rest[len..];
    }
    Some(out)
}

/// 读到的输出：头 [`KEEP`] 字节、尾 [`KEEP`] 字节，一共多少字节、多少个字、多少个换行。输出再多，内存也不涨。
#[derive(Debug, Clone)]
pub(super) struct Capture {
    head: Vec<u8>,
    tail: VecDeque<u8>,
    bytes: u64,
    chars: u64,
    breaks: u64,
    last: Option<u8>,
    fallback: Fallback,
    counter: Decoder,
}

impl Default for Capture {
    fn default() -> Self {
        Self::with_fallback(Fallback::system())
    }
}

/// 截给她看的。
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Shown {
    /// 没超过上限，整段。
    Whole(String),
    /// 超过了，只留头尾：中间省了多少个字，一共多少个字。
    Cut {
        /// 开头那一段。
        head: String,
        /// 结尾那一段。
        tail: String,
        /// 中间省掉的字数。
        omitted: u64,
        /// 一共多少个字。
        total: u64,
    },
}

impl Capture {
    fn with_fallback(fallback: Fallback) -> Self {
        Self {
            head: Vec::new(),
            tail: VecDeque::new(),
            bytes: 0,
            chars: 0,
            breaks: 0,
            last: None,
            counter: Decoder::with_fallback(fallback.clone()),
            fallback,
        }
    }

    #[cfg(test)]
    pub(super) fn with_table(rows: &'static [(&'static [u8], char)]) -> Self {
        Self::with_fallback(Fallback::Table(rows))
    }

    /// 又读到一段。
    pub(super) fn push(&mut self, chunk: &[u8]) {
        self.bytes += chunk.len() as u64;
        self.chars += self.counter.push(chunk).chars().count() as u64;
        self.breaks += chunk.iter().filter(|&&byte| byte == b'\n').count() as u64;
        if let Some(&byte) = chunk.last() {
            self.last = Some(byte);
        }
        let room = KEEP.saturating_sub(self.head.len()).min(chunk.len());
        let (head, rest) = chunk.split_at(room);
        self.head.extend_from_slice(head);
        self.tail.extend(rest);
        let over = self.tail.len().saturating_sub(KEEP);
        self.tail.drain(..over);
    }

    /// 什么都没输出。
    pub(super) fn is_empty(&self) -> bool {
        self.bytes == 0
    }

    /// 一共几行：最后一行没有换行的也算一行。
    pub(super) fn lines(&self) -> u64 {
        self.breaks + u64::from(self.last.is_some_and(|byte| byte != b'\n'))
    }

    fn total_chars(&self) -> u64 {
        self.chars + self.counter.clone().finish().chars().count() as u64
    }

    /// 截成给她看的。中间丢过的，头尾分别解码，避免接缝处把头尾半个多字节字拼在一起。
    pub(super) fn shown(&self) -> Shown {
        let total = self.total_chars();
        let dropped = self.bytes > (self.head.len() + self.tail.len()) as u64;
        if !dropped {
            let mut kept = self.head.clone();
            kept.extend(self.tail.iter());
            let text = decode_stream(&kept, &self.fallback);
            if text.chars().count() <= LIMIT {
                return Shown::Whole(unix(&text));
            }
            let head = front(&text, LIMIT / 2);
            let tail = back(&text, LIMIT / 2);
            let shown = (head.chars().count() + tail.chars().count()) as u64;
            return Shown::Cut {
                head: unix(head),
                tail: unix(tail),
                omitted: total.saturating_sub(shown),
                total,
            };
        }
        let head_text = decode_stream(&self.head, &self.fallback);
        let tail_slice: Vec<u8> = self.tail.iter().copied().collect();
        let tail_text = decode_bytes(&tail_slice, &self.fallback);
        let head = front(&head_text, LIMIT / 2);
        let tail = back(&tail_text, LIMIT / 2);
        let shown = (head.chars().count() + tail.chars().count()) as u64;
        Shown::Cut {
            head: unix(head),
            tail: unix(tail),
            omitted: total.saturating_sub(shown),
            total,
        }
    }
}

/// 开头的 `most` 个字：最后一个换行落在后一半里的，截在它后面。
fn front(text: &str, most: usize) -> &str {
    let end = text
        .char_indices()
        .nth(most)
        .map_or(text.len(), |(at, _)| at);
    let part = &text[..end];
    match part.rfind('\n') {
        Some(at) if at >= part.len() / 2 => &part[..=at],
        _ => part,
    }
}

/// 结尾的 `most` 个字：开头已经在行首的照原样；不然第一个换行落在前一半里的，从它后面起。
fn back(text: &str, most: usize) -> &str {
    let skip = text.chars().count().saturating_sub(most);
    let start = text
        .char_indices()
        .nth(skip)
        .map_or(text.len(), |(at, _)| at);
    let part = &text[start..];
    // 开头已经在行首的（前一个字是换行），照原样：不然多丢一整行（施工 4-9 再补二）。
    if start == 0 || text[..start].ends_with('\n') {
        return part;
    }
    match part.find('\n') {
        Some(at) if at < part.len() / 2 => &part[at + 1..],
        _ => part,
    }
}

/// `\r\n` 换成 `\n`。
fn unix(text: &str) -> String {
    text.replace("\r\n", "\n")
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum StreamMode {
    DetectBom,
    Bytes,
    Utf16Le,
}

/// 边读边解：一个字被切在两段中间的，留到下一段再解。
#[derive(Debug, Clone)]
pub(super) struct Decoder {
    buf: Vec<u8>,
    mode: StreamMode,
    fallback: Fallback,
}

impl Default for Decoder {
    fn default() -> Self {
        Self::with_fallback(Fallback::system())
    }
}

impl Decoder {
    /// 仅按 UTF-8 解码（不做代码页回退），供编码无关的基础单元测试使用。
    #[cfg(test)]
    pub(super) fn utf8() -> Self {
        Self::with_fallback(Fallback::None)
    }

    #[cfg(test)]
    pub(super) fn with_table(rows: &'static [(&'static [u8], char)]) -> Self {
        Self::with_fallback(Fallback::Table(rows))
    }

    fn with_fallback(fallback: Fallback) -> Self {
        Self {
            buf: Vec::new(),
            mode: StreamMode::DetectBom,
            fallback,
        }
    }

    /// 又读到一段：交回解得出的字。
    pub(super) fn push(&mut self, chunk: &[u8]) -> String {
        self.buf.extend_from_slice(chunk);
        if self.mode == StreamMode::DetectBom && !self.resolve_bom(false) {
            return String::new();
        }
        match self.mode {
            StreamMode::DetectBom => String::new(),
            StreamMode::Utf16Le => self.drain_utf16le(false),
            StreamMode::Bytes => {
                let hold = pending_tail(&self.buf, &self.fallback);
                let ready = self.buf.len() - hold;
                if ready == 0 {
                    return String::new();
                }
                let ready_bytes: Vec<u8> = self.buf.drain(..ready).collect();
                decode_bytes(&ready_bytes, &self.fallback)
            }
        }
    }

    /// 读完了：剩下的也交回，解不开的换成 U+FFFD。
    pub(super) fn finish(&mut self) -> String {
        if self.mode == StreamMode::DetectBom {
            let _ = self.resolve_bom(true);
        }
        match self.mode {
            StreamMode::DetectBom => String::new(),
            StreamMode::Utf16Le => self.drain_utf16le(true),
            StreamMode::Bytes => {
                let rest = std::mem::take(&mut self.buf);
                decode_bytes(&rest, &self.fallback)
            }
        }
    }

    fn resolve_bom(&mut self, eof: bool) -> bool {
        if self.buf.starts_with(&[0xFF, 0xFE]) {
            self.buf.drain(..2);
            self.mode = StreamMode::Utf16Le;
            return true;
        }
        if self.buf.starts_with(&[0xEF, 0xBB, 0xBF]) {
            self.buf.drain(..3);
            self.mode = StreamMode::Bytes;
            return true;
        }
        if !eof && (self.buf == [0xFF] || self.buf == [0xEF] || self.buf == [0xEF, 0xBB]) {
            return false;
        }
        self.mode = StreamMode::Bytes;
        true
    }

    fn drain_utf16le(&mut self, eof: bool) -> String {
        let even = self.buf.len() & !1;
        let units = self.buf[..even]
            .chunks_exact(2)
            .map(|pair| u16::from_le_bytes([pair[0], pair[1]]));
        let mut out: String = std::char::decode_utf16(units)
            .map(|res| res.unwrap_or('\u{FFFD}'))
            .collect();
        self.buf.drain(..even);
        if eof && !self.buf.is_empty() {
            self.buf.clear();
            out.push('\u{FFFD}');
        }
        out
    }
}

/// 将完整字节流（含可能的文件头 BOM）解为字符串。
fn decode_stream(bytes: &[u8], fallback: &Fallback) -> String {
    let mut decoder = Decoder::with_fallback(fallback.clone());
    let mut out = decoder.push(bytes);
    out.push_str(&decoder.finish());
    out
}

/// 逐行解码：优先保证合法 UTF-8，遇到非 UTF-8 行时整行或分段回退到系统代码页（如 CP936/GBK）。
fn decode_bytes(bytes: &[u8], fallback: &Fallback) -> String {
    if bytes.is_empty() {
        return String::new();
    }
    if fallback.is_empty() {
        return String::from_utf8_lossy(bytes).into_owned();
    }
    let mut out = String::with_capacity(bytes.len());
    for line in bytes.split_inclusive(|&byte| byte == b'\n') {
        decode_line(line, fallback, &mut out);
    }
    out
}

fn decode_line(line: &[u8], fallback: &Fallback, out: &mut String) {
    if let Ok(text) = std::str::from_utf8(line) {
        out.push_str(text);
        return;
    }
    if !contains_utf8_multibyte_token(line)
        && let Some(decoded) = fallback.decode_strict(line)
    {
        out.push_str(&decoded);
        return;
    }
    // 按 `< 0x40` 的 ASCII 边界切段：CP936/GBK（以及 CP932/CP949/CP950）双字节尾字节均 `>= 0x40`，
    // 不会切断诸如 `88 43`（堃）这样的低尾字节汉字，同时可将同一行内的 UTF-8 词与 GBK 错误信息分开解析。
    let mut idx = 0;
    while idx < line.len() {
        if line[idx] < 0x40 {
            out.push(char::from(line[idx]));
            idx += 1;
            continue;
        }
        let end = line[idx..]
            .iter()
            .position(|&byte| byte < 0x40)
            .map_or(line.len(), |off| idx + off);
        decode_token(&line[idx..end], fallback, out);
        idx = end;
    }
}

fn contains_utf8_multibyte_token(line: &[u8]) -> bool {
    line.split(|&byte| byte < 0x40).any(|seg| {
        !seg.is_empty()
            && std::str::from_utf8(seg).is_ok()
            && seg.iter().any(|&byte| (0xE0..=0xF4).contains(&byte))
    })
}

fn decode_token(token: &[u8], fallback: &Fallback, out: &mut String) {
    if let Ok(text) = std::str::from_utf8(token)
        && (token.iter().any(|&byte| (0xE0..=0xF4).contains(&byte))
            || fallback.decode_strict(token).is_none())
    {
        out.push_str(text);
        return;
    }
    if let Some(decoded) = fallback.decode_strict(token) {
        out.push_str(&decoded);
        return;
    }
    let mut i = 0;
    while i < token.len() {
        if let Some((ch, len)) = utf8_multibyte_at(&token[i..]) {
            out.push(ch);
            i += len;
        } else if let Some((ch, len)) = fallback.decode_prefix_char(&token[i..]) {
            out.push(ch);
            i += len;
        } else if let Some((ch, len)) = utf8_char_at(&token[i..]) {
            out.push(ch);
            i += len;
        } else {
            out.push('\u{FFFD}');
            i += 1;
        }
    }
}

fn utf8_multibyte_at(bytes: &[u8]) -> Option<(char, usize)> {
    let first = *bytes.first()?;
    let need = match first {
        0xE0..=0xEF => 3,
        0xF0..=0xF7 => 4,
        _ => return None,
    };
    let slice = bytes.get(..need)?;
    let ch = std::str::from_utf8(slice).ok()?.chars().next()?;
    Some((ch, need))
}

fn utf8_char_at(bytes: &[u8]) -> Option<(char, usize)> {
    let first = *bytes.first()?;
    let need = match first {
        0x00..=0x7F => 1,
        0xC2..=0xDF => 2,
        0xE0..=0xEF => 3,
        0xF0..=0xF4 => 4,
        _ => return None,
    };
    let slice = bytes.get(..need)?;
    let ch = std::str::from_utf8(slice).ok()?.chars().next()?;
    Some((ch, need))
}

/// 边读边把 `\r\n` 换成 `\n`（施工 7-3，后台命令的输出一段段写进文件）：一段以 `\r` 结尾的，留着它，看下一段是不是
/// 以 `\n` 开头。单独的 `\r` 不动，和截给她看的一样。
#[derive(Debug, Default)]
pub(super) struct Crlf(bool);

impl Crlf {
    /// 又解出一段字：交回换好的。
    pub(super) fn push(&mut self, text: &str) -> String {
        let mut text = match std::mem::take(&mut self.0) {
            true => format!("\r{text}"),
            false => text.to_string(),
        };
        if text.ends_with('\r') {
            text.pop();
            self.0 = true;
        }
        unix(&text)
    }

    /// 读完了：留着的 `\r` 交回来。
    pub(super) fn finish(&mut self) -> String {
        match std::mem::take(&mut self.0) {
            true => "\r".to_string(),
            false => String::new(),
        }
    }
}

fn pending_tail(bytes: &[u8], fallback: &Fallback) -> usize {
    if fallback.is_empty() {
        return unfinished(bytes);
    }
    if bytes.last().is_none_or(|&byte| byte < 0x80) {
        return 0;
    }
    let start = bytes
        .iter()
        .rposition(|&byte| byte < 0x40)
        .map_or(0, |pos| pos + 1);
    let tail = &bytes[start..];
    let mut i = 0;
    while i < tail.len() {
        let rest = &tail[i..];
        let rem = rest.len();
        // 先检查末尾是否正好处于多字节 UTF-8 序列的起始（如 `E4 B8` 可能是「中」的前两字节），
        // 避免误按 2 字节 GBK（如 `涓`）切出半个 UTF-8 字符。
        if rem <= 3 && unfinished(rest) == rem {
            return rem;
        }
        if let Some((_, len)) = utf8_multibyte_at(rest) {
            i += len;
        } else if let Some((_, len)) = fallback.decode_prefix_char(rest) {
            i += len;
        } else if let Some((_, len)) = utf8_char_at(rest) {
            i += len;
        } else if rem <= 3 {
            return rem;
        } else {
            i += 1;
        }
    }
    0
}

/// 末尾有几个字节是一个还没读完的 UTF-8 字。
fn unfinished(bytes: &[u8]) -> usize {
    for back in 1..=bytes.len().min(3) {
        let byte = bytes[bytes.len() - back];
        if byte & 0xC0 != 0x80 {
            let needs = match byte {
                0xC0..=0xDF => 2,
                0xE0..=0xEF => 3,
                0xF0..=0xF7 => 4,
                _ => 1,
            };
            return if needs > back { back } else { 0 };
        }
    }
    0
}
