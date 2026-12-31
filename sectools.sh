#!/usr/bin/env bash
#
# SecTools - Pentest tooling bootstrapper
# https://github.com/0xstaark
#
# Installs common offensive-security tools and fetches a curated set of
# scripts/binaries into a working directory of your choice.

###############################################################################
# Terminal capability detection
###############################################################################
# Colours are only emitted to an interactive terminal that supports them, and
# NO_COLOR (https://no-color.org) is honoured.
if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-dumb}" != "dumb" ]]; then
    USE_COLOR=1
else
    USE_COLOR=0
fi

if [[ "$USE_COLOR" -eq 1 ]]; then
    C_RESET=$'\e[0m';  C_BOLD=$'\e[1m';  C_DIM=$'\e[2m'
    C_RED=$'\e[38;5;203m'
    C_GREEN=$'\e[38;5;114m'
    C_YELLOW=$'\e[38;5;222m'
    C_CYAN=$'\e[38;5;80m'
    C_GREY=$'\e[38;5;245m'
else
    C_RESET='';  C_BOLD='';  C_DIM=''
    C_RED='';  C_GREEN='';  C_YELLOW='';  C_CYAN='';  C_GREY=''
fi

# Prefer Unicode glyphs when the locale looks UTF-8, otherwise fall back to ASCII.
if [[ "${LC_ALL:-}${LC_CTYPE:-}${LANG:-}" == *[Uu][Tt][Ff]* ]]; then
    GLYPH_OK='✔';  GLYPH_ERR='✘';  GLYPH_SKIP='•'
    GLYPH_INFO='›'; GLYPH_WARN='!'; GLYPH_ARROW='»'; GLYPH_DOT='·'
    SPIN_FRAMES=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
