#!/usr/bin/env bash
# DeepConsol one-shot bootstrap — first-time setup on a fresh Linux host.
#
# Supported (package installation):
#   - Debian 12 / 13, Ubuntu 22.04 / 24.04 / 26.04             (apt)
#   - RHEL, Rocky Linux, AlmaLinux, Oracle Linux 8, 9 and 10  (dnf)
# Older releases (Debian 11, Ubuntu 20.04) are refused: their PostgreSQL is too
# old and the PostgreSQL project no longer publishes packages for them.
# Any other distro: install the prerequisites yourself and run with SKIP_PKG=1.
# One-line install from GitHub (clones the repo, then runs this script):
#   curl -fsSL https://raw.githubusercontent.com/s-ttp/DeepConsol/main/ops/get.sh | bash
#
# Idempotent: safe to re-run. For a plain rebuild/redeploy after pulling code,
# use ops/install.sh (this script calls it at the end).
#
# What it does:
#   0. Pre-flight checks (OS, user, ports, Node version, Redis plan) — fails
#      fast, before anything on the host is changed
#   1. Install prerequisites (Node 22, PostgreSQL + pgvector, Redis/Valkey, Nginx)
#   2. Generate .env with strong random secrets — ONLY if .env doesn't exist
#   3. Create the Postgres role + database + extensions (vector, pg_trgm) and
#      verify the app can log in
#   4. Create runtime dirs, a self-signed TLS cert (if missing), open TCP 443
#   5. Build, migrate, seed, install systemd + nginx, start, and health-check
#
# Optional overrides (export before running):
#   APP_PUBLIC_HOST=1.2.3.4   # public IP/host (auto-detected otherwise)
#   REDIS_URL=redis://:pw@host:6379/2
#                             # use an existing Redis instead of installing one
#   PG_VERSION=16             # RHEL family: PostgreSQL major to install from
#                             # the PostgreSQL (PGDG) repo (default 16)
#   NODE_MAJOR=22             # Node.js major to install when node is missing
#                             # or older than 20 (default 22)
#   SKIP_PKG=1                # skip package installation (deps already present)
#   SKIP_NODE=1               # never replace the system Node.js (must already be >= 20.6)
#   SKIP_FIREWALL=1           # don't open TCP 443 in firewalld / ufw
#   CHECK_ONLY=1              # run the pre-flight checks only, change nothing
#
# Usage (as a normal user with sudo rights, not as root):
#   ./ops/bootstrap.sh
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"

log()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
note() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33m    WARNING: %s\033[0m\n' "$*" >&2; }
die()  { printf '\n\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

# psql as the postgres superuser. ON_ERROR_STOP makes SQL errors fatal (without
# it psql exits 0 even when a statement fails). Run from /tmp so psql doesn't
# warn that the postgres user can't read the caller's working directory.
pg() { (cd /tmp && sudo -u postgres psql -X -v ON_ERROR_STOP=1 "$@"); }

# Print "<process>" listening on TCP port $1, or nothing if the port is free.
port_owner() {
  local out
  out="$(sudo ss -ltnpH "sport = :$1" 2>/dev/null || true)"
  [ -n "$out" ] || return 0
  local name
  name="$(printf '%s\n' "$out" | grep -oE 'users:\(\("[^"]+"' | head -1 | sed -E 's/users:\(\("//; s/"$//' || true)"
  echo "${name:-unknown}"
}

is_private_ip() {
  [[ "$1" =~ ^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|127\.|169\.254\.|f[cd]|fe80:) ]]
}

# DeepConsol needs Node >= 20.6 (the services use node --env-file).
node_ok() { node -e 'const [a,b]=process.versions.node.split(".").map(Number);process.exit(a>20||(a===20&&b>=6)?0:1)' 2>/dev/null; }

# First global address of this host (hostname -I isn't installed everywhere).
detect_host() {
  local h
  h="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
  [ -n "$h" ] || h="$(ip -o -4 addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1 || true)"
  echo "${h:-127.0.0.1}"
}

# ── OS detection ─────────────────────────────────────────────────────────────
OS_ID=""; OS_LIKE=""; OS_VER=""; OS_NAME="unknown OS"; OS_UBUNTU_CODENAME=""
if [ -r /etc/os-release ]; then
  OS_ID="$(. /etc/os-release; echo "${ID:-}")"
  OS_LIKE="$(. /etc/os-release; echo "${ID_LIKE:-}")"
  OS_VER="$(. /etc/os-release; echo "${VERSION_ID:-}")"
  OS_NAME="$(. /etc/os-release; echo "${PRETTY_NAME:-${ID:-unknown}}")"
  OS_UBUNTU_CODENAME="$(. /etc/os-release; echo "${UBUNTU_CODENAME:-}")"
fi
EL_MAJOR="${OS_VER%%.*}"
case "$OS_ID" in
  debian|ubuntu) OS_FAMILY=debian ;;
  rhel|rocky|almalinux|ol|centos) OS_FAMILY=rhel ;;
  *)
    case " $OS_LIKE " in
      *" debian "*|*" ubuntu "*) OS_FAMILY=debian ;;
      *" rhel "*) OS_FAMILY=rhel ;;
      *) OS_FAMILY=unknown ;;
    esac ;;
