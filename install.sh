#!/bin/sh
# LiteMiyu 的安装脚本：安装、更新、卸载，以及卸载并删除配置和数据。
#
#   curl -fsSL <这个脚本的地址> | sh                    安装；已经安装过时更新到最新版
#   curl -fsSL <这个脚本的地址> | sh -s -- uninstall    卸载（remove 是同义词），保留配置和数据
#   curl -fsSL <这个脚本的地址> | sh -s -- purge        卸载，并删除配置和数据
#
# 选项：--version <版本> 安装指定的版本（只在安装到 ~/.local 时可用）；--yes 不询问，直接执行；
#       --no-modify-path 不修改 shell 的配置文件。
#
# 脚本不用 root 运行，按这台机器的情况选择安装方式：
#   Arch 系（有 pacman、makepkg、fakeroot）：下载 AUR 上 litemiyu-bin 的 PKGBUILD，用 makepkg 打包，再用 sudo pacman -U 装成系统包
#             （没有 sudo 的用 su，和 makepkg -si 一样）。
#   装了 Homebrew 的 macOS：brew install miyu-agent/tap/litemiyu。
#   其他情况：程序放在 ~/.local/lib/litemiyu，命令是 ~/.local/bin/litemiyu（一个链接）。只有 PATH 里没有
#             ~/.local/bin 时，脚本才在 shell 的配置文件里加一段；卸载时不删除这一段，因为别的程序也会用这个目录。
# 装完以后真的运行一次装好的程序（--version），运行不了的算安装失败。
# 环境变量 LITEMIYU_BIN_DIR、LITEMIYU_LIB_DIR 可以更换 ~/.local 下的这两个位置；卸载时要设成和安装时一样。
#
# 卸载时，脚本会先让 LiteMiyu 移除它加在 shell 启动文件里的 shell 集成，并让留在各终端后面的后台进程退出。
#
# 输出：开头一块写明系统、方式、版本，每一步一行（做完打勾，失败打叉），结尾一句结论。别的程序（curl、tar、makepkg、
# pacman、brew）的输出写进一个记录文件：成功了删掉；失败了印出最后 15 行和记录文件的路径。标准输出是终端时用颜色，
# 并把正在做的那一步改写成做完的样子；不是终端、设了 NO_COLOR、TERM=dumb 时不印任何控制字符。
#
# 提示里凡是要人「再运行一次」「加某个选项」「自己做某件事」的，都直接印出能整行复制的完整命令（单独一行、缩进四格），
# 不要求读的人知道怎么给脚本传参数：从管道跑的印 curl … | sh -s -- <参数>，从文件跑的印 sh <文件> <参数>（again）。
#
# 改了这个脚本以后，请运行 tools/install-test.sh（不联网，门禁里也跑），再运行 tools/install-containers.sh
# 在各发行版的容器里回归一遍。
# 注意：变量后面紧跟中文字符时要写成 ${名字}。macOS 自带的 sh（bash 3.2）会把后面的字节当成变量名的一部分。

set -eu

REPO="miyu-agent/litemiyu"
# 短链，302 跳到公开仓库 main 上的这个文件（https://raw.githubusercontent.com/miyu-agent/litemiyu/main/install.sh）。
# 短链必须是 HTTP 301 或 302 的跳转：curl -L 不认网页里的 meta refresh。
SCRIPT_URL="https://shorin.xyz/litemiyusetup"
AUR_PKG="litemiyu-bin"
BREW_FORMULA="miyu-agent/tap/litemiyu"
BIN_DIR="${LITEMIYU_BIN_DIR:-$HOME/.local/bin}"
LIB_DIR="${LITEMIYU_LIB_DIR:-$HOME/.local/lib/litemiyu}"
RECEIPT="$LIB_DIR/receipt"
MARK_BEGIN="# >>> added by the litemiyu installer: put ~/.local/bin on PATH >>>"
MARK_END="# <<< added by the litemiyu installer <<<"
RELEASES="https://github.com/$REPO/releases"
# 用法和提示里举例用的版本号，只是一个例子（提示里写明「换成你要的版本号」），不用跟着发版改。
EXAMPLE_VERSION="2026.11.3"

# 这一次是怎么跑的：从文件跑的（sh ./install.sh）$0 是那个文件，文件里有上面 SCRIPT_URL 那一行；从管道读进来的
# （curl … | sh）$0 是 sh 自己的名字或者路径，读不到文件，或者读到的是 sh 程序本身，里面没有那一行。
# SELF 是从文件跑时那个文件的绝对路径，从管道跑的是空的。
SELF=""
if [ -f "$0" ] && grep -qF "SCRIPT_URL=\"$SCRIPT_URL\"" "$0" 2>/dev/null; then
  case "$0" in
    /*) SELF="$0" ;;
    */*) SELF="$(CDPATH='' cd -- "${0%/*}" && pwd)/${0##*/}" ;;
    *) SELF="$(pwd)/$0" ;;
  esac
fi

case "${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}" in
  zh*) ZH=1 ;;
  *) ZH=0 ;;
esac

# 符号：字符集不是 UTF-8 的换成 ASCII。
case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
  *[Uu][Tt][Ff]-8* | *[Uu][Tt][Ff]8*) OK='✓'; NO='✗'; ELL='…'; TO='→' ;;
  *) OK='[ok]'; NO='[failed]'; ELL='...'; TO='->' ;;
esac
# 终端上改写正在做的那一步（回车加清行），颜色另外看 NO_COLOR。不是终端的一个控制字符都不印。
ESC=$(printf '\033')
REWRITE=0
if [ -t 1 ] && [ "${TERM:-dumb}" != dumb ]; then REWRITE=1; fi
BOLD=""; GREEN=""; RED=""; YELLOW=""; DIM=""; RESET=""
if [ "$REWRITE" = 1 ] && [ -z "${NO_COLOR:-}" ]; then
  BOLD="${ESC}[1m"; GREEN="${ESC}[32m"; RED="${ESC}[31m"; YELLOW="${ESC}[33m"; DIM="${ESC}[2m"; RESET="${ESC}[0m"
fi

# msg 中文 英文：照界面语言选一句印出来。t 中文 英文：同样选，不换行（放在 $(...) 里用）。
msg() { if [ "$ZH" = 1 ]; then printf '%s\n' "$1"; else printf '%s\n' "$2"; fi; }
t() { if [ "$ZH" = 1 ]; then printf '%s' "$1"; else printf '%s' "$2"; fi; }

# shq <字>：印成 shell 里的一个词：只有安全字符的原样印，别的加单引号（里面的单引号写成 '\''）。
shq() {
  case "$1" in
    '' | *[!A-Za-z0-9_./:=@%+,-]*) printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")" ;;
    *) printf '%s' "$1" ;;
  esac
}
# show_path <路径>：印成能整行复制的路径。家目录下、剩下的部分只有安全字符的写成 ~/…，别的照 shq。
show_path() {
  case "$1" in
    "$HOME"/?*)
      rest="${1#"$HOME"/}"
      # shellcheck disable=SC2088 # 印出来给人复制的就是 ~
      case "$rest" in
        *[!A-Za-z0-9_./:=@%+,-]*) shq "$1" ;;
        *) printf '~/%s' "$rest" ;;
      esac ;;
    *) shq "$1" ;;
  esac
}

