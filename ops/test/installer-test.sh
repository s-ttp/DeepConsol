#!/usr/bin/env bash
# End-to-end installer test: runs ops/bootstrap.sh on fresh distros inside
# systemd-enabled containers, then checks the result (HTTPS login through
# nginx, every service enabled + active, Redis password enforced).
#
# Usage:
#   ops/test/installer-test.sh                  # all distros
#   ops/test/installer-test.sh alma9 debian12   # a subset
#   DOCKER="sudo docker" ops/test/installer-test.sh alma8
#
# Distros: debian12 ubuntu2204 ubuntu2404 alma8 alma9
# Needs Docker with privileged containers (systemd runs as PID 1 inside), about
# 2 GB free RAM, and ~5–10 minutes per distro. Tests the files git would check
# out (tracked + new, not ignored), including uncommitted changes. Each install
# is limited to TIMEOUT seconds (default 1800).
set -euo pipefail
cd "$(dirname "$0")/../.."
DOCKER="${DOCKER:-docker}"
LOG_DIR="${LOG_DIR:-${TMPDIR:-/tmp}/deepconsol-installer-test}"
mkdir -p "$LOG_DIR"

declare -A FAMILY=( [debian12]=debian [ubuntu2204]=debian [ubuntu2404]=debian [alma8]=el [alma9]=el )
declare -A BASE=( [debian12]=debian:12 [ubuntu2204]=ubuntu:22.04 [ubuntu2404]=ubuntu:24.04 [alma8]=almalinux/8-init [alma9]=almalinux/9-init )
DISTROS=("$@"); [ ${#DISTROS[@]} -gt 0 ] || DISTROS=(debian12 ubuntu2204 ubuntu2404 alma8 alma9)

SRC_TAR="$LOG_DIR/src.tar"
git ls-files -co --exclude-standard -z | tar --null -T - -cf "$SRC_TAR"

# Runs inside the container as the test user, after bootstrap.
VERIFY='
set -u; cd ~/deepconsol; fail=0
ok(){ echo "  OK    $*"; }; bad(){ echo "  FAIL  $*"; fail=1; }
E=$(grep ^SEED_ADMIN_EMAIL= .env|cut -d= -f2-); P=$(grep ^SEED_ADMIN_PASSWORD= .env|cut -d= -f2-)
code=$(curl -sk -o /tmp/login.json -w "%{http_code}" -H "content-type: application/json" \
  -d "{\"email\":\"$E\",\"password\":\"$P\"}" https://127.0.0.1/api/auth/login || true)
[ "$code" = 200 ] && grep -q "\"role\":\"admin\"" /tmp/login.json && ok "admin login via nginx (HTTPS 200)" || bad "admin login via nginx: HTTP $code"
units="deepconsol-api deepconsol-worker deepconsol-web nginx"
for u in redis redis-server; do systemctl cat "$u.service" >/dev/null 2>&1 && [ "$(systemctl show -p Id --value $u)" = "$u.service" ] && units="$units $u"; done
units="$units $(systemctl list-unit-files --no-legend "postgresql*.service" | awk "{print \$1}" | grep -vE "@|^postgresql.service$" | sed "s/.service//" | head -1)"
systemctl list-unit-files --no-legend postgresql.service | grep -q enabled && units="$units postgresql"
for u in $units; do e=$(systemctl is-enabled $u 2>/dev/null); a=$(systemctl is-active $u)
  { [ "$a" = active ] && [[ "$e" =~ ^(enabled|static|alias)$ ]]; } && ok "$u enabled=$e active=$a" || bad "$u enabled=$e active=$a"; done
RU=$(grep ^REDIS_URL= .env|cut -d= -f2-); RP=${RU#*://}; RP=${RP%@*}; RP=${RP#*:}
[ "$(redis-cli -h 127.0.0.1 ping 2>&1 | head -1)" != PONG ] && ok "redis rejects unauthenticated clients" || bad "redis accepts clients without a password"
[ "$(REDISCLI_AUTH=$RP redis-cli -h 127.0.0.1 ping 2>&1)" = PONG ] && ok "redis accepts the .env password" || bad "redis rejects the .env password"
[ "$(stat -c %a .env)" = 600 ] && ok ".env mode 600" || bad ".env mode $(stat -c %a .env)"
exit $fail
'

declare -A RESULT
for d in "${DISTROS[@]}"; do
  fam="${FAMILY[$d]:-}"; [ -n "$fam" ] || { echo "unknown distro: $d" >&2; exit 2; }
  img="deepconsol-installer-test:$d"; name="deepconsol-installer-test-$d"; log="$LOG_DIR/$d.log"
  echo "=== $d (${BASE[$d]}) — log: $log"
  $DOCKER build -q -f "ops/test/Dockerfile.$fam" --build-arg "BASE=${BASE[$d]}" -t "$img" ops/test >/dev/null
  $DOCKER run --rm -d --name "$name" --privileged --cgroupns=private \
    --tmpfs /run --tmpfs /run/lock "$img" >/dev/null
  for _ in $(seq 1 60); do
    s=$($DOCKER exec "$name" systemctl is-system-running 2>/dev/null || true)
    [[ "$s" =~ ^(running|degraded)$ ]] && break; sleep 2
  done
  $DOCKER exec "$name" mkdir -p /home/dev/deepconsol
  $DOCKER cp "$SRC_TAR" "$name:/tmp/src.tar"
  $DOCKER exec "$name" tar -xf /tmp/src.tar -C /home/dev/deepconsol
  $DOCKER exec "$name" chown -R dev: /home/dev/deepconsol
  start=$(date +%s)
  # A hung install (e.g. a package waiting for input) fails instead of blocking.
  if timeout "${TIMEOUT:-1800}" $DOCKER exec -u dev -w /home/dev/deepconsol "$name" ./ops/bootstrap.sh </dev/null >"$log" 2>&1; then
    echo "  bootstrap OK in $(( $(date +%s) - start ))s"
    if $DOCKER exec -u dev "$name" bash -c "$VERIFY" | tee -a "$log"; then RESULT[$d]=PASS; else RESULT[$d]=FAIL; fi
  else
    echo "  bootstrap FAILED after $(( $(date +%s) - start ))s; last lines:"; tail -15 "$log" | sed 's/^/    /'
    RESULT[$d]=FAIL
  fi
  $DOCKER stop "$name" >/dev/null 2>&1 || true
done

echo; echo "=== Summary"; rc=0
for d in "${DISTROS[@]}"; do printf '  %-11s %s\n' "$d" "${RESULT[$d]}"; [ "${RESULT[$d]}" = PASS ] || rc=1; done
exit $rc