else
    GLYPH_OK='+';  GLYPH_ERR='x';  GLYPH_SKIP='-'
    GLYPH_INFO='>'; GLYPH_WARN='!'; GLYPH_ARROW='>'; GLYPH_DOT='-'
    SPIN_FRAMES=('|' '/' '-' '\')
fi

# Animate the spinner only when attached to an interactive terminal.
if [[ -t 1 && "$USE_COLOR" -eq 1 ]]; then SPIN_ANIMATE=1; else SPIN_ANIMATE=0; fi

# Always restore the cursor on exit/interrupt (the spinner hides it).
restore_cursor() { [[ "$SPIN_ANIMATE" -eq 1 ]] && printf '\e[?25h'; }
CACHE_DIR=""         # per-run scratch space (release metadata, smoke tests)
on_exit() { restore_cursor; [[ -n "$CACHE_DIR" ]] && rm -rf "$CACHE_DIR"; return 0; }
trap 'on_exit' EXIT
trap 'restore_cursor; echo; exit 130' INT TERM

NAME_WIDTH=30                                   # width of the item column
RULE="$(printf '%.0s─' {1..52})"
[[ "${LC_ALL:-}${LC_CTYPE:-}${LANG:-}" == *[Uu][Tt][Ff]* ]] || RULE="$(printf '%.0s-' {1..52})"

###############################################################################
# Environment
###############################################################################
# sudo may reset PATH to one without /usr/local, which would hide tools installed
# there behind same-named distro files (e.g. python3-httpx's /usr/bin/httpx).
export PATH="/usr/local/sbin:/usr/local/bin:${PATH}"
startdir="$(pwd)"
user_name="${SUDO_USER:-$(id -un)}"
user_home="$(getent passwd "$user_name" 2>/dev/null | cut -d: -f6)"
user_home="${user_home:-${HOME:-/root}}"
export HOME="${HOME:-$user_home}"       # unset in some minimal environments
zshrc_file="${user_home}/.zshrc"
bashrc_file="${user_home}/.bashrc"
LOGFILE="${startdir}/sectools.log"
# Commands redirect into the log, so an unwritable one would stop them running.
{ : >> "$LOGFILE"; } 2>/dev/null || LOGFILE="$(mktemp /tmp/sectools.XXXXXX.log)"

# Minimal containers and build chroots run as root and ship no sudo.
if [[ $EUID -eq 0 ]] && ! command -v sudo >/dev/null 2>&1; then
    sudo() { "$@"; }
fi

# Fully non-interactive apt: never blocks on debconf / needrestart prompts, waits
# for a concurrent apt instead of failing, and retries flaky mirrors.
apt_get() {
    sudo env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
        -o DPkg::Lock::Timeout=300 -o Acquire::Retries=5 "$@"
}
# --no-remove: installing one tool must never uninstall another.
apt_install() { apt_get -qq -y --no-remove install "$@"; }

SECTOOLS_VERSION="2.1"

DOWNLOAD_RETRIES=4

# Runtime flags (overridden by CLI arguments in main()).
ASSUME_YES=0        # -y : don't prompt; use defaults
PRESET_DIR=""       # --dir PATH : download target, skips the directory prompt
DO_UPDATE=0         # --update / -y : run apt update
DO_UPGRADE=0        # --upgrade : run apt upgrade
DRY_RUN=0           # --dry-run : show what would happen, change nothing
ONLY_LIST=""        # --only a,b,c : restrict the tool phase to these tools
SKIP_LIST=""        # --skip a,b,c : exclude these tools from the tool phase

# Per-phase counters (reset at the start of each phase).
STAT_OK=0; STAT_SKIP=0; STAT_FAIL=0
reset_stats() { STAT_OK=0; STAT_SKIP=0; STAT_FAIL=0; }

# Failures across every phase; any entry makes the script exit non-zero.
FAILED=()
record_fail() {
    STAT_FAIL=$((STAT_FAIL + 1))
    [[ " ${FAILED[*]} " == *" $1 "* ]] || FAILED+=("$1")
}

###############################################################################
# Output helpers
###############################################################################
info()  { printf '  %s%s%s  %s\n' "$C_CYAN"   "$GLYPH_INFO" "$C_RESET" "$*"; }
ok()    { printf '  %s%s%s  %s\n' "$C_GREEN"  "$GLYPH_OK"   "$C_RESET" "$*"; }
warn()  { printf '  %s%s%s  %s\n' "$C_YELLOW" "$GLYPH_WARN" "$C_RESET" "$*"; }
err()   { printf '  %s%s%s  %s\n' "$C_RED"    "$GLYPH_ERR"  "$C_RESET" "$*"; }
rule()  { printf '  %s%s%s\n' "$C_DIM" "$RULE" "$C_RESET"; }

section() {
    printf '\n  %s%s%s %s%s%s\n' "$C_CYAN" "$GLYPH_ARROW" "$C_RESET" "$C_BOLD" "$1" "$C_RESET"
    rule
}

# skip_line <name> [note]  - item already present / nothing to do
skip_line() {
    STAT_SKIP=$((STAT_SKIP + 1))
    printf '  %s%s%s  %-*s %s%s%s\n' \
        "$C_GREY" "$GLYPH_SKIP" "$C_RESET" "$NAME_WIDTH" "$1" "$C_GREY" "${2:-present}" "$C_RESET"
}

# fail_line <name> [note]  - record and print a failure
fail_line() {
    record_fail "$1"
    printf '  %s%s%s  %-*s %s%s%s\n' \
        "$C_RED" "$GLYPH_ERR" "$C_RESET" "$NAME_WIDTH" "$1" "$C_RED" "${2:-failed}" "$C_RESET"
}

# dry_line <name> <note> - a "would do X" line for --dry-run (no counters touched)
dry_line() {
    printf '  %s%s%s  %-*s %s%s%s\n' \
        "$C_CYAN" "$GLYPH_INFO" "$C_RESET" "$NAME_WIDTH" "$1" "$C_CYAN" "${2:-would install}" "$C_RESET"
}

# in_csv <name> <comma,separated,list> - true if name is an exact element
in_csv() {
    local csv=",${2},"
    [[ "$csv" == *",${1},"* ]]
}

# summary  - print the ok / skipped / failed tally for the current phase
summary() {
    rule
    printf '  %s%s %d%s   %s%s %d%s   %s%s %d%s\n\n' \
        "$C_GREEN" "$GLYPH_OK"   "$STAT_OK"   "$C_RESET" \
        "$C_GREY"  "$GLYPH_SKIP" "$STAT_SKIP" "$C_RESET" \
        "$C_RED"   "$GLYPH_ERR"  "$STAT_FAIL" "$C_RESET"
    [[ "$STAT_FAIL" -gt 0 ]] && info "Details for failures logged to ${C_BOLD}${LOGFILE}${C_RESET}"
}

log() { printf '%s  %s\n' "$(date '+%F %T')" "$*" >> "$LOGFILE" 2>/dev/null; }

###############################################################################
# Unified spinner
#
#   ( some_command ) & spinner "<name>" ["<action>"] ["<result>"]
#
#   name    : item label shown in the left column
#   action  : verb shown while running   (default "working")
#   result  : word shown on success      (default "done")
#
# Prints exactly one status line and returns the background job's exit code,
# updating the phase counters. Must be called immediately after `... &`.
###############################################################################
spinner() {
    local pid=$!
    local name="$1"
    local action="${2:-working}"
    local result="${3:-done}"
    local i=0

    if [[ "$SPIN_ANIMATE" -eq 1 ]]; then
        local start=$SECONDS elapsed tsuffix
        printf '\e[?25l'                                   # hide cursor
        while kill -0 "$pid" 2>/dev/null; do
            elapsed=$((SECONDS - start))
            # Show an elapsed timer once a task runs long, so a slow download
            # (e.g. docker) reads as "working" rather than "frozen".
            if [[ $elapsed -ge 2 ]]; then tsuffix=" (${elapsed}s)"; else tsuffix=""; fi
            printf '\r  %s%s%s  %-*s %s%s%s%s' \
                "$C_YELLOW" "${SPIN_FRAMES[i]}" "$C_RESET" \
                "$NAME_WIDTH" "$name" "$C_DIM" "$action" "$tsuffix" "$C_RESET"
            i=$(( (i + 1) % ${#SPIN_FRAMES[@]} ))
            sleep 0.08
        done
        printf '\e[?25h'                                   # show cursor
        printf '\r\e[K'                                    # clear the line
    fi

    wait "$pid"; local code=$?
    if [[ $code -eq 0 ]]; then
        STAT_OK=$((STAT_OK + 1))
        printf '  %s%s%s  %-*s %s%s%s\n' \
            "$C_GREEN" "$GLYPH_OK" "$C_RESET" "$NAME_WIDTH" "$name" "$C_GREEN" "$result" "$C_RESET"
    else
        fail_line "$name"
    fi
    return $code
}

###############################################################################
# Banner
###############################################################################
print_banner() {
    printf '\n%s%s' "$C_BOLD" "$C_CYAN"
    cat <<'ART'
      ___              _                     _
     / _ \            | |                   | |
    | | | |__  __ ___ | |_  __ _  __ __ ___ | | __
    | | | |\ \/ // __|| __|/ _\ |/ _\ || __|| |/ /
    | |_| | >  < \__ \| |_| (_| ||(_| || |  |   <
     \___/ /_/\_\|___/ \__|\__,_|\__,_||_|  |_|\_\
ART
    printf '%s' "$C_RESET"
    printf '    %sSecTools%s  %s%s offensive tooling bootstrapper%s\n' \
        "$C_BOLD" "$C_RESET" "$C_DIM" "$GLYPH_DOT" "$C_RESET"
    printf '    %shttps://github.com/0xstaark%s\n\n' "$C_CYAN" "$C_RESET"
}

###############################################################################
# Directory input with tab-completion
###############################################################################
read_directory() {
    local prompt="$1"
    local default="$2"
    local result=""

    if [[ -n "$BASH_VERSION" ]]; then
        bind 'set show-all-if-ambiguous on' 2>/dev/null
        bind 'TAB:complete' 2>/dev/null
        read -e -r -p "$prompt" result
        bind 'set show-all-if-ambiguous off' 2>/dev/null
    else
        read -r -p "$prompt" result
    fi

    if [[ -z "$result" ]]; then echo "$default"; else echo "$result"; fi
}

###############################################################################
# Preflight checks
###############################################################################
require_dependencies() {
    local dep missing=()
    chown_user "$LOGFILE"
    if [[ $EUID -ne 0 ]] && ! command -v sudo >/dev/null 2>&1; then
        err "Run this script as root, or install sudo."
        exit 1
    fi
    for dep in curl unzip git jq tar gzip python3 pipx; do
        command -v "$dep" >/dev/null 2>&1 || missing+=("$dep")
    done
    [[ -e /etc/ssl/certs/ca-certificates.crt ]] || missing+=(ca-certificates)
    if [[ ${#missing[@]} -gt 0 ]]; then
        info "Installing prerequisites: ${C_BOLD}${missing[*]}${C_RESET}"
        if ! command -v apt-get >/dev/null 2>&1; then
            err "apt-get not found. Install the prerequisites manually and re-run."
            exit 1
        fi
        # pipx also needs the venv module.
        [[ " ${missing[*]} " == *" pipx "* ]] && missing+=(python3-venv)
        # Container images ship without package lists; -y refreshes them anyway.
        (
            { compgen -G '/var/lib/apt/lists/*_Packages*' >/dev/null || apt_get -q update; } &&
                apt_install "${missing[@]}"
        ) >>"$LOGFILE" 2>&1 & spinner "prerequisites" "installing" "ready" || {
            err "Cannot continue without prerequisites. See ${LOGFILE}"
            exit 1
        }
    fi
    CACHE_DIR="$(mktemp -d)" || { err "Cannot create a temporary directory."; exit 1; }
}

# Any HTTP response proves connectivity. No -f (a rate-limited API is still
# reachable) and no ping (ICMP is often blocked).
check_network() {
    local url
    for url in https://github.com https://api.github.com https://http.kali.org; do
        curl -sS --retry 2 --connect-timeout 10 --max-time 20 -o /dev/null "$url" 2>>"$LOGFILE" && return 0
    done
    return 1
}

###############################################################################
# Cleanup and housekeeping
###############################################################################
perform_cleanup() {
    if [[ $EUID -eq 0 && "$(stat -c '%U' "$toolsdir" 2>/dev/null)" != "$user_name" ]]; then
        (chown -R "${user_name}:$(id -gn "$user_name")" "$toolsdir" >>"$LOGFILE" 2>&1) \
            & spinner "ownership" "updating" "done"
    fi
    cd "$startdir" 2>/dev/null || true
}

###############################################################################
# System update / upgrade prompts
###############################################################################
run_update()  { (apt_get -q update >>"$LOGFILE" 2>&1)    & spinner "apt update"  "refreshing package lists" "updated"; }
run_upgrade() { (apt_get -q -y upgrade >>"$LOGFILE" 2>&1) & spinner "apt upgrade" "upgrading packages"      "upgraded"; }

ask_update() {
    local choice
    read -r -p "$(printf '  %s%s%s  Run %ssudo apt update%s now? [y/N] ' "$C_CYAN" "$GLYPH_INFO" "$C_RESET" "$C_BOLD" "$C_RESET")" choice
    case "$choice" in
        [Yy]*) run_update ;;
        *)     skip_line "apt update" "skipped" ;;
    esac
}

ask_upgrade() {
    local choice
    read -r -p "$(printf '  %s%s%s  Run %ssudo apt upgrade%s now? [y/N] ' "$C_CYAN" "$GLYPH_INFO" "$C_RESET" "$C_BOLD" "$C_RESET")" choice
    case "$choice" in
        [Yy]*) run_upgrade ;;
        *)     skip_line "apt upgrade" "skipped" ;;
    esac
}

###############################################################################
# Verified downloads
#
# Everything is fetched to a temporary file, validated, and only then moved into
# place: a failed or bogus download never replaces a good copy, and a partial
# file is never mistaken for a finished one by a later run.
###############################################################################

# valid_download <file> <name> [sha256]
valid_download() {
    local file="$1" name="$2" sha="${3:-}"
    [[ -s "$file" ]] || { echo "$name: empty download"; return 1; }
    if [[ -n "$sha" ]] && ! echo "${sha}  ${file}" | sha256sum -c --status; then
        echo "$name: SHA-256 mismatch (expected $sha)"; return 1
    fi
    # Error and login pages arrive with HTTP 200 surprisingly often.
    if head -c 512 "$file" | tr -d '\0' | grep -aqiE '^[[:space:]]*(<!doctype html|<html)'; then
        echo "$name: got an HTML page instead of the file"; return 1
    fi
    case "$name" in
        *.exe) [[ "$(head -c 2 "$file" | tr -d '\0')" == "MZ" ]] || { echo "$name: not a Windows executable"; return 1; } ;;
        *.zip) unzip -tqq "$file" >/dev/null 2>&1 || { echo "$name: corrupt zip"; return 1; } ;;
        *.gz)  gzip -t "$file" 2>/dev/null || { echo "$name: corrupt gzip"; return 1; } ;;
    esac
}

# fetch <url> <destination> [sha256]
fetch() {
    local url="$1" out="$2" sha="${3:-}" part
    part="$(mktemp "${out}.part.XXXXXX")" || return 1
    # Abort on a stall rather than a fixed deadline, so big files are fine.
    if curl -fsSL --retry "$DOWNLOAD_RETRIES" --retry-all-errors --retry-delay 3 --connect-timeout 15 \
            --speed-limit 1024 --speed-time 60 "$url" -o "$part" &&
        valid_download "$part" "$(basename "$out")" "$sha" &&
        chmod 0644 "$part" && mv -f "$part" "$out"; then
        return 0
    fi
    echo "download failed: $url"
    rm -f "$part"
    return 1
}

# gh_release <owner/repo> - latest-release JSON, cached for the whole run.
# Anonymous API calls are limited to 60 per hour per IP address, so fall back to
# the public release page when the API refuses. GITHUB_TOKEN / GH_TOKEN, if set,
# raises the limit.
gh_release() {
    local cache="${CACHE_DIR}/${1//\//_}.json"
    local tmp="${cache}.${BASHPID}"
    if [[ ! -s "$cache" ]]; then
        if { _gh_release_api "$1" > "$tmp" && jq -e '.tag_name' "$tmp" >/dev/null 2>&1; } ||
            { _gh_release_web "$1" > "$tmp" && jq -e '.assets[0]' "$tmp" >/dev/null 2>&1; }; then
            mv -f "$tmp" "$cache"
        else
            rm -f "$tmp"
            echo "could not look up the latest release of $1" >&2
            return 1
        fi
    fi
    cat "$cache"
}

_gh_release_api() {
    local token="${GITHUB_TOKEN:-${GH_TOKEN:-}}" url="https://api.github.com/repos/$1/releases/latest"
    local opts=(-fsSL --retry 2 --retry-delay 2 --connect-timeout 15 --max-time 60)
    # The token goes in via stdin so it never shows up in the process list.
    if [[ -n "$token" ]]; then
        printf 'header = "Authorization: Bearer %s"\n' "$token" | curl "${opts[@]}" -K - "$url" && return 0
    fi
    curl "${opts[@]}" "$url"
}

# Rebuild the parts of the API reply we use from the release page.
_gh_release_web() {
    local opts=(-fsSL --retry 4 --retry-all-errors --retry-delay 3 --connect-timeout 15 --max-time 60)
    local tag page
    tag="$(curl "${opts[@]}" -o /dev/null -w '%{url_effective}' "https://github.com/$1/releases/latest")" || return 1
    [[ "$tag" == */releases/tag/* ]] || return 1
    tag="${tag##*/tag/}"
    page="$(curl "${opts[@]}" "https://github.com/$1/releases/expanded_assets/${tag}")" || return 1
    grep -oE 'href="/[^"]*/releases/download/[^"]*"|sha256:[0-9a-f]{64}' <<< "$page" \
        | awk '/^href=/ { if (u) print u "\t" d; u = substr($0, 7, length($0) - 7); d = ""; next }
               d == "" { d = $0 }
               END { if (u) print u "\t" d }' \
        | jq -Rn --arg tag "$tag" '{tag_name: $tag, assets: [inputs | split("\t") | {
              name: (.[0] | split("/") | last | gsub("%2B"; "+")),
              browser_download_url: ("https://github.com" + .[0]), digest: .[1]}]}'
}

# gh_asset <owner/repo> <name-regex> - "url sha256" of the first matching asset.
# The digest is blank for assets uploaded before GitHub started recording them.
gh_asset() {
    local found
    found="$(gh_release "$1" | jq -r --arg re "$2" '
        [.assets[] | select(.name | test($re))][0] | select(. != null)
        | "\(.browser_download_url) \((.digest // "") | ltrimstr("sha256:"))"')"
    [[ -n "$found" ]] || { echo "no release asset matching '$2' in $1" >&2; return 1; }
    echo "$found"
}

# gh_fetch <owner/repo> <name-regex> <dir> - download an asset, print its path
gh_fetch() {
    local found url sha
    found="$(gh_asset "$1" "$2")" || return 1
    read -r url sha <<< "$found"
    fetch "$url" "$3/$(basename "$url")" "$sha" >&2 || return 1
    echo "$3/$(basename "$url")"
}

# gh_install_bin <owner/repo> <asset-regex> <binary-in-archive> [install-name]
# Install one binary from a release asset (zip, tar.gz or bare) to /usr/local/bin.
gh_install_bin() {
    local tmp file bin rc=1
    tmp="$(mktemp -d)" || return 1
    if file="$(gh_fetch "$1" "$2" "$tmp")"; then
        mkdir "$tmp/x"
        case "$file" in
            *.zip)    unzip -qo "$file" -d "$tmp/x" ;;
            *.tar.gz) tar -xzf "$file" -C "$tmp/x" ;;
            *)        cp "$file" "$tmp/x/$3" ;;
        esac
        bin="$(find "$tmp/x" -type f -name "$3" | head -1)"
        if [[ -n "$bin" ]]; then
            sudo install -m 0755 "$bin" "/usr/local/bin/${4:-$3}" && rc=0
        else
            echo "$3 not found inside $(basename "$file")"
        fi
    fi
    rm -rf "$tmp"
    return $rc
}

