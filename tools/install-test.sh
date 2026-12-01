#!/bin/bash
# shellcheck disable=SC2016,SC2088 # 单引号里的 $ 是写给假工具、沙箱里的 sh 的；~ 只是印出来的字
# 不联网、不动真系统地把 install.sh 走一遍：装到 ~/.local、AUR、Homebrew 三路，成功的和失败的，卸载、purge，
# 每一种核对退出码、结尾那一行、文件系统的结果、假工具收到的调用。改了 install.sh 以后跑一遍。
#
#   tools/install-test.sh                  用找得到的每一种 sh 各跑一遍整套（dash、bash --posix、busybox sh、zsh 的 sh 模式）
#   tools/install-test.sh --shell bash     只用其中一种（dash、bash、busybox、zsh）
#
# 怎么保证不碰真的系统：
# - 每一种情形一个沙箱（target/install-test/<sh>/<情形>/），HOME、TMPDIR 都指到沙箱里，环境用 env -i 清空。
# - PATH 里只有沙箱的目录：假的 curl、uname、id、ps、sudo、sysctl、pacman、makepkg、fakeroot、brew（只记下被怎么调，
#   照夹具答），加上 install.sh 要用的几个基本命令的链接。真的 sudo、pacman、makepkg、brew、curl、wget、su 都不在 PATH 里，
#   每一种 sh 开跑以前用 command -v 核对一遍，不对就停。ps 也是假的：真的 ps 会列出这台机器上真在跑的 litemiyu，
#   卸载时会去结束它们。
# - 有 bwrap 时整个套在里面：根目录只读、只有 target/install-test 可写、断网（--unshare-net）、没有控制终端（--new-session）。
#   假工具放在仓库的 target/ 下，不放 /tmp（bwrap 后挂的 /tmp 会盖掉放在那里的东西）。没有 bwrap 的照样跑，印一句没断网。
set -u
D=$(cd "$(dirname "$0")/.." && pwd)
W=$D/target/install-test
V_OLD=2026.11.2
V_NEW=2026.11.3
ONLY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --shell) ONLY=$2; shift ;;
    *) echo "用法：tools/install-test.sh [--shell dash|bash|busybox|zsh]" >&2; exit 2 ;;
  esac
  shift
done

rm -rf "$W"
mkdir -p "$W/fixtures" "$W/bin" "$W/bin-busybox" "$W/tools-arch" "$W/tools-brew"
ENV_BIN=$(command -v env)

# ---- 假工具 ----
fake() { # fake <目录> <名字>，内容从标准输入来
  cat >"$1/$2"
  chmod +x "$1/$2"
}
fake "$W/bin" curl <<'EOF'
#!/bin/sh
# 假 curl：记下调用；照地址从 $FAKE/web 里给文件。-I 的（查最新版的跳转）答 <路径>.redirect 里写的地址。
# 有 -o 的存到那里；带 O 的（-fLO）存成当前目录下地址的最后一段；都没有的写到标准输出（curl … | sh 取脚本）。
echo "curl $*" >>"$FAKE/calls"
out=""; url=""; head=0; remote=0
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift ;;
    -w|--proto) shift ;;
    -*I*) head=1 ;;
    -*O*) remote=1 ;;
    -*) ;;
    *) url=$1 ;;
  esac
  shift
done
path=${url#https://}
if [ "$head" = 1 ]; then
  if [ -f "$FAKE/web/$path.redirect" ]; then cat "$FAKE/web/$path.redirect"; exit 0; fi
  echo "curl: (6) Could not resolve host: ${path%%/*}" >&2; exit 6
fi
if [ "$remote" = 1 ]; then out=${url##*/}; fi
if [ -f "$FAKE/web/$path" ]; then
  if [ -n "$out" ]; then cp "$FAKE/web/$path" "$out"; else cat "$FAKE/web/$path"; fi
  exit 0
fi
echo "curl: (22) The requested URL returned error: 404" >&2
exit 22
EOF
fake "$W/bin" uname <<'EOF'
#!/bin/sh
case "$1" in
  -s) cat "$FAKE/os" ;;
  -m) cat "$FAKE/arch" ;;
  *) cat "$FAKE/os" ;;
esac
EOF
fake "$W/bin" id <<'EOF'
#!/bin/sh
if [ -f "$FAKE/uid" ]; then cat "$FAKE/uid"; else echo 1000; fi
EOF
fake "$W/bin" ps <<'EOF'
#!/bin/sh
# 假 ps：只列 $FAKE/ps 里写的、还活着的进程（测试自己起的 sleep），已经结束的（包括还没收尸的）不列。
echo "ps $*" >>"$FAKE/calls"
if [ -f "$FAKE/ps" ]; then
  while read -r pid rest; do
    st=$(cut -d' ' -f3 "/proc/$pid/stat" 2>/dev/null)
    if [ -n "$st" ] && [ "$st" != Z ]; then echo "$pid $rest"; fi
  done <"$FAKE/ps"
fi
EOF
mkdir -p "$W/tools-wget" "$W/tools-apt"
fake "$W/tools-wget" wget <<'EOF'
#!/bin/sh
# 假 wget（busybox 那样不认 --https-only）：-O <文件> 存到文件，-O- / -qO- 写到标准输出，--spider -S 在标准错误上印跳转。
echo "wget $*" >>"$FAKE/calls"
out=""; url=""; spider=0
while [ $# -gt 0 ]; do
  case "$1" in
    --help) exit 0 ;;
    -O) out=$2; shift ;;
    -qO-|-O-) out=- ;;
    --spider) spider=1 ;;
    -*) ;;
    *) url=$1 ;;
  esac
  shift
done
path=${url#https://}
if [ "$spider" = 1 ]; then
  if [ -f "$FAKE/web/$path.redirect" ]; then echo "  Location: $(cat "$FAKE/web/$path.redirect")" >&2; exit 0; fi
  echo "wget: bad address '${path%%/*}'" >&2; exit 1
fi
[ -f "$FAKE/web/$path" ] || { echo "wget: server returned error: HTTP/1.1 404 Not Found" >&2; exit 1; }
if [ "$out" = - ]; then cat "$FAKE/web/$path"; else cp "$FAKE/web/$path" "$out"; fi
EOF
fake "$W/tools-apt" apt-get <<'EOF'
#!/bin/sh
# 假 apt-get：install <包> 把 $FAKE/pkg-<包> 里写的那个程序链进 $FAKE/bin（这个沙箱的 PATH 里的基本命令目录）。
echo "apt-get $*" >>"$FAKE/calls"
[ "$1" = install ] || exit 100
shift
for p in "$@"; do
  [ -f "$FAKE/pkg-$p" ] || { echo "E: Unable to locate package $p" >&2; exit 100; }
  ln -sf "$(cat "$FAKE/pkg-$p")" "$FAKE/bin/"
done
EOF
fake "$W/bin" sysctl <<'EOF'
#!/bin/sh
echo 0
EOF
fake "$W/bin" sudo <<'EOF'
#!/bin/sh
# 假 sudo：记下调用，-n（不问密码）在夹具说要问密码时失败；别的照原样跑后面的命令（PATH 里只有假工具）。
echo "sudo $*" >>"$FAKE/calls"
if [ "$1" = -n ]; then
  if [ -f "$FAKE/sudo-asks" ]; then exit 1; fi
  shift
fi
exec "$@"
EOF
fake "$W/tools-arch" pacman <<'EOF'
#!/bin/sh
# 假 pacman：「装上的包」记在 $FAKE/pacman-db，程序放在 $FAKE/root/usr/bin（这个目录在 PATH 里）。
echo "pacman $*" >>"$FAKE/calls"
case "$1" in
  -Q)
    if [ -f "$FAKE/pacman-db" ]; then echo "litemiyu-bin $(cat "$FAKE/pacman-db")"; exit 0; fi
    echo "error: package '$2' was not found" >&2; exit 1 ;;
  -Qqo) if [ -f "$FAKE/owner" ]; then cat "$FAKE/owner"; exit 0; fi; exit 1 ;;
  -Qlq)
    [ -f "$FAKE/pacman-db" ] || exit 1
    echo "$FAKE/root/usr/bin/"; echo "$FAKE/root/usr/bin/litemiyu" ;;
  -U)
    shift
    for f in "$@"; do case "$f" in -*) ;; *) ver=$(cat "$f") ;; esac; done
    echo "loading packages..."; echo "(1/1) installing litemiyu-bin"
    printf '%s\n' "$ver" >"$FAKE/pacman-db"
    mkdir -p "$FAKE/root/usr/bin"
    printf '#!/bin/sh\necho "litemiyu %s"\n' "${ver%-*}" >"$FAKE/root/usr/bin/litemiyu"
    chmod +x "$FAKE/root/usr/bin/litemiyu" ;;
  -R)
    echo "removing litemiyu-bin..."
    rm -f "$FAKE/pacman-db" "$FAKE/root/usr/bin/litemiyu" ;;
  *) echo "fake pacman: unknown $*" >&2; exit 1 ;;
esac
EOF
fake "$W/tools-arch" makepkg <<'EOF'
#!/bin/sh
# 假 makepkg：照当前目录的 PKGBUILD 打一个「包」（文件里写着版本），印一大屏没用的字；夹具里有 makepkg-fails 的失败。
echo "makepkg $*" >>"$FAKE/calls"
ver="$(sed -n 's/^pkgver=//p' PKGBUILD)-$(sed -n 's/^pkgrel=//p' PKGBUILD)"
pkg="$PWD/litemiyu-bin-$ver-x86_64.pkg.tar.zst"
if [ "$1" = --packagelist ]; then echo "$pkg"; exit 0; fi
i=0
while [ $i -lt 40 ]; do echo "==> makepkg noise line $i"; i=$((i + 1)); done
if [ -f "$FAKE/makepkg-fails" ]; then
  echo "==> ERROR: A failure occurred in package()."
  echo "    Aborting..."
  exit 4