esac
# True if version $1 (e.g. "11", "20.04") has a major number below $2.
# Unknown/empty versions (Debian testing, derivatives) are not "below".
ver_below() { [[ "$1" =~ ^[0-9]+ ]] && [ "${BASH_REMATCH[0]}" -lt "$2" ]; }

NODE_MAJOR="${NODE_MAJOR:-22}"
# Redis package/service per OS. RHEL 10 ships Valkey (a Redis-compatible fork)
# instead of Redis.
REDIS_PKGS=(redis-server redis-tools); REDIS_SERVICE=redis-server
if [ "$OS_FAMILY" = "rhel" ]; then
  if ver_below "$OS_VER" 10; then REDIS_PKGS=(redis); REDIS_SERVICE=redis
  else REDIS_PKGS=(valkey); REDIS_SERVICE=valkey; fi
fi

PUBLIC_HOST="${APP_PUBLIC_HOST:-$(detect_host)}"
HAVE_ENV=0; [ -f .env ] && HAVE_ENV=1

# ─────────────────────────────────────────────────────────────────────────────
log "[0/6] Pre-flight checks"
note "OS: ${OS_NAME} (family: ${OS_FAMILY})"

# Services run as the invoking user — never as root.
[ "$(id -u)" -ne 0 ] || die "Don't run this as root. Run it as a normal user with sudo rights:
       the DeepConsol services will run as that user."
command -v sudo >/dev/null 2>&1 || die "sudo is required."

