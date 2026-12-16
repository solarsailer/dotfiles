#!/usr/bin/env bash
# claude-sandbox — run Claude Code against a repo inside an OrbStack *isolated*
# machine with an *isolated network*: no access to your Mac's files (except the
# repo), your Mac or other machines; internet only.
#
# SECURITY LIMITS: what this does not protect against
#   - Login: your Claude login or token is readable by anything running in the
#     machine (including commands Claude runs) and could be sent out over the
#     internet. Prefer a token from `claude setup-token`; it's easy to revoke.
#   - Mounted repos: Claude can write to .git/config and .git/hooks, which run
#     on your Mac the next time you use git there. The script warns when they
#     change; review them, and review diffs before running the repo's code
#     (scripts, Makefiles, package.json) on your Mac.
#   - Network: the machine can't reach your Mac or other OrbStack machines, but
#     it has full internet access and can reach anything your Mac's network can,
#     such as VPN or company servers.
#   - Isolation: an isolated machine shares OrbStack's Linux kernel; it is not a
#     full VM. Fine for containing mistakes, not for running hostile code.
#   - Sudo: Claude has passwordless sudo inside the machine. The git push block
#     is a guard rail, not a lock (the machine has no git credentials anyway).
#   - Docker: Docker's engine can't start containers in an isolated machine (its
#     runtime needs a kernel feature the isolation blocks). Rootless Podman works,
#     with the usual docker commands; each sandbox's Claude is told how to set it
#     up, in a note the script keeps in /state/claude/CLAUDE.md.
#
# Usage:
#   claude-sandbox.sh [options] <repo-path-or-git-url> [-- <claude args>]
#   claude-sandbox.sh           (no arguments: list your sandboxes, pick one and
#                                start, continue or resume it, or open a shell)
#
# Each repo gets its own machine (claude-<repo>), reused on every run.
#
# HOW YOUR HISTORY AND LOGIN ARE KEPT
#
#   1. Conversations (history)
#      - Live inside the repo's machine, so -c / -r just work there.
#      - When a session ends, they are also copied to a backup on your Mac:
#        ~/.claude-sandbox/<machine>/state.tgz
#      - That backup is only used if the machine is recreated (e.g. --reset);
#        it is then restored automatically.
#      - Each repo's machine keeps its own conversations. Nothing is shared
#        between machines, and nothing goes back to Claude on your Mac.
#
#   2. Login
#      - Log in once, in any sandbox (run /login).
#      - When that session ends, the login is saved in your Mac's Keychain.
#      - Every sandbox, new or old, takes the login from the Keychain at start.
#      - Logins get refreshed now and then; the most recent one is always kept,
#        so a refresh in one sandbox reaches the others.
#      - Alternative: a long-lived token (claude setup-token, then --set-token).
#        Sturdier if you run several sandboxes at once; it takes precedence.
#
#   Secrets never appear on a command line, and the backup on your Mac contains
#   no login or token (those live only in the Keychain and in the machines).
#
# REPO AND GIT
#   local path (default)  mounted read/write at /work/<repo>: edits and commits
#                         land directly in your repo on the Mac
#   local path + --copy   copied into the machine (your files never exposed)
#   git URL               cloned inside the machine
#   Commits work (your git name/email is copied in). `git push` is blocked:
#   review and push from your Mac. After each session you are warned if
#   .git/config or .git/hooks changed, since those can run code on your Mac.
#
#   Fetch / pull from a private repo: --git-key gives that sandbox its own SSH
#   key, registered on the GitHub repo as a read-only deploy key. Fetch and pull
#   work; pushes are refused by GitHub itself. Your own keys never enter the
#   machine. With the GitHub CLI (gh) logged in on your Mac, registering is
#   automatic; otherwise the key is printed (and copied) for you to add under
#   the repo's Settings > Deploy keys, "Allow write access" unticked.
#   One key per sandbox, for its main repo. It's re-created and re-registered
#   automatically after --reset. --no-git-key removes it.
#
#   Extra projects, e.g. a second git repo, mounted read/write at /work/<name>.
#   Claude starts in the main repo and is given access to them (--add-dir);
#   the same git rules apply.
#     --with <path>       permanent: mounted now and on every later run
#     --with-temp <path>  this run only
#     --without <path|name>  stop mounting a permanent one
#   The permanent list is kept on the Mac in ~/.claude-sandbox/<machine>/with.
#   Changing what's mounted restarts the machine (so a --with-temp run restarts
#   it, and so does the next run without it).
#
# FEELS LIKE CLAUDE CODE ON YOUR MAC
#   - Paste images with Ctrl+V: while a session runs, images you copy on the Mac
#     (screenshots, images from a browser...) are passed into the machine. Only
#     images, only the latest one, only during the session; removed at the end.
#     Turn off with --no-clipboard. macOS may ask once to allow clipboard access.
#   - Drag and drop files from your repo or --with folders onto the terminal:
#     their Mac paths work inside the machine too.
#   - Copying out of Claude (e.g. /copy) uses your terminal's clipboard support
#     (OSC 52: Ghostty, iTerm2, kitty, WezTerm...).
#   - Your terminal's terminfo (e.g. Ghostty's xterm-ghostty) is copied into the
#     machine when it's missing, so colours, keys and the TUI work as on the Mac.
#   - Status line: the one from your Mac's Claude settings, copied on every
#     launch along with the files it uses from ~/.claude. It needs the folder to
#     be trusted (see TRUST PROMPT), and the tools it calls installed in the
#     machine (jq is).
#
# TRUST PROMPT
#   For every --with folder, on every launch (-c included), Claude asks:
#     "Adding a new directory ... Is this a directory you created or one you trust?"
#   Trust given there only lasts for that Claude process. Trusting /work once per
#   machine stops it for good: it covers everything mounted under /work, now and
#   later, and survives restarts, -c and --reset.
#
#     mac$     claude-sandbox.sh --shell <repo>
#     sandbox$ cd /work && claude      # choose "Yes, I trust this folder", then /exit
#     sandbox$ exit
#
#   Trust lets folders under /work configure Claude (hooks, CLAUDE.md, skills);
#   anything that runs is still contained by the machine.
#
# OPTIONS
#   Conversations
#   -c, --continue        continue the last conversation in this repo
#   -r, --resume          pick a past conversation
#       --import-sessions copy this repo's conversations from Claude on your Mac
#                         into the machine (one-way, best effort)
#       --no-backup       don't write the backup on your Mac
#
#   Login (work with or without a repo; without one, the script exits after)
#       --set-token       save a token from `claude setup-token` (hidden prompt)
#       --set-api-key     save an ANTHROPIC_API_KEY (hidden prompt)
#       --forget-token    remove token, API key and shared login from the Keychain
#                         (with a repo: also log out that machine)
#       --no-keychain     don't use the Keychain on this run
#   Precedence: CLAUDE_CODE_OAUTH_TOKEN / ANTHROPIC_API_KEY in your environment,
#   then the Keychain token/key, then the shared login.
#
#   Repo and machine
#   -n, --name NAME       machine name (default: claude-<repo>)
#   -d, --distro D        OrbStack distro, apt-based (default: debian:trixie,
#                         i.e. Debian 13); e.g. debian:bookworm, ubuntu
#       --copy            copy the repo instead of mounting it
#       --resync          with --copy: re-copy the repo (overwrites changes inside!)
#       --export DIR      copy /work/<repo> back to an empty DIR on the Mac, then exit
#       --with PATH       also mount PATH at /work/<name>, now and from now on
#       --with-temp PATH  same, for this run only
#       --without P|NAME  remove a permanent --with
#       --moved           the repo folder moved (e.g. into OneDrive): point its
#                         machine at the new location given as the repo. Keeps
#                         conversations and installed software. The folder must
#                         keep its name.
#       --reset           recreate the machine (conversations restored from backup)
#       --shell           open a shell in the repo instead of claude
#       --no-clipboard    don't pass images from the Mac clipboard (Ctrl+V)
#       --prune           find machines whose repo no longer exists on the Mac and
#                         offer to delete them (asks for each; no repo needed)
#
#   Permissions and access
#       --yolo            run claude with --dangerously-skip-permissions
#       --allow-push      don't block `git push` (still needs credentials)
#       --ssh-agent       forward your SSH agent (for private git@ clones)
#       --git-key         read-only deploy key so this sandbox can fetch/pull
#       --no-git-key      remove that key (from GitHub too, with gh)
#       --allow-machines  allow reaching other machines and your Mac's IPs
#       --tldr            show the main examples
#   -h, --help
#
# Inside the machine: /state/claude (Claude's config and history),
# /state/bash_history (shell history), /state/env (token/key, mode 600).
# Compatible with macOS's stock bash 3.2.

set -euo pipefail
# Never stop silently: report where an unexpected failure happened.
trap 'printf "\033[31merror:\033[0m unexpected failure at line %s (exit %s)\n" "$LINENO" "$?" >&2' ERR

die()  { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }
info() { printf '\033[36m==>\033[0m %s\n' "$*" >&2; }
# Colours, only on a terminal and unless NO_COLOR is set (https://no-color.org)
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_B=$'\033[1m' C_D=$'\033[2m' C_R=$'\033[0m'
  C_HEAD=$'\033[1;35m' C_CMD=$'\033[1;32m' C_FLAG=$'\033[33m' C_NOTE=$'\033[36m'
  C_WARN=$'\033[1;31m'
else
  C_B="" C_D="" C_R="" C_HEAD="" C_CMD="" C_FLAG="" C_NOTE="" C_WARN=""
fi

