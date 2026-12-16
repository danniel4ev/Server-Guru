# Shared helpers; every suite runs as root inside a disposable container.
PASS=0; FAIL=0; GURU=/root/server-guru.sh
g(){ bash "$GURU" "$@" </dev/null; }
t(){ # t "name" command... : passes when the command succeeds
  local name=$1 out rc=0; shift; out=$("$@" 2>&1) || rc=$?
  if ((rc==0)); then PASS=$((PASS+1)); printf 'ok    %s\n' "$name"; else FAIL=$((FAIL+1)); printf 'FAIL  %s (rc %s)\n' "$name" "$rc"; sed 's/^/        /' <<< "$out" | tail -20; fi
}
no(){ ! "$@"; }                                   # expected refusal
has(){ local want=$1 out; shift; out=$("$@" 2>&1) || true; [[ $out == *"$want"* ]] || { printf 'wanted: %s\ngot: %s\n' "$want" "$out"; return 1; }; }
hasnt(){ local want=$1 out; shift; out=$("$@" 2>&1) || true; [[ $out != *"$want"* ]] || { printf 'unwanted: %s\n%s\n' "$want" "$out"; return 1; }; }
eq(){ [[ $1 == "$2" ]] || { printf 'got [%s] want [%s]\n' "$1" "$2"; return 1; }; }
finish(){ printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"; ((FAIL==0)); }
login(){ ssh -p "$1" -o ControlPath=none -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -i /root/client_key "$2@127.0.0.1" "${3:-true}"; }
soon(){ local i; for i in {1..20}; do if "$@" >/dev/null 2>&1; then return 0; fi; sleep .3; done; "$@"; }   # nginx reloads are asynchronous
