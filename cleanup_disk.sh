#!/usr/bin/env bash
# cleanup_disk.sh — see where a Mac's disk space went, and win it back.
#
# Usage:
#   ./cleanup_disk.sh                    Analyse only (the default; changes
#                                        nothing): what takes how much space,
#                                        and what --clean could reclaim
#   ./cleanup_disk.sh --clean            Preview a numbered list of what would
#                                        be cleaned, largest first, ask, then
#                                        clean it
#
# Options:
#   --top N          Only the N largest items
#   --max-size SIZE  Only the largest items, until at least SIZE is covered
#                    (e.g. 10G, 500M, 1.5T; a bare number means GB)
#   --autoaccept     Clean without asking (with --clean). Alias: -y
#   --no-mole        Skip Mole's scan (~90 s) and its cleanup
#   -h, --help       Show this help
#
#   --top and --max-size combine (whichever limit is hit first) and also
#   filter the list in analysis mode.
#
# Candidates: Docker leftovers, stale Chrome code-sign clones, git worktrees
# whose work is all pushed, node_modules / .next / virtualenvs, package-manager
# and app caches, logs, Trash, and the caches Mole (mo clean) knows about.
# Before cleaning anything a dev server holds open, it stops running
# uv/npm/node processes. Never touches personal files.

set -euo pipefail

CYAN='\033[0;36m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

usage() {
    sed -n '2,/^$/p' "$0" | sed -e 's/^# \{0,1\}//' -e '$d'
}

die() {
    echo -e "${YELLOW}$*${NC}" >&2
    exit 2
}

section() {
    echo ""
    echo -e "${CYAN}━━━ $1 ━━━${NC}"
}

# "10G", "500M", "1.5T", "800K", "10" (GB) → KB. Fails on anything else.
parse_size_kb() {
    echo "$1" | awk '{
        s = toupper($0); sub(/I?B$/, "", s)
        if (s !~ /^[0-9]+(\.[0-9]+)?[KMGT]?$/) exit 1
        u = substr(s, length(s)); n = s + 0
        m = (u == "K") ? 1 : (u == "M") ? 1024 : (u == "T") ? 1073741824 : 1048576
        printf "%d\n", n * m
    }'
}

# ── Arguments ──
MODE=analyze
AUTOACCEPT=false
TOP=0
MAX_KB=0
USE_MOLE=true

while [ $# -gt 0 ]; do
    case "$1" in
        --*=*) set -- "${1%%=*}" "${1#*=}" "${@:2}"; continue ;;
    esac
    case "$1" in
        --clean) MODE=clean ;;
        --autoaccept | --yes | -y) AUTOACCEPT=true ;;
        --top)
            [ $# -ge 2 ] || die "--top needs a number, e.g. --top 10"
            [[ "$2" =~ ^[1-9][0-9]*$ ]] || die "--top needs a positive whole number, got '$2'"
            TOP=$2
            shift
            ;;
        --max-size)
            [ $# -ge 2 ] || die "--max-size needs a size, e.g. --max-size 10G"
            MAX_KB=$(parse_size_kb "$2") || die "--max-size: can't read '$2' — use e.g. 10G, 500M, 1.5T"
            [ "$MAX_KB" -gt 0 ] || die "--max-size must be more than 0"
            shift
            ;;
        --no-mole) USE_MOLE=false ;;
        -h | --help) usage; exit 0 ;;
        *) die "Unknown option: $1 (see --help)" ;;
    esac
    shift
done

if [ "$AUTOACCEPT" = true ] && [ "$MODE" != clean ]; then
    die "--autoaccept only applies with --clean"
fi

# ── Helpers ──

# Free space on the Data volume, in KB — the honest measure of what a cleanup
# freed. du can't be trusted for that: APFS clones share blocks, so du counts
# them in full every time (it put 83 GB on Chrome clones that held ~4 GB).
avail_kb() {
    df -k /System/Volumes/Data 2>/dev/null | awk 'NR==2{print $4}'
}

# Real on-disk size of one or more paths, in KB. dua counts fully shared APFS
# clones and hard links (pnpm's store is all hard links) once; du is the
# fallback. Always prints exactly one integer, even when some files are
# unreadable (du/dua still print a total, but exit non-zero).
size_kb() {
    if command -v dua &>/dev/null; then
        { dua -f bytes --deduplicate-apfs-clones aggregate "$@" 2>/dev/null || true; } \
            | awk '$NF == "total" {t = $1} {last = $1} END {printf "%d\n", (t != "" ? t : last) / 1024}'
    else
        { du -sk "$@" 2>/dev/null || true; } | awk '{s += $1} END {print s + 0}'
    fi
}

# KB → "1.2 GB" / "340 MB" / "12 KB"; negative means unknown → "?"
human_kb() {
    awk -v k="$1" 'BEGIN {
        if (k < 0) print "?"
        else if (k >= 1048576) printf "%.1f GB\n", k / 1048576
        else if (k >= 1024) printf "%.0f MB\n", k / 1024
        else printf "%d KB\n", k
    }'
}