# git_download <url> <dir> - shallow clone, swapped in only once complete
git_download() {
    local repo_url="$1" repo_name="$2"
    [[ "$DRY_RUN" -eq 1 ]] && { dry_line "$repo_name" "would clone"; return; }
    (
        tmp="$(mktemp -d ./.clone.XXXXXX)" || exit 1
        for try in 1 2 3; do
            [[ $try -gt 1 ]] && sleep 5
            rm -rf "$tmp/repo"
            if GIT_TERMINAL_PROMPT=0 timeout 300 git clone --depth 1 "$repo_url" "$tmp/repo"; then
                rm -rf "$repo_name" && mv "$tmp/repo" "$repo_name"; rc=$?
                rm -rf "$tmp"; exit $rc
            fi
        done
        rm -rf "$tmp"; exit 1
    ) >>"$LOGFILE" 2>&1 & spinner "$repo_name" "cloning" "cloned" || log "clone failed: $repo_url"
}

# folder_zip_download <url> <dir> - unpack a zip into its own folder
folder_zip_download() {
    local zip_url="$1" extract_dir="$2"
    [[ "$DRY_RUN" -eq 1 ]] && { dry_line "$extract_dir" "would download"; return; }
    (
        tmp="$(mktemp -d ./.unzip.XXXXXX)" || exit 1
        fetch "$zip_url" "$tmp/a.zip" && unzip -qo "$tmp/a.zip" -d "$tmp/x" &&
            rm -rf "$extract_dir" && mv "$tmp/x" "$extract_dir"; rc=$?
        rm -rf "$tmp"; exit $rc
    ) >>"$LOGFILE" 2>&1 & spinner "$extract_dir" "downloading" "ready" || log "zip failed: $zip_url"
}

# release_file <owner/repo> <asset-regex> <local-name> [path-in-zip]
# Save one file from the latest release, unpacking .zip / .gz assets.
release_file() {
    local repo="$1" regex="$2" out="$3" inner="${4:-$3}"
    [[ "$DRY_RUN" -eq 1 ]] && { dry_line "$out" "would download"; return; }
    (
        tmp="$(mktemp -d ./.asset.XXXXXX)" || exit 1
        if file="$(gh_fetch "$repo" "$regex" "$tmp")"; then
            case "$file" in
                *.zip) unzip -p "$file" "$inner" > "$tmp/out" ;;
                *.gz)  gzip -dc "$file" > "$tmp/out" ;;
                *)     mv "$file" "$tmp/out" ;;
            esac && valid_download "$tmp/out" "$out" && mv -f "$tmp/out" "$out"
        else
            false
        fi; rc=$?
        rm -rf "$tmp"; exit $rc
    ) >>"$LOGFILE" 2>&1 & spinner "$out" "downloading" "ready" || log "release file failed: $repo $regex"
}

# single_file_check_and_download_file <url> <file> - refreshed when the server
# reports a newer copy; an existing good file survives a failed refresh.
single_file_check_and_download_file() {
    local download_url="$1" local_file="$2" remote_time
    [[ "$DRY_RUN" -eq 1 ]] && { dry_line "$local_file" "would download"; return; }
    if valid_download "$local_file" "$local_file" >/dev/null 2>&1; then
        remote_time="$(curl -fsSIL --connect-timeout 10 --max-time 15 "$download_url" 2>/dev/null \
            | tr -d '\r' | sed -n 's/^[Ll]ast-[Mm]odified: *//p' | tail -1)"
        [[ -n "$remote_time" ]] && remote_time="$(date -d "$remote_time" +%s 2>/dev/null)"
        if [[ -z "$remote_time" || "$remote_time" -le "$(stat -c '%Y' "$local_file")" ]]; then
            skip_line "$local_file" "present"
            return
        fi
    fi
    (fetch "$download_url" "$local_file" >>"$LOGFILE" 2>&1) & spinner "$local_file" "downloading" "ready"
}

# download_obfuscated_scripts <url> <file> - payloads kept in their own folder
download_obfuscated_scripts() {
    local download_url="$1" filename="$2"
    [[ "$DRY_RUN" -eq 1 ]] && { dry_line "$filename" "would download"; return; }
    local local_file="${toolsdir}/obfuscated/${filename}"
    mkdir -p "${toolsdir}/obfuscated" 2>/dev/null || { fail_line "$filename" "cannot create directory"; return; }
    if valid_download "$local_file" "$filename" >/dev/null 2>&1; then
        skip_line "$filename" "present"
    else
        (fetch "$download_url" "$local_file" >>"$LOGFILE" 2>&1) & spinner "$filename" "downloading" "ready"
    fi
}

###############################################################################
# Install a single tool
#
#   install_tool <name> <install_cmd> <check_cmd>
#
# Installs are attempted twice, and count only if the check then passes.
###############################################################################
install_tool() {
    local tool_name="$1" install_command="$2" check_command="$3"

    if eval "$check_command" >/dev/null 2>&1; then
        skip_line "$tool_name" "installed"
        return
    fi
    log "installing: ${tool_name}"
    (
        for try in 1 2; do
            [[ $try -gt 1 ]] && sleep 10
            eval "$install_command" >>"$LOGFILE" 2>&1
            hash -r
            eval "$check_command" >/dev/null 2>&1 && exit 0
        done
        exit 1
    ) & spinner "$tool_name" "installing" "installed" || log "install failed: ${tool_name}"
}

###############################################################################
# Smoke tests - prove a tool actually starts, not merely that a file exists
###############################################################################

# first_of <cmd>... - print the first command that exists
first_of() {
    local c
    for c in "$@"; do command -v "$c" >/dev/null 2>&1 && { echo "$c"; return 0; }; done
    echo "$1"; return 1
}

# runs <cmd> [args] - true if the command starts. The exit status alone is no
# guide (netexec --version exits 1), so look for signs of a broken install.
# A throwaway HOME and directory keep first-run files off the system.
runs() {
    local dir out rc
    dir="$(mktemp -d "${CACHE_DIR}/run.XXXXXX")" || return 1
    out="$(cd "$dir" && HOME="$dir" TERM=dumb timeout -k 5 90 "$@" </dev/null 2>&1 | tr -d '\0'; exit "${PIPESTATUS[0]}")"
    rc=$?
    rm -rf "$dir"
    if [[ $rc -ge 124 ]] || grep -qE 'Traceback \(most recent call last\)|ModuleNotFoundError|ImportError|error while loading shared libraries|cannot load such file' <<< "$out"; then
        printf 'smoke test failed (rc=%s): %s\n%s\n' "$rc" "$*" "$(tail -15 <<< "$out")"
        return 1
    fi
}

