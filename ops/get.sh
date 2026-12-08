#!/usr/bin/env bash
# DeepConsol one-line installer: downloads (or updates) DeepConsol and runs
# ops/bootstrap.sh, which installs and starts everything.
#
#   curl -fsSL https://raw.githubusercontent.com/s-ttp/DeepConsol/main/ops/get.sh | bash
#
# Options go before `bash` (they apply to bash, not curl), for example:
#   curl -fsSL https://raw.githubusercontent.com/s-ttp/DeepConsol/main/ops/get.sh | APP_PUBLIC_HOST=203.0.113.10 bash
#
#   DEEPCONSOL_DIR=~/DeepConsol   # where to put the checkout (default ~/DeepConsol)
#   DEEPCONSOL_REF=main           # branch or tag to install (default main)
#   DEEPCONSOL_REPO=<git url>     # alternative repository / fork
# Every ops/bootstrap.sh option (APP_PUBLIC_HOST, REDIS_URL, CHECK_ONLY, …) is
# passed through.
#
# Re-running it updates the checkout (fast-forward only) and re-runs the
# installer, which keeps the existing .env and secrets.
#
# Everything is inside main(), so a partially downloaded script runs nothing.
set -euo pipefail

main() {
  local repo="${DEEPCONSOL_REPO:-https://github.com/s-ttp/DeepConsol.git}"
  local ref="${DEEPCONSOL_REF:-main}"
  local dir="${DEEPCONSOL_DIR:-$HOME/DeepConsol}"

  say() { printf '\033[1;36m==> %s\033[0m\n' "$*"; }
  die() { printf '\n\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

  [ "$(id -u)" -ne 0 ] || die "Don't run this as root: DeepConsol's services run as the user who installs it.
       Run it as a normal user with sudo rights. To create one, for example:
         adduser deepconsol && usermod -aG sudo deepconsol     # Debian/Ubuntu
         adduser deepconsol && usermod -aG wheel deepconsol    # RHEL family
       then log in as that user and run the command again."
  command -v sudo >/dev/null 2>&1 || die "sudo is required."

  # An existing install elsewhere must be updated in place, not duplicated: a
  # second checkout would take over the systemd services.
  local unit=/etc/systemd/system/deepconsol-api.service existing=""
  if [ -f "$unit" ]; then
    existing="$(sed -n 's#^WorkingDirectory=\(.*\)/apps/api$#\1#p' "$unit" | head -1)"
    if [ -n "$existing" ] && [ "$(readlink -f "$existing")" != "$(readlink -f "$dir" 2>/dev/null || echo "$dir")" ]; then
      die "DeepConsol is already installed in ${existing}.
       To update that install, re-run with DEEPCONSOL_DIR=${existing}"
    fi
  fi

  if ! command -v git >/dev/null 2>&1; then
    say "Installing git"
    if command -v apt-get >/dev/null 2>&1; then
      sudo env DEBIAN_FRONTEND=noninteractive apt-get update -qq
      sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq git
    elif command -v dnf >/dev/null 2>&1; then
      sudo dnf -y -q install git
    else
      die "git is required. Install it, then run this again."
    fi
  fi

  if [ -d "$dir/.git" ]; then
    say "Updating ${dir} (${ref})"
    [ -z "$(git -C "$dir" status --porcelain --untracked-files=no)" ] \
      || die "${dir} has local changes. Commit or stash them first (git -C ${dir} status)."
    git -C "$dir" fetch --quiet --tags origin
    if git -C "$dir" rev-parse -q --verify "refs/remotes/origin/${ref}" >/dev/null; then
      git -C "$dir" checkout --quiet "$ref" 2>/dev/null \
        || git -C "$dir" checkout --quiet -b "$ref" "origin/${ref}"
      git -C "$dir" merge --quiet --ff-only "origin/${ref}" \
        || die "${dir} can't be fast-forwarded to origin/${ref} (local commits?). Resolve it with git, then re-run."
    else
      git -C "$dir" checkout --quiet "$ref" || die "No branch or tag '${ref}' in ${repo}."
    fi
  elif [ -e "$dir" ] && [ -n "$(ls -A "$dir" 2>/dev/null)" ]; then
    die "${dir} exists and isn't a DeepConsol checkout. Move it away or set DEEPCONSOL_DIR."
  else
    say "Downloading DeepConsol (${ref}) into ${dir}"
    git clone --quiet --branch "$ref" "$repo" "$dir"
  fi

  say "Running the installer (ops/bootstrap.sh)"
  cd "$dir"
  # stdin may be the curl pipe: don't let the installer's tools read from it.
  # (sudo asks for a password on the terminal directly.)
  exec ./ops/bootstrap.sh </dev/null
}

main "$@"