usage() {
  sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//' | sed -E \
    -e "s/^(SECURITY LIMITS)(.*)/${C_WARN}\1${C_R}${C_B}\2${C_R}/" \
    -e "s/^([A-Z][A-Z ]{3,}[A-Z])\$/${C_HEAD}\1${C_R}/" \
    -e "s/^(Usage:|Inside the machine:)/${C_HEAD}\1${C_R}/" \
    -e "s/^(  )([A-Z][a-z][A-Za-z ]*)\$/\1${C_B}\2${C_R}/" \
    -e "s/^(  *)(-[a-z], )?(--[a-z-]+)/\1${C_FLAG}\2\3${C_R}/" \
    -e "s/^(  - )([A-Z][A-Za-z ]+:)/\1${C_B}\2${C_R}/" \
    -e "/^ +(mac|sandbox)\\$ /!s/(claude-sandbox\.sh)/${C_CMD}\1${C_R}/g" \
    -e "s/^( +)((mac|sandbox)\\$ +)([^#]*)(#.*)?\$/\1${C_NOTE}\2${C_R}${C_CMD}\4${C_R}${C_D}\5${C_R}/"
  exit "${1:-0}"
}

tldr() {
  local me; me="$(basename "$0")"
  h()  { printf '\n%s%s%s\n' "$C_HEAD" "$1" "$C_R"; }
  # Colour a command line: program name green, options yellow.
  paint() {
    printf '%s' "$1" | sed -E \
      -e "s/(^| )(-[A-Za-z]|--[a-z-]+)( |\$)/\1${C_FLAG}\2${C_R}\3/g" \
      -e "s/(^| )(-[A-Za-z]|--[a-z-]+)( |\$)/\1${C_FLAG}\2${C_R}\3/g" \
      -e "s/^([a-z][a-z.-]*|\/[a-z]+)/${C_CMD}\1${C_R}/"
  }
  ex() { printf '  %s%s%s\n    %s\n' "$C_D" "$1" "$C_R" "$(paint "$2")"; }

  printf '%s%s%s — main examples (full help: %s --help)\n' "$C_CMD" "$me" "$C_R" "$me"

  h "Start and continue"
  ex "list your sandboxes, pick one, then start / continue / resume" "$me"
  ex "start Claude in the repo (mounted)"   "$me ~/code/myapp"
  ex "continue the last conversation"       "$me -c ~/code/myapp"
  ex "pick a past conversation"             "$me -r ~/code/myapp"
  ex "no permission prompts"                "$me --yolo ~/code/myapp"
  ex "pass arguments to claude"             "$me ~/code/myapp -- -p \"run the tests\""
  ex "let this sandbox fetch/pull a private repo (read-only key)" "$me --git-key ~/code/myapp"
  ex "paste images with Ctrl+V as usual; to turn that off"  "$me --no-clipboard ~/code/myapp"

  h "Login (once, shared by all sandboxes)"
  ex "simplest: log in inside any sandbox; saved to the Keychain when the session ends" \
     "/login"
  ex "or save a long-lived token from 'claude setup-token'" "$me --set-token"
  ex "remove the saved login and token"     "$me --forget-token"

  h "More projects"
  ex "also mount lib, now and on every later run" "$me --with ~/code/lib ~/code/myapp"
  ex "also mount tmp, this run only"        "$me --with-temp ~/code/tmp ~/code/myapp"
  ex "stop mounting lib"                    "$me --without lib ~/code/myapp"
  ex "stop the 'Adding a new directory' prompt: trust /work once per machine" \
     "$me --shell ~/code/myapp"
  printf '    %ssandbox$%s %scd /work && claude%s  %s# choose "Yes, I trust this folder", then /exit%s\n' \
     "$C_NOTE" "$C_R" "$C_CMD" "$C_R" "$C_D" "$C_R"

  h "Other ways to get the repo in"
  ex "copy instead of mount"                "$me --copy ~/code/myapp"
  ex "clone inside the machine"             "$me https://github.com/org/repo.git"

  h "Maintenance"
  ex "bash in the machine, in the repo"     "$me --shell ~/code/myapp"
  ex "the repo folder moved: point its machine at the new location" "$me --moved ~/new/place/myapp"
  ex "recreate the machine (history and login kept)" "$me --reset ~/code/myapp"
  ex "clean up machines whose repo was deleted or moved" "$me --prune"
  ex "remove a repo's machine for good"     "orb delete claude-myapp"

  printf '\n%sGit:%s commit inside the sandbox, review and push from your Mac.\n' "$C_B" "$C_R"
  exit 0
}

# ---------- args ----------
ORIG_ARGC=$#
NAME="" DISTRO="debian:trixie" MOUNT=true RESYNC=false EXPORT_DIR="" SSH_AGENT=false
MOVED=false
ISOLATE_NET=true YOLO=false SHELL_ONLY=false RESET=false REPO=""
CONTINUE=false RESUME=false IMPORT_SESSIONS=false BACKUP=true
SET_TOKEN=false SET_API_KEY=false FORGET_TOKEN=false USE_KEYCHAIN=true PRUNE=false
CLIPBOARD=true
ALLOW_PUSH=false MOUNT_EXPLICIT=false GIT_KEY=false NO_GIT_KEY=false
WITH_ADD=() WITH_TEMP=() WITH_DROP=()
CLAUDE_ARGS=()

while [ $# -gt 0 ]; do
  case "$1" in
    -n|--name)         NAME="${2:?}"; shift 2 ;;
    -d|--distro)       DISTRO="${2:?}"; shift 2 ;;
    -c|--continue)     CONTINUE=true; shift ;;
    -r|--resume)       RESUME=true; shift ;;
    --import-sessions) IMPORT_SESSIONS=true; shift ;;
    --no-backup)       BACKUP=false; shift ;;
    --set-token)       SET_TOKEN=true; shift ;;
    --set-api-key)     SET_API_KEY=true; shift ;;
    --forget-token)    FORGET_TOKEN=true; shift ;;
    --no-keychain)     USE_KEYCHAIN=false; shift ;;
    --mount)           MOUNT=true; MOUNT_EXPLICIT=true; shift ;;   # default; kept for compatibility
    --copy)            MOUNT=false; shift ;;
    --allow-push)      ALLOW_PUSH=true; shift ;;
    --git-key)         GIT_KEY=true; shift ;;
    --no-git-key)      NO_GIT_KEY=true; shift ;;
    --with)            WITH_ADD+=("${2:?--with needs a path}"); shift 2 ;;
    --with-temp)       WITH_TEMP+=("${2:?--with-temp needs a path}"); shift 2 ;;
    --without)         WITH_DROP+=("${2:?--without needs a path or name}"); shift 2 ;;
    --resync)          RESYNC=true; shift ;;
    --export)          EXPORT_DIR="${2:?}"; shift 2 ;;
    --ssh-agent)       SSH_AGENT=true; shift ;;
    --allow-machines)  ISOLATE_NET=false; shift ;;
    --yolo)            YOLO=true; shift ;;
    --shell)           SHELL_ONLY=true; shift ;;
    --reset)           RESET=true; shift ;;
    --moved)           MOVED=true; shift ;;
    -h|--help)         usage 0 ;;
    --tldr)            tldr ;;
    --prune)           PRUNE=true; shift ;;
    --no-clipboard)    CLIPBOARD=false; shift ;;
    --)                shift; CLAUDE_ARGS=("$@"); break ;;
    -*)                die "unknown option: $1" ;;
    *)                 [ -z "$REPO" ] || die "only one repo allowed"; REPO="$1"; shift ;;
  esac
done
$CONTINUE && $RESUME && die "use either --continue or --resume, not both"

# ---------- Keychain credential store ----------
KC_SERVICE="claude-sandbox"
have_keychain() { command -v security >/dev/null 2>&1; }
kc_get() { have_keychain && security find-generic-password -s "$KC_SERVICE" -a "$1" -w 2>/dev/null; }
kc_set() {
  have_keychain || die "macOS 'security' tool not found"
  [ -t 0 ] || die "--set-token/--set-api-key need an interactive terminal"
  info "Paste your $1 when asked for the password (input is hidden, asked twice)."
  # -w as the LAST option makes `security` prompt for the secret itself,
  # so it is never passed as an argument (invisible to ps and shell history).
  security add-generic-password -U -s "$KC_SERVICE" -a "$1" \
    -l "claude-sandbox $1" -j "Used by claude-sandbox.sh" -w
  local v; v="$(kc_get "$1")" || die "could not read $1 back from the Keychain"
  case "$v" in
    *[[:space:]]*) die "stored value contains whitespace; run the command again" ;;
    sk-ant-*) info "$1 stored in Keychain (service '$KC_SERVICE')" ;;
    *) echo "warning: value doesn't start with sk-ant-; double-check it" >&2 ;;
  esac
}
KC_LOGIN="claude-login"   # Keychain item holding the base64 of .credentials.json
# Store a value read from stdin. `security -i` takes its commands on stdin, so the
# secret never becomes a process argument. Values here are base64 (no spaces).
kc_put_stdin() {
  local v; v="$(cat)"
  printf 'add-generic-password -U -s %s -a %s -l claude-sandbox-%s -w %s\n' \
    "$KC_SERVICE" "$1" "$1" "$v" | security -i >/dev/null 2>&1 || true
  [ "$(kc_get "$1")" = "$v" ]
}
share_login() { $USE_KEYCHAIN && have_keychain; }

# Keychain -> machine, if the Keychain copy is newer (or the machine has none).
sync_login_in() {
  share_login || return 0
  local kc; kc="$(kc_get "$KC_LOGIN" || true)"
  [ -n "$kc" ] || return 0
  if [ "$(printf '%s' "$kc" | in_vm claude-sandbox-cred put-if-newer)" = updated ]; then
    info "Using your shared Claude login from the Keychain"
  fi
}