# verify_tools - re-check and smoke-test every selected tool. Runs after all the
# installs, so it also catches one install breaking an earlier one.
verify_tools() {
    [[ ${#T_NAME[@]} -eq 0 ]] && define_tools
    [[ "$DRY_RUN" -eq 1 ]] && { section "Verifying tools (dry run)"; return; }
    reset_stats
    section "Verifying tools"
    local i jobs dir pids=()
    jobs="$(nproc 2>/dev/null || echo 2)"
    dir="$(mktemp -d "${CACHE_DIR}/verify.XXXXXX")" || { fail_line "verify"; return; }
    for i in "${!T_NAME[@]}"; do
        tool_selected "${T_NAME[i]}" || continue
        # Bounded parallelism: wait for the oldest test once the slots are full.
        [[ ${#pids[@]} -ge "$jobs" ]] && { wait "${pids[0]}"; pids=("${pids[@]:1}"); }
        ( { eval "${T_CHK[i]}" && eval "${T_SMOKE[i]}"; } >"$dir/$i.log" 2>&1 && touch "$dir/$i.ok" ) &
        pids+=("$!")
    done
    # Name the jobs: a bare wait would also block on unrelated ones.
    [[ ${#pids[@]} -gt 0 ]] && wait "${pids[@]}"
    for i in "${!T_NAME[@]}"; do
        tool_selected "${T_NAME[i]}" || continue
        if [[ -e "$dir/$i.ok" ]]; then
            STAT_OK=$((STAT_OK + 1))
        else
            fail_line "${T_NAME[i]}" "does not run"
            log "verify failed: ${T_NAME[i]}"
            cat "$dir/$i.log" >> "$LOGFILE"
        fi
    done
    [[ $STAT_FAIL -eq 0 ]] && ok "all ${STAT_OK} tools run"
    summary
}

###############################################################################
# Run a command as the invoking (non-root) user
#
# The script is normally run with sudo, but some tools must be installed into
# the user's own HOME and shell config, not root's. When we are root via sudo,
# drop back to $SUDO_USER (with -H so $HOME is theirs); otherwise run directly.
###############################################################################
run_as_user() {
    if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
        sudo -u "$SUDO_USER" -H bash -c "$1"
    else
        bash -c "$1"
    fi
}

# Give a file back to the invoking user when we are root via sudo, so files we
# write into their HOME (e.g. rc files) are not left owned by root.
chown_user() {
    [[ $EUID -eq 0 && -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]] || return 0
    chown "$SUDO_USER:$(id -gn "$SUDO_USER" 2>/dev/null || echo "$SUDO_USER")" "$1" 2>/dev/null
}

###############################################################################
# fzf - installed in the context of the user (never root), non-interactively
###############################################################################
install_fzf() {
    local target="${user_home}/.fzf"
    # --all runs the installer non-interactively (key bindings + completion +
    # rc update) so it never blocks on prompts behind the spinner.
    run_as_user "rm -rf '$target' && git clone --depth 1 https://github.com/junegunn/fzf.git '$target' && '$target'/install --all"
}

###############################################################################
# ProjectDiscovery Go tools (nuclei, httpx, subfinder) - track the latest
# upstream release, because the distro packages lag noticeably.
#
#   pd_is_latest    <binary> <owner/repo>   (check-command)
#   install_pd_tool <binary> <owner/repo>   (install-command)
###############################################################################

# Highest semver reported by an installed binary, or empty if not installed.
_pd_installed_version() {
    command -v "$1" >/dev/null 2>&1 || return 0
    timeout 60 "$1" -version </dev/null 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1
}

# Latest semver published for owner/repo, or empty if it can't be fetched.
_pd_latest_version() {
    gh_release "$1" 2>>"$LOGFILE" | jq -r '.tag_name' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1
}

# Check-command: true when <binary> is present AND not older than the latest
# release of <owner/repo>, so install_tool only (re)installs when it is missing
# or outdated. A newer/dev build is left alone; an unreachable API is treated as
# "current" so a working install is never churned.
pd_is_latest() {
    local cur latest newest
    cur="$(_pd_installed_version "$1")"
    [[ -n "$cur" ]] || return 1
    latest="$(_pd_latest_version "$2")"
    [[ -n "$latest" ]] || return 0
    newest="$(printf '%s\n%s\n' "$cur" "$latest" | sort -V | tail -1)"
    [[ "$newest" == "$cur" ]]
}

# Install the latest Linux release of <binary> from <owner/repo> into
# /usr/local/bin, which precedes /usr/bin on PATH and so wins over any distro
# copy. Never apt-remove the distro package instead: on Kali /usr/bin/httpx
# belongs to the python3-httpx library, and removing that takes netexec,
# certipy-ad and the kali-linux-* metapackages with it.
install_pd_tool() {
    gh_install_bin "$2" "^$1_[0-9.]+_linux_$(go_arch)\\.zip\$" "$1"
}

# CPU architecture as Go projects name it in release assets
go_arch() {
    case "$(uname -m)" in
        x86_64)        echo amd64 ;;
        aarch64|arm64) echo arm64 ;;
        *)             uname -m ;;
    esac
}

###############################################################################
# pipx install helper
#
# Installs Python CLI tools into isolated virtualenvs with their binaries placed
# on the system PATH (/usr/local/bin). Preferred over 'pip install
# --break-system-packages' (which pollutes the system interpreter) and over bare
# 'pip install <name>' fallbacks (which can be hijacked by a typosquatted PyPI
# package and run as root). Every spec below is explicit: a known PyPI name or a
# URL to the project's official git repository.
###############################################################################
pipx_install() {
    _pipx install --force "$@" && return 0
    # No prebuilt wheel for this Python/architecture: get a compiler and retry.
    apt_install build-essential python3-dev libffi-dev libssl-dev pkg-config git &&
        _pipx install --force "$@"
}
_pipx() {
    sudo env PIPX_HOME=/opt/pipx PIPX_BIN_DIR=/usr/local/bin PIPX_MAN_DIR=/usr/local/share/man \
        timeout 1200 pipx "$@"
}

###############################################################################
# Burp Suite Professional - always fetch the latest official build
#
# Resolves the newest stable desktop release from PortSwigger's release feed,
# downloads the official Linux installer, verifies its published SHA-256, and
# runs it unattended into /opt/BurpSuitePro. Professional and Community ship as
# one "desktop" build; the feed also lists DAST releases, which must be ignored.
# Licensing is deliberately untouched: the build activates as Professional only
# with your own licence key, entered on first launch. No key or activation logic
# is stored in this script.
###############################################################################
# _burp_latest - "version sha256" of the newest stable build for this machine
_burp_latest() {
    local platform cache="${CACHE_DIR}/burp.json"
    platform="$(_burp_platform)" || return 1
    [[ -s "$cache" ]] || fetch 'https://portswigger.net/burp/releases/data?pageSize=20' "$cache" >&2 || return 1
    jq -r --arg p "$platform" '
        [ .ResultSet.Results[]
          | select(.buildCategory == "desktop" and (.releaseChannels | index("Stable")))
          | .builds[] | select(.BuildCategoryPlatform == $p) ][0]
        | select(. != null) | "\(.Version) \(.Sha256Checksum)"' "$cache"
}

_burp_platform() {
    case "$(uname -m)" in
        x86_64)        echo Linux ;;
        aarch64|arm64) echo LinuxArm64 ;;
        *)             echo "no Burp Linux installer for $(uname -m)" >&2; return 1 ;;
    esac
}

# Check-command: installed and not older than the latest release. As with the
# ProjectDiscovery tools, an unreachable feed counts as current.
burp_is_latest() {
    local cur latest
    [[ -x /opt/BurpSuitePro/BurpSuitePro ]] || return 1
    cur="$(sed -n 's/^# install4j response file for Burp Suite.* \([0-9][0-9.]*\)$/\1/p' \
        /opt/BurpSuitePro/.install4j/response.varfile 2>/dev/null | head -1)"
    latest="$(_burp_latest 2>>"$LOGFILE")"; latest="${latest%% *}"
    [[ -n "$latest" ]] || return 0
    [[ -n "$cur" && "$(printf '%s\n%s\n' "$cur" "$latest" | sort -V | tail -1)" == "$cur" ]]
}

install_burp_pro() {
    local dir="/opt/BurpSuitePro"
    local platform build ver sha tmp rc
    if pgrep -f "^${dir}/jre/" >/dev/null 2>&1; then
        echo "Burp is running; close it to update"; return 1
    fi
    platform="$(_burp_platform)" || return 1
    build="$(_burp_latest)"
    read -r ver sha <<< "$build"
    [[ "$ver" =~ ^[0-9]+(\.[0-9]+)+$ && "$sha" =~ ^[0-9a-fA-F]{64}$ ]] \
        || { echo "could not resolve latest Burp release from portswigger.net"; return 1; }
    tmp="$(mktemp -d)"
    # fetch checks the SHA-256: never execute an unverified download as root.
    fetch "https://portswigger.net/burp/releases/download?product=desktop&version=${ver}&type=${platform}" \
        "$tmp/burp_installer.sh" "$sha" || { rm -rf "$tmp"; return 1; }
    # install4j unattended mode; the installer bundles its own JRE.
    # SC2024: $LOGFILE is user-writable in the launch dir; our shell applies the
    # redirect by design, not the sudo'd installer.
    # shellcheck disable=SC2024
    sudo sh "$tmp/burp_installer.sh" -q -dir "$dir" -overwrite >>"$LOGFILE" 2>&1
    rc=$?
    rm -rf "$tmp"
    [[ $rc -eq 0 ]] || return "$rc"
    # The unified desktop build names its launcher "BurpSuite"; keep the
    # documented BurpSuitePro path working.
    if [[ ! -e "$dir/BurpSuitePro" && -x "$dir/BurpSuite" ]]; then
        sudo ln -s BurpSuite "$dir/BurpSuitePro"
    fi
}

# validate_tool_filter <csv> <label> - reject names in --only/--skip that are not
# real tools, so a typo (e.g. "bloodhound" vs "bloodhound-CE") cannot silently
# produce an incomplete install.
validate_tool_filter() {
    [[ ${#T_NAME[@]} -eq 0 ]] && define_tools
    local name bad=0 names
    IFS=',' read -ra names <<< "$1"
    for name in "${names[@]}"; do
        [[ -z "$name" ]] && continue
        printf '%s\n' "${T_NAME[@]}" | grep -qxF -- "$name" \
            || { err "${2}: unknown tool '${C_BOLD}${name}${C_RESET}' (see --list)"; bad=1; }
    done
    return $bad
}

# tool_selected <name> - true if --only/--skip leave this tool in scope
tool_selected() {
    [[ -n "$ONLY_LIST" ]] && ! in_csv "$1" "$ONLY_LIST" && return 1
    [[ -n "$SKIP_LIST" ]] && in_csv "$1" "$SKIP_LIST" && return 1
    return 0
}

###############################################################################
# Installers that need more than one command
###############################################################################
install_rustscan() {
    apt_install rustscan && return 0
    local tmp deb rc
    tmp="$(mktemp -d)" || return 1
    deb="$(gh_fetch RustScan/RustScan "_$(go_arch)\\.deb\$" "$tmp")" && chmod 0755 "$tmp" && apt_install "$deb"
    rc=$?
    rm -rf "$tmp"
    return $rc
}

install_sublime() {
    local tmp key=/usr/local/share/keyrings/sublimehq-pub.asc
    tmp="$(mktemp -d)" || return 1
    fetch https://download.sublimetext.com/sublimehq-pub.gpg "$tmp/key.asc" &&
        grep -q 'BEGIN PGP PUBLIC KEY BLOCK' "$tmp/key.asc" &&
        sudo install -D -m 0644 "$tmp/key.asc" "$key" &&
        echo "deb [signed-by=${key}] https://download.sublimetext.com/ apt/stable/" \
            | sudo tee /etc/apt/sources.list.d/sublime-text.list >/dev/null &&
        apt_get -qq update && apt_install sublime-text
    local rc=$?
    rm -rf "$tmp"
    return $rc
}

install_bloodhound_ce() {
    local tmp rc
    tmp="$(mktemp -d)" || return 1
    fetch https://ghst.ly/getbhce "$tmp/docker-compose.yml" &&
        grep -q '^services:' "$tmp/docker-compose.yml" &&
        sudo install -D -m 0644 "$tmp/docker-compose.yml" /opt/bloodhoundCE/docker-compose.yml
    rc=$?
    rm -rf "$tmp"
    return $rc
}

###############################################################################
# Phase: install tools
###############################################################################
# -----------------------------------------------------------------------------
# Tool registry
#
#   tool <name> <install-cmd> <check-cmd> <smoke-cmd>
#
# Everything the installer knows lives in this table. Adding a tool is a single
# `tool ...` line below; the installer, verifier and menu pick it up themselves.
# The check is a cheap "is it there"; the smoke test proves that it starts.
# -----------------------------------------------------------------------------
T_NAME=(); T_INST=(); T_CHK=(); T_SMOKE=()
tool() { T_NAME+=("$1"); T_INST+=("$2"); T_CHK+=("$3"); T_SMOKE+=("$4"); }

define_tools() {
    tool "seclists"       "apt_install seclists"       "[[ -d /usr/share/seclists ]]" "[[ -d /usr/share/seclists/Discovery && -d /usr/share/seclists/Passwords ]]"
    tool "rustscan"       "install_rustscan"           "command -v rustscan"          "runs rustscan --version"
    tool "wfuzz"          "apt_install wfuzz"          "command -v wfuzz"             "runs wfuzz --version"
    tool "ffuf"           "apt_install ffuf"           "command -v ffuf"              "runs ffuf -V"
    tool "gobuster"       "apt_install gobuster"       "command -v gobuster"          "runs gobuster --help"
    tool "feroxbuster"    "apt_install feroxbuster"    "command -v feroxbuster"       "runs feroxbuster --version"
    tool "certipy-ad"     "pipx_install certipy-ad"    "command -v certipy"           "runs certipy --version"
    tool "pypykatz"       "pipx_install pypykatz"      "command -v pypykatz"          "runs pypykatz --help"
    tool "sublime-text"   "install_sublime"            "command -v subl"              "runs subl --version"
    tool "docker"         "apt_install docker.io"      "command -v docker"            "runs docker --version"
    tool "docker-compose" "apt_install docker-compose" "command -v docker-compose"    "runs docker-compose version"
    tool "bloodhound-CE"  "install_bloodhound_ce" \
        "[[ -s /opt/bloodhoundCE/docker-compose.yml ]]" \
        "grep -q '^services:' /opt/bloodhoundCE/docker-compose.yml"

    # --- Active Directory / network tooling (apt on Kali, pipx/gem fallback) ---
    tool "netexec" \
        "apt_install netexec || pipx_install git+https://github.com/Pennyw0rth/NetExec.git" \
        "first_of netexec nxc" "runs \$(first_of netexec nxc) --version"
    tool "impacket" \
        "apt_install impacket-scripts || pipx_install impacket" \
        "first_of impacket-secretsdump secretsdump.py" "runs \$(first_of impacket-secretsdump secretsdump.py) -h"
    tool "responder"      "apt_install responder"      "command -v responder"         "runs responder -h"
    tool "mitm6"          "apt_install mitm6 || pipx_install mitm6" \
        "command -v mitm6" "runs mitm6 --help"
    tool "evil-winrm"     "apt_install evil-winrm || { apt_install ruby ruby-dev build-essential libreadline-dev && sudo gem install evil-winrm; }" \
        "command -v evil-winrm" "runs evil-winrm --version"
    tool "enum4linux-ng"  "apt_install enum4linux-ng || pipx_install git+https://github.com/cddmp/enum4linux-ng.git" \
        "command -v enum4linux-ng" "runs enum4linux-ng -h"
    tool "ldapdomaindump" "apt_install ldapdomaindump || pipx_install ldapdomaindump" \
        "command -v ldapdomaindump" "runs ldapdomaindump --help"
    tool "smbmap"         "apt_install smbmap || pipx_install smbmap" \
        "command -v smbmap" "runs smbmap -h"

    # --- Recon / pivoting -----------------------------------------------------
    tool "pipx"           "apt_install pipx python3-venv" "command -v pipx"           "runs pipx --version"
    tool "fzf"            "install_fzf" \
        "first_of '${user_home}/.fzf/bin/fzf' fzf" "runs \$(first_of '${user_home}/.fzf/bin/fzf' fzf) --version"
    tool "bat"            "apt_install bat"            "first_of batcat bat"          "runs \$(first_of batcat bat) --version"
    tool "masscan"        "apt_install masscan"        "command -v masscan"           "runs masscan --version"
    local pd
    for pd in nuclei httpx subfinder katana dnsx naabu; do
        tool "$pd" \
            "$([[ $pd == naabu ]] && echo 'apt_install libpcap-dev; ')install_pd_tool $pd projectdiscovery/$pd" \
            "pd_is_latest $pd projectdiscovery/$pd" "runs $pd -version"
    done
    tool "coercer"        "apt_install coercer || pipx_install coercer" "command -v coercer" "runs coercer --help"
    tool "bloodyAD"       "apt_install bloodyad || pipx_install bloodyAD" \
        "first_of bloodyAD bloodyad" "runs \$(first_of bloodyAD bloodyad) --help"
    tool "ligolo-ng" \
        "apt_install ligolo-ng || gh_install_bin nicocha30/ligolo-ng \"^ligolo-ng_proxy_.*_linux_\$(go_arch)\\\\.tar\\\\.gz\\\$\" proxy ligolo-proxy" \
        "first_of ligolo-proxy ligolo-ng" "runs \$(first_of ligolo-proxy ligolo-ng) -h"

    # --- Scanning / recon -----------------------------------------------------
    tool "nmap"           "apt_install nmap"           "command -v nmap"              "runs nmap --version"
    tool "amass" \
        "apt_install amass || gh_install_bin owasp-amass/amass \"^amass_linux_\$(go_arch)\\\\.tar\\\\.gz\\\$\" amass" \
        "command -v amass" "runs amass -version"
    tool "gowitness" \
        "apt_install gowitness || gh_install_bin sensepost/gowitness \"-linux-\$(go_arch)\\\$\" gowitness" \
        "command -v gowitness" "runs gowitness version"
    tool "sqlmap"         "apt_install sqlmap"         "command -v sqlmap"            "runs sqlmap --version"

    # --- Password cracking ----------------------------------------------------
    tool "hashcat"        "apt_install hashcat"        "command -v hashcat"           "runs hashcat --version"
    tool "john"           "apt_install john"           "command -v john"              "runs john --list=build-info"

    # --- Active Directory extras (pipx, isolated) -----------------------------
    tool "adidnsdump"     "pipx_install adidnsdump"    "command -v adidnsdump"        "runs adidnsdump -h"
    tool "pywhisker"      "pipx_install pywhisker"     "command -v pywhisker"         "runs pywhisker -h"

    # --- Terminal / quality-of-life -------------------------------------------
    tool "terminator"     "apt_install terminator"     "command -v terminator"        "runs terminator --version"
    tool "tmux"           "apt_install tmux"           "command -v tmux"              "runs tmux -V"
    tool "jq"             "apt_install jq"             "command -v jq"                "runs jq --version"
    tool "proxychains-ng" "apt_install proxychains-ng || apt_install proxychains4" \
        "first_of proxychains4 proxychains-ng proxychains" "runs \$(first_of proxychains4 proxychains-ng proxychains) true"

    # --- Burp Suite Professional (latest official build; you supply the licence)
    tool "burpsuite-pro"  "install_burp_pro"           "burp_is_latest"               "runs /opt/BurpSuitePro/BurpSuitePro --version"
}

install_tools() {
    [[ ${#T_NAME[@]} -eq 0 ]] && define_tools
    if [[ "$DRY_RUN" -ne 1 && $UID -ne 0 ]]; then
        warn "Installing tools requires elevated privileges."
        sudo -v || { fail_line "tools" "sudo authentication failed"; return 1; }
    fi

    local i name
    if [[ "$DRY_RUN" -eq 1 ]]; then
        section "Installing tools (dry run)"
        local want=0 have=0
        for i in "${!T_NAME[@]}"; do
            name="${T_NAME[i]}"
            [[ -n "$ONLY_LIST" ]] && ! in_csv "$name" "$ONLY_LIST" && continue
            [[ -n "$SKIP_LIST" ]] && in_csv "$name" "$SKIP_LIST" && { skip_line "$name" "skipped"; continue; }
            if eval "${T_CHK[i]}" >/dev/null 2>&1; then
                skip_line "$name" "present"; have=$((have + 1))
            else
                dry_line "$name" "would install"; want=$((want + 1))
            fi
        done
        rule
        info "${want} would be installed, ${have} already present"
        return
    fi

    reset_stats
    section "Installing tools"
    for i in "${!T_NAME[@]}"; do
        name="${T_NAME[i]}"
        [[ -n "$ONLY_LIST" ]] && ! in_csv "$name" "$ONLY_LIST" && continue
        [[ -n "$SKIP_LIST" ]] && in_csv "$name" "$SKIP_LIST" && { skip_line "$name" "skipped"; continue; }
        install_tool "$name" "${T_INST[i]}" "${T_CHK[i]}"
    done
    summary
    verify_tools
}

###############################################################################
# Phase: download scripts
###############################################################################
# choose_dir <default> - set global `toolsdir`, prompting only when interactive.
# Honours --dir (PRESET_DIR) and -y (ASSUME_YES), and falls back to the default
# when stdin is not a terminal (e.g. piped) so it never blocks.
choose_dir() {
    local default="$1"
    if [[ -n "$PRESET_DIR" ]]; then
        toolsdir="$PRESET_DIR"
    elif [[ "$ASSUME_YES" -eq 1 || ! -t 0 ]]; then
        toolsdir="$default"
    else
        info "Choose a download directory (Tab completion enabled)."
        toolsdir="$(read_directory "$(printf '  %s%s%s  Directory [%s%s%s]: ' "$C_CYAN" "$GLYPH_INFO" "$C_RESET" "$C_BOLD" "$default" "$C_RESET")" "$default")"
    fi
}

download_scripts() {
    choose_dir "/opt/tools"

    if [[ "$DRY_RUN" -eq 1 ]]; then
        reset_stats
        section "Downloading scripts to ${toolsdir} (dry run)"
    else
        if [[ -d "$toolsdir" ]]; then
            info "Using directory: ${C_BOLD}${toolsdir}${C_RESET}"
        else
            if mkdir -p "$toolsdir" >/dev/null 2>&1; then
                info "Created directory: ${C_BOLD}${toolsdir}${C_RESET}"
            else
                fail_line "$toolsdir" "cannot create; re-run with sudo"
                return 1
            fi
        fi

        cd "$toolsdir" || { fail_line "$toolsdir" "cannot enter"; return 1; }

        reset_stats
        section "Downloading scripts to ${toolsdir}"
    fi



#####################################################################################################################
# Latest releases
#####################################################################################################################
# Usage: release_file "owner/repo" "asset name (regex)" "local file name" ["path inside zip"]

release_file "SpecterOps/SharpHound"   '^SharpHound_v[0-9.]+_windows_x86\.zip$' "SharpHound.exe"
release_file "peass-ng/PEASS-ng"       '^winPEASx64\.exe$'                      "winPEASx64.exe"
release_file "peass-ng/PEASS-ng"       '^winPEASany\.exe$'                      "winPEASany.exe"
release_file "peass-ng/PEASS-ng"       '^linpeas\.sh$'                          "linpeas.sh"
release_file "DominicBreuker/pspy"     '^pspy32$'                               "pspy32"
release_file "DominicBreuker/pspy"     '^pspy64$'                               "pspy64"
release_file "ropnop/kerbrute"         '^kerbrute_linux_amd64$'                 "kerbrute_linux_amd64"
release_file "ropnop/kerbrute"         '^kerbrute_windows_amd64\.exe$'          "kerbrute_windows_amd64.exe"
release_file "gentilkiwi/mimikatz"     '^mimikatz_trunk\.zip$'                  "mimikatz.exe" "x64/mimikatz.exe"
release_file "antonioCoco/RunasCs"     '^RunasCs\.zip$'                         "RunasCS.exe" "RunasCs.exe"

# chisel keeps its version in the file name
chisel_name="chisel_linux_amd64"
if [[ "$DRY_RUN" -ne 1 ]]; then
    chisel_asset="$(gh_asset jpillora/chisel '_linux_amd64\.gz$' 2>>"$LOGFILE")"
    chisel_asset="${chisel_asset%% *}"
    [[ -n "$chisel_asset" ]] && chisel_name="$(basename "$chisel_asset" .gz)"
fi
release_file "jpillora/chisel"         '_linux_amd64\.gz$'                      "$chisel_name"


#####################################################################################################################
# Single files
#####################################################################################################################

#Downloading powercat.ps1
single_file_check_and_download_file "https://github.com/besimorhino/powercat/raw/master/powercat.ps1" "powercat.ps1"


#Downloading Invoke-Mimikatz.ps1
single_file_check_and_download_file "https://github.com/clymb3r/PowerShell/raw/master/Invoke-Mimikatz/Invoke-Mimikatz.ps1" "Invoke-Mimikatz.ps1"


#Downloading Powerview.ps1
single_file_check_and_download_file "https://github.com/PowerShellMafia/PowerSploit/raw/master/Recon/PowerView.ps1" "PowerView.ps1"
    

#Downloading PowerUp.ps1
single_file_check_and_download_file "https://github.com/PowerShellMafia/PowerSploit/raw/master/Privesc/PowerUp.ps1" "PowerUp.ps1"


#Downloading Rubeus.exe
single_file_check_and_download_file "https://github.com/Flangvik/SharpCollection/raw/master/NetFramework_4.7_Any/Rubeus.exe" "Rubeus.exe"


#Downloading Invegih.ps1
single_file_check_and_download_file "https://github.com/Kevin-Robertson/Inveigh/raw/master/Inveigh.ps1" "Inveigh.ps1"


#Downloading nc64.exe
single_file_check_and_download_file "https://github.com/int0x33/nc.exe/raw/master/nc64.exe" "nc64.exe"


#Downloading nc.exe
single_file_check_and_download_file "https://github.com/int0x33/nc.exe/raw/master/nc.exe" "nc.exe"


#Downloading PlumHound.py
single_file_check_and_download_file "https://github.com/PlumHound/PlumHound/raw/master/PlumHound.py" "PlumHound.py"


#Downloading Linux Exploit Suggester
single_file_check_and_download_file "https://github.com/The-Z-Labs/linux-exploit-suggester/raw/master/linux-exploit-suggester.sh" "linux-exploit-suggester.sh"


#Downloading Linux PrivChecker
single_file_check_and_download_file "https://github.com/sleventyeleven/linuxprivchecker/raw/master/linuxprivchecker.py" "linuxprivchecker.py"


#Downloading LinEmnum.sh
single_file_check_and_download_file "https://github.com/rebootuser/LinEnum/raw/master/LinEnum.sh" "LinEnum.sh"


#Downloading Whisker.exe
single_file_check_and_download_file "https://github.com/Flangvik/SharpCollection/raw/master/NetFramework_4.7_Any/Whisker.exe" "Whisker.exe"


#Downloading SharpMapExec.exe
single_file_check_and_download_file "https://github.com/Flangvik/SharpCollection/raw/master/NetFramework_4.7_Any/SharpMapExec.exe" "SharpMapExec.exe"


#Downloading SharpChisel.exe
single_file_check_and_download_file "https://github.com/Flangvik/SharpCollection/raw/master/NetFramework_4.7_Any/SharpChisel.exe" "SharpChisel.exe"


#Downloading Seatbelt.exe
single_file_check_and_download_file "https://github.com/Flangvik/SharpCollection/raw/master/NetFramework_4.7_Any/Seatbelt.exe" "Seatbelt.exe"


#Downloading ADCSPwn.exe
single_file_check_and_download_file "https://github.com/Flangvik/SharpCollection/raw/master/NetFramework_4.7_Any/ADCSPwn.exe" "ADCSPwn.exe"


#Downloading BetterSafetyKatz.exe
single_file_check_and_download_file "https://github.com/Flangvik/SharpCollection/raw/master/NetFramework_4.7_Any/BetterSafetyKatz.exe" "BetterSafetyKatz.exe"


#Downloading PassTheCert.exe
single_file_check_and_download_file "https://github.com/Flangvik/SharpCollection/raw/master/NetFramework_4.7_Any/PassTheCert.exe" "PassTheCert.exe"


#Downloading SharPersist.exe
single_file_check_and_download_file "https://github.com/Flangvik/SharpCollection/raw/master/NetFramework_4.7_x64/SharPersist.exe" "SharPersist.exe"


#Downloading MailSniper.ps1
single_file_check_and_download_file "https://github.com/dafthack/MailSniper/raw/master/MailSniper.ps1" "MailSniper.ps1"


#Downloading ADSearch.exe
single_file_check_and_download_file "https://github.com/Flangvik/SharpCollection/raw/master/NetFramework_4.7_x64/ADSearch.exe" "ADSearch.exe"


#Downloading Invoke-DCOM.ps1
single_file_check_and_download_file "https://github.com/EmpireProject/Empire/raw/master/data/module_source/lateral_movement/Invoke-DCOM.ps1" "Invoke-DCOM.ps1"


#Downloading PowerUpSQL.ps1
single_file_check_and_download_file "https://github.com/NetSPI/PowerUpSQL/raw/master/PowerUpSQL.ps1" "PowerUpSQL.ps1"


#Downloading SharpSCCM.exe
single_file_check_and_download_file "https://github.com/Flangvik/SharpCollection/raw/master/NetFramework_4.7_x64/SharpSCCM.exe" "SharpSCCM.exe"


#Downloading LAPSToolkit.ps1
single_file_check_and_download_file "https://github.com/leoloobeek/LAPSToolkit/raw/master/LAPSToolkit.ps1" "LAPSToolkit.ps1"


#Downloading Certify.exe
single_file_check_and_download_file "https://github.com/Flangvik/SharpCollection/raw/master/NetFramework_4.5_Any/Certify.exe" "Certify.exe"


#Downloading Inveigh.exe
single_file_check_and_download_file "https://github.com/Flangvik/SharpCollection/raw/master/NetFramework_4.5_Any/Inveigh.exe" "Inveigh.exe"


#Downloading Invoke-RunasCs.ps1
single_file_check_and_download_file "https://github.com/antonioCoco/RunasCs/raw/refs/heads/master/Invoke-RunasCs.ps1" "Invoke-RunasCs.ps1"


#Downloading Snaffler.exe
single_file_check_and_download_file "https://github.com/Flangvik/SharpCollection/raw/master/NetFramework_4.7_Any/Snaffler.exe" "Snaffler.exe"



#####################################################################################################################
# GIT Download
#####################################################################################################################

#Downloading AutoRecon
git_download "https://github.com/Tib3rius/AutoRecon.git" "AutoRecon"

#Downloading PassTheCert
git_download "https://github.com/AlmondOffSec/PassTheCert.git" "PassTheCert"

#Downloading PetitPotam
git_download "https://github.com/topotam/PetitPotam.git" "PetitPotam"

#Downloading SprayingToolkit
git_download "https://github.com/byt3bl33d3r/SprayingToolkit.git" "SprayingToolkit"

#Downloading BloodHound.py for Community Edition Bloodhound (CE)
git_download "https://github.com/dirkjanm/BloodHound.py.git" "bloodhound.py"

#Downloading windapsearch (LDAP enumeration)
git_download "https://github.com/ropnop/windapsearch.git" "windapsearch"

#Downloading gMSADumper
git_download "https://github.com/micahvandeusen/gMSADumper.git" "gMSADumper"

#Downloading PKINITtools
git_download "https://github.com/dirkjanm/PKINITtools.git" "PKINITtools"


#####################################################################################################################
# ZIP folder Download
#####################################################################################################################

#Downloading Microsoft sysinternal PSTools
folder_zip_download "https://download.sysinternals.com/files/PSTools.zip" "PSTools"

    [[ "$DRY_RUN" -eq 1 ]] || perform_cleanup
    summary
}

###############################################################################
# Phase: download obfuscated payloads
###############################################################################
obfuscated_scripts() {
    choose_dir "${toolsdir:-/opt/tools}"

    if [[ "$DRY_RUN" -ne 1 ]]; then
        if [[ ! -d "$toolsdir" ]]; then
            mkdir -p "$toolsdir" >/dev/null 2>&1 || { fail_line "$toolsdir" "cannot create"; return 1; }
            info "Created directory: ${C_BOLD}${toolsdir}/obfuscated${C_RESET}"
        else
            info "Using directory: ${C_BOLD}${toolsdir}/obfuscated${C_RESET}"
        fi
    fi

    reset_stats
    section "Downloading obfuscated payloads$([[ "$DRY_RUN" -eq 1 ]] && echo ' (dry run)')"

# Downloading Certify.exe._obf.exe
download_obfuscated_scripts "https://raw.githubusercontent.com/Flangvik/ObfuscatedSharpCollection/main/NetFramework_4.7_Any/Certify.exe._obf.exe" "Certify.exe._obf.exe"

# Downloading Rubeus.exe._obf.exe
download_obfuscated_scripts "https://raw.githubusercontent.com/Flangvik/ObfuscatedSharpCollection/main/NetFramework_4.7_Any/Rubeus.exe._obf.exe" "Rubeus.exe._obf.exe"

# Downloading Seatbelt.exe._obf.exe
download_obfuscated_scripts "https://raw.githubusercontent.com/Flangvik/ObfuscatedSharpCollection/main/NetFramework_4.7_Any/Seatbelt.exe._obf.exe" "Seatbelt.exe._obf.exe"

# Downloading SharpEDRChecker.exe._obf.exe
download_obfuscated_scripts "https://raw.githubusercontent.com/Flangvik/ObfuscatedSharpCollection/main/NetFramework_4.7_Any/SharpEDRChecker.exe._obf.exe" "SharpEDRChecker.exe._obf.exe"

# Downloading SharpHound.exe._obf.exe
download_obfuscated_scripts "https://raw.githubusercontent.com/Flangvik/ObfuscatedSharpCollection/main/NetFramework_4.7_Any/SharpHound.exe._obf.exe" "SharpHound.exe._obf.exe"

# Downloading SharpSCCM.exe._obf.exe
download_obfuscated_scripts "https://raw.githubusercontent.com/Flangvik/ObfuscatedSharpCollection/main/NetFramework_4.7_Any/SharpSCCM.exe._obf.exe" "SharpSCCM.exe._obf.exe"

# Downloading SharpView.exe._obf.exe
download_obfuscated_scripts "https://raw.githubusercontent.com/Flangvik/ObfuscatedSharpCollection/main/NetFramework_4.7_Any/SharpView.exe._obf.exe" "SharpView.exe._obf.exe"

# Downloading Snaffler.exe._obf.exe
download_obfuscated_scripts "https://raw.githubusercontent.com/Flangvik/ObfuscatedSharpCollection/main/NetFramework_4.7_Any/Snaffler.exe._obf.exe" "Snaffler.exe._obf.exe"

# Downloading StickyNotesExtract.exe._obf.exe
download_obfuscated_scripts "https://raw.githubusercontent.com/Flangvik/ObfuscatedSharpCollection/main/NetFramework_4.7_Any/StickyNotesExtract.exe._obf.exe" "StickyNotesExtract.exe._obf.exe"

# Downloading Whisker.exe._obf.exe
download_obfuscated_scripts "https://raw.githubusercontent.com/Flangvik/ObfuscatedSharpCollection/main/NetFramework_4.7_Any/Whisker.exe._obf.exe" "Whisker.exe._obf.exe"

# Downloading winPEAS.exe._obf.exe
download_obfuscated_scripts "https://raw.githubusercontent.com/Flangvik/ObfuscatedSharpCollection/main/NetFramework_4.7_Any/winPEAS.exe._obf.exe" "winPEAS.exe._obf.exe"

# Downloading SharpWebServer.exe._obf.exe
download_obfuscated_scripts "https://raw.githubusercontent.com/Flangvik/ObfuscatedSharpCollection/main/NetFramework_4.7_Any/SharpWebServer.exe._obf.exe" "SharpWebServer.exe._obf.exe"

# Downloading SharpNoPSExec.exe._obf.exe
download_obfuscated_scripts "https://raw.githubusercontent.com/Flangvik/ObfuscatedSharpCollection/main/NetFramework_4.7_Any/SharpNoPSExec.exe._obf.exe" "SharpNoPSExec.exe._obf.exe"

# Downloading SharpMapExec.exe._obf.exe
download_obfuscated_scripts "https://raw.githubusercontent.com/Flangvik/ObfuscatedSharpCollection/main/NetFramework_4.7_Any/SharpMapExec.exe._obf.exe" "SharpMapExec.exe._obf.exe"

# Downloading SharpKatz.exe._obf.exe
download_obfuscated_scripts "https://raw.githubusercontent.com/Flangvik/ObfuscatedSharpCollection/main/NetFramework_4.7_Any/SharpKatz.exe._obf.exe" "SharpKatz.exe._obf.exe"

# Downloading ADCSPwn.exe._obf.exe
download_obfuscated_scripts "https://raw.githubusercontent.com/Flangvik/ObfuscatedSharpCollection/main/NetFramework_4.7_Any/ADCSPwn.exe._obf.exe" "ADCSPwn.exe._obf.exe"

# Downloading ADCollector.exe._obf.exe
download_obfuscated_scripts "https://raw.githubusercontent.com/Flangvik/ObfuscatedSharpCollection/main/NetFramework_4.7_Any/ADCollector.exe._obf.exe" "ADCollector.exe._obf.exe"

    summary
}

###############################################################################
# Phase: add custom shell functions to ~/.zshrc
###############################################################################
add_custom_functions() {
    toolsdir="${toolsdir:-/opt/tools}"

    if [[ "$DRY_RUN" -eq 1 ]]; then
        section "Adding custom shell functions (dry run)"
        dry_line "servtools"       "would add to ~/.zshrc"
        dry_line "extract_ports"   "would add to ~/.zshrc"
        dry_line "bloodhound-ce"   "would add to ~/.zshrc"
        dry_line "cat -> bat alias" "would add to shell rc"
        dry_line "rockyou.txt"     "would extract if present"
        return
    fi

    section "Adding custom shell functions"

    # ----- servtools: quick HTTP server from the tools directory -------------
    if grep -q 'servtools()' "$zshrc_file" 2>/dev/null; then
        skip_line "servtools" "already added"
    else
        {
            echo ""
            echo "# ---- SecTools additions ----"
            echo "# HTTP server that serves files from the tools directory."
            echo "# Usage: servtools <port> [--obf]"
            echo "servtools() {"
            echo '    GREEN="\e[32m"'
            echo '    BLUE="\e[34m"'
            echo '    NC="\e[0m"'
            echo "    PORT=\$1"
            echo "    if [[ \$2 == '--obf' ]]; then"
            echo '        DIR="'"${toolsdir}"'/obfuscated"'
            echo "    else"
            echo '        DIR="'"${toolsdir}"'"'
            echo "    fi"
            echo "    IP=\$(ip -4 addr show tun0 2>/dev/null | grep -oP \"(?<=inet ).*(?=/)\")"
            echo '    echo -e "${GREEN}Files in directory ${BLUE}[${DIR}]${NC}"'
            echo '    ls ${DIR}'
            echo '    echo -e "${GREEN}-------------------------------------------------------------------------${NC}"'
            echo "    echo -e \"[OK] Starting HTTP server from \${GREEN}[\$DIR]\${NC} on \$PORT\""
            echo "    echo -e \"[OK] Address: http://\$IP:\$PORT/\""
            echo "    python3 -m http.server \$PORT --directory \$DIR"
            echo "}"
        } >> "$zshrc_file" 2>/dev/null \
            && ok "servtools added. Reopen your terminal and run: ${C_BOLD}servtools <port> [--obf]${C_RESET}" \
            || fail_line "servtools" "cannot write ${zshrc_file}"
    fi

    # ----- extract_ports: comma-separated port list from tool output ---------
    if grep -q 'extract_ports()' "$zshrc_file" 2>/dev/null; then
        skip_line "extract_ports" "already added"
    else
        {
            echo ""
            echo "# Extract ports as a comma-separated list (e.g. from RustScan output)."
            echo "# Usage: extract_ports <file>"
            echo "extract_ports() {"
            echo '    if [[ -z "$1" ]]; then'
            echo '        echo "Usage: extract_ports <filename>"'
            echo '        return 1'
            echo '    fi'
            echo "    awk '{print \$1}' \"\$1\" | grep -o '^[0-9]*' | paste -sd,"
            echo "}"
        } >> "$zshrc_file" 2>/dev/null \
            && ok "extract_ports added. Reopen your terminal and run: ${C_BOLD}extract_ports <file>${C_RESET}" \
            || fail_line "extract_ports" "cannot write ${zshrc_file}"
    fi

    # ----- bloodhound-ce: spin BloodHound CE up/down without the compose line -
    if grep -q 'bloodhound-ce()' "$zshrc_file" 2>/dev/null; then
        skip_line "bloodhound-ce" "already added"
    else
        cat >> "$zshrc_file" 2>/dev/null <<'BHCE' || fail_line "bloodhound-ce" "cannot write ${zshrc_file}"

# Manage BloodHound Community Edition without the long docker compose command.
# Usage: bloodhound-ce [up|down|logs|pull|status]   (default: up)
bloodhound-ce() {
    local compose="/opt/bloodhoundCE/docker-compose.yml"
    if [[ ! -f "$compose" ]]; then
        echo "BloodHound CE not installed ($compose missing). Run sectools.sh --tools first."
        return 1
    fi
    local dc; if docker compose version >/dev/null 2>&1; then dc="docker compose"; else dc="docker-compose"; fi
    local sudo=""; docker info >/dev/null 2>&1 || sudo="sudo"
    case "${1:-up}" in
        up|start)
            echo "[*] Starting BloodHound CE ..."
            $sudo $dc -f "$compose" up -d || return 1
            echo "[+] BloodHound CE: http://localhost:8080  (login: admin)"
            echo "[*] First run only - reveal the initial password with:"
            echo "    bloodhound-ce logs | grep -i 'Initial Password'"
            ;;
        down|stop)   $sudo $dc -f "$compose" down ;;
        logs)        $sudo $dc -f "$compose" logs -f ;;
        pull|update) $sudo $dc -f "$compose" pull ;;
        status|ps)   $sudo $dc -f "$compose" ps ;;
        *)           echo "Usage: bloodhound-ce [up|down|logs|pull|status]" ;;
    esac
}
BHCE
        ok "bloodhound-ce added. Reopen your terminal and run: ${C_BOLD}bloodhound-ce${C_RESET}"
    fi
    chown_user "$zshrc_file"

    # ----- bat: alias cat to bat (batcat on Debian/Kali) in the user shells --
    local rc rc_files=("$zshrc_file")
    [[ -f "$bashrc_file" ]] && rc_files+=("$bashrc_file")
    for rc in "${rc_files[@]}"; do
        if grep -q 'SecTools: bat alias' "$rc" 2>/dev/null; then
            skip_line "cat->bat ($(basename "$rc"))" "already added"
            continue
        fi
        {
            echo ""
            echo "# SecTools: bat alias - use bat as a nicer cat when available"
            echo 'if command -v batcat >/dev/null 2>&1; then alias cat="batcat"'
            echo 'elif command -v bat >/dev/null 2>&1; then alias cat="bat"; fi'
        } >> "$rc" 2>/dev/null && chown_user "$rc" && ok "cat -> bat alias added to ${C_BOLD}$(basename "$rc")${C_RESET}"
    done

    # ----- rockyou wordlist: unzip the Kali-shipped archive if present -------
    local rockyou_gz="/usr/share/wordlists/rockyou.txt.gz"
    local rockyou_txt="/usr/share/wordlists/rockyou.txt"
    if [[ -f "$rockyou_txt" ]]; then
        skip_line "rockyou.txt" "already extracted"
    elif [[ -f "$rockyou_gz" ]]; then
        # SC2024: the log redirect is applied by our shell, not the sudo'd
        # gunzip; that is intended - $LOGFILE lives in the launch dir, not a
        # root-only path - so the redirect works whether or not we are root.
        # shellcheck disable=SC2024
        (sudo gunzip -f "$rockyou_gz" >>"$LOGFILE" 2>&1) & spinner "rockyou.txt" "extracting" "extracted"
    else
        skip_line "rockyou.txt" "not found"
    fi
}

###############################################################################
# Menu
###############################################################################
menu_choice() {
    printf '\n  %s%s%s %sWhat would you like to do?%s\n' "$C_CYAN" "$GLYPH_ARROW" "$C_RESET" "$C_BOLD" "$C_RESET"
    printf '    %s1%s  Install tools\n'              "$C_CYAN" "$C_RESET"
    printf '    %s2%s  Download scripts\n'           "$C_CYAN" "$C_RESET"
    printf '    %s3%s  Download obfuscated scripts\n' "$C_CYAN" "$C_RESET"
    printf '    %s4%s  Add custom shell functions\n' "$C_CYAN" "$C_RESET"
    printf '    %s5%s  All of the above\n'           "$C_CYAN" "$C_RESET"
    printf '    %s0%s  Exit\n'                       "$C_CYAN" "$C_RESET"
    printf '  %s%s%s\n' "$C_DIM" "Select one or more, e.g. 1 3 5 or 1,4" "$C_RESET"

    local choice
    read -r -p "$(printf '\n  %s%s%s  Enter choice(s) [0-5]: ' "$C_CYAN" "$GLYPH_INFO" "$C_RESET")" choice

    # Accept several selections at once (space- or comma-separated).
    local -a tokens picks=()
    read -ra tokens <<< "${choice//,/ }"

    local t
    for t in "${tokens[@]}"; do
        case "$t" in
            0) info "Exiting."; exit 0 ;;
            5) picks=(tools scripts obfuscated functions); break ;;
            1) picks+=(tools) ;;
            2) picks+=(scripts) ;;
            3) picks+=(obfuscated) ;;
            4) picks+=(functions) ;;
            *) warn "Ignoring invalid option: ${t}" ;;
        esac
    done

    if [[ ${#picks[@]} -eq 0 ]]; then
        warn "No valid option selected. Choose one or more numbers between 0 and 5."
        menu_choice
        return
    fi

    # De-duplicate while preserving the order given.
    local p seen=" " ordered=()
    for p in "${picks[@]}"; do
        [[ "$seen" == *" $p "* ]] && continue
        seen+="$p "
        ordered+=("$p")
    done

    for p in "${ordered[@]}"; do
        case "$p" in
            tools)      install_tools ;;
            scripts)    download_scripts ;;
            obfuscated) obfuscated_scripts ;;
            functions)  add_custom_functions ;;
        esac
    done
}