# Sum of sizes written like "2.3GB", "489MB", "1.1kB", "0B" (one per line,
# first word counts) → KB
human_to_kb() {
    awk '{
        s = $1; n = s + 0; u = toupper(s); gsub(/[0-9.]/, "", u)
        m = 1 / 1024
        if (u == "KB" || u == "K") m = 1
        else if (u == "MB" || u == "M") m = 1024
        else if (u == "GB" || u == "G") m = 1048576
        else if (u == "TB" || u == "T") m = 1073741824
        t += n * m
    } END { printf "%d\n", t }'
}

tilde() {
    echo "${1/#$HOME/~}"
}

strip_ansi() {
    perl -pe 's/\e\[[0-9;?]*[a-zA-Z]//g; s/\r/\n/g'
}

# Progress line on stderr while scanning — only when someone is watching
status() {
    if [ -t 2 ]; then printf '\r\033[K  %s' "$1" >&2; fi
}
status_done() {
    if [ -t 2 ]; then printf '\r\033[K' >&2; fi
}

has_tty() {
    { : </dev/tty; } 2>/dev/null
}

# macOS ships no `timeout` (it is GNU coreutils). Without a stand-in, every
# `timeout 10 docker info` failed with "command not found", so an older
# version of this script always decided Docker wasn't running and deleted its
# data. perl runs the command as a child and, after N seconds, sends it TERM
# (then KILL) and exits 124 like GNU timeout.
if ! command -v timeout &>/dev/null; then
    timeout() {
        local secs=$1
        shift
        perl -e '
            my $secs = shift;
            my $pid = fork() // exit 127;
            if (!$pid) { exec @ARGV or exit 127 }
            $SIG{ALRM} = sub { kill "TERM", $pid; sleep 1; kill "KILL", $pid; exit 124 };
            alarm $secs;
            waitpid($pid, 0);
            exit($? & 127 ? 128 + ($? & 127) : $? >> 8);
        ' "$secs" "$@"
    }
fi

# ── Dependencies ──
# Part of macOS itself: if one is missing the system is damaged, and there is
# nothing for this script to install.
SYSTEM_DEPS=(awk du df find ps pgrep lsof perl getconf sed chmod osascript diskutil)

# Installed with Homebrew — "command|formula|what this script uses it for"
BREW_DEPS=(
    "git|git|finding and removing git worktrees"
    "mo|mole|deep cache cleanup (mo clean)"
    "dua|dua-cli|sizes that count APFS clones and hard links once"
)

dep_present() {
    case "$1" in
        # /usr/bin/git exists even without the Command Line Tools — it is a
        # stub that opens an installer dialog — so ask it to actually run.
        git) git --version &>/dev/null ;;
        *) command -v "$1" &>/dev/null ;;
    esac
}

check_dependencies() {
    local dep missing_sys=() missing=() formulas=()
    for dep in "${SYSTEM_DEPS[@]}"; do
        command -v "$dep" &>/dev/null || missing_sys+=("$dep")
    done
    if [ ${#missing_sys[@]} -gt 0 ]; then
        echo -e "${YELLOW}Missing macOS system tools: ${missing_sys[*]}${NC}"
        echo "These ship with macOS and can't be installed by this script."
        exit 1
    fi

    local cmd formula why
    for dep in "${BREW_DEPS[@]}"; do
        IFS='|' read -r cmd formula why <<<"$dep"
        dep_present "$cmd" && continue
        missing+=("$(printf '  %-8s (brew install %s) — %s' "$cmd" "$formula" "$why")")
        formulas+=("$formula")
    done
    [ ${#formulas[@]} -eq 0 ] && return 0

    echo -e "${YELLOW}This script needs some tools that aren't installed:${NC}"
    printf '%s\n' "${missing[@]}"
    echo ""

    if ! command -v brew &>/dev/null; then
        echo "Homebrew is needed to install them. Install it from https://brew.sh,"
        echo "then run this script again."
        exit 1
    fi
    # Read the answer from the terminal even when stdin is redirected; with no
    # terminal at all there is nobody to ask, so stop rather than guess.
    if ! has_tty; then
        echo "No terminal to ask on. Install them with:"
        echo "  brew install ${formulas[*]}"
        exit 1
    fi

    local answer
    read -r -p "Install them now with Homebrew? [y/N] " answer </dev/tty
    case "$answer" in
        [yY] | [yY][eE][sS]) ;;
        *)
            echo "Not installing. The script needs them to run — exiting."
            exit 1
            ;;
    esac

    brew install "${formulas[@]}"
    for dep in "${BREW_DEPS[@]}"; do
        IFS='|' read -r cmd formula why <<<"$dep"
        if ! dep_present "$cmd"; then
            echo -e "${YELLOW}$cmd is still not available after installing — exiting.${NC}"
            exit 1
        fi
    done
    echo -e "${GREEN}All dependencies installed.${NC}"
    echo ""
}

# ── Running dev processes ──
# uv, npm/npx/pnpm/yarn, node and tsx processes (dev servers, watchers, stray
# workers) and everything they spawned — e.g. the Python child of
# `uv run uvicorn`. They pin disk: uv holds the cache lock (so `uv cache clean`
# would wait forever), and dev servers keep node_modules, .next and $TMPDIR
# files open. --clean stops them only when a selected item needs it.
# Spared: this script and its parent shells, and anything running under a
# Claude Code session (its MCP servers and tool commands) — killing those
# would break the session. Raycast/editor-bundled node helpers restart.
descendants() {
    local p
    for p in $(pgrep -P "$1" 2>/dev/null); do
        echo "$p"
        descendants "$p"
    done
}

DEV_PIDS=""
find_dev_processes() {
    local protected=" " targets=" " p c pid comm name t
    p=$$
    while [ -n "$p" ] && [ "$p" -gt 1 ]; do
        protected+="$p "
        p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
    done
    for c in $(pgrep -x claude 2>/dev/null); do
        protected+="$c $(descendants "$c" | tr '\n' ' ')"
    done

    while read -r pid comm; do
        # npm retitles itself ("npm run dev"), so match on the first word only
        name=${comm%% *}
        name=${name##*/}
        case "$name" in
            node | npm | npx | pnpm | yarn | uv | uvx | tsx) ;;
            *) continue ;;
        esac
        for t in "$pid" $(descendants "$pid"); do
            case "$protected$targets" in *" $t "*) continue ;; esac
            targets+="$t "
        done
    done < <(ps -x -U "$(id -u)" -o pid=,comm= 2>/dev/null)
    DEV_PIDS=$(echo $targets)
}