fi
printf '%s\n' "$ver" >"$pkg"
echo "==> Finished making: litemiyu-bin $ver"
EOF
fake "$W/tools-arch" fakeroot <<'EOF'
#!/bin/sh
exec "$@"
EOF
fake "$W/tools-brew" brew <<'EOF'
#!/bin/sh
# 假 brew：装上的版本记在 $FAKE/brew-db，最新版是 $FAKE/brew-latest，程序放在 $FAKE/brew/bin。
echo "brew $*" >>"$FAKE/calls"
case "$1" in
  list)
    [ -f "$FAKE/brew-db" ] || exit 1
    if [ "$2" = --versions ]; then echo "litemiyu $(cat "$FAKE/brew-db")"; fi ;;
  --prefix) echo "$FAKE/brew" ;;
  install|upgrade)
    latest=$(cat "$FAKE/brew-latest")
    if [ "$1" = upgrade ] && [ "$(cat "$FAKE/brew-db")" = "$latest" ]; then
      echo "Warning: miyu-agent/tap/litemiyu $latest already installed" >&2; exit 0
    fi
    echo "==> Fetching miyu-agent/tap/litemiyu"; echo "==> Pouring litemiyu--$latest.arm64_sequoia.bottle.tar.gz"
    printf '%s\n' "$latest" >"$FAKE/brew-db"
    mkdir -p "$FAKE/brew/bin"
    printf '#!/bin/sh\necho "litemiyu %s"\n' "$latest" >"$FAKE/brew/bin/litemiyu"
    chmod +x "$FAKE/brew/bin/litemiyu" ;;
  uninstall) echo "Uninstalling litemiyu..."; rm -f "$FAKE/brew-db" "$FAKE/brew/bin/litemiyu" ;;
  *) echo "fake brew: unknown $*" >&2; exit 1 ;;
esac
EOF

# install.sh 和假工具要用的基本命令：一份链到这台机器的，一份链到 busybox 的（busybox sh 那一遍用，像 Alpine）。
BASICS="sh sed awk tar gzip mktemp ln rm mv mkdir cat cp chmod head tail grep cut tr wc basename dirname readlink sha256sum true env"
for c in $BASICS; do
  p=$(type -P "$c") || { echo "这台机器上没有 $c" >&2; exit 1; }
  ln -s "$p" "$W/bin/$c"
done
BUSYBOX=$(command -v busybox || { [ -x /usr/lib/initcpio/busybox ] && echo /usr/lib/initcpio/busybox; } || true)
cp -P "$W"/bin/{curl,uname,id,ps,sysctl,sudo} "$W/bin-busybox/"
FROM_HOST=""
if [ -n "$BUSYBOX" ]; then
  # 精简的 busybox（例如 mkinitcpio 带的那一份没有 tr）缺的 applet 用这台机器的，印出来是哪几个。
  for c in $BASICS; do
    if "$BUSYBOX" --list | grep -qx "$c"; then ln -s "$BUSYBOX" "$W/bin-busybox/$c"
    else ln -s "$(type -P "$c")" "$W/bin-busybox/$c"; FROM_HOST="$FROM_HOST $c"; fi
  done
fi

# ---- 夹具：两版发行包、校验文件、最新版的跳转、AUR 的 info 和快照 ----
F=$W/fixtures
GH=github.com/miyu-agent/litemiyu/releases
prog() { # prog <版本> <好的: 1|0>：压缩包里的 litemiyu，一个答 --version、会撤 shell 集成的小脚本
  if [ "$2" = 1 ]; then
    printf '#!/bin/sh\ncase "$1" in\n  --version) echo "litemiyu %s" ;;\n' "$1"
    printf '  shellhook) echo "shellhook $*" >>"$FAKE/calls"; [ ! -f "$FAKE/hook-fails" ] || exit 1; f="$HOME/.bashrc"\n    awk '"'"'/# >>> litemiyu shellhook >>>/{s=1;next} /# <<< litemiyu shellhook <<</{s=0;next} !s'"'"' "$f" >"$f.new" && mv "$f.new" "$f" ;;\nesac\n'
  else
    printf '#!/bin/sh\necho "litemiyu: cannot execute binary file: Exec format error" >&2\nexit 126\n'
  fi
}
release() { # release <web 根> <版本> <好的> [平台]
  r=$1/$GH/download/v$2; n=litemiyu-$2-${4:-linux-x86_64}
  mkdir -p "$r" "$F/build/$n"
  prog "$2" "$3" >"$F/build/$n/litemiyu"; chmod +x "$F/build/$n/litemiyu"
  echo license >"$F/build/$n/LICENSE"
  tar -czf "$r/$n.tar.gz" -C "$F/build" "$n"
  rm -rf "$F/build"
  (cd "$r" && sha256sum litemiyu-*.tar.gz >SHA256SUMS)
}
mkdir -p "$F/web/$GH" "$F/web-bad/$GH"
release "$F/web" "$V_OLD" 1
release "$F/web" "$V_OLD" 1 macos-aarch64
release "$F/web" "$V_NEW" 1
release "$F/web-bad" "$V_NEW" 0
# 发行版页面上旧版的 Arch 包（假 pacman -U 认的是文件里写的版本），和短链给的脚本本身（curl … | sh 时取的那一份）。
echo "$V_OLD-1" >"$F/web/$GH/download/v$V_OLD/litemiyu-$V_OLD-1-x86_64.pkg.tar.zst"
mkdir -p "$(dirname "$F/web/shorin.xyz/litemiyusetup")"
cp "$D/install.sh" "$F/web/shorin.xyz/litemiyusetup"
for web in "$F/web" "$F/web-bad"; do
  echo "https://github.com/miyu-agent/litemiyu/releases/tag/v$V_NEW" >"$web/$GH/latest.redirect"
done
mkdir -p "$F/web/aur.archlinux.org/rpc/v5" "$F/web/aur.archlinux.org/cgit/aur.git/snapshot" "$F/aur/litemiyu-bin"
printf '{"resultcount":1,"results":[{"Name":"litemiyu-bin","Version":"%s-1"}]}\n' "$V_NEW" >"$F/web/aur.archlinux.org/rpc/v5/info?arg[]=litemiyu-bin"
printf 'pkgname=litemiyu-bin\npkgver=%s\npkgrel=1\n' "$V_NEW" >"$F/aur/litemiyu-bin/PKGBUILD"
printf 'pkgbase = litemiyu-bin\n\tpkgver = %s\n\tpkgrel = 1\n' "$V_NEW" >"$F/aur/litemiyu-bin/.SRCINFO"
tar -czf "$F/web/aur.archlinux.org/cgit/aur.git/snapshot/litemiyu-bin.tar.gz" -C "$F/aur" litemiyu-bin

# ---- 沙箱 ----
WRAP=()
NET="断网（bwrap --unshare-net）"
if command -v bwrap >/dev/null 2>&1 &&
   bwrap --ro-bind / / --bind "$W" "$W" --dev /dev --proc /proc --unshare-net --new-session --die-with-parent true 2>/dev/null; then
  WRAP=(bwrap --ro-bind / / --bind "$W" "$W" --dev /dev --proc /proc --unshare-net --new-session --die-with-parent --)
elif command -v setsid >/dev/null 2>&1; then
  WRAP=(setsid -w); NET="没有 bwrap（或者用不了），没有断网；PATH 里没有真的 curl、wget"
else
  NET="没有 bwrap、setsid，没有断网；没有终端可确认的那一条跳过"
fi