###############################################################################
# Usage / help
###############################################################################
disable_color() {
    USE_COLOR=0; SPIN_ANIMATE=0
    C_RESET=''; C_BOLD=''; C_DIM=''; C_RED=''; C_GREEN=''; C_YELLOW=''; C_CYAN=''; C_GREY=''
}

usage() {
    cat <<EOF

  ${C_BOLD}SecTools${C_RESET} ${C_DIM}v${SECTOOLS_VERSION}${C_RESET} - offensive tooling bootstrapper

  ${C_BOLD}USAGE${C_RESET}
    sudo ./sectools.sh [options]

    With no options an interactive menu is shown.

  ${C_BOLD}ACTIONS${C_RESET} (combine freely; they run in the order given)
    --tools           Install tools
    --scripts         Download scripts
    --obfuscated      Download obfuscated scripts
    --verify          Smoke-test the installed tools (also runs after --tools)
    --functions       Add custom shell functions to ~/.zshrc
    --all             All of the above

  ${C_BOLD}OPTIONS${C_RESET}
    --dir PATH        Download target (default /opt/tools); skips the prompt
    --only a,b,c      Tool phase: install only these tools
    --skip a,b,c      Tool phase: skip these tools
    --dry-run         Show what would happen; change nothing
    --list            List the tool inventory and exit
    --update          Run 'apt update' before the actions
    --upgrade         Run 'apt upgrade' before the actions
    -y, --yes         Non-interactive: assume defaults and run 'apt update'
    --no-color        Disable colours and the spinner animation
    -h, --help        Show this help and exit
    -V, --version     Show version and exit

  ${C_BOLD}EXIT STATUS${C_RESET}
    0 everything succeeded   1 something failed   2 bad usage

  ${C_BOLD}ENVIRONMENT${C_RESET}
    GITHUB_TOKEN      Raises GitHub's API rate limit
                      (sudo drops it: use sudo --preserve-env=GITHUB_TOKEN)

  ${C_BOLD}EXAMPLES${C_RESET}
    sudo ./sectools.sh --all -y
    sudo ./sectools.sh --tools --only netexec,impacket,bloodhound-CE
    sudo ./sectools.sh --tools --skip docker,docker-compose
    sudo ./sectools.sh --all --dry-run
    sudo ./sectools.sh --scripts --dir /opt/tools -y

EOF
}