if [ "${SKIP_PKG:-0}" != "1" ]; then
  TOO_OLD=0
  case "$OS_ID" in
    debian) ver_below "$OS_VER" 12 && TOO_OLD=1 ;;
    ubuntu) ver_below "$OS_VER" 22 && TOO_OLD=1 ;;
  esac
  case "$OS_UBUNTU_CODENAME" in xenial|bionic|focal) TOO_OLD=1 ;; esac
  case "$OS_FAMILY" in
    debian)
      [ "$TOO_OLD" = "0" ] || die "${OS_NAME} is too old for automatic installation (needs Debian 12+ or Ubuntu 22.04+).
       It has no pgvector package for its PostgreSQL, and the PostgreSQL project no longer
       publishes packages for it. This release is also past its end of support.
       Upgrade the OS, or install Node 20.6+, PostgreSQL 14+ with pgvector, Redis and Nginx
       yourself and re-run with SKIP_PKG=1. Nothing has been changed." ;;
    rhel)
      case "$EL_MAJOR" in
        8|9|10) ;;
        *) die "${OS_NAME}: only RHEL-family 8, 9 and 10 are supported for automatic installation.
       Install Node 20.6+, PostgreSQL 14+ with pgvector, Redis and Nginx yourself, then run with SKIP_PKG=1." ;;
      esac
      # Packages come from the BaseOS/AppStream repos. Red Hat Enterprise Linux
      # only has them once the system is registered; catch that here instead of
      # failing halfway through with a dnf error.
      if ! sudo dnf -q repolist --enabled 2>/dev/null | grep -qi appstream; then
        if [ "$OS_ID" = "rhel" ]; then
          die "No AppStream repository is enabled. This RHEL system is probably not registered with Red Hat.
       Register it and re-run, e.g.:
         sudo subscription-manager register        # or: rhc connect
       then check with: sudo dnf repolist   (BaseOS and AppStream must be listed). Nothing has been changed."
        else
          die "No AppStream repository is enabled (sudo dnf repolist). Enable your distribution's BaseOS and
       AppStream repositories and re-run. Nothing has been changed."
        fi
      fi ;;
    *) die "${OS_NAME} isn't supported for automatic package installation
       (supported: Debian 12+/Ubuntu 22.04+, RHEL/Rocky/AlmaLinux/Oracle Linux 8–10).
       Install Node 20.6+, PostgreSQL 14+ with pgvector, Redis and Nginx yourself, then re-run with
       SKIP_PKG=1 (and REDIS_URL=… for your Redis)." ;;
  esac
fi

# Node: DeepConsol needs >= 20.6. Upgrading replaces the SYSTEM-WIDE node.
INSTALL_NODE=0
if ! command -v node >/dev/null 2>&1 || ! node_ok; then
  CURRENT_NODE="$(node -v 2>/dev/null || echo none)"
  if [ "${SKIP_NODE:-0}" = "1" ] || [ "${SKIP_PKG:-0}" = "1" ]; then
    die "Node.js >= 20.6 is required (found: ${CURRENT_NODE}) and SKIP_NODE/SKIP_PKG is set. Install Node 20.6+ first."
  fi
  INSTALL_NODE=1
  if [ "$OS_FAMILY" = "rhel" ]; then HOW="Node ${NODE_MAJOR} from AppStream (dnf)"; else HOW="Node ${NODE_MAJOR} from NodeSource"; fi
  warn "System Node.js is ${CURRENT_NODE}; it will be REPLACED system-wide with ${HOW}."
  warn "Other apps on this host using the system node will be affected. Set SKIP_NODE=1 to abort instead."
fi

# Ports the stack binds. Ports held by DeepConsol's own services (re-run) or by
# nginx on 443 (we only add a site to it) are fine; anything else is a conflict.
check_port() { # port, allowed-owner-regex, description
  local owner; owner="$(port_owner "$1")"
  if [ -n "$owner" ] && ! [[ "$owner" =~ $2 ]]; then
    die "Port $1 ($3) is already in use by '${owner}'. Free it or move that service, then re-run."
  fi
}
check_port 443  '^nginx$' "HTTPS / nginx"
systemctl is-active --quiet deepconsol-api 2>/dev/null || { check_port 5001 '^$' "API"; check_port 5002 '^$' "terminal gateway"; }
systemctl is-active --quiet deepconsol-web 2>/dev/null || check_port 3002 '^$' "web UI"

# Redis plan:
#   existing .env      → keep its REDIS_URL
#   REDIS_URL exported → use that server, don't install Redis
#   SKIP_PKG=1         → assume a local unauthenticated Redis (warned)
#   otherwise          → install a local password-protected Redis on 6379,
#                        which must not already be taken by something else
REDIS_MODE="install"
if [ "$HAVE_ENV" = "1" ]; then
  REDIS_MODE="keep"
  note "Redis: keeping REDIS_URL from existing .env."