# again <参数>：「现在就照着再跑一次」的完整的一行（参数是已经拼好的一串，可以是空的），照这一次的跑法：
# 从文件跑的：sh <那个文件> <参数>；从管道跑的：curl -fsSL <短链> | sh -s -- <参数>，没有 curl、有 wget 的写 wget -qO-。
# later <参数>：装完、卸完以后留给以后用的那几行（结尾的更新、卸载等），一律写短链的那一种：那个文件以后可能已经不在了。
# 设了 LITEMIYU_BIN_DIR、LITEMIYU_LIB_DIR 的一起写上：卸载、更新时这两个要和安装时一样。
again() { run_cmd "$SELF" "$1"; }
later() { run_cmd "" "$1"; }
run_cmd() { # run_cmd <脚本文件，空的写短链> <参数>
  pre=""
  if [ -n "${LITEMIYU_BIN_DIR:-}" ]; then pre="LITEMIYU_BIN_DIR=$(shq "$LITEMIYU_BIN_DIR") "; fi
  if [ -n "${LITEMIYU_LIB_DIR:-}" ]; then pre="${pre}LITEMIYU_LIB_DIR=$(shq "$LITEMIYU_LIB_DIR") "; fi
  if [ -n "$1" ]; then
    if [ -n "$2" ]; then printf '%ssh %s %s' "$pre" "$(show_path "$1")" "$2"; else printf '%ssh %s' "$pre" "$(show_path "$1")"; fi
    return 0
  fi
  if command -v curl >/dev/null 2>&1 || ! command -v wget >/dev/null 2>&1; then get="curl -fsSL $SCRIPT_URL"
  else get="wget -qO- $SCRIPT_URL"; fi
  if [ -n "$2" ]; then printf '%s | %ssh -s -- %s' "$get" "$pre" "$2"; else printf '%s | %ssh' "$get" "$pre"; fi
}
# args <动作或空> <版本或空> <加 --yes: 0|1>：拼出给 again 的参数。这一次加了 --no-modify-path 的照样带上。
args() {
  a="$1"
  if [ -n "$2" ]; then a="${a:+$a }--version $(shq "$2")"; fi
  if [ "$3" = 1 ]; then a="${a:+$a }--yes"; fi
  if [ "$MODIFY_PATH" = 0 ]; then a="${a:+$a }--no-modify-path"; fi
  printf '%s' "$a"
}
# same_args：和这一次一样的参数（再运行同一件事）。
same_args() { args "$ACT_WORD" "$WANT" "$YES"; }
# hint_cmd <中文> <英文> <命令>：一句说明，下一行是缩进四格的命令。
hint_cmd() { msg "  $1" "  $2"; printf '    %s\n' "$3"; }

usage() {
  msg "用法：install.sh [install|update|uninstall|remove|purge] [--version <版本>] [--yes] [--no-modify-path]" \
      "usage: install.sh [install|update|uninstall|remove|purge] [--version <version>] [--yes] [--no-modify-path]"
  printf '\n'
  msg "常用的几条命令：" "Common commands:"
  hint_cmd "安装；已经安装过时，更新到最新版：" "Install, or update to the latest version:" "$(again "")"
  hint_cmd "安装指定的版本（把 ${EXAMPLE_VERSION} 换成你要的版本号）：" \
           "Install a given version (replace $EXAMPLE_VERSION with the version you want):" "$(again "--version $EXAMPLE_VERSION")"
  hint_cmd "卸载，保留配置和数据：" "Uninstall, keeping the configuration and data:" "$(again uninstall)"
  hint_cmd "卸载，并删除配置和数据：" "Uninstall and delete the configuration and data:" "$(again purge)"
  printf '\n'
  msg "选项：" "Options:"
  msg "  --version <版本>    安装指定的版本，只在安装到 ~/.local 时可用。" \
      "  --version <ver>     install that version (only into ~/.local)."
  msg "                      版本号在发行版页面上：" "                      The versions are listed at"
  printf '                      %s\n' "$RELEASES"
  msg "  --yes               不询问，直接执行" "  --yes               do not ask, go ahead"
  msg "  --no-modify-path    不修改 shell 的配置文件" "  --no-modify-path    do not edit the shell's configuration files"
}

ACTION=install
ACT_WORD=""     # 再运行时写的动作：安装不写，卸载写 uninstall，purge 写 purge
WANT=""
YES=0
MODIFY_PATH=1
while [ $# -gt 0 ]; do
  case "$1" in
    install|update) ACTION=install; ACT_WORD="" ;;
    uninstall|remove) ACTION=uninstall; ACT_WORD=uninstall ;;
    purge) ACTION=purge; ACT_WORD=purge ;;
    --version)
      if [ $# -lt 2 ]; then
        {
          msg "错误：--version 后面要跟版本号，例如：" "error: --version needs a version number, for example:"
          printf '    %s\n' "$(again "--version $EXAMPLE_VERSION")"
          msg "  请把 ${EXAMPLE_VERSION} 换成你要的版本号。版本号在发行版页面上：" \
              "  Replace $EXAMPLE_VERSION with the version you want. The versions are listed at:"
          printf '    %s\n' "$RELEASES"
        } >&2
        exit 1
      fi
      WANT="${2#v}"; shift ;;
    --version=*) WANT="${1#--version=}"; WANT="${WANT#v}" ;;
    -y|--yes) YES=1 ;;
    --no-modify-path) MODIFY_PATH=0 ;;
    -h|--help) usage; exit 0 ;;
    *) { msg "错误：不认识的参数 $(shq "$1")" "error: unknown argument $(shq "$1")"; printf '\n'; usage; } >&2; exit 2 ;;
  esac
  shift
done

# ---- 输出 ----

# 结尾的第一行用的说法：什么都没做就停下的（NOT_*），做到一半失败的（FAILED_*），失败时什么都没改的（UNCHANGED_*）。
if [ "$ACTION" = install ]; then
  NOT_ZH="没有安装"; NOT_EN="Not installed"
  FAILED_ZH="安装没有完成"; FAILED_EN="Installation did not finish"
  UNCHANGED_ZH="没有改动你的系统。"; UNCHANGED_EN="Nothing on your system was changed."
else
  NOT_ZH="没有卸载"; NOT_EN="Not uninstalled"
  FAILED_ZH="卸载没有完成"; FAILED_EN="Uninstalling did not finish"
  UNCHANGED_ZH="没有删除任何东西。"; UNCHANGED_EN="Nothing was deleted."
fi

LOG=""          # 别的程序的输出记在这里
KEEP_LOG=0      # 失败时留着记录文件
tmp=""          # 下载用的临时目录
ENDED=0         # 已经印了结尾
CHANGED=0       # 已经动了系统（失败时不再说「没有改动」）
STEP=""         # 正在做的那一步
FAIL_HINT=""    # 失败的结尾再加的一行