C=""; CASE=""; BAD=0; FAILS=0; RUNS=0; RC=0
LOCALE=(LANG=zh_CN.UTF-8); EXTRA=(); TOOLS=""
# new_case <名字> [arch|brew]：新的沙箱。第二个参数决定 PATH 里有没有 pacman/makepkg/fakeroot、brew。
new_case() {
  finish_case
  CASE=$1; C=$W/$SHN/$1; BAD=0
  mkdir -p "$C/home" "$C/tmp" "$C/state"
  cp -r "$F/web" "$C/state/web"
  echo Linux >"$C/state/os"; echo x86_64 >"$C/state/arch"
  case "${2:-}" in
    arch) TOOLS=$W/tools-arch: ;;
    brew) TOOLS=$W/tools-brew:; echo Darwin >"$C/state/os"; echo arm64 >"$C/state/arch"; echo "$V_NEW" >"$C/state/brew-latest" ;;
    *) TOOLS="" ;;
  esac
  LOCALE=(LANG=zh_CN.UTF-8); EXTRA=(); RUNS_IN_CASE=0; CBIN=""
}
# case_bin <不要的命令…>：这一组用自己的基本命令目录（$C/state/bin，假 apt-get 往这里装），去掉列出的几个。
case_bin() {
  mkdir -p "$C/state/bin"
  for f in "$SBIN"/*; do
    n=${f##*/}
    for x in "$@"; do [ "$n" = "$x" ] && continue 2; done
    cp -P "$f" "$C/state/bin/"
  done
  CBIN=$C/state/bin
}
finish_case() {
  [ -n "$CASE" ] || return 0
  RUNS=$((RUNS + 1))
  if [ "$BAD" = 0 ]; then echo "  过    $SHN：$CASE"; else FAILS=$((FAILS + 1)); fi
  CASE=""
}
sandbox_env() {
  printf '%s\n' HOME="$C/home" PATH="$TOOLS${CBIN:-$SBIN}:$C/state/root/usr/bin:$C/state/brew/bin" TMPDIR="$C/tmp" \
    FAKE="$C/state" SHELL=/bin/bash TERM=dumb "${LOCALE[@]}" "${EXTRA[@]}"
}
# inst <参数…>：在沙箱里从文件跑一次 install.sh（sh <文件> <参数>）。输出在 $C/out（标准输出和标准错误合在一起），
# 退出码在 RC，假工具收到的调用在 $C/state/calls。
inst() {
  : >"$C/state/calls"
  mapfile -t envs < <(sandbox_env)
  "${WRAP[@]}" "$ENV_BIN" -i "${envs[@]}" "${SHCMD[@]}" "$D/install.sh" "$@" >"$C/out" 2>&1 </dev/null
  RC=$?
  keep_out
}
keep_out() { RUNS_IN_CASE=$((${RUNS_IN_CASE:-0} + 1)); cp "$C/out" "$C/out.$RUNS_IN_CASE"; }
# inst_pipe <参数…>：像 curl … | sh -s -- <参数> 那样从管道跑一次（cat install.sh | sh -s -- <参数>）。
inst_pipe() {
  : >"$C/state/calls"
  mapfile -t envs < <(sandbox_env)
  cat "$D/install.sh" | "${WRAP[@]}" "$ENV_BIN" -i "${envs[@]}" "${SHCMD[@]}" -s -- "$@" >"$C/out" 2>&1
  RC=$?
  keep_out
}
# run_line <一行命令>：把屏幕上印出来的那一行原样交给沙箱里的 sh -c，在 $C/work 里跑，像人把它复制到终端里。
# PATH 里的 sh 是这一套正在测的那一种 sh，curl 是假的（短链给的是 install.sh 本身）。输出、退出码照 inst。
run_line() {
  : >"$C/state/calls"
  mkdir -p "$C/work"
  mapfile -t envs < <(sandbox_env)
  (cd "$C/work" && "${WRAP[@]}" "$ENV_BIN" -i "${envs[@]}" "${SHCMD[@]}" -c "$1") >"$C/out" 2>&1 </dev/null
  RC=$?
  keep_out
}
# printed <字>：印出来的命令：输出里含这段字的那一行的下一行，必须正好缩进四格、只有 ASCII（能整行复制，行里不夹中文的
# 标点），去掉缩进放进 CMD。
printed() {
  CMD=$(awk -v h="$1" 'f { print; exit } index($0, h) { f = 1 }' "$C/out")
  case "$CMD" in
    "    "[!\ ]*) CMD=${CMD#    } ;;
    *) no "「$1」下一行不是缩进四格的命令：「$CMD」"; CMD=""; return 1 ;;
  esac
  if [ "$(LC_ALL=C tr -d '\000-\177' <<<"$CMD" | wc -c)" != 0 ]; then no "印出来的命令里有非 ASCII 的字：$CMD"; fi
  return 0
}
# label_cmd <标签>：成功的结尾「更新」「卸载」那一列后面的命令，放进 CMD。
label_cmd() {
  CMD=$(sed -n "s/^  $1  *//p" "$C/out" | head -n 1)
  [ -n "$CMD" ] || no "没有「$1」那一行"
}
# check_listed_lines <文件> <说明那一行里的字>：说明下面印的「    行号:内容」每一行都和文件里的那一行一样；然后照着把这几行
# 从文件里删掉（像人照提示去删）。
check_listed_lines() {
  local file=$1 nums="" l n text
  while IFS= read -r l; do
    n=${l%%:*}; n=${n#    }; text=${l#*:}
    [ "$(sed -n "${n}p" "$file")" = "$text" ] || no "印出来的第 $n 行「$text」和文件里的「$(sed -n "${n}p" "$file")」不一样"
    nums="$nums $n"
  done < <(awk -v h="$2" 'f && /^    [0-9]+:/ { print; next } f { exit } index($0, h) { f = 1 }' "$C/out")
  [ -n "$nums" ] || { no "「$2」下面没有列出行"; return; }
  awk -v list="$nums" 'BEGIN { split(list, a, " "); for (i in a) d[a[i]] = 1 } !(FNR in d)' "$file" >"$file.new" && mv "$file.new" "$file"
}
# cmd_is <应该是的命令>：CMD 就是这一条。
cmd_is() { [ "$CMD" = "$1" ] || no "印出来的命令是「$CMD」，应该是「$1」"; }
# no <说明>：这一组没过。头一次没过时印出这一次的输出。
no() {
  echo "  没过  $SHN：$CASE：$1"
  if [ "$BAD" = 0 ]; then sed 's/^/        | /' "$C/out" | head -n 60; fi
  BAD=1
}
rc_is() { [ "$RC" = "$1" ] || no "退出码是 $RC，应该是 $1"; }
has() { grep -Fxq -- "$1" "$C/out" || no "输出里没有这一行：$1"; }
has_text() { grep -Fq -- "$1" "$C/out" || no "输出里没有：$1"; }
lacks() { if grep -Fq -- "$1" "$C/out"; then no "输出里不该有：$1"; fi; }
# end_is <一行>：结尾那一行（顶格、以符号开头的行）只有一行，就是这一行。
end_is() {
  ends=$(grep -E '^(✓|✗|!|\[ok\]|\[failed\]) ' "$C/out")
  [ "$ends" = "$1" ] || no "结尾那一行是「$ends」，应该是「$1」"
}
# in_order <一行>…：这几行都在，而且照这个次序。
in_order() {
  last=0
  for l in "$@"; do
    n=$(grep -Fxn -- "$l" "$C/out" | head -n 1 | cut -d: -f1)
    if [ -z "$n" ]; then no "输出里没有这一行：$l"; return; fi
    if [ "$n" -le "$last" ]; then no "次序不对：$l"; return; fi
    last=$n
  done
}
called() { grep -Fq -- "$1" "$C/state/calls" || { no "假工具没有收到：$1"; sed 's/^/        calls| /' "$C/state/calls"; }; }
not_called() { if grep -Fq -- "$1" "$C/state/calls"; then no "假工具不该收到：$1"; fi; }
# called_before <甲> <乙>：调用记录里甲在乙前面。
called_before() {
  a=$(grep -Fn -- "$1" "$C/state/calls" | head -n 1 | cut -d: -f1)
  b=$(grep -Fn -- "$2" "$C/state/calls" | head -n 1 | cut -d: -f1)
  if [ -z "$a" ] || [ -z "$b" ] || [ "$a" -ge "$b" ]; then no "调用的次序不对：「$1」应该在「$2」前面"; fi
}
is_file() { [ -f "$1" ] || no "应该有文件 ${1#"$C"/}"; }
is_gone() { if [ -e "$1" ] || [ -L "$1" ]; then no "不该有 ${1#"$C"/}"; fi; }
link_is() { [ "$(readlink "$1")" = "$2" ] || no "${1#"$C"/} 指向 $(readlink "$1")，应该指向 $2"; }
same() { [ "$1" = "$2" ] || no "$3：是「$1」，应该是「$2」"; }
no_ctrl() {
  if grep -q $'\033' "$C/out"; then no "不是终端，输出里却有 ESC"; fi
  if grep -q $'\r' "$C/out"; then no "不是终端，输出里却有回车"; fi
}
logs_left() { find "$C/tmp" -maxdepth 1 -name 'litemiyu-install.*' | wc -l; }
# kept_log：失败的结尾印了记录文件的路径，那个文件还在，里面有 $1。
kept_log() {
  p=$(sed -n 's/^  \(完整的输出\|Full output\)  //p' "$C/out")
  if [ -z "$p" ]; then no "结尾没有印记录文件的路径"; return; fi
  [ -f "$p" ] || { no "记录文件 $p 不在了"; return; }
  grep -Fq -- "$1" "$p" || no "记录文件里没有：$1"
}

H_BIN='~/.local/bin/litemiyu'
OK='✓'; NO='✗'

run_suite() {
  # 开跑以前：沙箱里找到的 sudo、makepkg、pacman、brew、curl 等必须是假的（或者没有）。
  C=$W/$SHN/check; mkdir -p "$C/state"; TOOLS="$W/tools-arch:$W/tools-brew:"; LOCALE=(LANG=C); EXTRA=()
  mapfile -t envs < <(sandbox_env)
  found=$("$ENV_BIN" -i "${envs[@]}" "${SHCMD[@]}" -c \
    'for c in sudo su makepkg pacman fakeroot brew curl wget uname id ps sysctl doas; do command -v "$c" || true; done')
  while read -r p; do
    case "$p" in "$W"/*) ;; *) echo "  停：沙箱里的 $p 不是假的，不跑 $SHN 这一套" >&2; FAILS=$((FAILS + 1)); return ;; esac
  done <<<"$found"
  [ "$(grep -c . <<<"$found")" = 10 ] || { echo "  停：沙箱里少了假工具：$found" >&2; FAILS=$((FAILS + 1)); return; }

  FILE_CMD="sh $D/install.sh"
  PIPE_CMD="curl -fsSL https://shorin.xyz/litemiyusetup | sh"

  # ---- 装到 ~/.local ----
  new_case local-ok
  inst
  rc_is 0
  end_is "$OK 安装成功：LiteMiyu $V_NEW"
  in_order "LiteMiyu 安装程序" "  方式    下载发行包，安装到 ~/.local" "  版本    $V_NEW" \
    "  $OK 核对校验和" "  $OK 安装到 ~/.local/lib/litemiyu" "  $OK 建立命令 $H_BIN" \
    "  $OK 把 ~/.local/bin 加进 PATH（~/.bashrc）" "  $OK 试运行：litemiyu $V_NEW" "$OK 安装成功：LiteMiyu $V_NEW" \
    "  开始使用    litemiyu" "              （PATH 在新打开的终端里才生效，请先打开一个新的终端）" \
    "  更新        $PIPE_CMD" "  卸载        $PIPE_CMD -s -- uninstall"
  grep -Eq "^  $OK 下载 litemiyu-$V_NEW-linux-x86_64\.tar\.gz（[0-9.]+ (B|kB|MB)）$" "$C/out" || no "没有下载那一步（带大小）"
  no_ctrl
  link_is "$C/home/.local/bin/litemiyu" "$C/home/.local/lib/litemiyu/current/litemiyu"
  link_is "$C/home/.local/lib/litemiyu/current" "releases/litemiyu-$V_NEW-linux-x86_64"
  same "$(cat "$C/home/.local/lib/litemiyu/receipt" 2>&1)" \
    "$(printf 'version=%s\nrelease=litemiyu-%s-linux-x86_64\nbin=%s' "$V_NEW" "$V_NEW" "$C/home/.local/bin/litemiyu")" "收据"
  same "$(grep -c 'added by the litemiyu installer: put' "$C/home/.bashrc" 2>&1)" 1 ".bashrc 里加 PATH 的段数"
  grep -Fxq "export PATH=\"$C/home/.local/bin:\$PATH\"" "$C/home/.bashrc" || no ".bashrc 里没有 export PATH 那一行"
  called "releases/latest"; called "SHA256SUMS"
  same "$(logs_left)" 0 "成功以后留下的记录文件"
  lacks "litemiyu-install."

  # 结尾的「更新」「卸载」是留给以后用的：从文件跑的也印短链的那一种（那个文件以后可能不在了）。原样拿去跑（假 curl 给的是
  # 这一份脚本）：更新的说已经是最新版；卸载的在没有终端时要 --yes，印出来的带 --yes 的（这时是从管道跑的）真的卸掉。
  label_cmd "更新"; cmd_is "$PIPE_CMD"; up=$CMD
  label_cmd "卸载"; cmd_is "$PIPE_CMD -s -- uninstall"; un=$CMD
  lacks "  更新        sh "; lacks "  卸载        sh "
  run_line "$up"
  rc_is 0
  end_is "$OK 已经是最新版：LiteMiyu $V_NEW"
  not_called ".tar.gz"
  same "$(grep -c 'added by the litemiyu installer: put' "$C/home/.bashrc")" 1 "再跑一次以后 .bashrc 里加 PATH 的段数"
  same "$(logs_left)" 0 "已经是最新版以后留下的记录文件"
  if [ ${#WRAP[@]} -gt 0 ]; then
    run_line "$un"
    rc_is 1
    end_is "$NO 没有卸载：没有可以用来确认的终端"
    printed "加上 --yes 再运行"; cmd_is "$PIPE_CMD -s -- uninstall --yes"
    called "curl -fsSL https://shorin.xyz/litemiyusetup"
    is_file "$C/home/.local/lib/litemiyu/receipt"
    run_line "$CMD"
    rc_is 0
    end_is "$OK 已卸载 LiteMiyu"
    is_gone "$C/home/.local/lib/litemiyu"; is_gone "$C/home/.local/bin/litemiyu"
  fi

  # ---- 从管道跑（curl … | sh）：印出来的是 curl … | sh -s -- … 那一种，原样跑（假 curl 给的是脚本本身）也做成了 ----
  new_case pipe
  inst_pipe
  rc_is 0
  end_is "$OK 安装成功：LiteMiyu $V_NEW"
  label_cmd "更新"; cmd_is "$PIPE_CMD"; up=$CMD
  label_cmd "卸载"; cmd_is "$PIPE_CMD -s -- uninstall"; un=$CMD
  lacks "install.sh"
  run_line "$up"
  rc_is 0
  end_is "$OK 已经是最新版：LiteMiyu $V_NEW"
  called "curl -fsSL https://shorin.xyz/litemiyusetup"
  if [ ${#WRAP[@]} -gt 0 ]; then
    run_line "$un"
    rc_is 1
    printed "加上 --yes 再运行"; cmd_is "$PIPE_CMD -s -- uninstall --yes"
    run_line "$CMD"
    rc_is 0
    end_is "$OK 已卸载 LiteMiyu"
    is_gone "$C/home/.local/lib/litemiyu"
  fi
  # 用法错时的例子也是管道的那一种；第一条（安装）原样跑能装上
  inst_pipe --bogus
  rc_is 2
  has "错误：不认识的参数 --bogus"
  printed "安装；已经安装过时，更新到最新版："; cmd_is "$PIPE_CMD"
  run_line "$CMD"
  rc_is 0
  end_is "$OK 安装成功：LiteMiyu $V_NEW"

  # ---- 没有 curl、只有 wget 的机器从管道跑：印出来的是 wget -qO- … | sh ----
  new_case pipe-wget
  case_bin curl; TOOLS=$W/tools-wget:
  inst_pipe
  rc_is 0
  end_is "$OK 安装成功：LiteMiyu $V_NEW"
  label_cmd "卸载"; cmd_is "wget -qO- https://shorin.xyz/litemiyusetup | sh -s -- uninstall"
  if [ ${#WRAP[@]} -gt 0 ]; then
    run_line "$CMD"
    rc_is 1
    printed "加上 --yes 再运行"; cmd_is "wget -qO- https://shorin.xyz/litemiyusetup | sh -s -- uninstall --yes"
    run_line "$CMD"
    rc_is 0
    end_is "$OK 已卸载 LiteMiyu"
    called "wget -qO- https://shorin.xyz/litemiyusetup"
    is_gone "$C/home/.local/lib/litemiyu"
  fi

  # ---- --no-modify-path：印出把 ~/.local/bin 加进 PATH 的那一条，照 shell 选文件；原样跑以后新的 shell 找得到 litemiyu ----
  for shell_case in bash zsh sh fish; do
    new_case "no-modify-path-$shell_case"
    case "$shell_case" in
      bash) EXTRA=(SHELL=/bin/bash); rcf=.bashrc ;;
      zsh) EXTRA=(SHELL=/usr/bin/zsh); rcf=.zshrc ;;
      sh) EXTRA=(SHELL=/bin/sh); rcf=.profile ;;
      fish) EXTRA=(SHELL=/usr/bin/fish); rcf="" ;;
    esac
    inst --no-modify-path
    rc_is 0
    end_is "$OK 安装成功：LiteMiyu $V_NEW"
    has "  开始使用    $H_BIN"
    label_cmd "更新"; cmd_is "$PIPE_CMD -s -- --no-modify-path"
    lacks "加进 PATH"
    is_gone "$C/home/.bashrc"; is_gone "$C/home/.config/fish"
    if [ "$shell_case" = fish ]; then
      printed "它把 PATH 的设置写进 fish 的配置，加完以后重新打开终端："
      cmd_is "mkdir -p ~/.config/fish/conf.d && echo 'fish_add_path -g \"\$HOME/.local/bin\"' >> ~/.config/fish/conf.d/local-bin-path.fish"
      run_line "$CMD"
      rc_is 0
      if command -v fish >/dev/null 2>&1; then
        # 照印出来的命令加好以后，新开的 fish 里找得到 litemiyu（这台机器的系统配置也照常读）
        mapfile -t envs < <(sandbox_env)
        found=$("${WRAP[@]}" "$ENV_BIN" -i "${envs[@]}" "$(command -v fish)" -c 'command -v litemiyu' 2>&1)
        same "$found" "$C/home/.local/bin/litemiyu" "新开的 fish 里找到的 litemiyu"
      else
        echo "  （没有 fish，没有核对新开的 fish 里找不找得到）"
      fi
    else
      if [ "$shell_case" = sh ]; then hint="加完以后重新登录："; else hint="加完以后重新打开终端："; fi
      has "  它在 ~/$rcf 的末尾加一行 PATH 的设置，$hint"
      printed "$hint"; cmd_is "echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ~/$rcf"
      run_line "$CMD"
      rc_is 0
      same "$(cat "$C/home/$rcf")" 'export PATH="$HOME/.local/bin:$PATH"' "照印出来的命令加进 ~/$rcf 的内容"
      # 新开的 shell 读这个文件以后找得到 litemiyu（只用沙箱的 HOME 和 PATH）
      found=$("$ENV_BIN" -i HOME="$C/home" PATH="${CBIN:-$SBIN}" "${SHCMD[@]}" -c ". ~/$rcf; command -v litemiyu" 2>&1)
      same "$found" "$C/home/.local/bin/litemiyu" "读过 ~/$rcf 的 shell 找到的 litemiyu"
    fi
  done

  # ---- 写错了参数：用法后面是几条常用的完整命令，原样跑都做成了 ----
  new_case usage
  inst --bogus
  rc_is 2
  has "错误：不认识的参数 --bogus"
  has_text "用法：install.sh"
  printed "安装；已经安装过时，更新到最新版："; cmd_is "$FILE_CMD"; c_install=$CMD
  printed "安装指定的版本（把 2026.11.3 换成你要的版本号）："; cmd_is "$FILE_CMD --version 2026.11.3"; c_version=$CMD
  printed "卸载，保留配置和数据："; cmd_is "$FILE_CMD uninstall"
  printed "卸载，并删除配置和数据："; cmd_is "$FILE_CMD purge"
  has "                      https://github.com/miyu-agent/litemiyu/releases"
  run_line "$c_version"
  rc_is 0
  end_is "$OK 安装成功：LiteMiyu 2026.11.3"
  not_called "releases/latest"
  run_line "$c_install"
  rc_is 0
  end_is "$OK 已经是最新版：LiteMiyu $V_NEW"
  inst --help
  rc_is 0
  printed "卸载，保留配置和数据："; cmd_is "$FILE_CMD uninstall"

  # ---- --version 后面没有跟版本号：印出带例子的完整命令和发行版页面；原样跑能装上 ----
  new_case version-missing
  inst --version
  rc_is 1
  printed "错误：--version 后面要跟版本号，例如："; cmd_is "$FILE_CMD --version 2026.11.3"
  has "  请把 2026.11.3 换成你要的版本号。版本号在发行版页面上："
  has "    https://github.com/miyu-agent/litemiyu/releases"
  run_line "$CMD"
  rc_is 0
  end_is "$OK 安装成功：LiteMiyu 2026.11.3"

  # ---- 指定的版本下载不了：指到发行版页面，再运行的命令带着这个版本号 ----
  new_case version-not-found
  inst --version 2099.1.1
  rc_is 1
  end_is "$NO 安装没有完成：无法下载 litemiyu-2099.1.1-linux-x86_64.tar.gz"
  printed "请确认发行版页面上有 2099.1.1 这一版："; cmd_is "https://github.com/miyu-agent/litemiyu/releases"
  printed "版本号没有错的话，请确认这台机器能打开 https://github.com，然后再运行一次："; cmd_is "$FILE_CMD --version 2099.1.1"
  in_order "  没有改动你的系统。" "  请确认发行版页面上有 2099.1.1 这一版："

  # ---- ~/.local/bin/litemiyu 是别的文件：印出改名的 mv 和再运行的命令，原样跑以后装上了 ----
  new_case bin-exists
  mkdir -p "$C/home/.local/bin"; echo 'not ours' >"$C/home/.local/bin/litemiyu"; echo old >"$C/home/.local/bin/litemiyu.bak"
  inst --no-modify-path
  rc_is 1
  end_is "$NO 没有安装：$H_BIN 已经存在，而且不是这个脚本安装的"
  printed "请先把它改名移走，例如改成 litemiyu.bak2："; cmd_is "mv ~/.local/bin/litemiyu ~/.local/bin/litemiyu.bak2"
  mv_cmd=$CMD
  printed "再运行一次："; cmd_is "$FILE_CMD --no-modify-path"; again_cmd=$CMD
  run_line "$mv_cmd"
  rc_is 0
  same "$(cat "$C/home/.local/bin/litemiyu.bak2" 2>&1)" "not ours" "改名以后的文件"
  same "$(cat "$C/home/.local/bin/litemiyu.bak" 2>&1)" "old" "原来的 .bak 没有被盖掉"
  run_line "$again_cmd"
  rc_is 0
  end_is "$OK 安装成功：LiteMiyu $V_NEW"
  link_is "$C/home/.local/bin/litemiyu" "$C/home/.local/lib/litemiyu/current/litemiyu"

  # ---- 换过位置的（LITEMIYU_BIN_DIR、LITEMIYU_LIB_DIR）：印出来的卸载命令带着这两个变量，在没设它们的终端里也卸得掉 ----
  new_case custom-dirs
  EXTRA=(LITEMIYU_BIN_DIR="$C/apps/bin" LITEMIYU_LIB_DIR="$C/apps/lib")
  inst --no-modify-path
  rc_is 0
  label_cmd "卸载"; cmd_is "curl -fsSL https://shorin.xyz/litemiyusetup | LITEMIYU_BIN_DIR=$C/apps/bin LITEMIYU_LIB_DIR=$C/apps/lib sh -s -- uninstall"
  EXTRA=()
  if [ ${#WRAP[@]} -gt 0 ]; then
    run_line "$CMD"
    rc_is 1
    printed "加上 --yes 再运行"; cmd_is "curl -fsSL https://shorin.xyz/litemiyusetup | LITEMIYU_BIN_DIR=$C/apps/bin LITEMIYU_LIB_DIR=$C/apps/lib sh -s -- uninstall --yes"
    run_line "$CMD"
    rc_is 0
    end_is "$OK 已卸载 LiteMiyu"
    is_gone "$C/apps/lib"; is_gone "$C/apps/bin/litemiyu"
  fi

  # ---- 没有 curl、wget：印出这台机器的包管理器装 curl 的命令和再运行的命令，原样跑以后装上了 ----
  new_case no-fetch
  case_bin curl; TOOLS=$W/tools-apt:; echo "$W/bin/curl" >"$C/state/pkg-curl"
  inst
  rc_is 1
  end_is "$NO 没有安装：需要 curl 或 wget"
  printed "请先用下面这一条装上 curl："; cmd_is "sudo apt-get install curl"; pkg=$CMD
  printed "装好以后再运行："; cmd_is "$FILE_CMD"; again_cmd=$CMD
  run_line "$pkg"
  rc_is 0
  called "sudo apt-get install curl"
  run_line "$again_cmd"
  rc_is 0
  end_is "$OK 安装成功：LiteMiyu $V_NEW"

  new_case no-sha
  case_bin sha256sum; TOOLS=$W/tools-apt:; echo "$(type -P sha256sum)" >"$C/state/pkg-coreutils"
  inst
  rc_is 1
  end_is "$NO 没有安装：需要 sha256sum 或 shasum 来核对下载的文件"
  printed "装好以后再运行："; cmd_is "$FILE_CMD"; again_cmd=$CMD
  printed "请先用下面这一条装上 coreutils："; cmd_is "sudo apt-get install coreutils"
  run_line "$CMD"
  rc_is 0
  run_line "$again_cmd"
  rc_is 0
  end_is "$OK 安装成功：LiteMiyu $V_NEW"

  # ---- 更新：先装旧版，再跑一次 ----
  new_case local-update
  inst --version "$V_OLD"
  rc_is 0
  end_is "$OK 安装成功：LiteMiyu $V_OLD"
  not_called "releases/latest"
  inst
  rc_is 0
  end_is "$OK 已更新：$V_OLD → $V_NEW"
  has "  版本    $V_OLD → $V_NEW"
  has "  $OK 试运行：litemiyu $V_NEW"
  lacks "加进 PATH"   # 第一次已经加过了（标记在），这一次不再印那一步
  same "$(grep -c 'added by the litemiyu installer: put' "$C/home/.bashrc")" 1 "更新以后 .bashrc 里加 PATH 的段数"
  link_is "$C/home/.local/lib/litemiyu/current" "releases/litemiyu-$V_NEW-linux-x86_64"
  is_file "$C/home/.local/lib/litemiyu/releases/litemiyu-$V_OLD-linux-x86_64/litemiyu"
  grep -qx "version=$V_NEW" "$C/home/.local/lib/litemiyu/receipt" || no "收据里不是新版"

  # ---- 校验和不对 ----
  new_case local-badsum
  echo "0000000000000000000000000000000000000000000000000000000000000000  litemiyu-$V_NEW-linux-x86_64.tar.gz" \
    >"$C/state/web/$GH/download/v$V_NEW/SHA256SUMS"
  inst
  rc_is 1
  end_is "$NO 安装没有完成：下载的文件和校验和不一致"
  in_order "  $NO 核对校验和" "$NO 安装没有完成：下载的文件和校验和不一致" "  没有改动你的系统。"
  is_gone "$C/home/.local/lib/litemiyu"; is_gone "$C/home/.local/bin/litemiyu"; is_gone "$C/home/.bashrc"
  kept_log "SHA256SUMS"
  no_ctrl
  # 结尾最后是再运行的命令；校验文件好了以后，原样跑能装上
  in_order "  没有改动你的系统。" "  下载的文件可能不完整，请再运行一次："
  printed "下载的文件可能不完整，请再运行一次："; cmd_is "$FILE_CMD"
  cp "$F/web/$GH/download/v$V_NEW/SHA256SUMS" "$C/state/web/$GH/download/v$V_NEW/SHA256SUMS"
  run_line "$CMD"
  rc_is 0
  end_is "$OK 安装成功：LiteMiyu $V_NEW"

  # ---- 下载失败 ----
  new_case local-download-fails
  rm "$C/state/web/$GH/download/v$V_NEW/litemiyu-$V_NEW-linux-x86_64.tar.gz"
  inst --no-modify-path
  rc_is 1
  end_is "$NO 安装没有完成：无法下载 litemiyu-$V_NEW-linux-x86_64.tar.gz"
  has "  $NO 下载 litemiyu-$V_NEW-linux-x86_64.tar.gz"
  has "    curl: (22) The requested URL returned error: 404"
  has "  没有改动你的系统。"
  kept_log "404"
  is_gone "$C/home/.local/lib/litemiyu"
  printed "请确认这台机器能打开 https://github.com，然后再运行一次："; cmd_is "$FILE_CMD --no-modify-path"

  # ---- 查不到最新版（连不上 GitHub）----
  new_case local-offline
  rm "$C/state/web/$GH/latest.redirect"
  inst
  rc_is 1
  end_is "$NO 安装没有完成：无法连接 GitHub"
  has "  $NO 查询最新的版本"
  has "  没有改动你的系统。"
  printed "请确认这台机器能打开 https://github.com，然后再运行一次："; cmd_is "$FILE_CMD"
  cp "$F/web/$GH/latest.redirect" "$C/state/web/$GH/latest.redirect"   # 网通了
  run_line "$CMD"
  rc_is 0
  end_is "$OK 安装成功：LiteMiyu $V_NEW"

  # ---- 试运行失败 ----
  new_case local-run-fails
  rm -rf "$C/state/web"; cp -r "$F/web-bad" "$C/state/web"
  inst
  rc_is 1
  end_is "$NO 安装没有完成：程序装上了但是运行不了"
  has "  $NO 试运行"
  has "    litemiyu: cannot execute binary file: Exec format error"
  has "  程序装在 $H_BIN，但是这台机器运行不了它。"
  has "  卸载        $PIPE_CMD -s -- uninstall"
  lacks "没有改动你的系统"
  lacks "再运行一次"   # 再运行一次也一样运行不了：只给卸载的命令
  is_file "$C/home/.local/lib/litemiyu/receipt"

  # ---- 英文、不是 UTF-8：只有 ASCII ----
  new_case local-english-ascii
  LOCALE=(LC_ALL=C)
  inst
  rc_is 0
  end_is "[ok] Installed: LiteMiyu $V_NEW"
  in_order "LiteMiyu installer" "  Method   release archive, installed into ~/.local" "  Version  $V_NEW" \
    "  [ok] Verify the checksum" "  [ok] Test run: litemiyu $V_NEW" "[ok] Installed: LiteMiyu $V_NEW" \
    "  Update      $PIPE_CMD" "  Uninstall   $PIPE_CMD -s -- uninstall"
  [ "$(LC_ALL=C tr -d '\000-\177' <"$C/out" | wc -c)" = 0 ] || no "LC_ALL=C 时输出里有非 ASCII 的字符"
  no_ctrl
  mkdir -p "$C/home/.config/litemiyu"
  if [ ${#WRAP[@]} -gt 0 ]; then
    inst uninstall
    rc_is 1
    end_is "[failed] Not uninstalled: no terminal to confirm on"
    printed "run it again with --yes:"; cmd_is "$FILE_CMD uninstall --yes"
  fi
  inst uninstall --yes
  rc_is 0
  end_is "[ok] Uninstalled LiteMiyu"
  [ "$(LC_ALL=C tr -d '\000-\177' <"$C/out" | wc -c)" = 0 ] || no "LC_ALL=C 时卸载的输出里有非 ASCII 的字符"
  printed "The configuration and data are kept. To delete them too, run:"; cmd_is "$PIPE_CMD -s -- purge --yes"
  inst --bogus
  rc_is 2
  has "error: unknown argument --bogus"
  printed "Install a given version (replace 2026.11.3 with the version you want):"; cmd_is "$FILE_CMD --version 2026.11.3"
  [ "$(LC_ALL=C tr -d '\000-\177' <"$C/out" | wc -c)" = 0 ] || no "LC_ALL=C 时用法里有非 ASCII 的字符"

  # ---- 终端上：有颜色，步骤那一行被改写；NO_COLOR 时没有颜色 ----
  if command -v python3 >/dev/null 2>&1; then
    new_case pty
    mapfile -t envs < <(sandbox_env | sed 's/^TERM=dumb$/TERM=xterm-256color/')
    python3 -I "$W/pty.py" "$C/out" "${WRAP[@]}" "$ENV_BIN" -i "${envs[@]}" "${SHCMD[@]}" "$D/install.sh"; RC=$?
    rc_is 0
    grep -q $'\033\\[32m✓\033\\[0m \033\\[1m安装成功' "$C/out" || no "终端上结尾的 ✓ 不是绿的"
    grep -q $'\033\\[1mLiteMiyu 安装程序' "$C/out" || no "终端上标题没有加粗"
    grep -q $'  … 核对校验和\r\033\\[K  \033\\[32m✓\033\\[0m 核对校验和' "$C/out" || no "终端上「… 核对校验和」没有被改写成 ✓"
    new_case pty-no-color
    mapfile -t envs < <(sandbox_env | sed 's/^TERM=dumb$/TERM=xterm-256color/'; echo NO_COLOR=1)
    python3 -I "$W/pty.py" "$C/out" "${WRAP[@]}" "$ENV_BIN" -i "${envs[@]}" "${SHCMD[@]}" "$D/install.sh"; RC=$?
    rc_is 0
    if grep -Eq $'\033\\[[0-9;]*m' "$C/out"; then no "设了 NO_COLOR，输出里还有颜色"; fi
    grep -q $'  … 核对校验和\r\033\\[K  ✓ 核对校验和' "$C/out" || no "NO_COLOR 时步骤那一行也该改写"
  else
    echo "  跳过  $SHN：pty（没有 python3）"
  fi

  # ---- 卸载：shell 集成、留在终端后面的进程、提醒的行、保留数据 ----
  new_case uninstall
  inst
  mkdir -p "$C/home/.config/litemiyu"
  printf '# >>> litemiyu shellhook >>>\neval hook\n# <<< litemiyu shellhook <<<\nalias lm=litemiyu\n' >>"$C/home/.bashrc"
  sleep 300 & worker=$!
  echo "$worker $C/home/.local/bin/litemiyu shellhook worker" >"$C/state/ps"
  inst uninstall --yes
  rc_is 0
  end_is "$OK 已卸载 LiteMiyu"
  in_order "LiteMiyu 卸载程序" "  将要删除" "    $H_BIN" "    ~/.local/lib/litemiyu" \
    "  将会保留（配置、会话、记忆）" "    ~/.config/litemiyu" \
    "  将要修改（移除 LiteMiyu 的 shell 集成）" "    ~/.bashrc" \
    "  $OK 移除 bash 的 shell 集成（~/.bashrc）" "  $OK 删除程序（~/.local/lib/litemiyu）" "$OK 已卸载 LiteMiyu" \
    "  已经打开的终端要重新打开，shell 集成才会去掉。" \
    "  配置和数据还留着。要把它们也删除，请运行：" \
    "  ~/.bashrc 里还有提到 litemiyu 的行，程序卸载以后这些行可能会报错。" \
    "  请打开这个文件，删除下面这几行（冒号前面是行号）："
  called "shellhook uninstall --shell bash"
  is_gone "$C/home/.local/bin/litemiyu"; is_gone "$C/home/.local/lib/litemiyu"
  [ -d "$C/home/.config/litemiyu" ] || no "配置目录不该删"
  if grep -q 'litemiyu shellhook' "$C/home/.bashrc"; then no "shell 集成那一段还在"; fi
  st=$(cut -d' ' -f3 "/proc/$worker/stat" 2>/dev/null)
  if [ "$st" != Z ] && [ -n "$st" ]; then no "shellhook worker（$worker）没有被结束"; kill "$worker"; fi
  wait "$worker" 2>/dev/null
  no_ctrl
  # 提醒的那几行：印出来的行号和内容就是文件里的那几行；照着删掉以后，文件里不再提到 litemiyu（加 PATH 的那一段不算）
  check_listed_lines "$C/home/.bashrc" "请打开这个文件，删除下面这几行（冒号前面是行号）："
  same "$(grep -c alias "$C/home/.bashrc")" 0 "照提醒删掉以后 .bashrc 里的 alias"
  # 印出来的 purge 命令原样跑：配置和数据删掉了
  printed "配置和数据还留着。要把它们也删除，请运行："; cmd_is "$PIPE_CMD -s -- purge --yes"
  run_line "$CMD"
  rc_is 0
  end_is "$OK 已删除 LiteMiyu 的配置和数据"
  is_gone "$C/home/.config/litemiyu"

  # ---- 没有终端，又没加 --yes：印出带 --yes 的完整命令，原样跑真的卸掉（purge 的也带着 purge）----
  if [ ${#WRAP[@]} -gt 0 ]; then
    inst; inst uninstall   # 上一步已经卸了：先重装再试
    rc_is 1
    end_is "$NO 没有卸载：没有可以用来确认的终端"
    in_order "$NO 没有卸载：没有可以用来确认的终端" "  确认过上面列的内容以后，加上 --yes 再运行，就不再询问、直接执行："
    is_file "$C/home/.local/lib/litemiyu/receipt"
    printed "加上 --yes 再运行"; cmd_is "$FILE_CMD uninstall --yes"
    mkdir -p "$C/home/.local/share/litemiyu"
    inst purge
    rc_is 1
    printed "加上 --yes 再运行"; cmd_is "$FILE_CMD purge --yes"
    run_line "$CMD"
    rc_is 0
    end_is "$OK 已卸载 LiteMiyu，并删除了配置和数据"
    is_gone "$C/home/.local/lib/litemiyu"; is_gone "$C/home/.local/share/litemiyu"
  fi

  # ---- shell 集成没能移除：在结尾以后列出要删的确切的行（bash）、要删的文件（fish），照着做以后集成不在了 ----
  new_case hook-fails
  inst
  printf 'export A=1\n# >>> litemiyu shellhook >>>\neval "$(x shellhook script bash)"\n# <<< litemiyu shellhook <<<\nexport B=2\n' >>"$C/home/.bashrc"
  mkdir -p "$C/home/.config/fish/conf.d"
  printf '# >>> litemiyu shellhook >>>\nx shellhook script fish | source\n' >"$C/home/.config/fish/conf.d/litemiyu-shellhook.fish"
  touch "$C/state/hook-fails"
  inst uninstall --yes
  rc_is 0
  end_is "$OK 已卸载 LiteMiyu"
  in_order "  $NO 移除 bash 的 shell 集成（~/.bashrc）" "    没有能够移除。要删除的行列在最后。" "$OK 已卸载 LiteMiyu" \
    "  ~/.bashrc 里还有 LiteMiyu 的 shell 集成。请打开这个文件，"
  lacks "还有提到 litemiyu 的行"   # 集成那一段单列，不在「提到 litemiyu 的行」里重复
  check_listed_lines "$C/home/.bashrc" "  删除下面这几行（冒号前面是行号）："
  if grep -q 'litemiyu shellhook' "$C/home/.bashrc"; then no "照印出来的行删掉以后，集成那一段还在"; fi
  grep -qx 'export A=1' "$C/home/.bashrc" && grep -qx 'export B=2' "$C/home/.bashrc" || no "照印出来的行删掉了不该删的行"
  printed "LiteMiyu 的 fish 集成还在，请删除它的文件："; cmd_is "rm ~/.config/fish/conf.d/litemiyu-shellhook.fish"
  run_line "$CMD"
  rc_is 0
  is_gone "$C/home/.config/fish/conf.d/litemiyu-shellhook.fish"

  # ---- purge ----
  new_case purge
  inst
  mkdir -p "$C/home/.config/litemiyu" "$C/home/.local/share/litemiyu"; echo x >"$C/home/.config/litemiyu/config.toml"
  inst purge --yes
  rc_is 0
  end_is "$OK 已卸载 LiteMiyu，并删除了配置和数据"
  in_order "  将要删除" "    ~/.config/litemiyu" "    ~/.local/share/litemiyu" "  $OK 删除配置和数据"
  is_gone "$C/home/.config/litemiyu"; is_gone "$C/home/.local/share/litemiyu"; is_gone "$C/home/.local/lib/litemiyu"
  inst uninstall --yes
  rc_is 0
  end_is "! 没有卸载：没有找到用这个脚本安装的 LiteMiyu"

  # ---- purge 时 LiteMiyu 还开着：说清怎么退出、列出进程号和 kill 的命令；照着结束以后，印出来的再运行的命令删掉了数据 ----
  new_case purge-running
  inst
  mkdir -p "$C/home/.config/litemiyu"
  sleep 300 & ui=$!
  echo "$ui $C/home/.local/bin/litemiyu -s 3" >"$C/state/ps"
  inst purge --yes
  rc_is 1
  end_is "$NO 没有卸载：LiteMiyu 正在运行，请先退出它，再删除数据"
  in_order "  退出的办法：在 LiteMiyu 的界面里输入 /exit 再按回车，" "  或者在输入框是空的时候按 Ctrl+D。" \
    "  还在运行的 LiteMiyu（进程号、命令）：" "    $ui $C/home/.local/bin/litemiyu -s 3"
  printed "找不到它的窗口的，可以用下面这一条结束它们："; cmd_is "kill $ui"
  kill_cmd=$CMD
  printed "退出以后再运行："; cmd_is "$FILE_CMD purge --yes"; again_cmd=$CMD
  [ -d "$C/home/.config/litemiyu" ] || no "还开着的时候不该删数据"
  run_line "$kill_cmd"
  rc_is 0
  st=$(cut -d' ' -f3 "/proc/$ui/stat" 2>/dev/null)
  if [ "$st" != Z ] && [ -n "$st" ]; then no "照印出来的 kill 跑完，进程 $ui 还在"; kill "$ui"; fi
  wait "$ui" 2>/dev/null
  run_line "$again_cmd"
  rc_is 0
  end_is "$OK 已卸载 LiteMiyu，并删除了配置和数据"
  is_gone "$C/home/.config/litemiyu"

  # ---- 用 root 跑：印出来的命令就是这一条（不带 sudo），换成普通用户原样跑能装上 ----
  new_case root
  echo 0 >"$C/state/uid"
  inst --no-modify-path
  rc_is 1
  end_is "$NO 没有安装：请不要用 root 运行这个脚本"
  [ ! -s "$C/state/calls" ] || no "用 root 跑时不该调任何工具：$(cat "$C/state/calls")"
  is_gone "$C/home/.local"
  printed "给一个用户安装：请用那个普通用户运行下面这一条（前面不要加 sudo）："; cmd_is "$FILE_CMD --no-modify-path"
  user_cmd=$CMD
  printed "给整台机器安装：请使用发行版页面上的系统包："; cmd_is "https://github.com/miyu-agent/litemiyu/releases/latest"
  rm "$C/state/uid"
  run_line "$user_cmd"
  rc_is 0
  end_is "$OK 安装成功：LiteMiyu $V_NEW"
  echo 0 >"$C/state/uid"
  inst uninstall --yes
  rc_is 1
  printed "卸载一个用户的 LiteMiyu：请用那个普通用户运行下面这一条（前面不要加 sudo）："; cmd_is "$FILE_CMD uninstall --yes"
  rm "$C/state/uid"
  run_line "$CMD"
  rc_is 0
  end_is "$OK 已卸载 LiteMiyu"

  # ---- 不认识的架构 ----
  new_case unsupported
  echo riscv64 >"$C/state/arch"
  inst
  rc_is 1
  end_is "$NO 没有安装：Linux 上暂时只有 x86_64 和 aarch64 的包，这台机器是 riscv64"
  has "  可以按照 https://github.com/miyu-agent/litemiyu 的说明从源码编译。"

  # ---- AUR ----
  new_case aur-ok arch
  inst
  rc_is 0
  end_is "$OK 安装成功：LiteMiyu $V_NEW（pacman 包 litemiyu-bin）"
  in_order "LiteMiyu 安装程序" "  方式    AUR 的 litemiyu-bin，用 makepkg 打包、pacman 安装" "  版本    $V_NEW" \
    "  $OK 下载打包文件" "  $OK 用 makepkg 打包" "  $OK 用 pacman 安装" "  $OK 试运行：litemiyu $V_NEW" \
    "$OK 安装成功：LiteMiyu $V_NEW（pacman 包 litemiyu-bin）" "  开始使用    litemiyu"
  lacks "makepkg noise"; lacks "下一步要用 sudo"; lacks "加进 PATH"
  called "makepkg -s --noconfirm"
  called "makepkg --packagelist"
  called "sudo pacman -U --noconfirm $C/tmp/"
  called_before "makepkg -s --noconfirm" "sudo pacman -U"
  not_called "makepkg -si"
  grep -q "^sudo pacman -U --noconfirm .*/litemiyu-bin/litemiyu-bin-$V_NEW-1-x86_64.pkg.tar.zst$" "$C/state/calls" ||
    no "sudo pacman -U 装的不是 makepkg --packagelist 列的那个包"
  same "$(cat "$C/state/pacman-db" 2>&1)" "$V_NEW-1" "装上的系统包"
  is_gone "$C/home/.local"
  no_ctrl
  same "$(logs_left)" 0 "成功以后留下的记录文件"

  inst   # 再跑一次
  rc_is 0
  end_is "$OK 已经是最新版：LiteMiyu $V_NEW（pacman 包 litemiyu-bin）"
  not_called "makepkg"; not_called "snapshot"

  inst uninstall --yes
  rc_is 0
  end_is "$OK 已卸载 LiteMiyu"
  has "    pacman 包 litemiyu-bin（sudo pacman -R litemiyu-bin）"
  has "  $OK 用 pacman 卸载 litemiyu-bin"
  called "sudo pacman -R --noconfirm litemiyu-bin"
  is_gone "$C/state/pacman-db"

  new_case aur-update-sudo-asks arch
  echo "$V_OLD-1" >"$C/state/pacman-db"; touch "$C/state/sudo-asks"
  inst
  rc_is 0
  end_is "$OK 已更新：$V_OLD → $V_NEW（pacman 包 litemiyu-bin）"
  in_order "  版本    $V_OLD → $V_NEW" "  $OK 用 makepkg 打包" "  下一步要用 sudo 安装、卸载系统包，sudo 会问你的密码：" "  $OK 用 pacman 安装"
  called "sudo -n true"

  new_case aur-makepkg-fails arch
  touch "$C/state/makepkg-fails"
  inst
  rc_is 1
  end_is "$NO 安装没有完成：makepkg 打包失败"
  in_order "  $OK 下载打包文件" "  $NO 用 makepkg 打包" "$NO 安装没有完成：makepkg 打包失败" "  最后的输出：" \
    "    ==> ERROR: A failure occurred in package()." "        Aborting..." "  没有改动你的系统。"
  same "$(grep -c '^    ==> makepkg noise' "$C/out")" 13 "印出来的 makepkg 的行数（最后 15 行里的）"
  kept_log "==> makepkg noise line 0"
  not_called "pacman -U"
  is_gone "$C/state/pacman-db"
  in_order "  没有改动你的系统。" "  出错的原因在上面最后的输出里，解决以后再运行一次："
  printed "出错的原因在上面最后的输出里，解决以后再运行一次："; cmd_is "$FILE_CMD"
  rm "$C/state/makepkg-fails"   # 解决了
  run_line "$CMD"
  rc_is 0
  end_is "$OK 安装成功：LiteMiyu $V_NEW（pacman 包 litemiyu-bin）"

  # ---- AUR 上带了 --version（英文）：印出装最新版的命令，和一定要那一版时下载 Arch 包、pacman -U 的两条；原样跑都做成了 ----
  new_case aur-version arch
  LOCALE=(LANG=en_US.UTF-8)
  inst --version "$V_OLD"
  rc_is 1
  end_is "$NO Not installed: the AUR has only the latest; --version is not possible"
  printed "To install the latest version, run it without --version:"; cmd_is "$FILE_CMD"; latest_cmd=$CMD
  printed "To get $V_OLD anyway, download its Arch package and install it:"
  cmd_is "curl -fLO https://$GH/download/v$V_OLD/litemiyu-$V_OLD-1-x86_64.pkg.tar.zst"; get_cmd=$CMD
  CMD=$(awk 'f == 1 { f = 2; next } f == 2 { sub(/^    /, ""); print; exit } index($0, "download its Arch package") { f = 1 }' "$C/out")
  cmd_is "sudo pacman -U litemiyu-$V_OLD-1-x86_64.pkg.tar.zst"; pac_cmd=$CMD
  printed "All files of that version are on the releases page:"; cmd_is "https://$GH/tag/v$V_OLD"
  not_called "makepkg"
  run_line "$get_cmd"
  rc_is 0
  is_file "$C/work/litemiyu-$V_OLD-1-x86_64.pkg.tar.zst"
  run_line "$pac_cmd"
  rc_is 0
  called "sudo pacman -U litemiyu-$V_OLD-1-x86_64.pkg.tar.zst"
  same "$(cat "$C/state/pacman-db" 2>&1)" "$V_OLD-1" "照印出来的两条装上的系统包"
  run_line "$latest_cmd"
  rc_is 0
  end_is "$OK Updated: $V_OLD → $V_NEW (pacman package litemiyu-bin)"

  # ---- AUR 的打包文件还在同步：印出过几分钟再运行的命令；同步好了以后原样跑能更新 ----
  new_case aur-syncing arch
  echo "$V_OLD-1" >"$C/state/pacman-db"
  mkdir -p "$C/aur/litemiyu-bin"
  printf 'pkgname=litemiyu-bin\npkgver=%s\npkgrel=1\n' "$V_OLD" >"$C/aur/litemiyu-bin/PKGBUILD"
  printf 'pkgbase = litemiyu-bin\n\tpkgver = %s\n\tpkgrel = 1\n' "$V_OLD" >"$C/aur/litemiyu-bin/.SRCINFO"
  tar -czf "$C/state/web/aur.archlinux.org/cgit/aur.git/snapshot/litemiyu-bin.tar.gz" -C "$C/aur" litemiyu-bin
  inst
  rc_is 0
  end_is "! 没有更新：AUR 上已经有 $V_NEW，但是它的打包文件还在同步"
  printed "现在安装的是 $V_OLD。请过几分钟再运行一次："; cmd_is "$FILE_CMD"
  cp "$F/web/aur.archlinux.org/cgit/aur.git/snapshot/litemiyu-bin.tar.gz" "$C/state/web/aur.archlinux.org/cgit/aur.git/snapshot/"
  run_line "$CMD"
  rc_is 0
  end_is "$OK 已更新：$V_OLD → $V_NEW（pacman 包 litemiyu-bin）"

  new_case aur-other-install arch
  mkdir -p "$C/state/root/usr/bin"; printf '#!/bin/sh\necho litemiyu 2026.11.0\n' >"$C/state/root/usr/bin/litemiyu"
  chmod +x "$C/state/root/usr/bin/litemiyu"; echo litemiyu >"$C/state/owner"
  inst
  rc_is 0
  end_is "! 没有安装：LiteMiyu 已经装在 $C/state/root/usr/bin/litemiyu（pacman 包 litemiyu），"
  has "  卸载        sudo pacman -R litemiyu"
  not_called "curl"; not_called "makepkg"
  printed "想交给这个脚本管理：先用上面的卸载命令卸掉这一份，再运行："; cmd_is "$PIPE_CMD"; again_cmd=$CMD
  inst uninstall --yes
  rc_is 0
  end_is "! 没有卸载：LiteMiyu 已经装在 $C/state/root/usr/bin/litemiyu（pacman 包 litemiyu），"
  is_file "$C/state/root/usr/bin/litemiyu"
  printed "想交给这个脚本管理：先用上面的卸载命令卸掉这一份，再运行："; cmd_is "$PIPE_CMD"
  # 照着做：先跑印出来的卸载命令，再跑印出来的命令，装上了脚本管的那一份
  label_cmd "卸载"; cmd_is "sudo pacman -R litemiyu"
  run_line "$CMD"
  rc_is 0
  rm -f "$C/state/owner"
  run_line "$again_cmd"
  rc_is 0
  end_is "$OK 安装成功：LiteMiyu $V_NEW（pacman 包 litemiyu-bin）"

  # ---- Homebrew ----
  new_case brew-ok brew
  inst
  rc_is 0
  end_is "$OK 安装成功：LiteMiyu $V_NEW（Homebrew）"
  in_order "  方式    Homebrew（miyu-agent/tap/litemiyu）" "  版本    Homebrew 上的最新版" "  $OK 用 Homebrew 安装" \
    "  $OK 试运行：litemiyu $V_NEW" "$OK 安装成功：LiteMiyu $V_NEW（Homebrew）"
  called "brew install miyu-agent/tap/litemiyu"
  lacks "Pouring"
  inst
  rc_is 0
  end_is "$OK 已经是最新版：LiteMiyu $V_NEW（Homebrew）"
  called "brew upgrade miyu-agent/tap/litemiyu"
  lacks "already installed"
  echo "$V_OLD" >"$C/state/brew-db"
  inst
  rc_is 0
  end_is "$OK 已更新：$V_OLD → $V_NEW（Homebrew）"
  inst uninstall --yes
  rc_is 0
  end_is "$OK 已卸载 LiteMiyu"
  called "brew uninstall litemiyu"

  # ---- Homebrew 上带了 --version：印出装最新版的命令，和一定要那一版时下载、解开发行包的命令；原样跑都做成了 ----
  new_case brew-version brew
  inst --version "$V_OLD"
  rc_is 1
  end_is "$NO 没有安装：Homebrew 只装最新版，不能指定版本"
  printed "装最新版：去掉 --version，运行："; cmd_is "$FILE_CMD"; latest_cmd=$CMD
  printed "一定要装 $V_OLD 的：下载、解开那一版的发行包："
  cmd_is "curl -fLO https://$GH/download/v$V_OLD/litemiyu-$V_OLD-macos-aarch64.tar.gz"; get_cmd=$CMD
  CMD=$(awk 'f == 1 { f = 2; next } f == 2 { sub(/^    /, ""); print; exit } index($0, "下载、解开那一版的发行包") { f = 1 }' "$C/out")
  cmd_is "tar -xzf litemiyu-$V_OLD-macos-aarch64.tar.gz"; tar_cmd=$CMD
  printed "解开以后可以直接运行："; cmd_is "./litemiyu-$V_OLD-macos-aarch64/litemiyu"; run_cmd=$CMD
  printed "要把它放进 PATH 的，请先卸掉 Homebrew 装的那一份："; cmd_is "brew uninstall litemiyu"
  run_line "$get_cmd"; rc_is 0
  run_line "$tar_cmd"; rc_is 0
  run_line "$run_cmd"; rc_is 0
  run_line "$run_cmd --version"; rc_is 0
  same "$(cat "$C/out")" "litemiyu $V_OLD" "解开的程序答的版本"
  run_line "$latest_cmd"
  rc_is 0
  end_is "$OK 安装成功：LiteMiyu $V_NEW（Homebrew）"

  # ---- 每一行不超过 78 列（中文一个字两列）----
  finish_case
  CASE=width; BAD=0
  for f in "$W/$SHN"/*/out.*; do
    wide=$(python3 -I -c 'import sys,unicodedata
for l in open(sys.argv[1], encoding="utf-8"):
    l = l.rstrip("\n")
    # 别的程序的输出、缩进四格的命令、记录文件和沙箱的路径、用法那一行（没改）、结尾那一列里再运行的命令都不算：
    # 命令比 78 列宽的不折行，折了就不能整行复制
    if l.startswith(("    ", "用法：", "usage:")) or "/tmp" in l or "target/install-test" in l: continue
    if "install.sh" in l or "litemiyusetup |" in l: continue
    w = sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in l)
    if w > 78: print(w, l)' "$f" 2>&1)
    [ -z "$wide" ] || no "${f#"$W"/} 里有超过 78 列的行：$wide"
  done

  finish_case
}

cat >"$W/pty.py" <<'EOF'
# pty.py <输出文件> <命令…>：在伪终端里跑命令，把它写到终端上的字节原样存下来，退出码照命令的。
import os, pty, sys
pid, fd = pty.fork()
if pid == 0:
    os.execvp(sys.argv[2], sys.argv[2:])
data = b""
while True:
    try:
        chunk = os.read(fd, 65536)
    except OSError:
        break
    if not chunk:
        break
    data += chunk
_, status = os.waitpid(pid, 0)
open(sys.argv[1], "wb").write(data)
sys.exit(os.waitstatus_to_exitcode(status))
EOF

echo "安装脚本的测试（$NET）"
SHELLS=0
try_shell() { # try_shell <名字> <基本命令的目录> <命令…>
  local name=$1 bin=$2; shift 2
  if [ -n "$ONLY" ] && [ "$ONLY" != "$name" ]; then return; fi
  if ! command -v "$1" >/dev/null 2>&1; then echo "  没有 $name，这一种 sh 没有跑"; return; fi
  if [ "$name" = busybox ] && [ -n "$FROM_HOST" ]; then echo "  （busybox 里没有的 applet 用这台机器的：$FROM_HOST）"; fi
  SHN=$name; SHCMD=("$(command -v "$1")" "${@:2}"); SHELLS=$((SHELLS + 1))
  # 印出来的命令里的 sh（curl … | sh、sh <文件>）要是正在测的这一种：基本命令目录另拷一份，sh 链到它
  # （bash、zsh 照程序名是 sh 就按 POSIX sh 的样子跑；busybox 那一份本来就是）。
  SBIN=$W/sbin-$name
  mkdir -p "$SBIN"
  cp -P "$bin"/* "$SBIN/"
  ln -sfn "${SHCMD[0]}" "$SBIN/sh"
  run_suite
}
try_shell dash "$W/bin" dash
try_shell bash "$W/bin" bash --posix
if [ -n "$BUSYBOX" ]; then try_shell busybox "$W/bin-busybox" "$BUSYBOX" sh; else try_shell busybox "$W/bin-busybox" busybox sh; fi
try_shell zsh "$W/bin" zsh --emulate sh

if [ "$SHELLS" = 0 ]; then echo "一种 sh 都没有跑"; exit 1; fi
if [ "$FAILS" = 0 ]; then echo "安装脚本：都过了（$SHELLS 种 sh，$RUNS 组）"; else echo "安装脚本：$FAILS 组没过（共 $RUNS 组），沙箱在 $W"; exit 1; fi
