#!/usr/bin/env bash
# Runs every suite against disposable, real systemd Ubuntu containers. Needs Docker on this computer.
# Usage: tests/run.sh [ubuntu:24.04 ...]     KEEP=1 leaves the containers running for inspection.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
bases=("$@"); ((${#bases[@]})) || bases=(ubuntu:24.04); fail=0; names=()
tidy(){ if [[ -z ${KEEP:-} ]]; then for c in ${names[@]+"${names[@]}"}; do docker rm -fv "$c" >/dev/null 2>&1; done; fi; }
trap tidy EXIT
echo '== static'; bash -n server-guru.sh || exit 1
docker run --rm -e LC_ALL=C.UTF-8 -v "$PWD:/w:ro" koalaman/shellcheck:stable -S warning -s bash /w/server-guru.sh && echo 'shellcheck clean' || fail=1
boot(){ # NAME IMAGE
  names+=("$1"); docker run -d --name "$1" --label server-guru-test --privileged --cgroupns=private --tmpfs /run --tmpfs /run/lock -v /var/lib/docker -v /var/lib/containerd "$2" >/dev/null || return 1
  ready "$1"; docker cp -q server-guru.sh "$1:/root/"; docker cp -q tests "$1:/root/"
}
ready(){ for _ in {1..60}; do case $(docker exec "$1" systemctl is-system-running 2>/dev/null) in running|degraded) return 0;; esac; sleep 1; done; echo "$1 did not boot"; return 1; }
for base in "${bases[@]}"; do
  tag=server-guru-test:${base//[:\/]/-}; n=sg-${base//[^a-z0-9]/}-$$
  echo "== $base: image"; docker build -q --build-arg BASE="$base" -t "$tag" tests >/dev/null || { fail=1; continue; }
  boot "$n" "$tag" || { fail=1; continue; }
  echo "== $base: unit"; docker exec "$n" bash /root/tests/unit.sh | grep -v '^ok' ; ((PIPESTATUS[0])) && fail=1
  echo "== $base: setup"; docker exec "$n" bash /root/tests/e2e-setup.sh || { fail=1; echo "setup failed, skipping the rest for $base"; continue; }
  echo "== $base: reboot and manage"; docker restart -t 20 "$n" >/dev/null; ready "$n"; docker exec "$n" bash /root/tests/e2e-manage.sh || fail=1
  boot "$n-old" "$tag" || { fail=1; continue; }
  echo "== $base: existing v1 server"; docker exec "$n-old" bash /root/tests/e2e-existing.sh || fail=1
done
((fail)) && echo 'SOME TESTS FAILED' || echo 'ALL SUITES PASSED'; exit "$fail"