elif [ -n "${REDIS_URL:-}" ]; then
  REDIS_MODE="external"
  note "Redis: using REDIS_URL from the environment (no local install)."
elif [ "${SKIP_PKG:-0}" = "1" ]; then
  REDIS_MODE="external"
  REDIS_URL="redis://127.0.0.1:6379/2"
  warn "SKIP_PKG=1 and no REDIS_URL given — assuming an unauthenticated Redis at ${REDIS_URL}."
else
  owner="$(port_owner 6379)"
  if [ -n "$owner" ]; then
    die "Port 6379 is already in use by '${owner}', so a local Redis can't be installed.
       To reuse that Redis deliberately, re-run with e.g.:
         REDIS_URL=redis://[:password@]127.0.0.1:6379/2 ./ops/bootstrap.sh
       (pick a DB index no other app uses), or free the port."
  fi
fi

if [ "$HAVE_ENV" = "0" ] && is_private_ip "$PUBLIC_HOST" && [ -z "${APP_PUBLIC_HOST:-}" ]; then
  warn "Auto-detected host ${PUBLIC_HOST} is a PRIVATE address. It is written into .env"
  warn "(APP_PUBLIC_URL, CORS) and the TLS cert. If users reach this server via a public"
  warn "IP or DNS name, re-run with APP_PUBLIC_HOST=<that host> (before .env exists)."
fi
note "Pre-flight OK."
if [ "${CHECK_ONLY:-0}" = "1" ]; then
  note "CHECK_ONLY=1 — stopping before making any changes."
  exit 0
fi

# ─────────────────────────────────────────────────────────────────────────────
log "[1/6] System prerequisites"

# apt must never stop to ask a question: tzdata on fresh images and Ubuntu's
# needrestart dialog would otherwise hang the install. Keep existing config
# files when a package upgrade ships a new one.
APT_ENV=(DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a NEEDRESTART_SUSPEND=1)
apt_get() {
  sudo env "${APT_ENV[@]}" apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
}

install_pkgs_debian() {
  apt_get update
  if [ "$INSTALL_NODE" = "1" ]; then
    note "Installing Node.js ${NODE_MAJOR} (NodeSource)…"
    curl -fsSL "https://deb.nodesource.com/setup_${NODE_MAJOR}.x" | sudo env "${APT_ENV[@]}" bash -
    apt_get install nodejs
  fi
  apt_get install postgresql postgresql-contrib nginx openssl curl
  # pgvector lives in the PostgreSQL project's own apt repo (apt.postgresql.org)
  # on most Debian/Ubuntu releases — add that repo if the distro lacks it.
  local pg_major
  pg_major="$(psql -V | grep -oE '[0-9]+' | head -1)"
  [ "$pg_major" -ge 14 ] || die "PostgreSQL ${pg_major} is installed, but DeepConsol needs 14 or newer.
       Upgrade PostgreSQL (e.g. from apt.postgresql.org), then re-run."
  if ! apt_get install "postgresql-${pg_major}-pgvector"; then
    note "pgvector not in the distro repos — adding apt.postgresql.org…"
    apt_get install postgresql-common
    sudo env "${APT_ENV[@]}" /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y
    apt_get install "postgresql-${pg_major}-pgvector" \
      || die "Could not install postgresql-${pg_major}-pgvector. Install pgvector for PostgreSQL ${pg_major} manually and re-run."
  fi
  sudo systemctl enable --now postgresql
  if [ "$REDIS_MODE" = "install" ]; then
    apt_get install "${REDIS_PKGS[@]}"
  fi
}

