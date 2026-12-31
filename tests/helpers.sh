#!/usr/bin/env bash
# Failure-injection tests for sectools.sh helpers. No root and no internet
# needed: downloads come from a local web server.
#   ./tests/helpers.sh
set -u
repo="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
cd "$work" || exit 1
# shellcheck source=../sectools.sh disable=SC1091
source "$repo/sectools.sh"
# shellcheck disable=SC2034  # read by sectools.sh
DOWNLOAD_RETRIES=0
CACHE_DIR="$work/cache"; mkdir "$CACHE_DIR" srv
trap 'kill "$srv_pid" 2>/dev/null; rm -rf "$work"' EXIT

pass=0; failed=0
t() { # t <description> <expected 0|1> <command...>
    local desc="$1" want="$2" got=0; shift 2
    "$@" >out.log 2>&1 || got=1
    if [[ $got -eq $want ]]; then pass=$((pass + 1)); echo "ok    $desc"
    else failed=$((failed + 1)); echo "FAIL  $desc"; sed 's/^/      /' out.log; fi
}

echo 'good payload' > srv/good.ps1
echo '<!DOCTYPE html><html>nope</html>' > srv/page.sh
: > srv/empty.ps1
echo 'not a PE' > srv/fake.exe
echo 'not a zip' > srv/fake.zip
python3 -u -m http.server 0 --bind 127.0.0.1 --directory srv > http.log 2>&1 &
srv_pid=$!
for _ in {1..50}; do port="$(grep -oE 'port [0-9]+' http.log | grep -oE '[0-9]+')"; [[ -n "$port" ]] && break; sleep 0.1; done
u="http://127.0.0.1:$port"
sha="$(sha256sum srv/good.ps1 | cut -d' ' -f1)"

# --- downloads ---
t "fetch accepts a good file"            0 fetch "$u/good.ps1" a.ps1
t "fetch accepts a matching digest"      0 fetch "$u/good.ps1" a.ps1 "$sha"
echo keep > keep.ps1
t "fetch rejects a wrong digest"         1 fetch "$u/good.ps1" keep.ps1 "${sha/[0-9]/x}"
t "fetch rejects an HTML page"           1 fetch "$u/page.sh" keep.ps1
t "fetch rejects an empty file"          1 fetch "$u/empty.ps1" keep.ps1
t "fetch fails on 404"                   1 fetch "$u/missing" keep.ps1
t "failed fetches keep the old copy"     0 grep -qx keep keep.ps1
t "fetch rejects a bogus .exe"           1 fetch "$u/fake.exe" b.exe
t "fetch rejects a bogus .zip"           1 fetch "$u/fake.zip" b.zip
t "no partial files are left behind"     1 compgen -G '*.part.*'

# --- release asset selection (canned API reply) ---
cat > "$CACHE_DIR/o_r.json" <<'J'
{"tag_name":"v1.2.3","assets":[
 {"name":"SharpHound_v1.2.3+debug_windows_x86.zip","browser_download_url":"http://x/debug.zip","digest":"sha256:aa"},
 {"name":"SharpHound_v1.2.3_windows_x86.zip","browser_download_url":"http://x/rel.zip","digest":"sha256:bb"},
 {"name":"old","browser_download_url":"http://x/old","digest":null}]}
J
is() { [[ "$1" == "$2" ]] || { echo "got '$1', want '$2'"; return 1; }; }
t "release build is chosen over debug"   0 is "$(gh_asset o/r '^SharpHound_v[0-9.]+_windows_x86\.zip$')" "http://x/rel.zip bb"
t "asset without a digest is accepted"   0 is "$(gh_asset o/r '^old$')" "http://x/old "
t "missing asset is an error"            1 gh_asset o/r '^nope$'
web_fallback() ( # API refuses; the release page must yield the same answer
    curl() {
        case "$*" in
            *api.github.com*)    return 22 ;;
            *releases/latest*)   printf 'https://github.com/w/r/releases/tag/v2.0.1' ;;
            *expanded_assets*)   printf '<a href="/w/r/releases/download/v2.0.1/a%%2Bdebug.zip">\n<a href="/w/r/releases/download/v2.0.1/a.zip">sha256:%064d sha256:%064d' 7 7 ;;
        esac
    }
    is "$(gh_asset w/r '^a\.zip$')" "https://github.com/w/r/releases/download/v2.0.1/a.zip $(printf '%064d' 7)" &&
        is "$(_pd_latest_version w/r)" 2.0.1
)
t "rate-limited API falls back to web"   0 web_fallback
printf '#!/bin/sh\necho 1.2.2\n' > pdtool; chmod +x pdtool; PATH="$work:$PATH"
t "outdated binary is detected"          1 pd_is_latest pdtool o/r
sed -i s/1.2.2/1.2.3/ pdtool
t "current binary is detected"           0 pd_is_latest pdtool o/r

# --- smoke tests ---
printf '#!/bin/sh\necho v1; exit 1\n' > odd; printf '#!/bin/sh\necho "ModuleNotFoundError: x"; exit 0\n' > broken; chmod +x odd broken
t "runs tolerates an odd exit status"    0 runs odd --version
t "runs catches a broken install"        1 runs broken
t "runs catches a missing command"       1 runs no-such-command

# --- failures must reach the exit status ---
# shellcheck disable=SC2034  # read by sectools.sh
{ T_NAME=(); T_INST=(); T_CHK=(); T_SMOKE=(); }
tool good true true true
tool bad  true true false
verify_quietly() { verify_tools >/dev/null; [[ "${FAILED[*]}" == bad ]]; }
t "verify records exactly the bad tool"  0 verify_quietly
t "unknown --only name exits 2"          0 bash -c '"$1" --tools --only bloodhound --dry-run; [[ $? -eq 2 ]]' _ "$repo/sectools.sh"
t "unknown option exits 2"               0 bash -c '"$1" --nope; [[ $? -eq 2 ]]' _ "$repo/sectools.sh"
t "installs cannot remove packages"      0 grep -q -- '--no-remove install' "$repo/sectools.sh"

echo; echo "$pass passed, $failed failed"
[[ $failed -eq 0 ]]
