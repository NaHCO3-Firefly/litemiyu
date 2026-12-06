# sakana shellhook 的 fish 脚本：每次 fish 起来时由 `sakana shellhook script --shell fish` 现印，conf.d 里只有调它的那一行，
# 所以升级以后新开的 fish 自动用新的。底子是 Miyu 终端的 fish 脚本。@PROGRAM@ 在印的时候换成装的时候记下的程序，
# @HOOK@ 换成这一版脚本的记号（开着的 fish 升级以后还是旧脚本：程序看记号对不上的说一声重开）。

function __sakana_shellhook
    @PROGRAM@ shellhook --hook @HOOK@ $argv
end

# 这个终端的记号：进程号加一个随机数，程序照它认「这个终端的会话」（一个终端一个会话）。只有进程号的话，进程号被以后的
# shell 重用时会接上别人的会话。
set -g __sakana_terminal $fish_pid-(random)

function __sakana_insert_newline
    commandline -f expand-abbr
    commandline -i \n
end

bind ctrl-j __sakana_insert_newline
bind \cj __sakana_insert_newline
bind -M insert ctrl-j __sakana_insert_newline
bind -M insert \cj __sakana_insert_newline

function __sakana_wrap_fish_prompt
    functions -q __sakana_original_fish_prompt; and return
    functions -q fish_prompt; or fish_prompt >/dev/null 2>/dev/null
    functions -q fish_prompt; or return

    functions -c fish_prompt __sakana_original_fish_prompt
    function fish_prompt
        if set -q __sakana_pending_buffer
            printf '\e[?25l'
        end
        __sakana_original_fish_prompt
        if set -q __sakana_show_cursor
            set -e __sakana_show_cursor
            printf '\e[?25h'
        end
    end
end

# 交出去的那句话在提示符那一行原样重放一遍，照普通的字色（不照报错色），上面留着你说了什么。
function __sakana_replay_buffer
    set -l buffer $argv[1]
    set -l lines (string split \n -- "$buffer")
    if test (count $lines) -gt 0
        set -l prompt (fish_prompt | string collect -N)
        set -l prompt_lines (string split \n -- "$prompt")
        set -l prompt_col (math (string length --visible -- "$prompt_lines[-1]") + 1)
        printf '\e[?25l'
        printf '\e[1A\e[%sG' $prompt_col
        set_color normal
        printf '%s\n' "$lines[1]"
        for line in $lines[2..-1]
            printf '  %s\n' "$line"
        end
        set_color normal
    end
end

function __sakana_restore_cursor
    # 交出去时开的同步输出：出错、被打断也要关上，不然认它的终端会一直等。
    printf '\e[?2026l\e[?25h'
end

function __sakana_on_prompt --on-event fish_prompt
    set -l sakana_status 0
    # 这一整段都算「在忙」：AI 答完时来的信号 fish 在 say 退出后的第一个空当办，那时还没画提示符（Miyu 实测）。
    set -g __sakana_busy 1
    if set -q __sakana_pending_buffer
        set -l buffer $__sakana_pending_buffer
        set -e __sakana_pending_buffer

        trap __sakana_restore_cursor INT TERM EXIT
        __sakana_replay_buffer "$buffer"
        # 清空输入行、重放都画完了：一次交给终端（开头在 __sakana_hand_to_ai）。
        printf '\e[?2026l'
        # AI 答话的时候提前敲的字：程序写进这个文件，答完放回命令行。$fish_pid 告诉它是哪个 shell：一个终端一个会话。
        # 临时文件建不出来的（/tmp 只读、满了）：照样说话，只是提前敲的字留不下；不带 `--leftover`（空着带的话后面的
        # 参数会被当成它的值，这句话就交不出去了），后面也不拿空的名字去认、去删文件。
        set -l leftover (mktemp -t sakana-shellhook.XXXXXX 2>/dev/null)
        set -l kept
        test -n "$leftover"; and set kept --leftover $leftover
        # /edit 放回来改过的这一句：替换上一轮重来（`--redo`）。
        set -l redo
        set -q __sakana_pending_redo; and set redo --redo
        set -e __sakana_pending_redo
        printf '%s' "$buffer" | __sakana_shellhook say --shell fish --shell-pid $fish_pid --terminal $__sakana_terminal --reports $kept $redo
        set sakana_status $status
        # /edit 放回命令行的：旁边有一份 .redo 标记，记着「在编辑」。
        if test -n "$leftover"; and test -e "$leftover.redo"
            set -g __sakana_editing 1
            rm -f -- "$leftover.redo"
        end
        trap - INT TERM EXIT
        if test -s "$leftover"; and functions -q __sakana_original_fish_prompt
            # 有字放回命令行：光标等 fish 画提示符时一起亮（夹在提示符的输出里，和命令行一次画出来），不先亮在提示符末尾、
            # 再跳到字后面。
            printf '\e[?2026l'
            set -g __sakana_show_cursor 1
            commandline -r -- (string collect < $leftover)
        else
            __sakana_restore_cursor
            test -s "$leftover"; and commandline -r -- (string collect < $leftover)
        end
        rm -f -- $leftover
    end
    # 前台跑着命令的时候来的后台回报：回到提示符再印（提示符还没画，不用擦）。
    while set -q __sakana_report_pending
        __sakana_report
    end
    set -e __sakana_busy
    # 刚才那一下空当里来的。
    while set -q __sakana_report_pending
        __sakana_report
    end
    return $sakana_status
