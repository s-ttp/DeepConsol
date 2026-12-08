#!/usr/bin/env bash
# End-to-end installer test: runs ops/bootstrap.sh on fresh distros inside
# systemd-enabled containers, then checks the result (HTTPS login through
# nginx, every service enabled + active, Redis password enforced).
#
# Usage:
#   ops/test/installer-test.sh                  # all targets
#   ops/test/installer-test.sh alma9 debian12   # a subset
#   DOCKER="sudo docker" ops/test/installer-test.sh alma8
#
# Targets:
#   install:  debian12 debian13 ubuntu2204 ubuntu2404 ubuntu2604 alma8 alma9 alma10
#             rhel10 (Red Hat UBI 10: real RHEL user space) rocky10 oracle10
#   refuse:   debian11 ubuntu2004   (too old) and rhel10-unregistered (RHEL
#             with no repos, as before subscription-manager register): bootstrap
#             must stop in pre-flight with the right message, changing nothing
#   one-line: get-ubuntu2404        (ops/get.sh piped into bash, cloning a git
#                                    repo built from the files under test)
# Needs Docker with privileged containers (systemd runs as PID 1 inside), about
# 2 GB free RAM, and ~5–10 minutes per distro. Tests the files git would check
# out (tracked + new, not ignored), including uncommitted changes. Each install
# is limited to TIMEOUT seconds (default 1800).
set -euo pipefail
cd "$(dirname "$0")/../.."
DOCKER="${DOCKER:-docker}"
read -r -a DK <<<"$DOCKER"   # as an array, for command arrays below
LOG_DIR="${LOG_DIR:-${TMPDIR:-/tmp}/deepconsol-installer-test}"
mkdir -p "$LOG_DIR"