# Machine -> Keychain, if the machine's login is newer (first /login, or a refresh).
sync_login_out() {
  share_login && vm_exists || return 0
  local cur kc ce ke
  cur="$(in_vm claude-sandbox-cred get 2>/dev/null || true)"
  [ -n "$cur" ] || return 0
  kc="$(kc_get "$KC_LOGIN" || true)"
  [ "$cur" = "$kc" ] && return 0
  ce="$(printf '%s' "$cur" | in_vm claude-sandbox-cred exp)"
  ke=0; [ -n "$kc" ] && ke="$(printf '%s' "$kc" | in_vm claude-sandbox-cred exp)"
  if [ "${ce:-0}" -gt "${ke:-0}" ]; then
    if printf '%s' "$cur" | kc_put_stdin "$KC_LOGIN"; then
      info "Saved your Claude login to the Keychain (shared with other sandboxes)"
    else
      echo "warning: could not save login to the Keychain; it stays in this machine only" >&2
    fi
  fi
}

kc_forget() {
  have_keychain || die "macOS 'security' tool not found"
  local a
  for a in CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_API_KEY "$KC_LOGIN"; do
    security delete-generic-password -s "$KC_SERVICE" -a "$a" >/dev/null 2>&1 \
      && info "Removed $a from Keychain"
  done
  return 0
}

if $SET_TOKEN; then
  echo "Tip: create a long-lived token with 'claude setup-token' on your Mac first." >&2
  kc_set CLAUDE_CODE_OAUTH_TOKEN
fi
$SET_API_KEY  && kc_set ANTHROPIC_API_KEY
$FORGET_TOKEN && kc_forget
# ---------- prune: machines whose repo is gone ----------
# Each machine's repo source is recorded on the Mac in ~/.claude-sandbox/<machine>/mode
# ("mount:<path>", "copy:<path>" or "clone:<url>"). Machines from older versions
# of this script have no record yet; their mode is read from inside the machine.
ask() { local a; read -r -p "$1 [y/N] " a </dev/tty || return 1; case "$a" in y|Y|yes) return 0 ;; esac; return 1; }
prune() {
  command -v orb >/dev/null 2>&1 || die "OrbStack CLI 'orb' not found"
  local base="$HOME/.claude-sandbox" interactive=false found=false
  [ -t 0 ] && interactive=true
  local name state mode kind src wd machines=" " handled=" "
  while read -r name state _; do
    [ -n "$name" ] && [ "$name" != NAME ] || continue
    machines="$machines$name "
    mode=""
    [ -f "$base/$name/mode" ] && mode="$(cat "$base/$name/mode")"
    if [ -z "$mode" ]; then
      case "$name" in claude-*) ;; *) continue ;; esac   # not ours
      mode="$(orb -m "$name" bash -c 'cat ~/.claude-sandbox.mode 2>/dev/null' </dev/null || true)"
      [ "$state" = stopped ] && orb stop "$name" </dev/null >/dev/null 2>&1
      [ -n "$mode" ] || continue
      mkdir -p "$base/$name" && chmod 700 "$base/$name" && printf '%s\n' "$mode" > "$base/$name/mode"
    fi
    kind="${mode%%:*}" src="${mode#*:}"
    case "$kind" in mount|copy) ;; *) continue ;; esac     # clones have no local repo
    [ -e "$src" ] && continue
    found=true
    printf '\n\033[1m%s\033[0m: repo %s no longer exists\n' "$name" "$src"
    if [ "$kind" = copy ]; then
      wd="/work/$(basename "$src" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-\n' '-')"
      echo "  This machine holds a *copy* of the repo: unsaved work in it is lost on delete."
      echo "  To save it first: orb -m $name bash -c 'tar -C $wd -czf - .' > $name-work.tgz"
    fi
    $interactive || continue
    if ask "  Delete machine $name?"; then
      orb delete -f "$name" </dev/null && info "Deleted $name"
      machines="${machines/ $name / }"; handled="$handled$name "
      if [ -d "$base/$name" ] && ask "  Also delete its saved history and backup ($base/$name)?"; then
        rm -rf "$base/$name" && info "Deleted $base/$name"
      fi
    fi
  done < <(orb list 2>/dev/null)

  # Saved state left behind by machines that no longer exist
  local d n
  for d in "$base"/*/; do
    [ -d "$d" ] || continue
    n="$(basename "$d")"
    case "$machines$handled" in *" $n "*) continue ;; esac
    found=true
    printf '\n\033[1m%s\033[0m: machine no longer exists; saved history remains in %s (%s)\n' \
      "$n" "$d" "$(du -sh "$d" 2>/dev/null | cut -f1)"
    echo "  (restored automatically if you run that repo again)"
    $interactive && ask "  Delete it?" && rm -rf "$d" && info "Deleted $d"
  done

  $found || info "Nothing to prune: every machine's repo still exists."
  $interactive || ! $found || echo "Run in a terminal to be asked about deleting." >&2
  exit 0
}
$PRUNE && prune

# ---------- dashboard: no arguments -> list sandboxes, pick one ----------
file_mtime() {   # GNU stat first: BSD-style `stat -f` means something else on Linux
  local t; t="$(stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null)"
  case "$t" in ''|*[!0-9]*) echo 0 ;; *) echo "$t" ;; esac
}
rel_time() {
  local s=$(( $(date +%s) - $1 ))
  if   [ "$1" -eq 0 ];    then echo "never"
  elif [ $s -lt 60 ];     then echo "just now"
  elif [ $s -lt 3600 ];   then echo "$((s/60))m ago"
  elif [ $s -lt 86400 ];  then echo "$((s/3600))h ago"
  else                         echo "$((s/86400))d ago"; fi
}
short_path() {
  local p="${1/#$HOME/~}"
  [ ${#p} -gt 70 ] && p="…${p: -69}"
  printf '%s' "$p"
}
default_name_for() {   # same rule as the main code: claude-<sanitized basename>
  local b; b="$(basename "$1" .git)"
  printf 'claude-%s' "$(printf '%s' "$b" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-\n' '-')"
}
dashboard() {
  local base="$HOME/.claude-sandbox" me; me="$(basename "$0")"
  local states=""
  command -v orb >/dev/null 2>&1 && \
    states=" $(orb list 2>/dev/null | awk '$1!="NAME"{printf "%s=%s ", $1, $2}' || true)"

  # Known sandboxes, most recently used first
  local d n m f rows=""
  for d in "$base"/*/; do
    [ -f "$d/mode" ] || continue
    n="$(basename "$d")"; m=0
    for f in "$d/state.tgz" "$d/mode"; do [ -f "$f" ] && { m="$(file_mtime "$f")"; break; }; done
    rows="$rows$m $n
"
  done
  if [ -z "$rows" ]; then
    info "No sandboxes yet."
    echo "Start one with: $me <repo>    (examples: $me --tldr)"
    exit 0
  fi

  local NAMES=() i=0 mode kind src st conv ok extras flags line size
  printf '%sYour sandboxes%s\n' "$C_HEAD" "$C_R"
  while read -r m n; do
    [ -n "$n" ] || continue
    d="$base/$n"; i=$((i+1)); NAMES+=("$n")
    mode="$(cat "$d/mode")"; kind="${mode%%:*}"; src="${mode#*:}"
    st="$(printf '%s' "$states" | tr ' ' '\n' | sed -n "s/^$n=//p")"
    case "$st" in
      running) st="${C_CMD}● running${C_R}" ;;
      "")      st="${C_WARN}✗ machine deleted${C_R} ${C_D}(recreated from backup on start)${C_R}" ;;
      *)       st="${C_D}○ $st${C_R}" ;;
    esac
    printf '\n %s%2d)%s %s%s%s  %s  %slast used %s%s\n' \
      "$C_B" "$i" "$C_R" "$C_B" "${n#claude-}" "$C_R" "$st" "$C_D" "$(rel_time "$m")" "$C_R"

    ok=""
    case "$kind" in
      mount|copy) [ -e "$src" ] || ok="  ${C_WARN}✗ repo not found (see --prune)${C_R}"
                  src="$(short_path "$src")" ;;
    esac
    case "$kind" in mount) kind="mounted" ;; copy) kind="copied" ;; clone) kind="cloned" ;; esac
    printf '     %s  %s(%s)%s%s\n' "$src" "$C_D" "$kind" "$C_R" "$ok"

    line=""
    if [ -s "$d/with" ]; then
      extras=""
      while IFS= read -r f; do
        [ -n "$f" ] || continue
        if [ -d "$f" ]; then extras="$extras, $(basename "$f")"
        else extras="$extras, $(basename "$f") ${C_WARN}(missing)${C_R}"; fi
      done < "$d/with"
      line="+ ${extras#, }"
    fi
    if [ -f "$d/state.tgz" ]; then
      conv="$(tar -tzf "$d/state.tgz" 2>/dev/null | grep -cE '^\./claude/projects/[^/]+/[^/]+\.jsonl$' || true)"
      size="$(du -h "$d/state.tgz" 2>/dev/null | cut -f1 | tr -d ' ')"
      line="${line:+$line · }$conv conversation$([ "$conv" = 1 ] || echo s) · backup $size"
    fi
    flags="$(cat "$d/flags" 2>/dev/null || true)"
    [ -n "$flags" ] && line="${line:+$line · }${C_FLAG}$flags${C_R}"
    [ -f "$d/git-key" ] && line="${line:+$line · }fetch key"
    [ -n "$line" ] && printf '     %s%s%s\n' "$C_D" "$line" "$C_R"
  done <<EOF