list_dev_processes() {
    ps -o pid=,command= -p "${DEV_PIDS// /,}" 2>/dev/null | cut -c1-100 | sed 's/^/    /'
}

stop_dev_processes() {
    local t alive=""
    echo "  Stopping running dev processes first:"
    list_dev_processes
    kill -TERM $DEV_PIDS 2>/dev/null || true
    # Give servers a moment to exit cleanly, then force the stragglers
    for _ in 1 2 3 4 5; do
        alive=""
        for t in $DEV_PIDS; do
            if kill -0 "$t" 2>/dev/null; then alive+="$t "; fi
        done
        if [ -z "$alive" ]; then break; fi
        sleep 1
    done
    if [ -n "$alive" ]; then kill -KILL $alive 2>/dev/null || true; fi
    echo -e "  ${GREEN}Stopped $(echo $DEV_PIDS | wc -w | tr -d ' ') processes${NC}"
}

# ── Candidate registry ──
# Each candidate: size (KB; -1 = unknown until done), whether it needs dev
# processes stopped / sudo, a label, and an action (a function call, stored
# shell-quoted and run with eval).
C_KB=()
C_STOP=()
C_SUDO=()
C_LABEL=()
C_ACT=()
MIN_KB=1024 # under 1 MB isn't worth a line

add() { # add KB STOP SUDO LABEL ACTION [ARGS...]
    local kb=$1 stop=$2 sudo=$3 label=$4
    shift 4
    if [ "$kb" -ge 0 ] && [ "$kb" -lt "$MIN_KB" ]; then return 0; fi
    C_KB+=("$kb")
    C_STOP+=("$stop")
    C_SUDO+=("$sudo")
    C_LABEL+=("$label")
    C_ACT+=("$(printf '%q ' "$@")")
}

add_rm() { # add_rm PATH LABEL [STOP] — delete PATH outright
    local path=$1 label=$2 stop=${3:-0} kb
    [ -e "$path" ] || return 0
    kb=$(size_kb "$path")
    add "$kb" "$stop" 0 "$label" act_rm "$path"
}

add_empty() { # add_empty DIR LABEL [STOP] — empty DIR but keep it
    local dir=$1 label=$2 stop=${3:-0} kb
    [ -d "$dir" ] || return 0
    kb=$(size_kb "$dir")
    add "$kb" "$stop" 0 "$label" act_empty "$dir"
}

# ── Actions ──
SUDO=""

act_rm() {
    local p
    for p in "$@"; do
        if ! rm -rf "$p" 2>/dev/null; then
            # node_modules can carry a "deny delete" ACL — strip it and retry
            chmod -RN "$p" 2>/dev/null || true
            rm -rf "$p" 2>/dev/null || true
        fi
    done
}