# tilde <路径>：印的时候把家目录写成 ~。
tilde() {
  case "$1" in
    "$HOME" | "$HOME"/*) printf '~%s' "${1#"$HOME"}" ;;
    *) printf '%s' "$1" ;;
  esac
}

# step <文本>：开始一步。终端上先印「… 文本」，做完由 ok 改写成打勾的一行；不是终端的做完才印。
step() {
  STEP="$1"
  if [ "$REWRITE" = 1 ]; then printf '  %s %s' "$ELL" "$STEP"; fi
}
# step_quiet <文本>：开始一步，但先不印（这一步里 sudo、su 可能会在终端上问密码）。
step_quiet() { STEP="$1"; QUIET_STEP=1; }
QUIET_STEP=0
clear_line() {
  if [ "$REWRITE" = 1 ] && [ "$QUIET_STEP" = 0 ] && [ -n "$STEP" ]; then printf '\r%s[K' "$ESC"; fi
}
# ok [文本]：这一步做完了；给了文本的印这个文本（例如带上结果）。
ok() {
  if [ $# -gt 0 ]; then new_text="$1"; else new_text="$STEP"; fi
  clear_line
  printf '  %s%s%s %s\n' "$GREEN" "$OK" "$RESET" "$new_text"
  STEP=""; QUIET_STEP=0
}
# step_clear：这一步做完了，不留一行（查版本号那一步，结果印在开头那一块里）。
step_clear() { clear_line; STEP=""; QUIET_STEP=0; }
# step_failed：正在做的那一步失败了，印成打叉的一行。
step_failed() {
  if [ -n "$STEP" ]; then
    clear_line
    printf '  %s%s%s %s\n' "$RED" "$NO" "$RESET" "$STEP"
    STEP=""; QUIET_STEP=0
  fi
}

# conclude ok|fail|note <中文> <英文>：结尾的第一行，前面空一行。
conclude() {
  ENDED=1
  case "$1" in
    ok) c="$GREEN"; s="$OK" ;;
    fail) c="$RED"; s="$NO" ;;
    *) c="$YELLOW"; s="!" ;;
  esac
  printf '\n%s%s%s %s%s%s\n' "$c" "$s" "$RESET" "$BOLD" "$(t "$2" "$3")" "$RESET"
}

# show_log：失败的结尾里印记录文件的最后 15 行和它的路径（这时不删）。
show_log() {
  if [ -n "$LOG" ] && [ -s "$LOG" ]; then
    KEEP_LOG=1
    printf '\n'
    msg "  最后的输出：" "  Last output:"
    tail -n 15 "$LOG" | tr -d '\r' | sed "s/${ESC}\[[0-9;?]*[A-Za-z]//g; s/^/    ${DIM}/; s/\$/${RESET}/"
    msg "  完整的输出  $LOG" "  Full output  $LOG"
  fi
}

# die <中文原因> <英文原因>：做到一半失败了。印出打叉的那一步和结尾，退出 1。
die() {
  {
    step_failed
    conclude fail "${FAILED_ZH}：$1" "$FAILED_EN: $2"
    show_log
    if [ "$CHANGED" = 0 ]; then msg "  $UNCHANGED_ZH" "  $UNCHANGED_EN"; fi
    if [ -n "$FAIL_HINT" ]; then printf '%s\n' "$FAIL_HINT"; else next_step; fi
  } >&2
  exit 1
}
# next_step：失败的结尾最后一句「接下来可以怎么办」和再运行的命令。NEXT_ZH、NEXT_EN 是出错的地方给的那一句，没给的用通用的。
NEXT_ZH=""; NEXT_EN=""
next_step() {
  nz="$NEXT_ZH"; ne="$NEXT_EN"
  if [ -n "$nz" ]; then :
  elif [ "$KEEP_LOG" = 1 ]; then nz="出错的原因在上面最后的输出里，解决以后再运行一次："; ne="The cause is in the last output above. Once it is fixed, run this again:"
  else nz="解决以后再运行一次："; ne="Once that is fixed, run this again:"; fi
  hint_cmd "$nz" "$ne" "$(again "$(same_args)")"
}
# net_next <地址>：连不上、下载不了时的那一句。
net_next() {
  NEXT_ZH="请确认这台机器能打开 ${1}，然后再运行一次："; NEXT_EN="Check that this machine can reach $1, then run this again:"
}

# refuse <中文原因> <英文原因>：什么都没做就停下（没有安装，因为……），退出 1。要再加几行的，调用的地方先 refuse_line。
refuse_line() { step_failed; conclude fail "${NOT_ZH}：$1" "$NOT_EN: $2"; }
refuse() { refuse_line "$1" "$2" >&2; exit 1; }

# 退出时：删掉临时目录；成功的删掉记录文件。没有走到结尾就退出的（被中断、意外出错）补一个结尾。
on_exit() {
  st=$?
  trap - EXIT
  if [ "$st" != 0 ] && [ "$ENDED" = 0 ]; then
    {
      step_failed
      case "$st" in
        130|143) conclude fail "${FAILED_ZH}：被中断了" "$FAILED_EN: interrupted"
                 NEXT_ZH="要接着做完，再运行一次："; NEXT_EN="To finish it, run this again:" ;;
        *) conclude fail "${FAILED_ZH}：脚本意外中止（退出码 ${st}）" "$FAILED_EN: the script stopped unexpectedly (exit code $st)" ;;
      esac
      show_log
      next_step
    } >&2
  fi
  if [ -n "$tmp" ]; then rm -rf "$tmp"; fi
  if [ -n "$LOG" ] && [ "$LOG" != /dev/null ] && [ "$KEEP_LOG" = 0 ]; then rm -f "$LOG"; fi
  exit "$st"
}

# run <命令…>：命令的输出进记录文件。run_in <目录> <命令…>：在那个目录里跑。
run() {
  printf '$ %s\n' "$*" >>"$LOG"
  "$@" >>"$LOG" 2>&1
}
run_in() {
  dir="$1"; shift
  printf '$ (cd %s) %s\n' "$dir" "$*" >>"$LOG"
  (cd "$dir" && "$@") >>"$LOG" 2>&1
}

# field <中文标签> <英文标签> <值>：开头那一块的一行。
field() { if [ "$ZH" = 1 ]; then printf '  %s    %s\n' "$1" "$3"; else printf '  %-9s%s\n' "$2" "$3"; fi; }
header() { # header <方式>：开头那一块的系统、方式两行
  field "系统" "System" "$OS_DESC"
  field "方式" "Method" "$1"
}
version_line() { # version_line <装着的，可以空> <要装的>
  if [ -n "$1" ] && [ "$1" != "$2" ]; then field "版本" "Version" "$1 $TO $2"; else field "版本" "Version" "$2"; fi
}

# 成功的结尾后面的三行。PATH_STATE：added 刚加进 PATH，manual 没加（--no-modify-path），空的是本来就在 PATH 里。
PATH_STATE=""
done_hint() {
  if [ "$PATH_STATE" = manual ]; then
    tp=$(show_path "$BIN_DIR/litemiyu")
    msg "  开始使用    $tp" "  Run         $tp"
  else
    msg "  开始使用    litemiyu" "  Run         litemiyu"
    if [ "$PATH_STATE" = added ]; then
      msg "              （PATH 在新打开的终端里才生效，请先打开一个新的终端）" \
          "              (PATH changes apply to new terminals; open a new one first)"
    fi
  fi
  up=$(later "$(args "" "" 0)")
  msg "  更新        $up" "  Update      $up"
  uninstall_hint
  if [ "$PATH_STATE" = manual ]; then path_hint; fi
}
uninstall_hint() {
  un=$(later uninstall)
  msg "  卸载        $un" "  Uninstall   $un"
}

# rc_file：照 $SHELL 选加 PATH 那一段的文件，放进 rc；shell_name 是 shell 的名字。fish 的是 conf.d 下单独的一个文件。
rc_file() {
  shell_name=$(basename "${SHELL:-sh}")
  case "$shell_name" in
    fish) rc="${XDG_CONFIG_HOME:-$HOME/.config}/fish/conf.d/local-bin-path.fish" ;;
    zsh) if [ "$(uname -s)" = Darwin ]; then rc="$HOME/.zprofile"; else rc="${ZDOTDIR:-$HOME}/.zshrc"; fi ;;
    bash) if [ "$(uname -s)" = Darwin ]; then rc="$HOME/.bash_profile"; else rc="$HOME/.bashrc"; fi ;;
    *) rc="$HOME/.profile" ;;
  esac
}

# path_hint：没有把 BIN_DIR 加进 PATH 的（--no-modify-path），印出把它加进去的那一条命令：bash、zsh 和别的 sh 是往配置文件
# 末尾加一行 export，fish 是 fish_add_path。
path_hint() {
  rc_file
  tb=$(show_path "$BIN_DIR")
  printf '\n'
  case "$BIN_DIR" in
    *[\"\$\`\\\'!]*)   # 写进 export 那一行会出错的字符：只说一句
      msg "  ${tb} 不在 PATH 里，想直接输入 litemiyu 运行，请把它加进 PATH。" \
          "  $tb is not on PATH; add it to PATH to run litemiyu by name."
      return 0 ;;
  esac
  case "$BIN_DIR" in "$HOME"/*) val="\$HOME/${BIN_DIR#"$HOME"/}" ;; *) val="$BIN_DIR" ;; esac
  msg "  ${tb} 不在 PATH 里。想直接输入 litemiyu 运行，请运行下面这一条，" \
      "  $tb is not on PATH. To run litemiyu by name, run the command below;"
  if [ "$shell_name" = fish ]; then
    # 和不加 --no-modify-path 时一样写进 conf.d 下的一个文件（fish_add_path -g）。不直接印 fish_add_path：
    # 系统的配置里把 fish_user_paths 设成全局变量的机器上，它改的是全局的那一份，新开的终端里没有。
    msg "  它把 PATH 的设置写进 fish 的配置，加完以后重新打开终端：" \
        "  it adds a PATH line to fish's configuration. Then open a new terminal:"
    # shellcheck disable=SC2016 # 写进 fish 配置里的就是字面的 $HOME
    printf '    mkdir -p %s && echo '\''fish_add_path -g "%s"'\'' >> %s\n' "$(show_path "$(dirname "$rc")")" "$val" "$(show_path "$rc")"
    return 0
  fi
  if [ "$shell_name" = bash ] || [ "$shell_name" = zsh ]; then
    msg "  它在 $(show_path "$rc") 的末尾加一行 PATH 的设置，加完以后重新打开终端：" \
        "  it adds a PATH line to the end of $(show_path "$rc"). Then open a new terminal:"
  else
    msg "  它在 $(show_path "$rc") 的末尾加一行 PATH 的设置，加完以后重新登录：" \
        "  it adds a PATH line to the end of $(show_path "$rc"). Then log in again:"
  fi
  # shellcheck disable=SC2016 # 印出来的命令里就是字面的 $PATH
  printf '    echo '\''export PATH="%s:$PATH"'\'' >> %s\n' "$val" "$(show_path "$rc")"
}

# ---- 安装 ----

# 问一句，答 y 才往下。`curl | sh` 时标准输入是脚本本身，只能从终端读；没有终端又没加 --yes 的不做。
confirm() {
  [ "$YES" = 1 ] && return 0
  # 在子 shell 里试：给 `:` 这种特殊内建命令的重定向失败，整个脚本会直接退出。
  if ! (exec </dev/tty) 2>/dev/null; then
    {
      refuse_line "没有可以用来确认的终端" "no terminal to confirm on"
      hint_cmd "确认过上面列的内容以后，加上 --yes 再运行，就不再询问、直接执行：" \
               "To go ahead without being asked, run it again with --yes:" "$(again "$(args "$ACT_WORD" "$WANT" 1)")"
    } >&2
    exit 1
  fi
  printf '%s ' "$1" >/dev/tty
  read -r answer </dev/tty || return 1
  printf '\n'
  case "$answer" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

# busybox 的 wget 不认 --https-only（只有 GNU wget 有）：认得的才加。
wget_https() { if wget --help 2>&1 | grep -q -- --https-only; then echo --https-only; fi; }

# pkg_cmd <包名>：照这台机器的包管理器印出装这个包的命令；认不出包管理器的印空的。
pkg_cmd() {
  if command -v apt-get >/dev/null 2>&1; then printf 'sudo apt-get install %s' "$1"
  elif command -v dnf >/dev/null 2>&1; then printf 'sudo dnf install %s' "$1"
  elif command -v yum >/dev/null 2>&1; then printf 'sudo yum install %s' "$1"
  elif command -v zypper >/dev/null 2>&1; then printf 'sudo zypper install %s' "$1"
  elif command -v apk >/dev/null 2>&1; then printf 'sudo apk add %s' "$1"
  elif command -v pacman >/dev/null 2>&1; then printf 'sudo pacman -S %s' "$1"
  elif command -v brew >/dev/null 2>&1; then printf 'brew install %s' "$1"
  fi
}
# refuse_missing <中文原因> <英文原因> <包名>：缺了某个程序。印出装它的命令和装好以后再运行的命令，退出 1。
refuse_missing() {
  {
    refuse_line "$1" "$2"
    pm=$(pkg_cmd "$3")
    if [ -n "$pm" ]; then hint_cmd "请先用下面这一条装上 ${3}：" "Install $3 first:" "$pm"
    else msg "  请先用系统的包管理器装上 ${3}。" "  Install $3 with your system's package manager first."; fi
    hint_cmd "装好以后再运行：" "Then run:" "$(again "$(same_args)")"
  } >&2
  exit 1
}
need_fetch() {
  command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 || refuse_missing "需要 curl 或 wget" "curl or wget is required" curl
}
# shellcheck disable=SC2046 # wget_https 没有那个选项时印的是空的，要让它分词
fetch() { # fetch <地址> <存到哪>
  if command -v curl >/dev/null 2>&1; then curl -fsSL --proto '=https' --tlsv1.2 -o "$2" "$1"
  else wget -q $(wget_https) -O "$2" "$1"; fi
}

latest_version() { # 跟着 releases/latest 的跳转取标签名，放进 LATEST
  url="https://github.com/$REPO/releases/latest"
  printf '$ latest_version %s\n' "$url" >>"$LOG"
  net_next "https://github.com"
  if command -v curl >/dev/null 2>&1; then
    final=$(curl -fsSLI --proto '=https' -o /dev/null -w '%{url_effective}' "$url" 2>>"$LOG") ||
      die "无法连接 GitHub" "could not reach GitHub"
  else
    # shellcheck disable=SC2046
    final=$(wget -q $(wget_https) --spider -S "$url" 2>&1 | sed -n 's/^ *[Ll]ocation: *//p' | tail -n 1 | tr -d '\r')
  fi
  tag="${final##*/}"
  case "$tag" in v[0-9]*) LATEST="${tag#v}" ;; *) die "没有取到最新的版本号" "could not find the latest version" ;; esac
  NEXT_ZH=""; NEXT_EN=""
}