$(printf '%s' "$rows" | sort -rn)
EOF

  # Machines from older versions of the script have no record on the Mac yet
  local legacy=0
  for f in $states; do
    n="${f%%=*}"
    case "$n" in claude-*) [ -f "$base/$n/mode" ] || legacy=$((legacy+1)) ;; esac
  done
  [ $legacy -gt 0 ] && printf '\n%s%d older machine(s) not listed; they appear after their next run (or %s --prune).%s\n' \
    "$C_D" "$legacy" "$me" "$C_R"

  [ -t 0 ] || exit 0
  echo
  local sel act
  read -r -p "Select a sandbox [1-$i], or q to quit: " sel </dev/tty || exit 0
  case "$sel" in q|Q|"") exit 0 ;; esac
  case "$sel" in *[!0-9]*) die "not a number: $sel" ;; esac
  [ "$sel" -ge 1 ] && [ "$sel" -le "$i" ] || die "no sandbox $sel"
  n="${NAMES[$((sel-1))]}"; d="$base/$n"
  mode="$(cat "$d/mode")"; kind="${mode%%:*}"; src="${mode#*:}"
  case "$kind" in mount|copy) [ -e "$src" ] || die "repo $src no longer exists (clean up with --prune)" ;; esac

  read -r -p "[c]ontinue last conversation, [r]esume one, [n]ew, [s]hell? [c] " act </dev/tty || exit 0
  local args=()
  case "$act" in
    ""|c|C) args+=(--continue) ;;
    r|R)    args+=(--resume) ;;
    n|N)    ;;
    s|S)    args+=(--shell) ;;
    *)      die "unknown choice: $act" ;;
  esac
  [ "$kind" = copy ] && args+=(--copy)
  [ "$n" = "$(default_name_for "$src")" ] || args+=(--name "$n")
  flags="$(cat "$d/flags" 2>/dev/null || true)"
  for f in $flags; do args+=("$f"); done
  args+=("$src")
  info "Running: $me ${args[*]}"
  exec "$0" "${args[@]}"
}
[ "$ORIG_ARGC" -eq 0 ] && dashboard

if [ -z "$REPO" ]; then
  if $SET_TOKEN || $SET_API_KEY || $FORGET_TOKEN; then exit 0; fi
  usage 1
fi

# ---------- preflight ----------
command -v orb >/dev/null 2>&1 || die "OrbStack CLI 'orb' not found (install OrbStack)"
orb create --help 2>&1 | grep -q -- '--isolated' \
  || die "your OrbStack has no isolated machines; update OrbStack"

# ---------- resolve repo ----------
if [ -d "$REPO" ]; then
  SRC="$(cd "$REPO" && pwd -P)"
  REPO_NAME="$(basename "$SRC")"
  if $MOUNT; then MODE="mount:$SRC"; else MODE="copy:$SRC"; fi
elif printf '%s' "$REPO" | grep -Eq '^(https?://|ssh://|git@)|\.git$'; then
  $MOUNT_EXPLICIT && die "--mount only works with a local path"
  $MOVED && die "--moved only works with a local path"
  MOUNT=false
  $IMPORT_SESSIONS && die "--import-sessions only works with a local path"
  SRC="$REPO"
  REPO_NAME="$(basename "$REPO" .git)"
  MODE="clone:$SRC"
else
  die "'$REPO' is neither a directory nor a git URL"
fi

REPO_NAME="$(printf '%s' "$REPO_NAME" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-\n' '-')"
[ -n "$NAME" ] || NAME="claude-$REPO_NAME"
WORKDIR="/work/$REPO_NAME"
Q_WORKDIR="$(printf '%q' "$WORKDIR")"

# ---------- mounts: main repo (unless --copy/clone) + --with extras ----------
bad_mount_path() { case "$1" in *,*|*:*) return 0 ;; esac; return 1; }
PRIMARY_SPEC=""
if $MOUNT; then
  bad_mount_path "$SRC" && die "can't mount a path containing ',' or ':' ($SRC); use --copy"
  PRIMARY_SPEC="$SRC:$WORKDIR"
fi
abs_dir() { [ -d "$1" ] && (cd "$1" && pwd -P); }

# Permanent extras: one absolute path per line in ~/.claude-sandbox/<machine>/with
WITH_FILE="$HOME/.claude-sandbox/$NAME/with"
PERM=()
if [ -f "$WITH_FILE" ]; then
  while IFS= read -r l; do [ -n "$l" ] && PERM+=("$l"); done < "$WITH_FILE"
fi
PERM_CHANGED=false ADDED=()
for e in ${WITH_DROP[@]+"${WITH_DROP[@]}"}; do
  t="$(abs_dir "$e" || printf '%s' "$e")"
  KEEP=() hit=false
  for p in ${PERM[@]+"${PERM[@]}"}; do
    if [ "$p" = "$t" ] || [ "$(basename "$p")" = "$e" ]; then hit=true; else KEEP+=("$p"); fi
  done
  $hit || die "--without: '$e' is not in the permanent list (see $WITH_FILE)"
  PERM=(${KEEP[@]+"${KEEP[@]}"}); PERM_CHANGED=true
  info "No longer mounting $e permanently"
done
for e in ${WITH_ADD[@]+"${WITH_ADD[@]}"}; do
  t="$(abs_dir "$e")" || die "--with: '$e' is not a directory"
  dup=false
  for p in ${PERM[@]+"${PERM[@]}"}; do [ "$p" = "$t" ] && dup=true; done
  $dup || { PERM+=("$t"); PERM_CHANGED=true; ADDED+=("$t"); }
done

# This run's extras = permanent (skipping missing folders) + temporary
ALL_EXTRA=() ALL_KIND=()
for p in ${PERM[@]+"${PERM[@]}"}; do
  if [ -d "$p" ]; then ALL_EXTRA+=("$p"); ALL_KIND+=(permanent)
  else echo "warning: permanent mount $p no longer exists; skipped (remove with --without)" >&2; fi
done
for e in ${WITH_TEMP[@]+"${WITH_TEMP[@]}"}; do
  [ -d "$e" ] || die "--with-temp: '$e' is not a directory"
  ALL_EXTRA+=("$e"); ALL_KIND+=("this run only")
done