act_empty() {
    [ -d "$1" ] || return 0
    # Include dotfiles: caches like huggingface keep state in .locks
    rm -rf "${1:?}"/* "${1:?}"/.[!.]* 2>/dev/null || true
}

act_sudo_rm() {
    if [ -n "$SUDO" ]; then
        # The directory itself, not its contents — macOS recreates it on demand
        $SUDO rm -rf "${1:?}" 2>/dev/null || true
    else
        echo "    needs sudo — skipped"
    fi
}

act_npm() {
    npm cache clean --force &>/dev/null || true
    # npx's package installs live outside the cache npm cleans
    rm -rf "$HOME/.npm/_npx" 2>/dev/null || true
}

act_pip() {
    pip3 cache purge &>/dev/null || true
}

act_uv() {
    # Waits on the cache lock while any uv process runs; cap the wait in case
    # one started after the dev processes were stopped
    timeout 120 uv cache clean &>/dev/null || echo "    uv cache is locked by a running uv process — skipped"
}

act_pnpm() {
    pnpm store prune &>/dev/null || true
}

act_brew() {
    brew cleanup --prune=all -s &>/dev/null || true
}

act_docker_prune() {
    local running
    running=$(docker ps -q 2>/dev/null || true)
    if [ -n "$running" ]; then
        timeout 30 docker kill $running &>/dev/null || true
    fi
    timeout 300 docker system prune -a --volumes -f &>/dev/null || true
}

act_docker_data() {
    pkill -9 -f Docker 2>/dev/null || true
    sleep 2
    rm -rf "${1:?}" 2>/dev/null || true
}

act_worktree() {
    # git refuses if the worktree got dirty since the preview — never forced
    if git -C "$1" worktree remove "$2" 2>/dev/null; then return 0; fi
    chmod -RN "$2" 2>/dev/null || true
    git -C "$1" worktree remove "$2" 2>/dev/null || echo "    git refused to remove it (changed since the preview?) — skipped"
}

act_simctl() {
    xcrun simctl delete unavailable 2>/dev/null || true
}

act_syslogs() {
    if [ -n "$SUDO" ]; then
        $SUDO rm -f /private/var/log/*.log 2>/dev/null || true
    else
        echo "    needs sudo — skipped"
    fi
}

act_mole() {
    # From a terminal Mole offers sudo for system caches; without one it does
    # user-level cleanup only. Its own whitelist protects paths you list with
    # `mo clean --whitelist`.
    timeout 1800 mo clean || echo "    mo clean exited with an error"
}

act_trash() {
    local t="$HOME/.Trash"
    rm -rf "${t:?}"/* "${t:?}"/.[!.]* 2>/dev/null || true
    # Installers drag root-owned bundles in here (Adobe does this) — those
    # survive a plain rm and quietly keep GBs pinned
    if [ -n "$(/bin/ls -A "$t" 2>/dev/null | grep -v '^\.DS_Store$' || true)" ]; then
        if [ -n "$SUDO" ]; then
            $SUDO rm -rf "${t:?}"/* "${t:?}"/.[!.]* 2>/dev/null || true
        else
            echo "    some items are root-owned and need sudo — left in Trash"
        fi
    fi
}

# ── Collectors ── (read-only: they only measure and register candidates)

collect_docker() {
    command -v docker &>/dev/null || return 0
    local data="$HOME/Library/Containers/com.docker.docker/Data" kb n
    if timeout 10 docker info &>/dev/null; then
        kb=$({ docker system df --format '{{.Reclaimable}}' 2>/dev/null || true; } | human_to_kb)
        n=$({ docker ps -q 2>/dev/null || true; } | wc -l | tr -d ' ')
        if [ "$kb" -ge "$MIN_KB" ] || [ "$n" -gt 0 ]; then
            add "$kb" 0 0 "Docker: kill $n running containers, prune unused images, volumes & build cache" act_docker_prune
        fi
    elif [ -d "$data" ]; then
        # Docker Desktop isn't running, so there's no prune — only deleting
        # its data dir, which takes EVERY image, container and volume with it
        kb=$(size_kb "$data")
        add "$kb" 0 0 "Docker Desktop data — Docker isn't running, so this deletes ALL images, containers & volumes" act_docker_data "$data"
    fi
}

collect_xcode() {
    add_empty "$HOME/Library/Developer/Xcode/DerivedData" "Xcode DerivedData"
    # `command -v xcrun` is NOT a test for Xcode — xcrun ships with the Command
    # Line Tools too, where simctl does not exist. Probe for simctl itself.
    if xcrun --find simctl &>/dev/null; then
        add -1 0 0 "Unavailable iOS simulators (xcrun simctl delete unavailable)" act_simctl
    else
        # No Xcode — simulator caches still on disk are orphaned. Root-owned.
        # (Not listed: the runtime in /System/Volumes/Data/System/Library/
        # AssetsV2, which SIP protects even from root — see the analysis.)
        local c=/Library/Developer/CoreSimulator/Caches kb
        if [ -d "$c" ]; then
            kb=$(size_kb "$c")
            add "$kb" 0 1 "Orphaned iOS Simulator caches — Xcode is gone (needs sudo)" act_sudo_rm "$c"
        fi
    fi
}

# Chrome (and other Chromium browsers) clone their app bundle into the per-user
# X/ cache dir on every launch and delete the clone on a clean exit. Crashes and
# force-quits leave it behind, and X/ is NOT cleared on reboot — 57 had piled up
# here. Kept: any clone a running process has open, AND the newest clone of
# each browser regardless — at launch Chrome makes the clone a few seconds
# before it starts running from it, so a scan in that window sees a live clone
# that nothing has open yet.
collect_chrome_clones() {
    local tmp parent root c newest in_use kb clones=()
    tmp=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)
    [ -n "$tmp" ] || return 0
    parent="${tmp%/}"
    parent="${parent%/T}/X"
    in_use=$(lsof -nP -Fn 2>/dev/null | grep -o 'code_sign_clone\.[^/]*' | sort -u || true)
    for root in "$parent"/*.code_sign_clone; do
        [ -d "$root" ] || continue
        newest=$(/bin/ls -t "$root" 2>/dev/null | head -1 || true)
        for c in "$root"/code_sign_clone.*; do
            [ -d "$c" ] || continue
            if [ "$(basename "$c")" = "$newest" ]; then continue; fi
            if [ -n "$in_use" ] && grep -qxF "$(basename "$c")" <<<"$in_use"; then continue; fi
            clones+=("$c")
        done
    done
    [ ${#clones[@]} -gt 0 ] || return 0
    kb=$(size_kb "${clones[@]}")
    add "$kb" 0 0 "${#clones[@]} stale Chrome code-sign clones (left by crashes; survive reboots)" act_rm "${clones[@]}"
}

# Linked worktrees of every repo in ~/github whose work is all safely on a
# remote: no modified/staged/untracked files, and every commit reachable from
# HEAD is on some remote-tracking branch. Kept, never forced: dirty ones, ones
# with commits on no remote (incl. squash-merged branches whose remote branch
# is gone), locked ones, and ones a running process is working in. Only the
# directory goes — the branch stays, so `git worktree add <path> <branch>`
# brings it back. Ignored files inside (node_modules, .venv, a copied .env)
# go with it.
WT_PATHS=()
WT_KEPT=()
collect_worktrees() {
    [ -d "$HOME/github" ] || return 0
    local busy repo wt st unpushed branch kb
    busy=$(lsof -nP -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' || true)

    for repo in "$HOME/github"/*/; do
        repo=${repo%/}
        # Main checkouts only — a linked worktree has a .git *file*
        [ -d "$repo/.git" ] || continue
        git -C "$repo" worktree prune 2>/dev/null || true

        # Every worktree but the first (the main one), skipping locked ones
        while IFS= read -r wt; do
            [ -d "$wt" ] || continue
            if ! st=$(git -C "$wt" status --porcelain 2>/dev/null); then
                WT_KEPT+=("broken     $(tilde "$wt")")
                continue
            fi
            if [ -n "$st" ]; then
                WT_KEPT+=("dirty      $(tilde "$wt")")
                continue
            fi
            unpushed=$(git -C "$wt" rev-list --count HEAD --not --remotes 2>/dev/null || echo err)
            if [ "$unpushed" != 0 ]; then
                WT_KEPT+=("unpushed   $(tilde "$wt")")
                continue
            fi
            if printf '%s\n' "$busy" | awk -v w="$wt" '$0==w || index($0, w "/")==1 {f=1} END {exit !f}'; then
                WT_KEPT+=("in use     $(tilde "$wt")")
                continue
            fi
            branch=$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "?")
            kb=$(size_kb "$wt")
            WT_PATHS+=("$wt")
            add "$kb" 1 0 "worktree  $(tilde "$wt")  [$branch]" act_worktree "$repo" "$wt"
        done < <(git -C "$repo" worktree list --porcelain 2>/dev/null | awk '
            # Print the previous entry once we know it ended; entry 1 is main
            /^worktree / { if (n++ >= 2 && !l) print p; p = substr($0, 10); l = 0; next }
            /^locked/    { l = 1 }
            END          { if (n > 1 && p != "" && !l) print p }')
    done
}