need_sha() {
  command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1 ||
    refuse_missing "需要 sha256sum 或 shasum 来核对下载的文件" "sha256sum or shasum is required to verify the download" coreutils
}
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

# 认出这台机器：TARGET 是发行包的名字里的那一段，OS_DESC 是开头那一块里印的。
detect_target() {
  os=$(uname -s); arch=$(uname -m)
  case "$os" in
    Linux)
      case "$arch" in
        x86_64|amd64) TARGET=linux-x86_64 ;;
        aarch64|arm64) TARGET=linux-aarch64 ;;
        *) refuse_source "Linux 上暂时只有 x86_64 和 aarch64 的包，这台机器是 $arch" "only x86_64 and aarch64 builds exist for Linux, this machine is $arch" ;;
      esac
      name=$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | head -n 1 | tr -d '"' || true)
      OS_DESC="${name:-Linux} $arch" ;;
    Darwin)
      if [ "$arch" = x86_64 ] && [ "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" = 1 ]; then arch=arm64; fi
      case "$arch" in
        arm64) TARGET=macos-aarch64 ;;
        *) refuse_source "macOS 上只有 Apple 芯片的包" "macOS builds exist only for Apple silicon" ;;
      esac
      name=$(sw_vers -productVersion 2>/dev/null || true)
      OS_DESC="macOS${name:+ $name} $arch" ;;
    MINGW*|MSYS*|CYGWIN*) refuse "Windows 上暂时没有 LiteMiyu" "LiteMiyu is not available for Windows yet" ;;
    *) refuse_source "$os 上暂时没有预编译的包" "no prebuilt package for $os yet" ;;
  esac
}
# refuse_source <中文原因> <英文原因>：这台机器没有现成的包。指到从源码编译的说明，退出 1。
refuse_source() {
  {
    refuse_line "$1" "$2"
    msg "  可以按照 https://github.com/$REPO 的说明从源码编译。" "  See https://github.com/$REPO to build it from source."
  } >&2
  exit 1
}

# 这台机器走哪种装法：aur、brew、local。
route() {
  if command -v pacman >/dev/null 2>&1 && command -v makepkg >/dev/null 2>&1 && command -v fakeroot >/dev/null 2>&1; then
    echo aur
  elif [ "$(uname -s)" = Darwin ] && command -v brew >/dev/null 2>&1; then
    echo brew
  else
    echo local
  fi
}

aur_installed() { pacman -Q "$AUR_PKG" 2>/dev/null | cut -d' ' -f2; }
brew_installed() { [ "$(uname -s)" = Darwin ] && command -v brew >/dev/null 2>&1 && brew list --formula litemiyu >/dev/null 2>&1; }
brew_version() { brew list --versions litemiyu 2>/dev/null | awk '{ print $NF }' | head -n 1; }