install_pkgs_rhel() {
  # Only install curl/openssl if missing: RHEL 9 ships curl-minimal, which
  # conflicts with the full curl package.
  local pkgs=(nginx policycoreutils)
  command -v curl >/dev/null 2>&1 || pkgs+=(curl)
  command -v openssl >/dev/null 2>&1 || pkgs+=(openssl)
  sudo dnf -y install "${pkgs[@]}"
  if [ "$INSTALL_NODE" = "1" ]; then
    if ver_below "$EL_MAJOR" 10; then
      note "Installing Node.js ${NODE_MAJOR} (AppStream module nodejs:${NODE_MAJOR})…"
      sudo dnf -y module reset nodejs
      sudo dnf -y module enable "nodejs:${NODE_MAJOR}"
    else
      note "Installing Node.js from AppStream…"   # EL10 has no module streams
    fi
    sudo dnf -y install nodejs
    # The nodejs:22+ module streams ship npm as a separate package.
    command -v npm >/dev/null 2>&1 || sudo dnf -y install npm
    node_ok || die "The installed Node.js is $(node -v 2>/dev/null || echo missing); DeepConsol needs 20.6+."
    command -v npm >/dev/null 2>&1 || die "npm is missing after installing Node.js; install it (dnf install npm) and re-run."
  fi

  # PostgreSQL + pgvector. RHEL's own PostgreSQL has no pgvector package, so
  # both come from the PostgreSQL project's repo (PGDG): postgresqlNN-server,
  # pgvector_NN, service postgresql-NN, data in /var/lib/pgsql/NN/data.
  if rpm -q postgresql-server >/dev/null 2>&1; then
    die "PostgreSQL from RHEL AppStream (postgresql-server) is installed. pgvector isn't available for it.
       Use PostgreSQL from the PGDG repo instead (this script installs it on a host without
       AppStream PostgreSQL), or install pgvector for your PostgreSQL manually and re-run with SKIP_PKG=1."
  fi
  local existing
  existing="$(rpm -qa --qf '%{NAME}\n' 'postgresql[0-9]*-server' | sed -E 's/postgresql([0-9]+)-server/\1/' | sort -n | tail -1)"
  PG_MAJOR="${existing:-${PG_VERSION:-16}}"
  [ -n "$existing" ] && note "Using installed PGDG PostgreSQL ${PG_MAJOR}."
  if ! rpm -q pgdg-redhat-repo >/dev/null 2>&1; then
    note "Adding the PostgreSQL (PGDG) repository…"
    sudo dnf -y install "https://download.postgresql.org/pub/repos/yum/reporpms/EL-${EL_MAJOR}-$(uname -m)/pgdg-redhat-repo-latest.noarch.rpm"
  fi
  # PGDG's repo URLs use $releasever_major.$releasever_minor. Oracle Linux
  # doesn't define a minor release version, which leaves "rhel-10.-x86_64";
  # there, use PGDG's major-version path (rhel-10-x86_64), kept current too.
  if ! rpm -q --provides --whatprovides system-release 2>/dev/null | grep -q 'releasever_minor'; then
    sudo sed -i 's/\$releasever_major\.\$releasever_minor/$releasever_major/g' /etc/yum.repos.d/pgdg-*.repo
  fi
  # EL8/9: hide AppStream's postgresql module so it can't shadow the PGDG
  # packages. (EL10 has no modules, and its package names don't clash.)
  if ver_below "$EL_MAJOR" 10; then sudo dnf -qy module disable postgresql; fi
  sudo dnf -y install "postgresql${PG_MAJOR}-server" "postgresql${PG_MAJOR}-contrib" "pgvector_${PG_MAJOR}" \
    || die "Could not install PostgreSQL ${PG_MAJOR} + pgvector_${PG_MAJOR} from PGDG."
  if ! sudo test -f "/var/lib/pgsql/${PG_MAJOR}/data/PG_VERSION"; then
    note "Initialising the PostgreSQL ${PG_MAJOR} data directory…"
    sudo "/usr/pgsql-${PG_MAJOR}/bin/postgresql-${PG_MAJOR}-setup" initdb
  fi
  sudo systemctl enable --now "postgresql-${PG_MAJOR}"

  if [ "$REDIS_MODE" = "install" ]; then
    sudo dnf -y install "${REDIS_PKGS[@]}"
  fi
}