end

# 后台回报：一句话说完以后还有后台任务、循环的，拿着会话的进程留着；它有了新的东西（后台任务结束了、被叫醒开了一轮、
# 在等确认）就给这个 fish 发 SIGUSR1。停在提示符上的当场印；前台在跑命令的（vim、一行里的几条命令）、AI 正在答的先
# 记着，回到提示符再印。AI 答话时来的信号 fish 等答完才办，那时 current-command 已经是 fish，只看它会当成停在提示符上、
# 往上擦掉刚印的收尾行（Miyu 2026-10-20 验收）：答话期间记着 __sakana_busy。
function __sakana_report_signal --on-signal SIGUSR1
    if not set -q __sakana_busy; and test (status current-command) = fish
        # 提示符已经画着：有要印的，程序回到提示符的第一行、往下清掉，在那里印。fish 重画时从光标所在往上回「提示符行数 - 1」
        # 行：印完补上这么多个换行，它才画在印的下面，不盖掉（Miyu 实测）。没有要印的什么都不动。敲到一半的字照旧在。
        # 提示符在屏幕上占几行：每一行照显示的宽度算它折成几行（路径长过终端宽的会折行）。
        set -l rows -1
        for line in (fish_prompt)
            set -l width (string length --visible -- $line)
            set rows (math "$rows + 1 + floor(max($width - 1, 0) / $COLUMNS)")
        end
        test $rows -lt 0; and set rows 0
        __sakana_report $rows; or return
        # 印的时候又来的：接着印。
        while set -q __sakana_report_pending
            __sakana_report
        end
        test $rows -gt 0; and printf '%.0s\n' (seq $rows)
        commandline -f repaint
    else
        set -g __sakana_report_pending 1
    end
end

# 印留着的进程要给人看的。给了行数的是停在提示符上（提示符在光标那一行上面还有几行）：程序有要印的才擦掉提示符；没有
# 要印的交回 1。
function __sakana_report
    set -e __sakana_report_pending
    set -l above
    test (count $argv) -gt 0; and set above --above $argv[1]
    # 印的时候敲的字：接在命令行后面（原来敲到一半的 fish 自己留着）。
    set -l leftover (mktemp -t sakana-shellhook.XXXXXX 2>/dev/null)
    set -l kept
    test -n "$leftover"; and set kept --leftover $leftover
    set -l was_busy (set -q __sakana_busy; and echo 1)
    set -g __sakana_busy 1
    __sakana_shellhook report --shell fish --shell-pid $fish_pid --terminal $__sakana_terminal $kept $above
    set -l printed $status
    # 程序收工时不亮光标（亮早了停在最后一行末尾闪一下），这里亮。
    __sakana_restore_cursor
    test -n "$was_busy"; or set -e __sakana_busy
    if test -s "$leftover"
        commandline -i -- (string collect < $leftover)
    end
    test -n "$leftover"; and rm -f -- $leftover "$leftover.redo"
    return $printed
end

function __sakana_execute_or_continue
    commandline --is-valid
    if test $status -eq 2
        commandline -i \n
        commandline -f repaint
    else
        commandline -f execute
    end
end

function __sakana_buffer_is_multiline
    test (string split \n -- "$argv[1]" | count) -gt 1
end

function __sakana_first_command
    set -l tokens (commandline --input="$argv[1]" --tokens-expanded 2>/dev/null)
    while test (count $tokens) -gt 0
        set -l token $tokens[1]
        if string match -qr '^[A-Za-z_][A-Za-z0-9_]*=' -- "$token"
            set -e tokens[1]
            continue
        end
        printf '%s' "$token"
        return 0
    end
    return 1
end

