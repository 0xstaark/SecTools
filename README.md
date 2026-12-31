<p align="center">
  <img src="assets/sectools.svg" alt="SecTools" width="660">
</p>

<p align="center">
  <img alt="Shell" src="https://img.shields.io/badge/shell-bash-121011?logo=gnubash&logoColor=white">
  <img alt="Platform" src="https://img.shields.io/badge/platform-Kali%20%7C%20Debian-1793d1">
  <img alt="License" src="https://img.shields.io/badge/license-MIT-green">
  <a href="https://github.com/0xstaark/SecTools/actions/workflows/shellcheck.yml"><img alt="ShellCheck" src="https://github.com/0xstaark/SecTools/actions/workflows/shellcheck.yml/badge.svg"></a>
</p>

<p align="center">
  A single script that bootstraps a pentest workstation &mdash; installs common
  offensive-security tools, fetches a curated set of scripts and binaries, and
  adds a few shell quality-of-life helpers.
</p>

---

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/0xstaark/SecTools/main/sectools.sh -o sectools.sh && chmod +x sectools.sh && sudo ./sectools.sh
```

This downloads the script to a file first so you can review it before running it
with root &mdash; recommended over piping straight into a shell. Prefer `wget`?

```bash
wget -q https://raw.githubusercontent.com/0xstaark/SecTools/main/sectools.sh
chmod +x sectools.sh && sudo ./sectools.sh
```

Requires a Debian-based distribution (built for **Kali**). `curl`, `wget`,
`unzip`, and `git` are pulled in automatically if missing.

## Usage

Run with no arguments for an interactive menu (which accepts several choices at
once, e.g. `1 3 5` or `1,4`), or drive it non-interactively with flags:

```bash
sudo ./sectools.sh --all -y                       # everything, unattended
sudo ./sectools.sh --tools --only netexec,impacket # a subset of tools
sudo ./sectools.sh --all --dry-run                 # preview, change nothing
sudo ./sectools.sh --list                          # list available tools
```

| Flag | Description |
| ---- | ----------- |
| `--tools` `--scripts` `--obfuscated` `--functions` | Run a phase (combine freely) |
| `--all` | Run every phase |
| `--dir PATH` | Download target (default `/opt/tools`) |
| `--only a,b` / `--skip a,b` | Install only / skip named tools |
| `--dry-run` | Show what would happen, change nothing |
| `--list` | Print the tool inventory and exit |
| `--update` / `--upgrade` | `apt update` / `apt upgrade` first |
| `-y, --yes` | Assume defaults (non-interactive) |
| `--no-color` | Plain output |
| `--verify` | Smoke-test the installed tools |
| `-h, --help` / `-V, --version` | Help / version |

### Reliability

- The exit status is `0` if everything succeeded, `1` if anything failed and `2`
  for bad usage, so unattended runs can depend on it.
- Downloads are validated before they replace anything, and checked against the
  publisher's SHA-256 where one is available.
- Installing a tool can never remove another package (`apt-get --no-remove`).
- `--verify` starts every tool to prove that it works; it also runs automatically
  after `--tools`.
- GitHub allows 60 anonymous API calls an hour; past that, the script reads the
  public release pages instead. Setting `GITHUB_TOKEN` raises the limit.
- In Docker, run with `--cap-add NET_ADMIN`: Kali's `nmap` cannot start without it
  and is otherwise reported as failed.

Output auto-adapts to the terminal (colour, Unicode, `NO_COLOR`), each phase
ends with an `ok / skipped / failed` summary, and failures are recorded in
`sectools.log` in the launch directory.

## What it sets up

<details>
<summary><b>Tools</b> (apt on Kali, with pip/gem/GitHub-release fallbacks)</summary>

seclists · rustscan · wfuzz · ffuf · gobuster · feroxbuster · certipy-ad ·
pypykatz · sublime-text · docker · docker-compose · bloodhound-CE · netexec ·
impacket · responder · mitm6 · evil-winrm · enum4linux-ng · ldapdomaindump ·
smbmap · pipx · fzf · bat · masscan · nuclei · httpx · subfinder · coercer ·
bloodyAD · ligolo-ng · katana · dnsx · naabu · nmap · amass · gowitness ·
sqlmap · hashcat · john · adidnsdump · pywhisker · terminator · tmux · jq ·
proxychains-ng · burpsuite-pro

BloodHound is installed as **Community Edition** (`bloodhound-CE`), which brings
its own neo4j in its Docker stack &mdash; no standalone neo4j is installed.

**Burp Suite Professional** (`burpsuite-pro`) always fetches the latest official
build from PortSwigger and installs it unattended to `/opt/BurpSuitePro`; re-running
the tools phase updates it. It is
the same installer as Community &mdash; it activates as Professional with **your
own licence key**, entered on first launch. No key or activation logic is stored
in this script.

`fzf` and `bat` are installed for the invoking user (not root); `bat` is aliased
to `cat` in `~/.zshrc` and `~/.bashrc`. The ProjectDiscovery tools (`nuclei`,
`httpx`, `subfinder`, `katana`, `dnsx`, `naabu`) are pulled from their latest
GitHub release into `/usr/local/bin`, which takes precedence over any lagging apt
build (left in place, since other packages may depend on it) &mdash; so re-running
the tools phase also updates them.

Python tools are installed with **pipx** into isolated virtualenvs (binaries on
`/usr/local/bin`) rather than `pip install --break-system-packages`. Fallbacks
for tools without an apt package use an **explicit official git URL** (e.g.
NetExec, enum4linux-ng) instead of a bare PyPI name, so a typosquatted package
cannot be installed as root.
</details>

<details>
<summary><b>Scripts &amp; binaries</b> (downloaded to your tools directory)</summary>

**Windows / AD:** SharpHound, Rubeus, Certify, Seatbelt, Whisker, SharpMapExec,
SharpChisel, ADCSPwn, BetterSafetyKatz, PassTheCert, SharPersist, ADSearch,
SharpSCCM, Snaffler, mimikatz, Inveigh, nc.exe / nc64.exe, RunasCs, Rubeus,
PowerView, PowerUp, PowerUpSQL, LAPSToolkit, MailSniper, Invoke-Mimikatz,
Invoke-DCOM, Invoke-RunasCs, powercat

**Linux / privesc:** linpeas, winPEAS (x64 / any), pspy32 / pspy64,
linux-exploit-suggester, linuxprivchecker, LinEnum, chisel, PlumHound

**Release / repo:** kerbrute, PSTools, AutoRecon, PetitPotam, PassTheCert,
SprayingToolkit, BloodHound.py, windapsearch, gMSADumper, PKINITtools

**Obfuscated builds** (`--obfuscated`): the Flangvik ObfuscatedSharpCollection
set, saved to an `obfuscated/` sub-folder.
</details>

<details>
<summary><b>Shell helpers</b> (added to <code>~/.zshrc</code>)</summary>

- `servtools <port> [--obf]` &mdash; HTTP server from the tools directory
- `extract_ports <file>` &mdash; comma-separated port list from tool output
- `bloodhound-ce [up|down|logs|pull|status]` &mdash; start/stop BloodHound CE
  without the full `docker compose` command (default `up` &rarr;
  http://localhost:8080)
- `cat` aliased to `bat`/`batcat` when installed
- `rockyou.txt.gz` unzipped in place if present
</details>

## Disclaimer

For authorised security testing, research, and educational use only. You are
responsible for complying with all applicable laws and for having explicit
permission to test any system. The authors accept no liability for misuse.

## License

Released under the [MIT License](LICENSE).

<p align="center"><sub>Created by <a href="https://github.com/0xstaark">0xstaark</a></sub></p>