EXTRA_SRCS=() EXTRA_DSTS=() EXTRA_DESC=""
k=0
while [ $k -lt ${#ALL_EXTRA[@]} ]; do
  e="${ALL_EXTRA[$k]}" kind="${ALL_KIND[$k]}"; k=$((k+1))
  s="$(abs_dir "$e")"
  dup=false
  for x in ${EXTRA_SRCS[@]+"${EXTRA_SRCS[@]}"}; do [ "$x" = "$s" ] && dup=true; done
  $dup && continue
  bad_mount_path "$s" && die "--with: path can't contain ',' or ':' ($s)"
  [ "$s" = "${SRC:-}" ] && die "--with: '$s' is already the main repo"
  n="$(basename "$s" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-\n' '-')"
  d="/work/$n"
  [ "$d" = "$WORKDIR" ] && die "--with: '$s' would collide with the main repo at $d"
  for x in ${EXTRA_DSTS[@]+"${EXTRA_DSTS[@]}"}; do
    [ "$x" = "$d" ] && die "--with: two folders would both mount at $d"
  done
  EXTRA_SRCS+=("$s"); EXTRA_DSTS+=("$d")
  EXTRA_DESC="$EXTRA_DESC
  $d  <- $s ($kind)"
done
# Save the permanent list only once everything above checked out.
if $PERM_CHANGED; then
  mkdir -p "$(dirname "$WITH_FILE")"; chmod 700 "$(dirname "$WITH_FILE")"
  : > "$WITH_FILE"
  for p in ${PERM[@]+"${PERM[@]}"}; do printf '%s\n' "$p" >> "$WITH_FILE"; done
  for p in ${ADDED[@]+"${ADDED[@]}"}; do info "Mounting $p permanently"; done
fi
WANT_MOUNTS="$PRIMARY_SPEC"
i=0
while [ $i -lt ${#EXTRA_SRCS[@]} ]; do
  WANT_MOUNTS="${WANT_MOUNTS:+$WANT_MOUNTS,}${EXTRA_SRCS[$i]}:${EXTRA_DSTS[$i]}"
  i=$((i+1))
done

HOST_STATE_DIR="$HOME/.claude-sandbox/$NAME"
BACKUP_FILE="$HOST_STATE_DIR/state.tgz"

in_vm()      { orb -m "$NAME" "$@"; }
in_vm_root() { orb -m "$NAME" -u root "$@"; }
vm_exists()  { orb list 2>/dev/null | awk '{print $1}' | grep -x "$NAME" >/dev/null; }  # no -q: avoids SIGPIPE + pipefail

# Claude Code names a project's session folder after its path, with every
# non-alphanumeric character replaced by '-'.
project_key() { printf '%s' "$1" | sed 's/[^A-Za-z0-9]/-/g'; }

backup_state() {
  sync_login_out
  $BACKUP || return 0
  vm_exists || return 0
  local excl="--exclude=./env --exclude=./ssh/deploy_key --exclude=./ssh/deploy_key.pub"
  share_login && excl="$excl --exclude=./claude/.credentials.json"
  mkdir -p "$HOST_STATE_DIR"; chmod 700 "$HOST_STATE_DIR"
  local tmp="$BACKUP_FILE.tmp"
  ( umask 077
    if in_vm bash -c "tar -C /state $excl -czf - ." > "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
      [ -f "$BACKUP_FILE" ] && mv -f "$BACKUP_FILE" "$BACKUP_FILE.prev"
      mv -f "$tmp" "$BACKUP_FILE"
      info "State backed up to $BACKUP_FILE"
    else
      rm -f "$tmp"; echo "warning: state backup failed" >&2
    fi )
}

# ---------- export mode ----------
if [ -n "$EXPORT_DIR" ]; then
  vm_exists || die "machine '$NAME' does not exist"
  if [ -d "$EXPORT_DIR" ] && [ -n "$(ls -A "$EXPORT_DIR")" ]; then
    die "export target '$EXPORT_DIR' is not empty"
  fi
  mkdir -p "$EXPORT_DIR"
  info "Exporting $NAME:$WORKDIR -> $EXPORT_DIR"
  in_vm bash -c "tar -C $Q_WORKDIR -czf - ." | tar -C "$EXPORT_DIR" -xzf -
  info "Done."
  exit 0
fi

# ---------- create / reuse machine ----------
if $RESET && vm_exists; then
  backup_state            # never lose history on reset
  info "Deleting machine $NAME"
  orb delete -f "$NAME"
fi

FRESH=false
if vm_exists; then
  info "Reusing machine $NAME"
  PREV_MODE="$(in_vm bash -c 'cat ~/.claude-sandbox.mode 2>/dev/null' || true)"
  if [ -n "$PREV_MODE" ] && [ "$PREV_MODE" != "$MODE" ] \
     && $MOVED && [ "${PREV_MODE%%:*}" = "${MODE%%:*}" ]; then
    # Same kind of repo (mount/copy), new location: just update the record.
    # The mount itself is switched below, like any change of mounts.
    info "Repo moved: ${PREV_MODE#*:}"
    info "        -> ${MODE#*:}"
    PREV_MODE="$MODE"
  fi
  if [ -n "$PREV_MODE" ] && [ "$PREV_MODE" != "$MODE" ]; then
    if [ "${PREV_MODE%%:*}" = "${MODE%%:*}" ] && [ "${PREV_MODE%%:*}" != clone ]; then
      die "machine '$NAME' was set up for ${PREV_MODE#*:}
       If the repo moved to $SRC, update the machine with:
         $(basename "$0") --moved $(printf '%q' "$SRC")
       (keeps conversations and installed software)."
    fi
    case "$PREV_MODE" in
      copy:*) die "machine '$NAME' holds a *copy* of the repo, not a mount.
       Keep using it with --copy, or save its work first:
         $0 --copy --export <empty-dir> $REPO
       then switch to mounting with --reset (login and history are kept)." ;;
      *) die "machine was created for '$PREV_MODE', now asked for '$MODE' (use --reset or --name)" ;;
    esac
  fi
else
  FRESH=true
  CREATE_ARGS=(--isolated)
  $ISOLATE_NET && CREATE_ARGS+=(--isolate-network)
  $SSH_AGENT   && CREATE_ARGS+=(--forward-ssh-agent)
  $MOUNT       && CREATE_ARGS+=(--mount "$SRC:$WORKDIR")
  info "Creating isolated machine $NAME ($DISTRO): orb create ${CREATE_ARGS[*]}"
  orb create "${CREATE_ARGS[@]}" "$DISTRO" "$NAME" \
    || die "could not create '$DISTRO' machine (update OrbStack if it doesn't know this version)"
  info "Created: $(in_vm sh -c '. /etc/os-release; echo "$PRETTY_NAME"')"
fi

# Apply --with mounts. What's mounted now is remembered on the Mac, so the
# machine is only restarted when the set of mounts actually changes.
MOUNTS_FILE="$HOST_STATE_DIR/mounts"
if $FRESH; then HAVE_MOUNTS="$PRIMARY_SPEC"
else HAVE_MOUNTS="$(cat "$MOUNTS_FILE" 2>/dev/null || printf '%s' "$PRIMARY_SPEC")"; fi
$MOVED && ! $FRESH && HAVE_MOUNTS="(moved)"     # always re-apply mounts after a move
if [ "$WANT_MOUNTS" != "$HAVE_MOUNTS" ]; then
  $FRESH || info "Mounts changed; restarting $NAME (ends any other session running in it)"
  orb config set "machine.$NAME.mounts" "$WANT_MOUNTS" >/dev/null \
    || die "could not update mounts (does your OrbStack support 'orb config set machine.*.mounts'?)"
  orb stop "$NAME" >/dev/null 2>&1 || true
  orb start "$NAME" >/dev/null
fi
mkdir -p "$HOST_STATE_DIR"; chmod 700 "$HOST_STATE_DIR"
printf '%s' "$WANT_MOUNTS" > "$MOUNTS_FILE"
i=0
while [ $i -lt ${#EXTRA_DSTS[@]} ]; do
  in_vm test -d "${EXTRA_DSTS[$i]}" || die "mount of ${EXTRA_SRCS[$i]} at ${EXTRA_DSTS[$i]} is missing"
  i=$((i+1))
done

[ -n "$EXTRA_DESC" ] && info "Extra mounts:$EXTRA_DESC"
VM_USER="$(in_vm whoami)"

# ---------- provision packages + Claude Code (once) ----------
if ! in_vm bash -c 'test -f ~/.claude-sandbox.provisioned' 2>/dev/null; then
  info "Installing base packages"
  in_vm_root bash -c '
    set -e
    command -v apt-get >/dev/null || { echo "only apt-based distros are supported" >&2; exit 1; }
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq git curl ca-certificates ripgrep build-essential perl rsync jq gh >/dev/null'

  info "Installing Claude Code (native installer)"
  in_vm bash -c '
    set -e
    curl -fsSL https://claude.ai/install.sh | bash
    grep -q "\.local/bin" ~/.profile 2>/dev/null \
      || echo '\''export PATH="$HOME/.local/bin:$PATH"'\'' >> ~/.profile
    touch ~/.claude-sandbox.provisioned'
fi

# Packages added to the defaults after a machine was created: install if missing.
in_vm_root bash -c '
  missing=""
  for p in rsync jq gh; do command -v "$p" >/dev/null || missing="$missing $p"; done
  [ -z "$missing" ] && exit 0
  echo "==> Installing$missing" >&2
  export DEBIAN_FRONTEND=noninteractive
  apt-get install -y -qq $missing >/dev/null 2>&1 \
    || { apt-get update -qq && apt-get install -y -qq $missing >/dev/null; }' \
  || echo "note: couldn't install a default package; the session still starts" >&2

# ---------- persistent state layout (every run; idempotent) ----------
in_vm_root bash -c "
  set -e
  mkdir -p /work /state/claude
  touch /state/bash_history
  chown $VM_USER:$VM_USER /work
  chown -R $VM_USER:$VM_USER /state
  chmod 700 /state
  rm -f /etc/profile.d/claude-sandbox   # misnamed copy from an earlier version: never loaded
  cat > /etc/profile.d/claude-sandbox.sh <<'EOF'
export CLAUDE_CONFIG_DIR=/state/claude
export HISTFILE=/state/bash_history HISTSIZE=100000 HISTFILESIZE=100000 HISTCONTROL=ignoredups
if [ -n \"\$BASH_VERSION\" ]; then
  shopt -s histappend
  PROMPT_COMMAND=\"history -a\${PROMPT_COMMAND:+; \$PROMPT_COMMAND}\"
fi
[ -f /state/env ] && . /state/env
EOF"

# Restore state from the Mac into a freshly created machine
if $FRESH && [ -s "$BACKUP_FILE" ]; then
  info "Restoring history and Claude session from $BACKUP_FILE"
  in_vm bash -c 'tar -xzf - -C /state' < "$BACKUP_FILE"
fi

# Claude's config lives in /state/claude (CLAUDE_CONFIG_DIR). Anything Claude
# wrote to ~/.claude while that variable wasn't set (older versions of this
# script, or a shell that didn't load it) is merged in without losing anything,
# then ~/.claude points to /state/claude so both paths are the same folder.
in_vm bash -c '
  s=/state/claude
  expiry() { tr -d "\n" < "$1" | sed -n "s/.*\"expiresAt\"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p"; }
  if [ -d ~/.claude ] && [ ! -L ~/.claude ]; then
    if [ -n "$(ls -A ~/.claude)" ]; then
      h=~/.claude
      # Login: keep whichever expires last.
      if [ -s "$h/.credentials.json" ] && { [ ! -s "$s/.credentials.json" ] ||
           [ "$(expiry "$h/.credentials.json")" -gt "$(expiry "$s/.credentials.json")" ] 2>/dev/null; }; then
        cp -a "$h/.credentials.json" "$s/.credentials.json"
      fi
      # Settings: both kept; values already in /state win.
      if [ -s "$h/settings.json" ] && [ -s "$s/settings.json" ]; then
        jq -s ".[0] * .[1]" "$h/settings.json" "$s/settings.json" > "$s/settings.json.tmp" 2>/dev/null \
          && mv -f "$s/settings.json.tmp" "$s/settings.json"
      fi
      # Instructions: your own text stays above the managed note.
      if [ -s "$h/CLAUDE.md" ] && ! grep -q "claude-sandbox: begin" "$h/CLAUDE.md"; then
        if [ -s "$s/CLAUDE.md" ]; then
          { cat "$h/CLAUDE.md"; echo; cat "$s/CLAUDE.md"; } > "$s/CLAUDE.md.tmp" && mv -f "$s/CLAUDE.md.tmp" "$s/CLAUDE.md"
        else cp -a "$h/CLAUDE.md" "$s/CLAUDE.md"; fi
      fi
      # Prompt history: add the lines missing from /state.
      if [ -s "$h/history.jsonl" ] && [ -s "$s/history.jsonl" ]; then
        grep -vxFf "$s/history.jsonl" "$h/history.jsonl" >> "$s/history.jsonl" || true
      fi
      # Everything else (conversations...): copied, nothing overwritten.
      cp -a --update=none "$h/." "$s/" 2>/dev/null || cp -an "$h/." "$s/" 2>/dev/null
      echo "==> Moved Claude data from ~/.claude into /state/claude" >&2
    fi
    mv ~/.claude ~/.claude.moved-"$(date +%Y%m%d-%H%M%S)"
  fi
  [ -e ~/.claude ] || ln -s "$s" ~/.claude
  if [ -f ~/.claude.json ] && [ ! -L ~/.claude.json ]; then
    { [ ! -e "$s/.claude.json" ] || [ ~/.claude.json -nt "$s/.claude.json" ]; } \
      && cp -a ~/.claude.json "$s/.claude.json"
    mv ~/.claude.json ~/.claude.json.moved
  fi
  if [ -f ~/.claude-sandbox.env ]; then mv ~/.claude-sandbox.env /state/env; chmod 600 /state/env; fi
  if [ -s ~/.bash_history ] && [ ! -s /state/bash_history ]; then cp ~/.bash_history /state/bash_history; fi
  true'

printf '%s\n' "$MODE" | in_vm bash -c 'cat > ~/.claude-sandbox.mode'
mkdir -p "$HOST_STATE_DIR"; chmod 700 "$HOST_STATE_DIR"
printf '%s\n' "$MODE" > "$HOST_STATE_DIR/mode"     # lets --prune check without starting machines

# ---------- login-sharing helper (sent over stdin; secrets only on stdin/stdout) ----------
in_vm_root bash -c 'cat > /usr/local/bin/claude-sandbox-cred && chmod 755 /usr/local/bin/claude-sandbox-cred' <<'HELPER'
#!/bin/bash
# claude-sandbox-cred: move Claude's login file in/out as base64 on stdin/stdout
f=/state/claude/.credentials.json
expiry() { tr -d '\n' | sed -n 's/.*"expiresAt"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p'; }
case "$1" in
  get) [ -s "$f" ] && base64 -w0 < "$f" ;;
  exp) base64 -d | expiry ;;
  put-if-newer)
    new="$(base64 -d)" || exit 1
    ne="$(printf '%s' "$new" | expiry)"; oe=0
    [ -s "$f" ] && oe="$(expiry < "$f")"
    if [ "${ne:-0}" -gt "${oe:-0}" ]; then
      ( umask 077; printf '%s' "$new" > "$f.tmp" ) && mv -f "$f.tmp" "$f" && echo updated
    fi ;;
  *) exit 2 ;;
esac
HELPER

# ---------- Mac-like UX inside the machine ----------
# 1. A read-only `xclip` that answers Claude Code's Ctrl+V image requests from the
#    image the Mac side pushes into ~/.cache/claude-sandbox/clipboard.png.
#    Claude Code asks `xclip -selection clipboard -o -t TARGETS`, then `-t image/png`.
in_vm_root bash -c 'cat > /usr/local/bin/xclip && chmod 755 /usr/local/bin/xclip' <<'XCLIP'
#!/bin/bash
# claude-sandbox: read-only xclip serving images copied on the Mac (see claude-sandbox.sh)
img="$HOME/.cache/claude-sandbox/clipboard.png"
out=false target=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o|-out)                 out=true ;;
    -t|-target)              target="${2:-}"; shift ;;
    -selection|-sel|-d|-display) shift ;;
  esac
  shift