# 只看首词长什么样，所以取没展开的原文：--tokens-expanded 会真的跑命令替换，放在每次回车上按不得。老版本 fish 不认
# --tokens-raw，拿不到就当判不出来。
function __sakana_first_token_raw
    set -l tokens (commandline --input="$argv[1]" --tokens-raw 2>/dev/null)
    while test (count $tokens) -gt 0
        set -l token $tokens[1]
        if string match -qr '^[A-Za-z_][A-Za-z0-9_]*=' -- "$token"
            set -e tokens[1]
            continue
        end
        printf '%s' "$token"
        return 0
    end
    return 1
end

# 首词是不是一个「展开后还是它自己」的普通词。$ ( ) ~ { } % 引号、反斜杠会把首词换成别的东西，判不出来就交回 fish；
# ; & | < > # ^ ! 和空白同理。通配符 * ? [ ] 故意不在名单里：命令位上出现通配符，本来就说明这不是命令名。不能用 \w
# 白名单：fish 的正则里 \w 只认 ASCII，中文会被当成元字符。
function __sakana_head_is_plain_word
    test -n "$argv[1]"; or return 1
    string match -qr '[\x27"$()~{}%;&|<>#^!\x5c\s]' -- "$argv[1]"; and return 1
    return 0
end

# /edit 放回命令行以后：中途执行了别的命令、Ctrl+C 清了命令行，就不算在编辑了，之后说的话照一句新的发。
function __sakana_edit_done --on-event fish_preexec --on-event fish_cancel
    set -e __sakana_editing
end

function __sakana_hand_to_ai
    __sakana_wrap_fish_prompt
    # 在编辑的这一句交出去：替换上一轮重来。
    if set -q __sakana_editing
        set -g __sakana_pending_redo 1
        set -e __sakana_editing
    end
    history append -- "$argv[1]"
    set -g __sakana_pending_buffer "$argv[1]"
    # 同步输出：fish 清空输入行会先擦掉长文，再由 __sakana_on_prompt 重放，中间那一下就是闪。从这里起终端先不画，重放完一起画。
    printf '\e[?2026h\e[?25l'
    commandline -b -- ""
    commandline -f execute
end

function __sakana_accept_line
    status is-interactive; or return

    commandline -f expand-abbr
    set -l buffer (commandline -b | string collect)
    set -l trimmed (string trim -- "$buffer")
    if test -z "$trimmed"
        __sakana_execute_or_continue
        return
    end

    if not __sakana_buffer_is_multiline "$buffer"
        # 单行本来靠 fish_command_not_found 兜底，但 fish 是先展开再找命令：话里带个没匹配上的通配符，fish 在展开时就报错，
        # 兜底永远不触发。首词是普通词又不是任何命令时提前接管。
        set -l head (__sakana_first_token_raw "$buffer")
        if not __sakana_head_is_plain_word "$head"; or type -q -- "$head"
            __sakana_execute_or_continue
            return
        end
        __sakana_hand_to_ai "$buffer"
        return
    end

    set -l first_command (__sakana_first_command "$buffer")
    if test -n "$first_command"; and not contains -- "$first_command" time test date which type command history; and type -q -- "$first_command"
        __sakana_execute_or_continue
        return
    end

    # 多行：交给程序判是命令还是一句话。0 是命令，1 是话，别的（出错）照命令交回 fish。
    printf '%s' "$buffer" | __sakana_shellhook classify --shell fish 2>/dev/null
    if test $status -eq 1
        __sakana_hand_to_ai "$buffer"
        return
    end
    __sakana_execute_or_continue
end

bind enter __sakana_accept_line
bind \r __sakana_accept_line
bind -M insert enter __sakana_accept_line
bind -M insert \r __sakana_accept_line

function fish_command_not_found
    status is-interactive; or return 127

    set -l current_line (status current-commandline 2>/dev/null | string collect)
    if test -n "$current_line"; and not string match -qr '[\n\r]' -- "$current_line"
        set -l top_command (__sakana_first_command "$current_line")
        if test -z "$top_command"; or not type -q -- "$top_command"
            printf '%s' "$current_line" | __sakana_shellhook say --shell fish --shell-pid $fish_pid --terminal $__sakana_terminal --reports
            return 127
        end
    end

    set -l command $argv
    test (count $command) -eq 0; and return 127
    set -l text (string join ' ' -- $command)
    string match -qr '[\n\r]' -- $text; and return 127
    printf '%s' "$text" | __sakana_shellhook say --shell fish --shell-pid $fish_pid --terminal $__sakana_terminal --reports
    return 127
end
