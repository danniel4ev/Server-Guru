#!/usr/bin/env bash
# Pure-function tests: the script is sourced, so nothing runs.
. /root/tests/lib.sh; . "$GURU"; set +e; trap - ERR; ui_init; tmpd
VAR=$TMPD/var; ETC=$TMPD/etc; CONF=$ETC/config; LOG=$TMPD/log; mkdir -p "$VAR" "$ETC"; shopt -s nullglob
for v in 1 22 65535; do t "port $v" valid_port $v; done; for v in 0 65536 99999 abc '' 22x -1; do t "port rejects '$v'" no valid_port "$v"; done
for v in deploy _x a-b a1; do t "user $v" valid_user $v; done; for v in Root 1a 'a b' 'a;id' -x ''; do t "user rejects '$v'" no valid_user "$v"; done
for v in example.com a.b-c.io xn--mgbh0fb.com; do t "domain $v" valid_domain $v; done; for v in localhost ../x 'a.com;' -a.com a..com '' 'a.com b'; do t "domain rejects '$v'" no valid_domain "$v"; done
for v in 1.2.3.4 10.0.0.0/8 ::1 2001:db8::/32; do t "ip $v" valid_ip $v; done; for v in 1.2.3 256.1.1.1 1.2.3.4/33 'x' '1.2.3.4;' 2001:db8::/129; do t "ip rejects '$v'" no valid_ip "$v"; done
ssh-keygen -q -t ed25519 -N '' -f $TMPD/k; ssh-keygen -q -t rsa -b 2048 -N '' -f $TMPD/r2; ssh-keygen -q -t rsa -b 3072 -N '' -f $TMPD/r3
t 'key ed25519' valid_pubkey "$(<$TMPD/k.pub)"; t 'key rsa 3072' valid_pubkey "$(<$TMPD/r3.pub)"; t 'key rejects rsa 2048' no valid_pubkey "$(<$TMPD/r2.pub)"
t 'key rejects private key' no valid_pubkey "$(<$TMPD/k)"; t 'key rejects options prefix' no valid_pubkey "command=\"x\" $(<$TMPD/k.pub)"; t 'key rejects garbage' no valid_pubkey 'ssh-ed25519 AAAA'; t 'key rejects two lines' no valid_pubkey "$(cat $TMPD/k.pub $TMPD/r3.pub)"
hbytes 0; t 'bytes 0' eq "$OUT" '0 B'; hbytes 1536; t 'bytes 1.5 KB' eq "$OUT" '1.5 KB'; hbytes 8589934592; t 'bytes 8 GB' eq "$OUT" '8.0 GB'
pad 'é●' 5; t 'pad counts characters' eq "${#OUT}" 5; pad abcdefgh 4; t 'pad truncates' eq "$OUT" 'abc…'
spark 100 0 50 100; t 'spark scales' eq "$OUT" '▁▄█'; spark 0 0 0; t 'spark all zero' eq "$OUT" '▁▁'
json_str $'a"b\\c\nd'; t 'json escapes' eq "$OUT" '"a\"b\\c\nd"'
conf_set ALERT_CPU 80; conf_set WEBHOOK_URL 'https://x/y?a=b=c'; t 'config keeps =' eq "$(conf_get WEBHOOK_URL)" 'https://x/y?a=b=c'; conf_set ALERT_CPU ''; t 'config default after unset' eq "$(conf_get ALERT_CPU 90)" 90; t 'config is private' eq "$(stat -c %a $CONF)" 600
echo old > $TMPD/f; chmod 640 $TMPD/f; ln -s f $TMPD/l
change_begin t; write_file $TMPD/f 644 <<< new; write_file $TMPD/g 644 <<< created; remove_file $TMPD/l; t 'write applied' eq "$(<$TMPD/f)" new; d=$CHANGE; change_abort
t 'abort restores content' eq "$(<$TMPD/f)" old; t 'abort restores mode' eq "$(stat -c %a $TMPD/f)" 640; t 'abort removes created' test ! -e $TMPD/g; t 'abort restores symlink' eq "$(readlink $TMPD/l)" f
DRY=1; write_file $TMPD/f 644 <<< nope >/dev/null; run x touch $TMPD/ran >/dev/null; mut touch $TMPD/ran >/dev/null; DRY=0; t 'dry run writes nothing' eq "$(<$TMPD/f)" old; t 'dry run executes nothing' test ! -e $TMPD/ran
t 'run returns the exit code' eq "$(run x bash -c 'exit 7' >/dev/null 2>&1; echo $?)" 7
NOTES=''; notify(){ NOTES+="$1;"; }; mkdir -p $VAR/alerts; for i in 1 2 3 4; do alert cpu 1 hot; done; t 'alert fires once after 3' eq "$NOTES" 'ALERT: hot;'; alert cpu 0 ''; alert cpu 0 ''; t 'alert recovers once' eq "$NOTES" 'ALERT: hot;RECOVERED: cpu;'
NOTES=''; alert mem 1 m; alert mem 0 ''; t 'blip stays silent' eq "$NOTES" ''
SSHD_D=$TMPD/sshd.d; mkdir $SSHD_D; SSHD_OURS=$SSHD_D/00-server-guru.conf; printf 'Port 2222\nAllowUsers a\nMatch User b\n  AllowUsers b\n' > $SSHD_D/50-x.conf; cp /etc/ssh/sshd_config $TMPD/orig
ssh_neutralize port; ssh_neutralize allowusers; t 'ssh: global directives commented, Match kept' eq "$(<$SSHD_D/50-x.conf)" $'#server-guru# Port 2222\n#server-guru# AllowUsers a\nMatch User b\n  AllowUsers b'; t 'ssh: untouched file identical' cmp /etc/ssh/sshd_config $TMPD/orig
C='Connection from 1.1.1.1 port 5 on 2.2.2.2 port 22 rdomain ""'; A='Accepted publickey for deploy from 1.1.1.1 port 5 ssh2: ED25519 x'
t 'login on the old port does not count' no login_seen deploy 48222 <<< "$C"$'\n'"$A"; t 'login on the new port counts' login_seen deploy 22 <<< "$C"$'\n'"$A"; t 'login counts without verbose logs' login_seen deploy 48222 <<< "$A"; t 'other user does not count' no login_seen bob 22 <<< "$A"
finish; rc=$?; rm -rf "$TMPD"; exit $rc