# 这个脚本没管着的 litemiyu（别的系统包、npm 等）：印出那一份的位置和它该用的命令，不另装第二份。
other_install() {
  found=$(command -v litemiyu 2>/dev/null || true)
  [ -n "$found" ] || return 1
  [ "$found" = "$BIN_DIR/litemiyu" ] && return 1
  case "$found" in "$LIB_DIR"/*) return 1 ;; esac
  how="?"; rm_cmd=""
  page="https://github.com/$REPO/releases/latest"
  if command -v pacman >/dev/null 2>&1 && pkg=$(pacman -Qqo "$found" 2>/dev/null); then
    how=$(t "pacman 包 $pkg" "pacman package $pkg"); rm_cmd="sudo pacman -R $pkg"
  elif command -v dpkg-query >/dev/null 2>&1 && pkg=$(dpkg-query -S "$found" 2>/dev/null | cut -d: -f1 | head -n 1) && [ -n "$pkg" ]; then
    how=$(t "deb 包 $pkg" "deb package $pkg"); rm_cmd="sudo apt remove $pkg"
  elif command -v rpm >/dev/null 2>&1 && pkg=$(rpm -qf --qf '%{NAME}\n' "$found" 2>/dev/null); then
    how=$(t "rpm 包 $pkg" "rpm package $pkg"); rm_cmd="sudo dnf remove $pkg"
  elif head -n 1 "$found" 2>/dev/null | grep -q node; then
    how="npm"; rm_cmd="npm uninstall -g litemiyu"
  fi
  if [ "$how" = "?" ]; then shown=$(t "不知道是怎么装的" "installed some other way"); else shown="$how"; fi
  conclude note "${NOT_ZH}：LiteMiyu 已经装在 ${found}（${shown}），" "$NOT_EN: LiteMiyu is already installed at $found ($shown),"
  msg "  它不是这个脚本安装的，脚本不会改动它。" "  not by this script; it is left alone."
  printf '\n'
  case "$how" in
    npm) msg "  更新        npm install -g litemiyu@latest" "  Update      npm install -g litemiyu@latest" ;;
    \?) ;;
    *) msg "  更新        下载新版的包再安装：" "  Update      install the new package from"
       printf '              %s\n' "$page" ;;
  esac
  [ -z "$rm_cmd" ] || msg "  卸载        $rm_cmd" "  Uninstall   $rm_cmd"
  printf '\n'
  # 再运行的是安装：这一次就是安装的照这一次的参数（不带 --yes），卸载时遇到的写不带参数的安装。
  if [ "$ACTION" = install ]; then ia=$(args "" "$WANT" 0); else ia=""; fi
  if [ -n "$rm_cmd" ]; then
    hint_cmd "想交给这个脚本管理：先用上面的卸载命令卸掉这一份，再运行：" \
             "To let this script manage it, uninstall that copy with the command above, then run:" "$(later "$ia")"
  else
    hint_cmd "想交给这个脚本管理：先用安装它的办法卸掉这一份，再运行：" \
             "To let this script manage it, remove that copy the way it was installed, then run:" "$(later "$ia")"
  fi
  return 0
}

receipt_get() { sed -n "s/^$1=//p" "$RECEIPT" 2>/dev/null | head -n 1; }

new_tmp() { tmp=$(mktemp -d); }

# try_run <程序>：装好的程序真的运行一次 --version，印出它答的版本。运行不了的算安装失败。
try_run() {
  step "$(t "试运行" "Test run")"
  printf '$ %s --version\n' "$1" >>"$LOG"
  if answer=$("$1" --version </dev/null 2>>"$LOG") && [ -n "$answer" ]; then
    answer=$(printf '%s\n' "$answer" | head -n 1)
    ok "$(t "试运行：${answer}" "Test run: $answer")"
  else
    printf '%s\n' "$answer" >>"$LOG"
    FAIL_HINT=$(t "  程序装在 $(tilde "$1")，但是这台机器运行不了它。" "  The program is at $(tilde "$1"), but this machine cannot run it.")
    FAIL_HINT="$FAIL_HINT
$(uninstall_hint)"
    die "程序装上了但是运行不了" "the program was installed but does not run"
  fi
}

# 用 sudo（没有 sudo 的用 su，和 makepkg -si 一样）装、卸系统包。要密码的，先说一声；密码由 sudo、su 自己在终端上问。
# as_root <这一步的文字> <pacman 的参数…>
as_root() {
  label="$1"; shift
  if command -v sudo >/dev/null 2>&1; then
    if sudo -n true >/dev/null 2>&1; then
      step "$label"
    else
      msg "  下一步要用 sudo 安装、卸载系统包，sudo 会问你的密码：" "  Next, sudo installs or removes system packages and asks for your password:"
      step_quiet "$label"
    fi
    run sudo pacman "$@"
  else
    msg "  下一步要用 su 安装、卸载系统包，请输入 root 的密码：" "  Next, su installs or removes system packages; enter the root password:"
    step_quiet "$label"
    cmd="pacman"
    for arg in "$@"; do cmd="$cmd '$arg'"; done
    printf '$ su root -c %s\n' "$cmd" >>"$LOG"
    # su 在标准错误上问密码：标准错误留在终端上。
    su root -c "$cmd" >>"$LOG"
  fi
}

# refuse_version <中文原因> <英文原因>：这一路不能指定版本（AUR、Homebrew）。印出装最新版的命令，和一定要那一版时
# 下载那一版的命令（AUR 的一路是那一版的 Arch 包加 pacman -U，Homebrew 的一路是发行包），退出 1。
refuse_version() {
  {
    refuse_line "$1" "$2"
    printf '\n'
    hint_cmd "装最新版：去掉 --version，运行：" "To install the latest version, run it without --version:" "$(again "$(args "" "" 0)")"
    base="$RELEASES/download/v$WANT"
    if [ "$ROUTE" = aur ]; then
      # 发行版页面上 Arch 包的名字：版本号里的 -rc. 写成 rc（pkgver 不许有 -）。
      pkgver=$(printf '%s' "$WANT" | sed 's/-rc\./rc/')
      f="litemiyu-$pkgver-1-${TARGET#linux-}.pkg.tar.zst"
      msg "  一定要装 ${WANT} 的：下载那一版的 Arch 包，再用 pacman 安装：" \
          "  To get $WANT anyway, download its Arch package and install it:"
      printf '    curl -fLO %s\n' "$(shq "$base/$f")"
      printf '    sudo pacman -U %s\n' "$(shq "$f")"
    else
      f="litemiyu-$WANT-$TARGET"
      msg "  一定要装 ${WANT} 的：下载、解开那一版的发行包：" "  To get $WANT anyway, download and unpack its release archive:"
      printf '    curl -fLO %s\n' "$(shq "$base/$f.tar.gz")"
      printf '    tar -xzf %s\n' "$(shq "$f.tar.gz")"
      hint_cmd "解开以后可以直接运行：" "Then you can run it directly:" "./$(shq "$f/litemiyu")"
      hint_cmd "要把它放进 PATH 的，请先卸掉 Homebrew 装的那一份：" "To put it on PATH, first remove the Homebrew copy:" "brew uninstall litemiyu"
    fi
    hint_cmd "这一版的所有文件都在发行版页面上：" "All files of that version are on the releases page:" "$RELEASES/tag/v$WANT"
  } >&2
  exit 1
}

aur_install() {
  [ -z "$WANT" ] || refuse_version "AUR 上只有最新版，不能指定版本" "the AUR has only the latest; --version is not possible"
  have=$(aur_installed)
  if [ -z "$have" ] && other_install; then exit 0; fi
  header "$(t "AUR 的 ${AUR_PKG}，用 makepkg 打包、pacman 安装" "$AUR_PKG from the AUR, built by makepkg, installed by pacman")"
  need_fetch
  new_tmp
  step "$(t "查询 AUR" "Query the AUR")"
  net_next "https://aur.archlinux.org"
  run fetch "https://aur.archlinux.org/rpc/v5/info?arg[]=$AUR_PKG" "$tmp/info.json" || die "无法连接 AUR" "could not reach the AUR"
  latest=$(sed -n 's/.*"Version":"\([^"]*\)".*/\1/p' "$tmp/info.json")
  [ -n "$latest" ] || die "AUR 上找不到 $AUR_PKG" "$AUR_PKG was not found on the AUR"
  step_clear
  version_line "${have%-*}" "${latest%-*}"
  if [ "$have" = "$latest" ]; then
    conclude ok "已经是最新版：LiteMiyu ${latest%-*}（pacman 包 ${AUR_PKG}）" "Already up to date: LiteMiyu ${latest%-*} (pacman package $AUR_PKG)"
    exit 0
  fi
  printf '\n'
  step "$(t "下载打包文件" "Download the packaging files")"
  run fetch "https://aur.archlinux.org/cgit/aur.git/snapshot/$AUR_PKG.tar.gz" "$tmp/aur.tar.gz" || die "无法下载 PKGBUILD" "could not download the PKGBUILD"
  NEXT_ZH=""; NEXT_EN=""
  run tar -xzf "$tmp/aur.tar.gz" -C "$tmp" || die "解不开 AUR 的打包文件" "could not unpack the AUR snapshot"
  ok
  # 打包文件的下载地址有缓存，刚发新版的几分钟里拿到的可能还是上一版：装的是哪一版以拿到的这一份为准。
  srcinfo="$tmp/$AUR_PKG/.SRCINFO"
  got="$(sed -n 's/^[[:space:]]*pkgver = //p' "$srcinfo" 2>/dev/null | head -n 1)-$(sed -n 's/^[[:space:]]*pkgrel = //p' "$srcinfo" 2>/dev/null | head -n 1)"
  if [ "$got" != "$latest" ] && [ "$got" != "-" ]; then
    if [ "$have" = "$got" ]; then
      conclude note "没有更新：AUR 上已经有 ${latest%-*}，但是它的打包文件还在同步" "Not updated: the AUR already lists ${latest%-*}, but its packaging files are still syncing"
      hint_cmd "现在安装的是 ${have%-*}。请过几分钟再运行一次：" "${have%-*} is installed for now. Run this again in a few minutes:" "$(again "$(same_args)")"
      exit 0
    fi
    msg "  （AUR 的打包文件还是 ${got%-*}，装的是这一版）" "  (the AUR packaging files are still at ${got%-*}; installing that)"
    latest="$got"
  fi
  step "$(t "用 makepkg 打包" "Build the package with makepkg")"
  run_in "$tmp/$AUR_PKG" makepkg -s --noconfirm || die "makepkg 打包失败" "makepkg failed to build the package"
  # makepkg -si 装的就是 --packagelist 列的这几个包：拆成打包、装包两步，sudo 问密码时屏幕上不夹着 makepkg 的输出。
  pkgs=$(cd "$tmp/$AUR_PKG" && makepkg --packagelist 2>>"$LOG") || die "makepkg 没有列出打好的包" "makepkg did not list the built package"
  set --
  for f in $pkgs; do
    if [ -f "$f" ]; then set -- "$@" "$f"; fi
  done
  [ $# -gt 0 ] || die "makepkg 没有打出包" "makepkg did not produce a package"
  ok
  CHANGED=1
  as_root "$(t "用 pacman 安装" "Install with pacman")" -U --noconfirm "$@" || die "pacman 没有完成安装" "pacman did not finish the installation"
  ok
  prog=$(pacman -Qlq "$AUR_PKG" 2>/dev/null | grep '/bin/litemiyu$' | head -n 1 || true)
  try_run "${prog:-/usr/bin/litemiyu}"
  if [ -n "$have" ]; then
    conclude ok "已更新：${have%-*} $TO ${latest%-*}（pacman 包 ${AUR_PKG}）" "Updated: ${have%-*} $TO ${latest%-*} (pacman package $AUR_PKG)"
  else
    conclude ok "安装成功：LiteMiyu ${latest%-*}（pacman 包 ${AUR_PKG}）" "Installed: LiteMiyu ${latest%-*} (pacman package $AUR_PKG)"
  fi
  printf '\n'
  done_hint
}

brew_install() {
  [ -z "$WANT" ] || refuse_version "Homebrew 只装最新版，不能指定版本" "Homebrew installs only the latest; --version is not possible"
  old=""
  if brew_installed; then
    old=$(brew_version)
  else
    other_install && exit 0
  fi
  header "Homebrew（${BREW_FORMULA}）"
  if [ -n "$old" ]; then
    field "版本" "Version" "$(t "装着 ${old}，更新到 Homebrew 上的最新版" "$old installed; updating to the latest on Homebrew")"
  else
    field "版本" "Version" "$(t "Homebrew 上的最新版" "the latest on Homebrew")"
  fi
  printf '\n'
  CHANGED=1
  if [ -n "$old" ]; then
    step "$(t "用 Homebrew 更新" "Update with Homebrew")"
    run brew upgrade "$BREW_FORMULA" || die "brew upgrade 没有成功" "brew upgrade failed"
  else
    step "$(t "用 Homebrew 安装" "Install with Homebrew")"
    run brew install "$BREW_FORMULA" || die "brew install 没有成功" "brew install failed"
  fi
  ok
  new=$(brew_version)
  prefix=$(brew --prefix 2>/dev/null || true)
  try_run "${prefix:-/opt/homebrew}/bin/litemiyu"
  # brew upgrade 碰上已经是最新版时只在自己的输出里说一句（进了记录文件），这里照版本号自己判断。
  if [ -n "$old" ] && [ "$old" = "$new" ]; then
    conclude ok "已经是最新版：LiteMiyu ${new}（Homebrew）" "Already up to date: LiteMiyu $new (Homebrew)"
    return 0
  elif [ -n "$old" ]; then
    conclude ok "已更新：$old $TO ${new}（Homebrew）" "Updated: $old $TO $new (Homebrew)"
  else
    conclude ok "安装成功：LiteMiyu ${new}（Homebrew）" "Installed: LiteMiyu $new (Homebrew)"
  fi
  printf '\n'
  done_hint
}

# PATH 里没有 BIN_DIR 的，在 shell 的配置文件里加一段带首尾标记的（fish 单独放一个文件）。卸载时不去掉。
add_to_path() {
  case ":$PATH:" in *":$BIN_DIR:"*) return 0 ;; esac
  if [ "$MODIFY_PATH" != 1 ]; then PATH_STATE=manual; return 0; fi
  rc_file
  file="$rc"
  wrote=1
  if [ "$shell_name" = fish ]; then
    mkdir -p "$(dirname "$file")"
    printf '%s\nfish_add_path -g %s\n%s\n' "$MARK_BEGIN" "$BIN_DIR" "$MARK_END" >"$file"
  else
    if grep -qF "$MARK_BEGIN" "$file" 2>/dev/null; then
      wrote=0   # 以前加过了（这个终端是加之前开的）：不再印一步
    else
      # shellcheck disable=SC2016 # 写进配置文件的就是字面的 $PATH
      printf '\n%s\nexport PATH="%s:$PATH"\n%s\n' "$MARK_BEGIN" "$BIN_DIR" "$MARK_END" >>"$file"
    fi
  fi
  PATH_STATE=added
  if [ "$wrote" = 1 ]; then
    tb=$(tilde "$BIN_DIR"); tf=$(tilde "$file")
    ok "$(t "把 $tb 加进 PATH（${tf}）" "Add $tb to PATH ($tf)")"
  fi
}