# Inside a worktree that is itself a candidate? Then it's counted there.
under_worktree() {
    local w
    for w in ${WT_PATHS[@]+"${WT_PATHS[@]}"}; do
        case "$1" in "$w"/*) return 0 ;; esac
    done
    return 1
}

# node_modules rebuild from lockfiles. Virtualenvs too, but a venv rebuild
# needs the network and can drift if a transitive dependency isn't pinned —
# if you're mid-work in a repo, leave that one unselected.
collect_build_dirs() {
    [ -d "$HOME/github" ] || return 0
    local d
    while IFS= read -r d; do
        if under_worktree "$d"; then continue; fi
        add_rm "$d" "node_modules  $(tilde "$(dirname "$d")")" 1
    done < <(find "$HOME/github" -name node_modules -type d -prune 2>/dev/null)
    while IFS= read -r d; do
        if under_worktree "$d"; then continue; fi
        add_rm "$d" "$(basename "$d")  $(tilde "$(dirname "$d")")" 1
    done < <(find "$HOME/github" -maxdepth 4 \( -name .venv -o -name venv -o -name .next \) -type d -prune 2>/dev/null)
}

# Extensions re-download on next launch. Config, credentials and skills are
# deliberately left alone — they cost almost nothing and are painful to lose.
collect_editor() {
    local d
    for d in "$HOME/.cursor/extensions" "$HOME/.antigravity/extensions" \
        "$HOME/.gemini/antigravity-browser-profile" "$HOME/.gemini/antigravity" \
        "$HOME/.gemini/tmp"; do
        add_rm "$d" "$(tilde "$d")"
    done
    # Chrome's on-device AI model (~4 GB) — Chrome re-fetches it if it needs it
    add_rm "$HOME/Library/Application Support/Google/Chrome/OptGuideOnDeviceModel" "Chrome on-device AI model"
}

collect_pkg_caches() {
    local kb dir
    if [ -d "$HOME/.npm" ]; then
        kb=$(size_kb "$HOME/.npm")
        add "$kb" 1 0 "npm cache + npx installs (~/.npm)" act_npm
    fi
    if command -v pip3 &>/dev/null; then
        dir=$(pip3 cache dir 2>/dev/null || echo "$HOME/Library/Caches/pip")
        if [ -d "$dir" ]; then
            kb=$(size_kb "$dir")
            add "$kb" 0 0 "pip cache ($(tilde "$dir"))" act_pip
        fi
    fi
    if command -v uv &>/dev/null; then
        dir=$(uv cache dir 2>/dev/null || echo "$HOME/.cache/uv")
        if [ -d "$dir" ]; then
            kb=$(size_kb "$dir")
            add "$kb" 1 0 "uv cache ($(tilde "$dir"))" act_uv
        fi
    fi
    if command -v pnpm &>/dev/null; then
        dir=$(pnpm store path 2>/dev/null || true)
        if [ -n "$dir" ] && [ -d "$dir" ]; then
            add -1 1 0 "pnpm store: prune packages no project links to any more" act_pnpm
        fi
    fi
    if command -v brew &>/dev/null; then
        kb=$({ brew cleanup --prune=all -s -n 2>/dev/null || true; } \
            | sed -n 's/.*would free approximately \([0-9.]*[KMGT]*B\).*/\1/p' | human_to_kb)
        add "$kb" 0 0 "Homebrew: old versions and download cache" act_brew
    fi
    add_empty "$HOME/Library/Caches/go-build" "Go build cache"
}