declare -A BASE=(
  [debian12]=debian:12 [debian13]=debian:13
  [ubuntu2204]=ubuntu:22.04 [ubuntu2404]=ubuntu:24.04 [ubuntu2604]=ubuntu:26.04
  [alma8]=almalinux/8-init [alma9]=almalinux/9-init [alma10]=almalinux/10-init
  [rhel10]=registry.access.redhat.com/ubi10/ubi-init [rocky10]=rockylinux/rockylinux:10 [oracle10]=oraclelinux:10
  [debian11]=debian:11 [ubuntu2004]=ubuntu:20.04
  [get-ubuntu2404]=ubuntu:24.04 [rhel10-unregistered]=registry.access.redhat.com/ubi10/ubi-init
)
declare -A MODE=( [debian11]=refuse [ubuntu2004]=refuse [rhel10-unregistered]=refuse [get-ubuntu2404]=get )
# refuse targets: the message bootstrap must stop with, and any setup first.
declare -A EXPECT=(
  [debian11]="too old for automatic installation" [ubuntu2004]="too old for automatic installation"
  [rhel10-unregistered]="probably not registered with Red Hat"
)
declare -A PREP=( [rhel10-unregistered]="rm -f /etc/yum.repos.d/*.repo" )
DISTROS=("$@")
[ ${#DISTROS[@]} -gt 0 ] || DISTROS=(debian12 debian13 ubuntu2204 ubuntu2404 ubuntu2604 alma8 alma9 alma10 rhel10 rocky10 oracle10 debian11 ubuntu2004 rhel10-unregistered get-ubuntu2404)

SRC_TAR="$LOG_DIR/src.tar"
git ls-files -co --exclude-standard -z | tar --null -T - -cf "$SRC_TAR"
# For the one-line test: the same files as a git repo, for get.sh to clone.
GIT_TAR="$LOG_DIR/src-git.tar"
make_git_tar() {
  local t; t="$(mktemp -d)"
  tar -xf "$SRC_TAR" -C "$t"
  git -C "$t" init -q -b main
  git -C "$t" add -A
  git -C "$t" -c user.name=test -c user.email=test@example.invalid commit -qm "installer test"
  tar -cf "$GIT_TAR" -C "$t" .
  rm -rf -- "$t"
}

# Runs inside the container as the test user, after bootstrap.
VERIFY='
set -u; cd "$APPDIR"; fail=0
ok(){ echo "  OK    $*"; }; bad(){ echo "  FAIL  $*"; fail=1; }
E=$(grep ^SEED_ADMIN_EMAIL= .env|cut -d= -f2-); P=$(grep ^SEED_ADMIN_PASSWORD= .env|cut -d= -f2-)
code=$(curl -sk -o /tmp/login.json -w "%{http_code}" -H "content-type: application/json" \
  -d "{\"email\":\"$E\",\"password\":\"$P\"}" https://127.0.0.1/api/auth/login || true)
[ "$code" = 200 ] && grep -q "\"role\":\"admin\"" /tmp/login.json && ok "admin login via nginx (HTTPS 200)" || bad "admin login via nginx: HTTP $code"
units="deepconsol-api deepconsol-worker deepconsol-web nginx"
for u in redis redis-server valkey; do systemctl cat "$u.service" >/dev/null 2>&1 && [ "$(systemctl show -p Id --value $u)" = "$u.service" ] && units="$units $u"; done
units="$units $(systemctl list-unit-files --no-legend "postgresql*.service" | awk "{print \$1}" | grep -vE "@|^postgresql.service$" | sed "s/.service//" | head -1)"
systemctl list-unit-files --no-legend postgresql.service | grep -q enabled && units="$units postgresql"
for u in $units; do e=$(systemctl is-enabled $u 2>/dev/null); a=$(systemctl is-active $u)
  { [ "$a" = active ] && [[ "$e" =~ ^(enabled|static|alias)$ ]]; } && ok "$u enabled=$e active=$a" || bad "$u enabled=$e active=$a"; done
RU=$(grep ^REDIS_URL= .env|cut -d= -f2-); RP=${RU#*://}; RP=${RP%@*}; RP=${RP#*:}
CLI=redis-cli; command -v redis-cli >/dev/null || CLI=valkey-cli
[ "$($CLI -h 127.0.0.1 ping 2>&1 | head -1)" != PONG ] && ok "redis rejects unauthenticated clients ($CLI)" || bad "redis accepts clients without a password"
[ "$(REDISCLI_AUTH=$RP VALKEYCLI_AUTH=$RP $CLI -h 127.0.0.1 ping 2>&1)" = PONG ] && ok "redis accepts the .env password" || bad "redis rejects the .env password"
echo "  INFO  node $(node -v), $(psql -V | head -1), nginx $(nginx -v 2>&1 | cut -d/ -f2)"
[ "$(stat -c %a .env)" = 600 ] && ok ".env mode 600" || bad ".env mode $(stat -c %a .env)"
exit $fail
'

# Runs inside a "refuse" container after bootstrap has failed.
UNCHANGED='
fail=0
for c in psql nginx node redis-server git; do command -v $c >/dev/null && { echo "  FAIL  $c was installed"; fail=1; }; done
[ -e /home/dev/deepconsol/.env ] && { echo "  FAIL  .env was written"; fail=1; }
[ $fail = 0 ] && echo "  OK    nothing was installed or written"
exit $fail
'

declare -A RESULT
for d in "${DISTROS[@]}"; do
  base="${BASE[$d]:-}"; [ -n "$base" ] || { echo "unknown target: $d" >&2; exit 2; }
  mode="${MODE[$d]:-install}"
  case "$base" in almalinux/*|rockylinux/*|oraclelinux:*|*/ubi*) fam=el ;; *) fam=debian ;; esac
  img="deepconsol-installer-test:$d"; name="deepconsol-installer-test-$d"; log="$LOG_DIR/$d.log"
  echo "=== $d (${base}, ${mode}) — log: $log"
  if [ "$mode" = refuse ]; then
    # Bootstrap must stop at the OS check, so no systemd is needed, and these
    # EOL releases may no longer get packages: a plain image, a test user and
    # a pass-through sudo are enough.
    $DOCKER run --rm -d --name "$name" "$base" sleep 3600 >/dev/null
    $DOCKER exec "$name" sh -c 'useradd -m -s /bin/bash dev && printf "#!/bin/sh\nexec \"\$@\"\n" >/usr/local/bin/sudo && chmod 755 /usr/local/bin/sudo'
    [ -z "${PREP[$d]:-}" ] || $DOCKER exec "$name" sh -c "${PREP[$d]}"
  else
    if ! $DOCKER build -q -f "ops/test/Dockerfile.$fam" --build-arg "BASE=${base}" -t "$img" ops/test >"$log" 2>&1; then
      echo "  image build FAILED; last lines:"; tail -5 "$log" | sed 's/^/    /'
      RESULT[$d]=FAIL; continue
    fi
    $DOCKER run --rm -d --name "$name" --privileged --cgroupns=private \
      --tmpfs /run --tmpfs /run/lock "$img" >/dev/null
    for _ in $(seq 1 60); do
      s=$($DOCKER exec "$name" systemctl is-system-running 2>/dev/null || true)
      [[ "$s" =~ ^(running|degraded)$ ]] && break; sleep 2
    done
  fi
  start=$(date +%s)
  if [ "$mode" = get ]; then
    # Like `curl …/get.sh | bash`: the script arrives on stdin, git isn't
    # installed yet, and get.sh clones the repo itself.
    [ -f "$GIT_TAR" ] || make_git_tar
    app=/home/dev/DeepConsol
    $DOCKER exec "$name" mkdir -p /srv/deepconsol.git
    $DOCKER cp "$GIT_TAR" "$name:/var/tmp/src-git.tar"
    $DOCKER exec "$name" tar -xf /var/tmp/src-git.tar -C /srv/deepconsol.git
    $DOCKER exec "$name" chown -R dev: /srv/deepconsol.git
    run=(timeout "${TIMEOUT:-1800}" "${DK[@]}" exec -i -u dev -w /home/dev -e DEEPCONSOL_REPO=/srv/deepconsol.git "$name" bash)
    in=ops/get.sh
  else
    app=/home/dev/deepconsol
    $DOCKER exec "$name" mkdir -p "$app"
    # /var/tmp, not /tmp: Debian 13 mounts a tmpfs over /tmp at boot, hiding files copied there.
    $DOCKER cp "$SRC_TAR" "$name:/var/tmp/src.tar"
    $DOCKER exec "$name" tar -xf /var/tmp/src.tar -C "$app"
    $DOCKER exec "$name" chown -R dev: "$app"
    # A hung install (e.g. a package waiting for input) fails instead of blocking.
    run=(timeout "${TIMEOUT:-1800}" "${DK[@]}" exec -u dev -w "$app" "$name" ./ops/bootstrap.sh)
    in=/dev/null
  fi
  if "${run[@]}" <"$in" >"$log" 2>&1; then
    echo "  bootstrap OK in $(( $(date +%s) - start ))s"
    if [ "$mode" = refuse ]; then
      echo "  FAIL  bootstrap should have refused this release"; RESULT[$d]=FAIL
    elif $DOCKER exec -u dev -e APPDIR="$app" "$name" bash -c "$VERIFY" | tee -a "$log"; then RESULT[$d]=PASS
    else RESULT[$d]=FAIL; fi
  elif [ "$mode" = refuse ]; then
    if grep -q "${EXPECT[$d]}" "$log" && $DOCKER exec "$name" bash -c "$UNCHANGED" | tee -a "$log"; then
      echo "  refused as expected: $(grep -m1 -B1 "${EXPECT[$d]}" "$log" | tr -s ' \n' ' ' | sed 's/\x1b\[[0-9;]*m//g; s/ERROR: //')"
      RESULT[$d]=PASS
    else
      echo "  bootstrap failed, but not with the expected refusal; last lines:"; tail -15 "$log" | sed 's/^/    /'
      RESULT[$d]=FAIL
    fi
  else
    echo "  bootstrap FAILED after $(( $(date +%s) - start ))s; last lines:"; tail -15 "$log" | sed 's/^/    /'
    RESULT[$d]=FAIL
  fi
  $DOCKER stop "$name" >/dev/null 2>&1 || true
done

echo; echo "=== Summary"; rc=0
for d in "${DISTROS[@]}"; do printf '  %-15s %s\n' "$d" "${RESULT[$d]}"; [ "${RESULT[$d]}" = PASS ] || rc=1; done
exit $rc