local_install() {
  if [ ! -f "$RECEIPT" ] && other_install; then exit 0; fi
  if [ -e "$BIN_DIR/litemiyu" ] && [ ! -L "$BIN_DIR/litemiyu" ]; then
    {
      refuse_line "$(tilde "$BIN_DIR")/litemiyu 已经存在，而且不是这个脚本安装的" "$(tilde "$BIN_DIR")/litemiyu exists and was not installed by this script"
      # 改名到一个还没有的 .bak 名字，不盖掉以前留的。
      bak="$BIN_DIR/litemiyu.bak"; n=1
      while [ -e "$bak" ] || [ -L "$bak" ]; do n=$((n + 1)); bak="$BIN_DIR/litemiyu.bak$n"; done
      hint_cmd "请先把它改名移走，例如改成 ${bak##*/}：" "Move it out of the way first, for example to ${bak##*/}:" \
               "mv $(show_path "$BIN_DIR/litemiyu") $(show_path "$bak")"
      hint_cmd "再运行一次：" "Then run this again:" "$(again "$(same_args)")"
    } >&2
    exit 1
  fi
  detect_target
  # shellcheck disable=SC2088 # 只是印出来的字
  if [ -z "${LITEMIYU_BIN_DIR:-}" ] && [ -z "${LITEMIYU_LIB_DIR:-}" ]; then where="~/.local"; else where=$(tilde "$LIB_DIR"); fi
  header "$(t "下载发行包，安装到 ${where}" "release archive, installed into $where")"
  current=$(receipt_get version)
  if [ -n "$WANT" ]; then
    version="$WANT"
  else
    need_fetch
    step "$(t "查询最新的版本" "Look up the latest version")"
    latest_version
    step_clear
    version="$LATEST"
  fi
  version_line "$current" "$version"
  if [ "$current" = "$version" ] && [ -x "$LIB_DIR/current/litemiyu" ]; then
    conclude ok "已经是最新版：LiteMiyu $version" "Already up to date: LiteMiyu $version"
    exit 0
  fi
  need_fetch
  need_sha
  printf '\n'

  name="litemiyu-$version-$TARGET"
  base="https://github.com/$REPO/releases/download/v$version"
  new_tmp
  step "$(t "下载 ${name}.tar.gz" "Download $name.tar.gz")"
  net_next "https://github.com"
  if [ -n "$WANT" ]; then
    # 指定的版本下载不了，多半是版本号写错了：指到列着所有版本的页面。
    FAIL_HINT="$(hint_cmd "请确认发行版页面上有 ${WANT} 这一版：" "Check that $WANT is listed on the releases page:" "$RELEASES")
$(hint_cmd "版本号没有错的话，请确认这台机器能打开 https://github.com，然后再运行一次：" \
           "If the version is right, check that this machine can reach https://github.com, then run this again:" "$(again "$(same_args)")")"
  fi
  run fetch "$base/$name.tar.gz" "$tmp/$name.tar.gz" || die "无法下载 ${name}.tar.gz" "could not download $name.tar.gz"
  FAIL_HINT=""
  bytes=$(wc -c <"$tmp/$name.tar.gz" | tr -d ' ')
  size=$(awk -v b="$bytes" 'BEGIN { if (b >= 1048576) printf "%.1f MB", b / 1048576; else if (b >= 1024) printf "%.0f kB", b / 1024; else printf "%d B", b }')
  ok "$(t "下载 ${name}.tar.gz（${size}）" "Download $name.tar.gz ($size)")"

  step "$(t "核对校验和" "Verify the checksum")"
  run fetch "$base/SHA256SUMS" "$tmp/SHA256SUMS" || die "无法下载校验文件" "could not download SHA256SUMS"
  NEXT_ZH=""; NEXT_EN=""
  want_sum=$(awk -v f="$name.tar.gz" '$2 == f || $2 == "*" f {print $1}' "$tmp/SHA256SUMS")
  [ -n "$want_sum" ] || die "校验文件里没有 ${name}.tar.gz" "$name.tar.gz is not listed in SHA256SUMS"
  NEXT_ZH="下载的文件可能不完整，请再运行一次：" NEXT_EN="The download may be incomplete; run this again:"
  [ "$(sha256_of "$tmp/$name.tar.gz")" = "$want_sum" ] || die "下载的文件和校验和不一致" "the download does not match its checksum"
  NEXT_ZH=""; NEXT_EN=""
  ok

  step "$(t "安装到 $(tilde "$LIB_DIR")" "Install into $(tilde "$LIB_DIR")")"
  run tar -xzf "$tmp/$name.tar.gz" -C "$tmp" || die "解不开下载的压缩包" "could not unpack the download"
  [ -x "$tmp/$name/litemiyu" ] || die "压缩包里没有 litemiyu" "the archive has no litemiyu binary"
  CHANGED=1
  {
    mkdir -p "$LIB_DIR/releases" "$BIN_DIR" &&
      rm -rf "$LIB_DIR/releases/$name" &&
      mv "$tmp/$name" "$LIB_DIR/releases/$name" &&
      ln -sfn "releases/$name" "$LIB_DIR/current"
  } 2>>"$LOG" || die "没能把程序放进 $(tilde "$LIB_DIR")" "could not put the program into $(tilde "$LIB_DIR")"
  ok

  step "$(t "建立命令 $(tilde "$BIN_DIR")/litemiyu" "Create the command $(tilde "$BIN_DIR")/litemiyu")"
  ln -sfn "$LIB_DIR/current/litemiyu" "$BIN_DIR/litemiyu" 2>>"$LOG" || die "没能建立命令 $(tilde "$BIN_DIR")/litemiyu" "could not create $(tilde "$BIN_DIR")/litemiyu"

  # 留着正在用的和上一版，更早的删掉。
  previous=$(receipt_get release)
  for dir in "$LIB_DIR"/releases/*; do
    keep="${dir##*/}"
    [ "$keep" = "$name" ] || [ "$keep" = "$previous" ] || rm -rf "$dir"
  done

  printf 'version=%s\nrelease=%s\nbin=%s\n' "$version" "$name" "$BIN_DIR/litemiyu" >"$RECEIPT.new"
  mv "$RECEIPT.new" "$RECEIPT"
  ok
  add_to_path
  try_run "$BIN_DIR/litemiyu"

  if [ -n "$current" ]; then
    conclude ok "已更新：$current $TO $version" "Updated: $current $TO $version"
  else
    conclude ok "安装成功：LiteMiyu $version" "Installed: LiteMiyu $version"
  fi
  printf '\n'
  done_hint
}