if [ "${SKIP_PKG:-0}" = "1" ]; then
  note "Skipping package installation (SKIP_PKG=1)."
  note "Ensure Node>=20.6, PostgreSQL 14+ (+pgvector +pg_trgm), Redis, Nginx and openssl are installed."
else
  "install_pkgs_${OS_FAMILY}"
fi

# Configure the local Redis: loopback-only + a generated password.
if [ "$REDIS_MODE" = "install" ]; then
  REDIS_PASS="$(openssl rand -hex 24)"
  REDIS_CONF=""
  for c in /etc/redis/redis.conf /etc/redis.conf /etc/valkey/valkey.conf; do sudo test -f "$c" && { REDIS_CONF="$c"; break; }; done
  [ -n "$REDIS_CONF" ] || die "Redis config not found (/etc/redis/redis.conf, /etc/redis.conf or /etc/valkey/valkey.conf)."
  # "bind 127.0.0.1" works on every Redis version (the "-::1" form needs 6.2+).
  sudo sed -i -E 's/^bind .*/bind 127.0.0.1/' "$REDIS_CONF"
  if sudo grep -qE '^#?[[:space:]]*requirepass ' "$REDIS_CONF"; then
    sudo sed -i -E "s/^#?[[:space:]]*requirepass .*/requirepass ${REDIS_PASS}/" "$REDIS_CONF"
  else
    echo "requirepass ${REDIS_PASS}" | sudo tee -a "$REDIS_CONF" >/dev/null
  fi
  command -v restorecon >/dev/null 2>&1 && sudo restorecon "$REDIS_CONF" 2>/dev/null || true
  sudo systemctl enable "$REDIS_SERVICE"
  sudo systemctl restart "$REDIS_SERVICE"
  REDIS_URL="redis://:${REDIS_PASS}@127.0.0.1:6379/2"
fi

# ─────────────────────────────────────────────────────────────────────────────
log "[2/6] Environment file (.env)"
if [ "$HAVE_ENV" = "1" ]; then
  note ".env already exists — leaving its secrets untouched."
else
  note "Generating .env from .env.example with fresh random secrets…"
  DB_PASS="$(openssl rand -hex 24)"
  JWT="$(openssl rand -hex 32)"
  KEK="$(openssl rand -base64 32)"
  ADMIN_PW="$(openssl rand -base64 18 | tr -dc 'A-Za-z0-9' | cut -c1-20)"
  # IPv6 literals need brackets inside a URL.
  URL_HOST="$PUBLIC_HOST"; [[ "$PUBLIC_HOST" == *:* ]] && URL_HOST="[${PUBLIC_HOST}]"
  # Write with restrictive permissions from the start.
  ( umask 077; cp .env.example .env )
  sed -i \
    -e "s#^APP_PUBLIC_HOST=.*#APP_PUBLIC_HOST=${PUBLIC_HOST}#" \
    -e "s#^APP_PUBLIC_URL=.*#APP_PUBLIC_URL=https://${URL_HOST}#" \
    -e "s#^DATABASE_URL=.*#DATABASE_URL=postgres://deepconsol:${DB_PASS}@127.0.0.1:5432/deepconsol#" \
    -e "s#^REDIS_URL=.*#REDIS_URL=${REDIS_URL}#" \
    -e "s#^JWT_SECRET=.*#JWT_SECRET=${JWT}#" \
    -e "s#^SSH_CRED_ENCRYPTION_KEY=.*#SSH_CRED_ENCRYPTION_KEY=${KEK}#" \
    -e "s#^SEED_ADMIN_PASSWORD=.*#SEED_ADMIN_PASSWORD=${ADMIN_PW}#" \
    -e "s#^CORS_ALLOWED_ORIGINS=.*#CORS_ALLOWED_ORIGINS=https://${URL_HOST}#" \
    .env
  chmod 600 .env
  note "Created .env (mode 600). The seed admin password is SEED_ADMIN_PASSWORD in .env."
  note "GEMINI_API_KEY is left as a placeholder — set a real key here or via Admin → LLM Config."