collect_app_caches() {
    local d
    for d in \
        "$HOME/Library/Caches/Google" \
        "$HOME/Library/Caches/com.todesktop.230313mzl4w4u92.ShipIt" \
        "$HOME/Library/Caches/ms-playwright-go" \
        "$HOME/Library/Caches/ms-playwright" \
        "$HOME/Library/Caches/node-gyp" \
        "$HOME/Library/Caches/com.spotify.client" \
        "$HOME/Library/Caches/com.microsoft.VSCode" \
        "$HOME/Library/Caches/com.cursor.Cursor" \
        "$HOME/Library/Caches/com.microsoft.VSCode.ShipIt" \
        "$HOME/Library/Caches/puccinialin" \
        "$HOME/Library/Caches/Steam" \
        "$HOME/.cache/huggingface" \
        "$HOME/.cache/pre-commit"; do
        # ms-playwright: `npx playwright install` re-fetches the browsers.
        # VSCode.ShipIt: stale auto-update installers. huggingface: model
        # weights, re-downloaded on next use. pre-commit: rebuilt (slowly) on
        # the next commit in each repo.
        add_empty "$d" "$(tilde "$d")"
    done
}

collect_tmp() {
    [ -n "${TMPDIR:-}" ] && [ -d "$TMPDIR" ] || return 0
    local d kb pp=()
    # Node's temp caches — rebuilt on demand, once node is stopped
    for d in "$TMPDIR/node-compile-cache" "$TMPDIR/tsx-$(id -u)" \
        "$TMPDIR/playwright-transform-cache-$(id -u)"; do
        add_rm "$d" "\$TMPDIR/$(basename "$d")" 1
    done
    # Puppeteer leaves a ~90 MB Chrome profile per run when a test dies.
    # Untouched for a day means no live browser is using it.
    while IFS= read -r d; do pp+=("$d"); done < <(find "$TMPDIR" -maxdepth 1 -type d \
        -name 'puppeteer_dev_chrome_profile-*' -mmin +1440 2>/dev/null)
    if [ ${#pp[@]} -gt 0 ]; then
        kb=$(size_kb "${pp[@]}")
        add "$kb" 0 0 "${#pp[@]} stale Puppeteer profiles in \$TMPDIR" act_rm "${pp[@]}"
    fi
}

collect_logs() {
    local kb
    add_empty "$HOME/Library/Logs" "User logs (~/Library/Logs)"
    kb=$({ du -sk /private/var/log/*.log 2>/dev/null || true; } | awk '{s += $1} END {print s + 0}')
    add "$kb" 0 1 "System logs /private/var/log/*.log (needs sudo)" act_syslogs
}

# Mole (github.com/tw93/Mole) knows ~100 cache locations this script doesn't:
# Chrome service-worker and updater caches, old Chrome versions, VS Code caches
# and obsolete extensions, macOS app caches, Python bytecode... Its estimate
# can overlap a few entries above (npm, uv, pip, Go caches).
collect_mole() {
    [ "$USE_MOLE" = true ] && command -v mo &>/dev/null || return 0
    local out kb items
    out=$({ mo clean --dry-run </dev/null 2>&1 || true; } | strip_ansi)
    kb=$(printf '%s\n' "$out" | sed -n 's/.*Potential space: \([0-9.]*[KMGT]*B\).*/\1/p' | head -1 | human_to_kb)
    items=$(printf '%s\n' "$out" | sed -n 's/.*Potential space:.* \([0-9]*\) items.*/\1/p' | head -1)
    add "$kb" 0 0 "Mole deep clean: ${items:-?} files in caches only Mole knows (see: mo clean --dry-run)" act_mole
}

collect_trash() {
    local t="$HOME/.Trash" kb
    # /bin/ls, not ls — eza is aliased over ls here and does not accept -A the same way
    [ -d "$t" ] && [ -n "$(/bin/ls -A "$t" 2>/dev/null | grep -v '^\.DS_Store$' || true)" ] || return 0
    kb=$(size_kb "$t")
    add "$kb" 0 0 "Trash" act_trash
}

collect_all() {
    status "Scanning Docker…";           collect_docker
    status "Scanning Xcode…";            collect_xcode
    status "Scanning Chrome clones…";    collect_chrome_clones
    status "Scanning git worktrees…";    collect_worktrees
    status "Scanning build dirs…";       collect_build_dirs
    status "Scanning editor data…";      collect_editor
    status "Scanning package caches…";   collect_pkg_caches
    status "Scanning app caches…";       collect_app_caches
    status "Scanning \$TMPDIR…";         collect_tmp
    status "Scanning logs…";             collect_logs
    if [ "$USE_MOLE" = true ]; then
        status "Scanning with Mole (about 90 s — skip with --no-mole)…"
        collect_mole
    fi
    status "Scanning Trash…";            collect_trash
    status_done
}

# ── Selection ──
SORTED=()
SELECTED=()
SEL_KB=0
TOTAL_KB=0

select_candidates() {
    local i kb
    if [ ${#C_KB[@]} -eq 0 ]; then return 0; fi
    # Largest first; unknown sizes (-1) sink to the bottom
    while IFS=$'\t' read -r kb i; do
        SORTED+=("$i")
        if [ "$kb" -gt 0 ]; then TOTAL_KB=$((TOTAL_KB + kb)); fi
    done < <(for i in "${!C_KB[@]}"; do printf '%s\t%s\n' "${C_KB[$i]}" "$i"; done | sort -t$'\t' -k1,1nr -k2,2n)

    for i in "${SORTED[@]}"; do
        if [ "$TOP" -gt 0 ] && [ ${#SELECTED[@]} -ge "$TOP" ]; then break; fi
        if [ "$MAX_KB" -gt 0 ] && [ "$SEL_KB" -ge "$MAX_KB" ]; then break; fi
        SELECTED+=("$i")
        kb=${C_KB[$i]}
        if [ "$kb" -gt 0 ]; then SEL_KB=$((SEL_KB + kb)); fi
    done
}

print_selected() {
    local n=0 cum=0 i kb label
    if [ ${#SELECTED[@]} -eq 0 ]; then
        echo "  Nothing to clean."
        return 0
    fi
    printf "  ${DIM}%4s  %8s  %8s  %s${NC}\n" "#" "size" "total" "item"
    for i in "${SELECTED[@]}"; do
        n=$((n + 1))
        kb=${C_KB[$i]}
        if [ "$kb" -gt 0 ]; then cum=$((cum + kb)); fi
        label=${C_LABEL[$i]}
        if [ "${C_STOP[$i]}" = 1 ] && [ -n "$DEV_PIDS" ]; then label+=" ${DIM}[stops dev servers]${NC}"; fi
        printf "  %4d  %8s  %8s  %b\n" "$n" "$(human_kb "$kb")" "$(human_kb "$cum")" "$label"
    done
    local rest=$((${#SORTED[@]} - ${#SELECTED[@]}))
    echo ""
    echo -e "  ${BOLD}${#SELECTED[@]} items, ~$(human_kb "$SEL_KB")${NC}"
    if [ "$rest" -gt 0 ]; then
        echo -e "  ${DIM}+ $rest more not selected (~$(human_kb $((TOTAL_KB - SEL_KB)))) — beyond --top / --max-size${NC}"
    fi
}

# ── Analysis ──

show_overview() {
    section "Disk overview"
    df -h /System/Volumes/Data 2>/dev/null \
        | awk 'NR==2 {printf "  Data volume: %s used of %s (%s), %s free\n", $3, $2, $5, $4}'

    # Every APFS volume in the container that holds /, by space consumed —
    # Preboot/VM/Recovery live outside the Data volume that df reports
    local container
    container=$(diskutil info / 2>/dev/null | awk -F': *' '/APFS Container:/ {print $2}')
    [ -n "$container" ] || return 0
    diskutil apfs list "$container" 2>/dev/null | awk '
        /Size \(Capacity Ceiling\)/ {
            if (match($0, /\([0-9.]+ [KMGT]B\)/)) cap = substr($0, RSTART + 1, RLENGTH - 2)
        }
        /Capacity In Use By Volumes/ {
            if (match($0, /\([0-9.]+ [KMGT]B\)/)) used = substr($0, RSTART + 1, RLENGTH - 2)
            if (match($0, /[0-9.]+% used/)) pct = substr($0, RSTART, RLENGTH - 5)
            printf "  APFS container: %s of %s used (%s) — all volumes below share it\n", used, cap, pct
        }
        /APFS Volume Disk \(Role\)/ { role = $NF; gsub(/[()]/, "", role) }
        /Name:/ { name = $0; sub(/.*Name: */, "", name); sub(/ \(Case.*/, "", name) }
        /Capacity Consumed/ {
            if (match($0, /\([0-9.]+ [KMGT]B\)/))
                printf "    %-28s %-9s %s\n", name, role, substr($0, RSTART + 1, RLENGTH - 2)
        }'
}

show_biggest() {
    section "Biggest folders (APFS clones & hard links counted once)"
    local d dirs=() tmpbase
    tmpbase=$(dirname "$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || echo /nonexistent/x)")
    shopt -s nullglob
    # ~/Library and ~/github are listed by their contents instead of as one
    # lump, so skip the parents — otherwise the same space shows up twice
    for d in "$HOME"/* "$HOME"/.[!.]* "$HOME"/Library/* "$HOME"/github/* "$HOME"/github/.[!.]* \
        /Applications /opt/homebrew /usr/local /Library "$tmpbase"; do
        [ -e "$d" ] || continue
        [ "$d" = "$HOME/Library" ] || [ "$d" = "$HOME/github" ] || dirs+=("$d")
    done
    shopt -u nullglob
    status "Measuring folders…"
    { dua --deduplicate-apfs-clones aggregate "${dirs[@]}" 2>/dev/null || true; } \
        | sed -e 's/ *<[0-9]* IO Errors>//' | grep -v ' total$' | tail -15 \
        | sed -e "s|$HOME|~|" -e "s|$tmpbase|\$TMPDIR/..|" -e 's/^/  /' || true
    status_done
    echo -e "  ${DIM}Explore and delete interactively: dua --deduplicate-apfs-clones interactive ~${NC}"
}

show_kept() {
    if [ ${#WT_KEPT[@]} -gt 0 ]; then
        section "Kept on purpose: ${#WT_KEPT[@]} worktrees with work not on any remote"
        printf '  %s\n' "${WT_KEPT[@]}" | sort
        echo -e "  ${DIM}Commit & push (or delete) these by hand; --clean will then pick them up.${NC}"
    fi
    if [ -n "$DEV_PIDS" ]; then
        section "Running dev processes (--clean stops them only if a selected item needs it)"
        list_dev_processes
    fi
}

show_macos_only() {
    section "Needs macOS, not this script"
    local kb n
    kb=$(size_kb /Library/Updates)
    if [ "$kb" -ge "$MIN_KB" ]; then
        printf '  %8s  /Library/Updates — a downloaded macOS update; install it in\n            System Settings → General → Software Update to clear it\n' "$(human_kb "$kb")"
    fi
    kb=$(size_kb /System/Volumes/Data/System/Library/AssetsV2)
    if [ "$kb" -ge "$MIN_KB" ]; then
        printf '  %8s  AssetsV2 — SIP-protected system assets (simulator runtimes, Siri,\n            languages); macOS purges them by itself when space runs low\n' "$(human_kb "$kb")"
    fi
    n=$({ tmutil listlocalsnapshots / 2>/dev/null || true; } | grep -c 'com.apple' || true)
    if [ "$n" -gt 0 ]; then
        echo "  $n local APFS snapshots (Time Machine / OS update) — macOS removes them"
        echo "            as needed; 'tmutil listlocalsnapshots /' to see them"
    fi
}

# ── Main ──
check_dependencies
find_dev_processes
collect_all
select_candidates

if [ "$MODE" = analyze ]; then
    show_overview
    show_biggest
    filter=""
    if [ "$TOP" -gt 0 ] || [ "$MAX_KB" -gt 0 ]; then filter=" (filtered by --top / --max-size)"; fi
    section "Reclaimable with --clean, largest first${filter}"
    print_selected
    show_kept
    show_macos_only
    echo ""
    echo -e "${CYAN}Next:${NC} ./cleanup_disk.sh --clean  [--top N] [--max-size 10G] [--autoaccept] [--no-mole]"
    exit 0
fi

# --clean
section "Preview — this is what will be cleaned"
print_selected
[ ${#SELECTED[@]} -gt 0 ] || exit 0

need_stop=0
need_sudo=0
for i in "${SELECTED[@]}"; do
    if [ "${C_STOP[$i]}" = 1 ]; then need_stop=1; fi
    if [ "${C_SUDO[$i]}" = 1 ]; then need_sudo=1; fi
done
if [ "$need_stop" = 1 ] && [ -n "$DEV_PIDS" ]; then
    echo ""
    echo -e "  ${YELLOW}Items marked [stops dev servers] need these processes stopped first:${NC}"
    list_dev_processes
fi
echo ""

if [ "$AUTOACCEPT" = true ]; then
    echo "  --autoaccept given — going ahead."
elif ! has_tty; then
    echo "No terminal to ask on — rerun with --autoaccept to clean without asking."
    exit 1
else
    read -r -p "Clean these ${#SELECTED[@]} items (~$(human_kb "$SEL_KB"))? [y/N] " answer </dev/tty
    case "$answer" in
        [yY] | [yY][eE][sS]) ;;
        *) echo "Nothing cleaned."; exit 0 ;;
    esac
fi

# A few targets are root-owned (system logs, orphaned simulator caches, bundles
# an installer dropped in the Trash). Use sudo when we can, skip when we can't.
if [ "$need_sudo" = 1 ]; then
    if sudo -n true 2>/dev/null; then
        SUDO=sudo
    elif has_tty; then
        echo -e "${YELLOW}Some items are root-owned — sudo may ask for your password.${NC}"
        if sudo -v </dev/tty; then SUDO=sudo; fi
    fi
fi

section "Cleaning"
if [ "$need_stop" = 1 ] && [ -n "$DEV_PIDS" ]; then
    stop_dev_processes
fi

before_avail=$(avail_kb)
n=0
# Run in scan order, not size order: Mole and Trash come last on purpose
while read -r i; do
    n=$((n + 1))
    echo -e "  [$n/${#SELECTED[@]}] $(human_kb "${C_KB[$i]}")  ${C_LABEL[$i]}"
    eval "${C_ACT[$i]}" || true
done < <(printf '%s\n' "${SELECTED[@]}" | sort -n)
freed=$(($(avail_kb) - before_avail))

section "Summary"
if [ "$freed" -gt 0 ]; then
    echo -e "${GREEN}Freed $(human_kb "$freed") (measured from free space; preview estimated ~$(human_kb "$SEL_KB"))${NC}"
else
    echo -e "${YELLOW}Free space didn't grow — macOS may still be releasing it; check again in a minute.${NC}"
fi
echo ""
df -h /System/Volumes/Data 2>/dev/null | awk 'NR==2 {printf "Data volume now: %s used of %s (%s), %s free\n", $3, $2, $5, $4}'