do_install() {
  # 用 ~/.local 装过的一直照这种更新；没装过的照这台机器挑。
  if [ -f "$RECEIPT" ]; then local_install; return; fi
  ROUTE=$(route)
  case "$ROUTE" in
    aur) detect_target; aur_install ;;
    brew) detect_target; brew_install ;;
    *) local_install ;;
  esac
}

# ---- 卸载 ----

data_dirs() {
  if [ -n "${LITEMIYU_HOME:-}" ]; then printf '%s\n' "$LITEMIYU_HOME"; return; fi
  for pair in "XDG_CONFIG_HOME:.config" "XDG_DATA_HOME:.local/share" "XDG_CACHE_HOME:.cache" "XDG_STATE_HOME:.local/state"; do
    var="${pair%%:*}"; val=""; eval "val=\${$var:-}"
    case "$val" in /*) printf '%s/litemiyu\n' "$val" ;; *) printf '%s/%s/litemiyu\n' "$HOME" "${pair#*:}" ;; esac
  done
}

# 当前用户的 litemiyu 进程：一行一个，进程号在前。shell 集成留在各终端后面的那个进程（`shellhook worker`）单列。
procs() { ps -u "$(id -u)" -o pid=,args= 2>/dev/null | awk '{ n = split($2, a, "/"); if (a[n] == "litemiyu") print }'; }
workers() { procs | awk '$3 == "shellhook" && $4 == "worker" { print $1 }'; }
running() { procs | awk '!($3 == "shellhook" && $4 == "worker")' | grep -q .; }

# 装了 shell 集成的启动文件：一行一个「shell 名 文件」。认的是 `litemiyu shellhook install` 写的那一行记号。
HOOK_MARK="# >>> litemiyu shellhook >>>"
HOOK_END="# <<< litemiyu shellhook <<<"
FISH_HOOK="${XDG_CONFIG_HOME:-$HOME/.config}/fish/conf.d/litemiyu-shellhook.fish"
# hook_block <文件>：bash、zsh 启动文件里 shell 集成的那一段（从 HOOK_MARK 那一行到 HOOK_END 那一行），一行一个「行号:内容」。
hook_block() {
  awk -v b="$HOOK_MARK" -v e="$HOOK_END" '$0 == b { s = 1 } s { printf "    %d:%s\n", NR, $0 } s && $0 == e { s = 0 }' "$1"
}
# left_hooks：卸载以后启动文件里还在的 shell 集成（没能移除的，或者找不到程序、没有去移除的），印出要删的确切的行。
left_hooks() {
  for f in "$HOME/.bashrc" "${ZDOTDIR:-$HOME}/.zshrc"; do
    if grep -qF "$HOOK_MARK" "$f" 2>/dev/null; then
      printf '\n'
      msg "  $(tilde "$f") 里还有 LiteMiyu 的 shell 集成。请打开这个文件，" \
          "  $(tilde "$f") still has LiteMiyu's shell integration. Open the file and"
      msg "  删除下面这几行（冒号前面是行号）：" "  delete these lines (line number before the colon):"
      hook_block "$f"
    fi
  done
  if grep -qF "$HOOK_MARK" "$FISH_HOOK" 2>/dev/null; then
    printf '\n'
    hint_cmd "LiteMiyu 的 fish 集成还在，请删除它的文件：" \
             "LiteMiyu's fish integration is still there; delete its file:" "rm $(show_path "$FISH_HOOK")"
  fi
}
hook_files() {
  for pair in "bash:$HOME/.bashrc" "zsh:${ZDOTDIR:-$HOME}/.zshrc" \
              "fish:${XDG_CONFIG_HOME:-$HOME/.config}/fish/conf.d/litemiyu-shellhook.fish"; do
    if grep -qF "$HOOK_MARK" "${pair#*:}" 2>/dev/null; then printf '%s %s\n' "${pair%%:*}" "${pair#*:}"; fi
  done
}

# shell 配置文件里提到 litemiyu 的行（安装脚本加的 PATH 那一段、shell 集成那一段不算，后者由 left_hooks 单列）：
# 脚本不动，只提醒。
leftover_lines() {
  awk -v b="$MARK_BEGIN" -v e="$MARK_END" -v hb="$HOOK_MARK" -v he="$HOOK_END" '
    $0 == b { skip = 1; next }
    skip { if ($0 == e) skip = 0; next }
    $0 == hb { hook = 1; next }
    hook { if ($0 == he) hook = 0; next }
    /litemiyu/ { printf "    %d:%s\n", NR, $0 }' "$1"
}

item() { printf '    %s\n' "$(tilde "$1")"; }

do_uninstall() { # do_uninstall <purge: 0|1>
  purge="$1"
  kind=none
  if [ -f "$RECEIPT" ]; then kind=local
  elif command -v pacman >/dev/null 2>&1 && [ -n "$(aur_installed)" ]; then kind=aur
  elif brew_installed; then kind=brew
  fi
  other=0
  if [ "$kind" = none ]; then
    if [ "$purge" = 0 ]; then
      other_install || conclude note "${NOT_ZH}：没有找到用这个脚本安装的 LiteMiyu" "$NOT_EN: no LiteMiyu installed by this script was found"
      exit 0
    fi
    if other_install; then other=1; fi
  fi
  if [ "$purge" = 1 ] && running; then
    {
      refuse_line "LiteMiyu 正在运行，请先退出它，再删除数据" "LiteMiyu is running; quit it before deleting its data"
      msg "  退出的办法：在 LiteMiyu 的界面里输入 /exit 再按回车，" "  To quit, type /exit in LiteMiyu and press Enter,"
      msg "  或者在输入框是空的时候按 Ctrl+D。" "  or press Ctrl+D while the input box is empty."
      printf '\n'
      msg "  还在运行的 LiteMiyu（进程号、命令）：" "  LiteMiyu processes still running (process ID, command):"
      procs | awk '!($3 == "shellhook" && $4 == "worker") { $1 = $1; print "    " $0 }'
      pids=$(procs | awk '!($3 == "shellhook" && $4 == "worker") { printf "%s%s", s, $1; s = " " }')
      hint_cmd "找不到它的窗口的，可以用下面这一条结束它们：" "If you cannot find its window, end them with:" "kill $pids"
      printf '\n'
      hint_cmd "退出以后再运行：" "Then run:" "$(again "$(same_args)")"
    } >&2
    exit 1
  fi

  existing=""
  for dir in $(data_dirs); do [ -e "$dir" ] && existing="$existing $dir"; done
  if [ "$kind" = none ] && [ -z "$existing" ]; then
    if [ "$other" = 0 ]; then
      conclude note "${NOT_ZH}：没有找到用这个脚本安装的 LiteMiyu，也没有它的配置和数据" \
                    "$NOT_EN: no LiteMiyu installed by this script, and no configuration or data, was found"
    fi
    exit 0
  fi
  if [ "$other" = 1 ]; then printf '\n'; fi

  # shell 集成要趁程序还在的时候让它自己撤：找得到程序的才列出来。
  case "$kind" in
    local) prog="$LIB_DIR/current/litemiyu" ;;
    *) prog=$(command -v litemiyu 2>/dev/null || true) ;;
  esac
  hooks=""
  if [ -n "$prog" ] && [ -x "$prog" ]; then hooks=$(hook_files); fi

  msg "  将要删除" "  Will delete"
  case "$kind" in
    local) item "$(receipt_get bin)"; item "$LIB_DIR" ;;
    aur) msg "    pacman 包 ${AUR_PKG}（sudo pacman -R ${AUR_PKG}）" "    the pacman package $AUR_PKG (sudo pacman -R $AUR_PKG)" ;;
    brew) msg "    Homebrew 安装的 litemiyu（brew uninstall litemiyu）" "    litemiyu from Homebrew (brew uninstall litemiyu)" ;;
  esac
  if [ "$purge" = 1 ]; then
    for dir in $existing; do item "$dir"; done
  elif [ -n "$existing" ]; then
    msg "  将会保留（配置、会话、记忆）" "  Will keep (configuration, sessions, memory)"
    for dir in $existing; do item "$dir"; done
  fi
  if [ -n "$hooks" ]; then
    msg "  将要修改（移除 LiteMiyu 的 shell 集成）" "  Will edit (to remove LiteMiyu's shell integration)"
    printf '%s\n' "$hooks" | while read -r _ file; do item "$file"; done
  fi
  printf '\n'
  confirm "$(t '确定要继续吗？[y/N]' 'Proceed? [y/N]')" || {
    conclude note "已取消，没有删除任何东西" "Cancelled; nothing was deleted"
    exit 1
  }

  if [ -n "$hooks" ]; then
    set -f; old_ifs="$IFS"; IFS='
'
    for line in $hooks; do
      IFS="$old_ifs"
      sh_name="${line%% *}"; file="${line#* }"
      step "$(t "移除 $sh_name 的 shell 集成（$(tilde "$file")）" "Remove the $sh_name shell integration ($(tilde "$file"))")"
      CHANGED=1
      if run "$prog" shellhook uninstall --shell "$sh_name" </dev/null; then
        ok
      else
        step_failed
        msg "    没有能够移除。要删除的行列在最后。" "    Could not remove it. The lines to delete are listed at the end."
      fi
    done
    IFS="$old_ifs"; set +f
  fi
  # shell 集成留在各终端后面的进程：程序都要删了，让它们退出。
  for pid in $(workers); do kill "$pid" 2>/dev/null || true; done

  case "$kind" in
    local)
      step "$(t "删除程序（$(tilde "$LIB_DIR")）" "Delete the program ($(tilde "$LIB_DIR"))")"
      CHANGED=1
      bin=$(receipt_get bin)
      if [ -L "$bin" ]; then case "$(readlink "$bin")" in "$LIB_DIR"/*) rm -f "$bin" ;; esac; fi
      rm -rf "$LIB_DIR"
      ok ;;
    aur)
      as_root "$(t "用 pacman 卸载 $AUR_PKG" "Remove $AUR_PKG with pacman")" -R --noconfirm "$AUR_PKG" || die "pacman -R 没有成功" "pacman -R failed"
      CHANGED=1
      ok ;;
    brew)
      step "$(t "用 Homebrew 卸载 litemiyu" "Remove litemiyu with Homebrew")"
      run brew uninstall litemiyu || die "brew uninstall 没有成功" "brew uninstall failed"
      CHANGED=1
      ok ;;
  esac
  if [ "$purge" = 1 ] && [ -n "$existing" ]; then
    step "$(t "删除配置和数据" "Delete the configuration and data")"
    CHANGED=1
    for dir in $existing; do rm -rf "$dir"; done
    ok
  fi

  if [ "$kind" = none ]; then conclude ok "已删除 LiteMiyu 的配置和数据" "Deleted LiteMiyu's configuration and data"
  elif [ "$purge" = 1 ]; then conclude ok "已卸载 LiteMiyu，并删除了配置和数据" "Uninstalled LiteMiyu and deleted its configuration and data"
  else conclude ok "已卸载 LiteMiyu" "Uninstalled LiteMiyu"; fi
  if [ -n "$hooks" ]; then
    msg "  已经打开的终端要重新打开，shell 集成才会去掉。" "  Terminals that are already open keep the shell integration until you reopen them."
  fi
  if [ "$purge" = 0 ] && [ -n "$existing" ]; then
    hint_cmd "配置和数据还留着。要把它们也删除，请运行：" "The configuration and data are kept. To delete them too, run:" \
             "$(later "$(args purge "" "$YES")")"
  fi

  left_hooks
  for rc in "$HOME/.bashrc" "$HOME/.bash_profile" "$HOME/.zshrc" "$HOME/.zprofile" "$HOME/.profile" \
            "${XDG_CONFIG_HOME:-$HOME/.config}/fish/config.fish" "$FISH_HOOK"; do
    [ -f "$rc" ] || continue
    if [ "$rc" = "$FISH_HOOK" ] && grep -qF "$HOOK_MARK" "$rc"; then continue; fi   # 整个文件都是 shell 集成，上面列过了
    lines=$(leftover_lines "$rc")
    if [ -n "$lines" ]; then
      printf '\n'
      msg "  $(tilde "$rc") 里还有提到 litemiyu 的行，程序卸载以后这些行可能会报错。" \
          "  $(tilde "$rc") still mentions litemiyu; these lines may fail now."
      msg "  请打开这个文件，删除下面这几行（冒号前面是行号）：" \
          "  Open the file and delete these lines (line number before the colon):"
      printf '%s\n' "$lines"
    fi
  done
}

# ---- 开始 ----

if [ "$ACTION" = install ]; then title=$(t "LiteMiyu 安装程序" "LiteMiyu installer")
else title=$(t "LiteMiyu 卸载程序" "LiteMiyu uninstaller"); fi
printf '%s%s%s\n\n' "$BOLD" "$title" "$RESET"

if [ "$(id -u)" = 0 ]; then
  {
    refuse_line "请不要用 root 运行这个脚本" "do not run this script as root"
    printf '\n'
    if [ "$ACTION" = install ]; then
      hint_cmd "给一个用户安装：请用那个普通用户运行下面这一条（前面不要加 sudo）：" \
               "To install for one user, run this as that normal user (without sudo):" "$(again "$(same_args)")"
      hint_cmd "给整台机器安装：请使用发行版页面上的系统包：" "To install for the whole machine, use a system package from:" \
               "https://github.com/$REPO/releases/latest"
    else
      hint_cmd "卸载一个用户的 LiteMiyu：请用那个普通用户运行下面这一条（前面不要加 sudo）：" \
               "To uninstall it for one user, run this as that normal user (without sudo):" "$(again "$(same_args)")"
    fi
  } >&2
  exit 1
fi

d="${TMPDIR:-/tmp}"
LOG=$(mktemp "${d%/}/litemiyu-install.XXXXXX" 2>/dev/null) || LOG=/dev/null
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

case "$ACTION" in
  install) do_install ;;
  uninstall) do_uninstall 0 ;;
  purge) do_uninstall 1 ;;
esac