fi

# Verify Redis is reachable with the configured URL before building anything.
# Parse the URL ourselves: redis-cli 7's -u treats "redis://:pw@…" as an empty
# username and fails AUTH, although the app's client (ioredis) accepts it.
REDIS_URL_ENV="$(grep -E '^REDIS_URL=' .env | cut -d= -f2-)"
r_rest="${REDIS_URL_ENV#*://}"; r_auth=""
if [[ "$r_rest" == *@* ]]; then r_auth="${r_rest%@*}"; r_rest="${r_rest##*@}"; fi
r_hostport="${r_rest%%/*}"; r_host="${r_hostport%:*}"; r_port="${r_hostport##*:}"
[ "$r_port" = "$r_hostport" ] && r_port=6379
r_pass="${r_auth#*:}"
REDIS_CLI=""
for c in redis-cli valkey-cli; do command -v "$c" >/dev/null 2>&1 && { REDIS_CLI="$c"; break; }; done
if [ -n "$REDIS_CLI" ]; then
  # REDISCLI_AUTH keeps the password out of the process list. Only set it when
  # there is a password: an empty one makes redis-cli send AUTH "" and fail.
  if [ -n "$r_pass" ]; then
    reply="$(REDISCLI_AUTH="$r_pass" VALKEYCLI_AUTH="$r_pass" "$REDIS_CLI" -h "$r_host" -p "$r_port" ping 2>&1 || true)"
  else
    reply="$("$REDIS_CLI" -h "$r_host" -p "$r_port" ping 2>&1 || true)"
  fi
  [ "$reply" = "PONG" ] || die "Redis at ${r_host}:${r_port} (REDIS_URL in .env) did not answer PING: ${reply}"
  if [ -n "$r_pass" ]; then note "Redis reachable (password accepted)."
  else note "Redis reachable (no password set — consider requirepass)."; fi
else
  timeout 3 bash -c ">/dev/tcp/${r_host}/${r_port}" 2>/dev/null \
    || die "Cannot connect to Redis at ${r_host}:${r_port} (from REDIS_URL in .env)."
  note "Redis port reachable (no redis-cli/valkey-cli; auth not verified)."
fi

# Pull the DB password back out of .env (works for generated or pre-existing files).
DB_PASS="$(grep -E '^DATABASE_URL=' .env | sed -E 's#^DATABASE_URL=postgres://[^:]+:([^@]+)@.*#\1#')"

# ─────────────────────────────────────────────────────────────────────────────
log "[3/6] PostgreSQL role + database + extensions"
# SQL with the password goes in on stdin, so it never shows up in `ps`.
if pg -tAc "SELECT 1 FROM pg_roles WHERE rolname='deepconsol'" | grep -q 1; then
  printf "ALTER ROLE deepconsol LOGIN PASSWORD '%s';\n" "$DB_PASS" | pg -q
else
  printf "CREATE ROLE deepconsol LOGIN PASSWORD '%s';\n" "$DB_PASS" | pg -q
fi
if ! pg -tAc "SELECT 1 FROM pg_database WHERE datname='deepconsol'" | grep -q 1; then
  pg -qc "CREATE DATABASE deepconsol OWNER deepconsol"
fi
pg -d deepconsol -qc "CREATE EXTENSION IF NOT EXISTS vector" \
  || die "pgvector extension is not installed for this PostgreSQL (Debian/Ubuntu: postgresql-<major>-pgvector from apt.postgresql.org; RHEL family: pgvector_<major> from the PGDG repo). Install it and re-run."
