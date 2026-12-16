#!/usr/bin/env bash
# Fresh server -> guided setup -> state checks. run.sh then reboots and runs e2e-manage.sh.
. /root/tests/lib.sh
umount /etc/hostname /etc/hosts 2>/dev/null; echo fresh > /etc/hostname; printf '127.0.0.1 localhost\n127.0.1.1 fresh\n' > /etc/hosts
ssh-keygen -q -t ed25519 -N '' -f /root/client_key
t 'refuses setup without a terminal' has 'real terminal' g setup
t 'refuses setup in dry-run' has 'no dry run' g --dry-run setup
expect /root/tests/setup.exp 48222 > /root/setup.log 2>&1; rc=$?
t 'setup wizard completes' test "$rc" -eq 0 -o "$rc" -eq 2; ((rc==0||rc==2)) || tail -40 /root/setup.log
t 'setup warnings' eq "$rc" 0; ((rc==0)) || { grep -aE '✖|▲' /root/setup.log; }
finish