done
$out && [ -s "$img" ] || exit 1
case "$target" in
  TARGETS)   printf 'TARGETS\nimage/png\n' ;;
  image/png) cat "$img" ;;
  *)         exit 1 ;;
esac
XCLIP
# 2. Make the Mac paths of mounted folders resolve in the machine, so files
#    dragged onto the terminal (which types their Mac path) can be read.
{
  $MOUNT && printf '%s\t%s\n' "$SRC" "$WORKDIR"
  i=0
  while [ $i -lt ${#EXTRA_SRCS[@]} ]; do
    printf '%s\t%s\n' "${EXTRA_SRCS[$i]}" "${EXTRA_DSTS[$i]}"; i=$((i+1))
  done
  true
} | in_vm_root bash -c '
  while IFS="	" read -r mac dst; do
    [ -n "$mac" ] || continue
    case "$mac" in /work|/work/*) continue ;; esac
    if [ -L "$mac" ] || [ ! -e "$mac" ]; then
      mkdir -p "$(dirname "$mac")" && ln -sfn "$dst" "$mac"
    fi
  done'

# 3. Your terminal's terminfo entry (Ghostty: xterm-ghostty, kitty: xterm-kitty...)
#    is usually unknown to Debian, which breaks the TUI ("unknown terminal type").
#    Copy it from the Mac when the machine lacks it; checked on every run.
if [ -n "${TERM:-}" ] && command -v infocmp >/dev/null 2>&1 \
   && ! in_vm env TERM="$TERM" infocmp "$TERM" </dev/null >/dev/null 2>&1; then
  if infocmp -x "$TERM" 2>/dev/null | in_vm_root tic -x - >/dev/null 2>&1; then
    info "Installed terminfo for $TERM in the machine"
  else
    echo "note: couldn't install terminfo for $TERM; if the display looks wrong, run with TERM=xterm-256color" >&2
  fi
fi

# 4. Notes for Claude about this sandbox, in its user-level CLAUDE.md (kept in
#    /state, so it survives --reset). Only the block between the markers is
#    managed; anything else in that file is left alone. Rewritten on every run.
in_vm bash -c '
  f=/state/claude/CLAUDE.md; note="$(cat)"
  touch "$f"
  perl -0777 -i -pe "s/\n*<!-- claude-sandbox: begin.*?<!-- claude-sandbox: end -->\n*/\n/s; s/\A\n+//" "$f"
  { [ -s "$f" ] && printf "\n"; printf "%s\n" "$note"; } >> "$f"' <<'NOTE'
<!-- claude-sandbox: begin (managed by claude-sandbox.sh; edits inside this block are overwritten) -->
## Sandbox notes

You are running in an OrbStack isolated Linux machine (Debian) that the user set
up as a disposable sandbox for the projects mounted under /work. It is cut off
from the user's Mac and their other files, and you have passwordless sudo.

- Setting up the environment is expected here, without asking first: install
  the system packages (apt), language runtimes, tools and dependencies the
  project needs to build, run or test, including those its README or docs ask
  for. If a package isn't in Debian, use the project's documented method or the
  tool's official installer. Mention what you installed in your reply.
- Still ask before anything that sends the user's code, data or credentials to
  a third-party service, or that changes .git/config or .git/hooks (they run
  on the user's Mac).
- Containers: Docker's engine (docker.io) cannot start containers here, because
  its runtime (runc) needs a kernel feature the isolation blocks. Do not install
  docker.io. Use rootless Podman, which provides the usual docker commands:

      sudo apt-get install -y podman podman-docker podman-compose
      sudo touch /etc/containers/nodocker
      echo 'unqualified-search-registries = ["docker.io"]' \
        | sudo tee /etc/containers/registries.conf.d/docker-hub.conf

  Then run `docker ...` and `docker compose ...` as usual, without sudo.
- Containers can't publish ports below 1024; use 8080 rather than 80, for example.
- Tools that talk to the Docker API directly (Testcontainers, Docker SDKs) need
  Podman's socket: `systemctl --user enable --now podman.socket`, then
  `export DOCKER_HOST=unix://$XDG_RUNTIME_DIR/podman/podman.sock`.
<!-- claude-sandbox: end -->
NOTE

# 5. Claude's status line, copied from your Mac's Claude settings on every
#    launch, whatever its kind. Files it uses from your Mac's Claude folder
#    (e.g. ~/.claude/statusline.sh) are copied to /state/claude and its paths
#    rewritten. Only the statusLine block leaves the Mac, never the rest of your
#    settings. A status line you set inside a sandbox yourself is left alone.
MAC_CFG="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
MAC_CFG="${MAC_CFG%/}"
mac_settings_get() {   # $1 = jq path (.statusLine, .statusLine.command), $2 = plutil keypath
  local f="$MAC_CFG/settings.json"
  [ -s "$f" ] || return 0
  if command -v jq >/dev/null 2>&1; then
    jq -c "$1 // empty" "$f" 2>/dev/null | sed -n '1p' || true
  elif command -v plutil >/dev/null 2>&1; then
    plutil -extract "$2" json -o - "$f" 2>/dev/null || true
  fi
}
SL_JSON="$(mac_settings_get .statusLine statusLine)"
if [ -n "$SL_JSON" ]; then
  SL_CMD="$(printf '%s' "$SL_JSON" | in_vm jq -r '.command // empty' 2>/dev/null || true)"
  SL_MAP=()        # pairs: text in the command -> path in the machine
  SL_COPY=()       # items to copy, relative to the Mac's Claude folder
  set -f
  for tok in $SL_CMD; do
    tok="${tok#[\"\']}"; tok="${tok%[\"\']}"
    case "$tok" in
      "~/"*)       p="$HOME/${tok#\~/}" ;;
      '$HOME/'*)   p="$HOME/${tok#\$HOME/}" ;;
      '${HOME}/'*) p="$HOME/${tok#\$\{HOME\}/}" ;;
      /*)          p="$tok" ;;
      *)           continue ;;
    esac
    [ -e "$p" ] || continue
    case "$p" in
      "$MAC_CFG"/*)
        rel="${p#"$MAC_CFG"/}"
        top="${rel%%/*}"     # a script in a subfolder brings its whole folder
        SL_COPY+=("$top"); SL_MAP+=("$tok" "/state/claude/$rel") ;;
      *) echo "note: your status line uses $p, outside $MAC_CFG; it isn't copied into the sandbox" >&2 ;;
    esac
  done
  set +f
  if [ ${#SL_COPY[@]} -gt 0 ]; then
    # -h: copy what symlinks point to (e.g. a status line kept in a dotfiles repo)
    COPYFILE_DISABLE=1 tar -h -C "$MAC_CFG" -cf - "${SL_COPY[@]}" 2>/dev/null \
      | in_vm tar -xf - -C /state/claude 2>/dev/null \
      || echo "note: couldn't copy your status line files into the sandbox" >&2
  fi
  printf '%s' "$SL_JSON" | in_vm bash -c '
    f=/state/claude/settings.json; last=/state/claude/.statusline-from-mac
    new="$(jq -c . 2>/dev/null)" || exit 0
    while [ $# -ge 2 ]; do
      new="$(printf "%s" "$new" | jq -c --arg a "$1" --arg b "$2" \
        "if .command then .command |= (split(\$a) | join(\$b)) else . end")"; shift 2
    done
    [ -s "$f" ] || echo "{}" > "$f"
    cur="$(jq -c ".statusLine // empty" "$f" 2>/dev/null)" || exit 0
    prev="$(cat "$last" 2>/dev/null)"
    old_default="{\"type\":\"command\",\"command\":\"/state/claude/statusline.sh\"}"
    # Ours to update: none yet, the one we copied last time, or the old default.
    if [ -z "$cur" ] || [ "$cur" = "$prev" ] || [ "$cur" = "$old_default" ]; then
      if [ "$cur" != "$new" ]; then
        jq --argjson s "$new" ".statusLine = \$s" "$f" > "$f.tmp" && mv -f "$f.tmp" "$f"
      fi
      printf "%s" "$new" > "$last"
    fi' _ ${SL_MAP[@]+"${SL_MAP[@]}"} \
    || echo "note: couldn't set up the status line" >&2
fi

# ---------- git: block push, trust the mounted repo, copy identity ----------
# The wrapper is sent over stdin, so no quoting gymnastics.
in_vm_root bash -c 'cat > /usr/local/bin/git && chmod 755 /usr/local/bin/git' <<'WRAPPER'
#!/bin/bash
# claude-sandbox: refuse `git push` unless CLAUDE_SANDBOX_ALLOW_PUSH=1
args=("$@"); i=0
while [ $i -lt ${#args[@]} ]; do
  case "${args[$i]}" in
    -C|-c|--git-dir|--work-tree|--namespace|--exec-path|--config-env) i=$((i+2)) ;;
    -*) i=$((i+1)) ;;
    push)
      if [ "${CLAUDE_SANDBOX_ALLOW_PUSH:-0}" != 1 ]; then
        echo "git push is disabled in this sandbox: commit here, review and push from your Mac." >&2
        exit 1
      fi
      break ;;
    *) break ;;
  esac
done
exec /usr/bin/git "$@"
WRAPPER
# Mounted files can be owned by a different uid than the machine user.
in_vm /usr/bin/git config --global --replace-all safe.directory '*'
GIT_NAME="$(git config --global --get user.name 2>/dev/null || true)"
GIT_EMAIL="$(git config --global --get user.email 2>/dev/null || true)"
[ -n "$GIT_NAME" ]  && in_vm /usr/bin/git config --global user.name "$GIT_NAME"
[ -n "$GIT_EMAIL" ] && in_vm /usr/bin/git config --global user.email "$GIT_EMAIL"

# ---------- read-only git key (--git-key): fetch/pull without your own keys ----------
# A per-sandbox SSH key, registered on the GitHub repo as a read-only deploy key.
# The private key stays in the machine (/state/ssh) and is left out of the Mac
# backup; the Mac only remembers that this sandbox uses one, so after --reset a
# new key is created and registered in place of the old one.
GITKEY_MARK="$HOST_STATE_DIR/git-key"
KEY_TITLE="claude-sandbox $NAME (read-only)"
gh_slug() {   # owner/repo from a github.com remote URL, or nothing
  printf '%s\n' "${1%/}" \
    | sed -nE 's#^(git@github\.com:|ssh://git@github\.com/|https://github\.com/)([^/]+/[^/]+)$#\2#p' \
    | sed -E 's#(\.git)?/?$##'
}
have_gh() { command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; }
gh_remove_key() {   # remove keys with our title from the repo
  local id
  for id in $(gh repo deploy-key list --repo "$1" --json id,title \
                --jq ".[] | select(.title==\"$KEY_TITLE\") | .id" 2>/dev/null); do
    gh repo deploy-key delete "$id" --repo "$1" >/dev/null 2>&1 || true
  done
}
REMOTE_URL=""
case "$MODE" in
  clone:*) REMOTE_URL="$SRC" ;;
  *)       REMOTE_URL="$(git -C "$SRC" remote get-url origin 2>/dev/null || true)" ;;
esac
SLUG="$(gh_slug "$REMOTE_URL")"
[ -n "$SLUG" ] || SLUG="$(cat "$GITKEY_MARK" 2>/dev/null || true)"

if $NO_GIT_KEY; then
  if [ -f "$GITKEY_MARK" ] || $GIT_KEY; then
    if [ -n "$SLUG" ] && have_gh; then
      gh_remove_key "$SLUG"; info "Removed the deploy key from github.com/$SLUG"
    elif [ -n "$SLUG" ]; then
      echo "Remove \"$KEY_TITLE\" at https://github.com/$SLUG/settings/keys" >&2
    fi
  fi
  in_vm bash -c 'rm -f /state/ssh/deploy_key /state/ssh/deploy_key.pub
                 git config --global --unset core.sshCommand; true'
  [ -n "$SLUG" ] && in_vm /usr/bin/git config --global --unset "url.git@github.com:$SLUG.insteadOf" 2>/dev/null
  rm -f "$GITKEY_MARK"; GIT_KEY=false
  info "This sandbox can no longer fetch with its own key."
fi

if $GIT_KEY || [ -f "$GITKEY_MARK" ]; then
  [ -n "$REMOTE_URL" ] || echo "note: no 'origin' remote found; the key is created, register it yourself" >&2
  in_vm_root bash -c 'command -v ssh-keygen >/dev/null || {
    export DEBIAN_FRONTEND=noninteractive; apt-get install -y -qq openssh-client >/dev/null; }'
  NEW_KEY=false
  if ! in_vm test -s /state/ssh/deploy_key; then
    in_vm bash -c 'mkdir -p /state/ssh && chmod 700 /state/ssh &&
      ssh-keygen -q -t ed25519 -N "" -C "$1" -f /state/ssh/deploy_key' _ "$KEY_TITLE"
    NEW_KEY=true
  fi
  # Every git SSH operation in the machine uses this key (machine-wide git config,
  # re-applied each run; the repo's own .git/config is untouched).
  in_vm /usr/bin/git config --global core.sshCommand \
    "ssh -i /state/ssh/deploy_key -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/state/ssh/known_hosts"
  # An https:// GitHub remote for this repo goes over SSH inside the machine only.
  [ -n "$SLUG" ] && in_vm /usr/bin/git config --global \
    "url.git@github.com:$SLUG.insteadOf" "https://github.com/$SLUG"

  if $NEW_KEY || $GIT_KEY; then
    PUB="$(in_vm cat /state/ssh/deploy_key.pub)"
    REGISTERED=false
    if [ -n "$SLUG" ] && have_gh; then
      gh_remove_key "$SLUG"        # replaces the key of a previous --reset
      tmp="$(mktemp)"; printf '%s\n' "$PUB" > "$tmp"
      if gh repo deploy-key add "$tmp" --repo "$SLUG" --title "$KEY_TITLE" >/dev/null 2>&1; then
        info "Read-only deploy key registered on github.com/$SLUG"; REGISTERED=true
      else
        echo "warning: couldn't register the key on $SLUG (deploy keys need admin rights on the repo)" >&2
      fi
      rm -f "$tmp"
    fi
    if ! $REGISTERED; then
      printf '%sAdd this key to the repo as a deploy key, "Allow write access" unticked:%s\n  %s\n' \
        "$C_B" "$C_R" "$PUB" >&2
      if [ -n "$SLUG" ]; then
        echo "  https://github.com/$SLUG/settings/keys/new" >&2
        command -v gh >/dev/null 2>&1 || echo "  (with the GitHub CLI 'gh' logged in, this is automatic)" >&2
      else
        echo "  (GitLab and others: the repo's Settings > Repository > Deploy keys)" >&2
      fi
      command -v pbcopy >/dev/null 2>&1 && printf '%s' "$PUB" | pbcopy \
        && echo "  The key is on your clipboard." >&2
    fi
  fi
  printf '%s\n' "${SLUG:-$REMOTE_URL}" > "$GITKEY_MARK"
fi

# ---------- get the repo into the machine ----------
case "$MODE" in
  copy:*)
    if $RESYNC || ! in_vm test -d "$WORKDIR"; then
      info "Copying $SRC -> $NAME:$WORKDIR"
      COPYFILE_DISABLE=1 tar -C "$SRC" -czf - . \
        | in_vm bash -c "rm -rf $Q_WORKDIR && mkdir -p $Q_WORKDIR && tar -xzf - -C $Q_WORKDIR"
    fi ;;
  clone:*)
    if ! in_vm test -d "$WORKDIR/.git"; then
      info "Cloning $SRC inside the machine"
      in_vm git clone "$SRC" "$WORKDIR"
    fi ;;
  mount:*) : ;;  # already mounted at creation
esac

# ---------- import this repo's Claude sessions from the Mac ----------
if $IMPORT_SESSIONS; then
  MAC_CFG="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
  MAC_PROJ="$MAC_CFG/projects/$(project_key "$SRC")"
  VM_PROJ="/state/claude/projects/$(project_key "$WORKDIR")"
  [ -d "$MAC_PROJ" ] || die "no Claude sessions for $SRC found in $MAC_PROJ"
  info "Importing sessions from $MAC_PROJ"
  # Copy (never overwrite newer in-machine files) and rewrite Mac paths to the machine path.
  COPYFILE_DISABLE=1 tar -C "$MAC_PROJ" -czf - . \
    | in_vm env FROM="$SRC" TO="$WORKDIR" DEST="$VM_PROJ" bash -c '
        set -e
        mkdir -p "$DEST"
        tar -xzf - -C "$DEST" --skip-old-files
        find "$DEST" -name "*.jsonl" -exec perl -pi -e "s/\\Q\$ENV{FROM}\\E/\$ENV{TO}/g" {} +'
fi

# ---------- credentials (via stdin, never argv) ----------
if $FORGET_TOKEN; then
  in_vm bash -c 'rm -f /state/env /state/claude/.credentials.json'
  info "Logged out $NAME"
fi
sync_login_in
OAUTH="${CLAUDE_CODE_OAUTH_TOKEN:-}" APIKEY="${ANTHROPIC_API_KEY:-}" CRED_SRC="environment"
if [ -z "$OAUTH$APIKEY" ] && $USE_KEYCHAIN; then
  OAUTH="$(kc_get CLAUDE_CODE_OAUTH_TOKEN || true)"
  APIKEY="$(kc_get ANTHROPIC_API_KEY || true)"
  CRED_SRC="Keychain"
fi
if [ -n "$OAUTH$APIKEY" ]; then
  info "Injecting credentials from $CRED_SRC"
  # printf is a shell builtin, so the values only travel through the pipe.
  {
    [ -n "$OAUTH" ]  && printf 'export CLAUDE_CODE_OAUTH_TOKEN=%q\n' "$OAUTH"
    [ -n "$APIKEY" ] && printf 'export ANTHROPIC_API_KEY=%q\n' "$APIKEY"
    true
  } | in_vm bash -c 'umask 077; cat > /state/env.tmp && mv -f /state/env.tmp /state/env'
fi
unset OAUTH APIKEY

# ---------- launch ----------
if $SHELL_ONLY; then
  CMD="bash -l"
else
  PRE=()
  $YOLO     && PRE+=(--dangerously-skip-permissions)
  $CONTINUE && PRE+=(--continue)
  $RESUME   && PRE+=(--resume)
  for d in ${EXTRA_DSTS[@]+"${EXTRA_DSTS[@]}"}; do PRE+=(--add-dir "$d"); done
  CLAUDE_ARGS=(${PRE[@]+"${PRE[@]}"} ${CLAUDE_ARGS[@]+"${CLAUDE_ARGS[@]}"})
  CMD="claude"
  [ ${#CLAUDE_ARGS[@]} -gt 0 ] && CMD="$CMD $(printf '%q ' "${CLAUDE_ARGS[@]}")"
fi

# Remember this run's options, shown and reused by the no-argument menu
SAVED_FLAGS=""
$YOLO        && SAVED_FLAGS="$SAVED_FLAGS --yolo"
$ALLOW_PUSH  && SAVED_FLAGS="$SAVED_FLAGS --allow-push"
$SSH_AGENT   && SAVED_FLAGS="$SAVED_FLAGS --ssh-agent"
$ISOLATE_NET || SAVED_FLAGS="$SAVED_FLAGS --allow-machines"
printf '%s\n' "${SAVED_FLAGS# }" > "$HOST_STATE_DIR/flags"

PUSH_ENV=""
$ALLOW_PUSH && PUSH_ENV="export CLAUDE_SANDBOX_ALLOW_PUSH=1;"

# Files under .git that make your Mac run code the next time you use git there,
# for every mounted repo (main + --with).
SURFACE_DIRS=()
$MOUNT && SURFACE_DIRS+=("$SRC")
SURFACE_DIRS+=(${EXTRA_SRCS[@]+"${EXTRA_SRCS[@]}"})
git_exec_surface() {
  local d
  for d in ${SURFACE_DIRS[@]+"${SURFACE_DIRS[@]}"}; do
    [ -d "$d/.git" ] || continue
    # `find` fails when one of these doesn't exist (often info/attributes); with
    # pipefail that used to abort the whole script silently, so tolerate it.
    ( cd "$d/.git" && { find config hooks info/attributes -type f 2>/dev/null \
        -exec shasum -a 256 {} + 2>/dev/null || true; } ) | sed "s|  |  $d/.git/|"
  done | sort -k2
}
SURFACE_BEFORE="$(git_exec_surface)"

info "Launching in $NAME:$WORKDIR $( $ISOLATE_NET && echo '(network isolated)')"
# ---------- clipboard bridge (Mac -> machine, images only, this session only) ----------
CLIP_DIR="" CLIP_PID="" CLIP_DOG=""
start_clip_bridge() {
  $CLIPBOARD || return 0
  command -v osascript >/dev/null 2>&1 || return 0
  [ -t 0 ] || return 0
  CLIP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/claude-sandbox-clip.XXXXXX")" || return 0
  chmod 700 "$CLIP_DIR"
  cat > "$CLIP_DIR/watch.js" <<'JXA'
ObjC.import('AppKit');
function say(s) {
  $.NSFileHandle.fileHandleWithStandardOutput
    .writeData($(s + "\n").dataUsingEncoding($.NSUTF8StringEncoding));
}
function run(argv) {
  const path = argv[0];
  const pb = $.NSPasteboard.generalPasteboard;
  let last = -1;
  while (true) {
    const count = pb.changeCount;
    if (count !== last) {
      last = count;
      let data = pb.dataForType($.NSPasteboardTypePNG);
      if (data.isNil()) {
        const tiff = pb.dataForType($.NSPasteboardTypeTIFF);
        if (!tiff.isNil()) {
          const rep = $.NSBitmapImageRep.imageRepWithData(tiff);
          if (!rep.isNil()) data = rep.representationUsingTypeProperties(4 /* PNG */, $({}));
        }
      }
      say(!data.isNil() && data.writeToFileAtomically(path, true) ? "image" : "none");
    }
    delay(0.25);
  }
}
JXA
  ( osascript -l JavaScript "$CLIP_DIR/watch.js" "$CLIP_DIR/clip.png" 2>"$CLIP_DIR/log" \
    | while IFS= read -r ev; do
        case "$ev" in
          image) orb -m "$NAME" bash -c 'umask 077; d=~/.cache/claude-sandbox; mkdir -p "$d" &&
                   cat > "$d/clipboard.png.tmp" && mv -f "$d/clipboard.png.tmp" "$d/clipboard.png"' \
                   < "$CLIP_DIR/clip.png" >/dev/null 2>&1 ;;
          none)  orb -m "$NAME" bash -c 'rm -f ~/.cache/claude-sandbox/clipboard.png' \
                   </dev/null >/dev/null 2>&1 ;;
        esac
      done ) &
  CLIP_PID=$!
  # If this script is killed outright, stop the watcher anyway.
  ( while kill -0 $$ 2>/dev/null; do sleep 2; done; kill_tree "$CLIP_PID" ) &
  CLIP_DOG=$!
  disown "$CLIP_PID" "$CLIP_DOG" 2>/dev/null || true   # no "Terminated" messages
}
kill_tree() {   # a process and all its descendants (including an in-flight push)
  local kids c
  kids="$(pgrep -P "$1" 2>/dev/null || true)"
  kill "$1" 2>/dev/null || true          # parent first, so it can't report "Terminated"
  for c in $kids; do kill_tree "$c"; done
}
stop_clip_bridge() {
  [ -n "$CLIP_PID" ] || return 0
  kill_tree "$CLIP_DOG"; kill_tree "$CLIP_PID"
  orb -m "$NAME" bash -c 'rm -f ~/.cache/claude-sandbox/clipboard.png' </dev/null >/dev/null 2>&1
  if [ -s "$CLIP_DIR/log" ]; then
    echo "note: image pasting (Ctrl+V) had a problem; details: $CLIP_DIR/log" >&2
    echo "      (turn it off with --no-clipboard)" >&2
  else
    rm -rf "$CLIP_DIR"
  fi
  CLIP_PID=""
}

trap '' INT                      # Ctrl-C goes to claude, not this script
trap 'stop_clip_bridge; backup_state; exit 143' TERM
start_clip_bridge
trap - ERR     # claude's own exit code is reported by claude, not as a script error
set +e
orb -m "$NAME" bash -lc "$PUSH_ENV cd $Q_WORKDIR || exit 1; $CMD"
RC=$?
stop_clip_bridge
SURFACE_AFTER="$(git_exec_surface)"
if [ "$SURFACE_BEFORE" != "$SURFACE_AFTER" ]; then
  printf '\033[33mwarning:\033[0m git files that can run code on your Mac changed:\n' >&2
  diff <(printf '%s\n' "$SURFACE_BEFORE") <(printf '%s\n' "$SURFACE_AFTER") \
    | sed -n 's/^[<>] [0-9a-f]*  */  /p' | sort -u >&2
  echo "  Review them before running git on the Mac (git config --local --list; ls -la .git/hooks)." >&2
fi
set -e
trap - INT TERM
backup_state
exit $RC