pg -d deepconsol -qc "CREATE EXTENSION IF NOT EXISTS pg_trgm"
# Log in exactly like the app will (password over TCP to 127.0.0.1) before the
# long build — catches pg_hba.conf set to 'ident' (RHEL AppStream default) etc.
if ! (cd /tmp && PGPASSWORD="$DB_PASS" psql -X -q -h 127.0.0.1 -p 5432 -U deepconsol -d deepconsol -tAc "SELECT 1" >/dev/null 2>&1); then
  HBA="$(pg -tAc 'SHOW hba_file' 2>/dev/null || echo pg_hba.conf)"
  die "The app can't log in to PostgreSQL as 'deepconsol' over 127.0.0.1 with its password.
       Check ${HBA}: the 'host' lines for 127.0.0.1/32 and ::1/128 must use
       scram-sha-256 (or md5), not 'ident' or 'peer'. Then reload PostgreSQL and re-run."
fi
note "Database 'deepconsol' ready with vector + pg_trgm; app login verified."

# ─────────────────────────────────────────────────────────────────────────────
log "[4/6] Runtime directories, TLS certificate, firewall"
sudo mkdir -p /var/lib/deepconsol/docs /var/lib/deepconsol/uploads /var/log/deepconsol
sudo chown -R "$(id -un):$(id -gn)" /var/lib/deepconsol /var/log/deepconsol
if ! sudo test -f /etc/ssl/deepconsol/server.crt; then
  note "Generating a self-signed cert (10y) for ${PUBLIC_HOST}…"
  SAN="DNS:deepconsol.local,DNS:localhost,IP:127.0.0.1"
  if [[ "$PUBLIC_HOST" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ || "$PUBLIC_HOST" == *:* ]]; then
    SAN="IP:${PUBLIC_HOST},${SAN}"
  else
    SAN="DNS:${PUBLIC_HOST},${SAN}"
  fi
  sudo mkdir -p /etc/ssl/deepconsol
  sudo openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
    -keyout /etc/ssl/deepconsol/server.key \
    -out    /etc/ssl/deepconsol/server.crt \
    -subj "/CN=${PUBLIC_HOST}" -addext "subjectAltName=${SAN}" 2>/dev/null
  sudo chmod 600 /etc/ssl/deepconsol/server.key
else
  note "TLS cert already present at /etc/ssl/deepconsol/ — keeping it."
fi

# Open HTTPS in the host firewall, if one is active.
if [ "${SKIP_FIREWALL:-0}" = "1" ]; then
  note "Firewall: skipped (SKIP_FIREWALL=1)."
elif systemctl is-active --quiet firewalld 2>/dev/null; then
  if sudo firewall-cmd -q --query-service=https; then
    note "Firewall (firewalld): https already allowed."
  else
    sudo firewall-cmd -q --permanent --add-service=https && sudo firewall-cmd -q --reload
    note "Firewall (firewalld): opened https (TCP 443)."
  fi
elif command -v ufw >/dev/null 2>&1 && sudo ufw status 2>/dev/null | grep -q "Status: active"; then
  sudo ufw allow 443/tcp >/dev/null
  note "Firewall (ufw): allowed TCP 443."
else
  note "Firewall: no active firewalld/ufw found. Make sure TCP 443 is open in any cloud security group."
fi

# ─────────────────────────────────────────────────────────────────────────────
log "[5/6] Build, migrate, seed, and install services"
bash ops/install.sh

# ─────────────────────────────────────────────────────────────────────────────
log "[6/6] Done"
APP_URL="$(grep -E '^APP_PUBLIC_URL=' .env | cut -d= -f2-)"
note "DeepConsol is up. Browse to: ${APP_URL}/  (accept the self-signed cert)"
note "Login:  $(grep -E '^SEED_ADMIN_EMAIL=' .env | cut -d= -f2-)  — password: SEED_ADMIN_PASSWORD in ${ROOT}/.env"
note "Enable AI: set a provider key in Admin → LLM Config (and Admin → Embeddings)."