# list_inventory - print the tool registry and exit (no network, no install)
list_inventory() {
    [[ ${#T_NAME[@]} -eq 0 ]] && define_tools
    printf '\n  %s%s%s %s%s%s\n' "$C_CYAN" "$GLYPH_ARROW" "$C_RESET" "$C_BOLD" "Tools (${#T_NAME[@]})" "$C_RESET"
    rule
    local i
    for i in "${!T_NAME[@]}"; do
        printf '    %s%s%s %s\n' "$C_CYAN" "$GLYPH_SKIP" "$C_RESET" "${T_NAME[i]}"
    done
    rule
    info "Filter with ${C_BOLD}--only${C_RESET} / ${C_BOLD}--skip${C_RESET}; preview with ${C_BOLD}--dry-run${C_RESET}."
    info "Scripts and obfuscated payloads are fetched by ${C_BOLD}--scripts${C_RESET} / ${C_BOLD}--obfuscated${C_RESET}."
    echo
}

###############################################################################
# Main
###############################################################################
main() {
    local actions=() do_list=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --tools)       actions+=(tools) ;;
            --scripts)     actions+=(scripts) ;;
            --obfuscated)  actions+=(obfuscated) ;;
            --verify)      actions+=(verify) ;;
            --functions)   actions+=(functions) ;;
            --all)         actions+=(tools scripts obfuscated functions) ;;
            --dir)         shift; PRESET_DIR="${1:-}"; [[ -z "$PRESET_DIR" ]] && { err "--dir requires a path"; exit 2; } ;;
            --dir=*)       PRESET_DIR="${1#*=}" ;;
            --only)        shift; ONLY_LIST="${1:-}"; [[ -z "$ONLY_LIST" ]] && { err "--only requires a comma-separated list"; exit 2; } ;;
            --only=*)      ONLY_LIST="${1#*=}" ;;
            --skip)        shift; SKIP_LIST="${1:-}"; [[ -z "$SKIP_LIST" ]] && { err "--skip requires a comma-separated list"; exit 2; } ;;
            --skip=*)      SKIP_LIST="${1#*=}" ;;
            --dry-run)     DRY_RUN=1 ;;
            --list)        do_list=1 ;;
            --update)      DO_UPDATE=1 ;;
            --upgrade)     DO_UPGRADE=1 ;;
            -y|--yes)      ASSUME_YES=1; DO_UPDATE=1 ;;
            --no-color)    disable_color ;;
            -h|--help)     usage; exit 0 ;;
            -V|--version)  echo "sectools ${SECTOOLS_VERSION}"; exit 0 ;;
            --)            shift; break ;;
            *)             err "Unknown option: $1"; usage; exit 2 ;;
        esac
        shift
    done

    if [[ "$do_list" -eq 1 ]]; then
        list_inventory
        exit 0
    fi

    local bad=0
    [[ -n "$ONLY_LIST" ]] && { validate_tool_filter "$ONLY_LIST" "--only" || bad=1; }
    [[ -n "$SKIP_LIST" ]] && { validate_tool_filter "$SKIP_LIST" "--skip" || bad=1; }
    [[ $bad -eq 0 ]] || exit 2

    print_banner

    # A dry run makes no changes, so it needs neither network nor privileges.
    # Prerequisites come first: the network check itself needs curl.
    if [[ "$DRY_RUN" -eq 1 ]]; then
        CACHE_DIR="$(mktemp -d)"
    else
        require_dependencies
        check_network || { err "No network connection. Exiting."; exit 1; }
    fi

    if [[ ${#actions[@]} -gt 0 ]]; then
        # Non-interactive run driven by flags.
        [[ "$DRY_RUN" -ne 1 && "$DO_UPDATE"  -eq 1 ]] && run_update
        [[ "$DRY_RUN" -ne 1 && "$DO_UPGRADE" -eq 1 ]] && run_upgrade
        local a
        for a in "${actions[@]}"; do
            case "$a" in
                tools)      install_tools ;;
                scripts)    download_scripts ;;
                obfuscated) obfuscated_scripts ;;
                functions)  add_custom_functions ;;
                verify)     verify_tools ;;
            esac
        done
    elif [[ ! -t 0 ]]; then
        err "No TTY for the interactive menu. Pass an action such as --all (see --help)."
        exit 2
    else
        ask_update
        ask_upgrade
        menu_choice
    fi

    if [[ ${#FAILED[@]} -gt 0 ]]; then
        printf '\n'
        err "${#FAILED[@]} failed: ${C_BOLD}${FAILED[*]}${C_RESET}"
        info "Details in ${C_BOLD}${LOGFILE}${C_RESET}"
        printf '\n'
        exit 1
    fi
    printf '\n  %s%s Done.%s\n\n' "$C_GREEN" "$GLYPH_OK" "$C_RESET"
}

# Run unless sourced (the tests source this file to exercise the helpers).
(return 0 2>/dev/null) || main "$@"
