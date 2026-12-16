#!/usr/bin/env bash
# Everything you do to a server that is already running. Starts from the state e2e-setup.sh left, after a reboot.
. /root/tests/lib.sh
tx(){ expect /root/tests/tx.exp "$@"; }
etc_hash(){ (cd /etc && find . -type f ! -name '*.lock' ! -name '.pwd.lock' ! -name mtab ! -name resolv.conf -print0 | sort -z | xargs -0 sha256sum) | sha256sum; }
umount /etc/hostname /etc/hosts 2>/dev/null
echo '-- survives a reboot'
t 'key login on new port' login 48222 deploy; t 'port 22 closed' no login 22 deploy; t 'root refused' no login 48222 root
t 'password login refused' has 'Permission denied (publickey)' ssh -p 48222 -o PubkeyAuthentication=no -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null deploy@127.0.0.1
for s in ufw fail2ban docker nginx server-guru-monitor.timer certbot.timer apt-daily-upgrade.timer; do t "$s active" systemctl is-active "$s"; done
t 'firewall rules' has '48222/tcp' ufw status; t 'firewall has no port 22' hasnt '22/tcp                     ALLOW' ufw status
t 'fail2ban guards the new port' grep -q '^port = 48222$' /etc/fail2ban/jail.d/sshd.local; t 'deploy runs docker' runuser -u deploy -- docker ps
t 'timezone' has Europe/Berlin g system info; t 'installed command' eq "$(/usr/local/sbin/guru version)" 2.0.0
t 'audit has no failures' has '0 failed' g audit; t 'audit JSON parses' bash -c 'bash /root/server-guru.sh --json audit | jq -e ".fail==0 and .score>80"'; t 'status JSON parses' bash -c 'bash /root/server-guru.sh --json status | jq -e ".services.docker==true"'
t 'legacy --audit works' has Score g --audit
echo '-- dry run'
h=$(etc_hash); h0=$(hostname); for c in 'docker mirror https://mirror.example' 'docker defaults' 'ssh port 2200' 'ssh harden --keep-root-key' 'firewall allow 9999' 'firewall disable' 'nginx add dry.example.com --proxy 3000' 'user add dryuser --sudo' 'user docker deploy off' 'system hostname dry' 'fail2ban tune 3 5m 2h' 'backup schedule 02:00' 'system auto-updates off' 'monitor enable' 'undo' 'config set ALERT_CPU 50'; do t "dry: $c" g --dry-run $c; done
t 'dry run left /etc identical' eq "$(etc_hash)" "$h"; t 'dry run made no user' no id dryuser; t 'dry run kept hostname' eq "$(hostname)" "$h0"
echo '-- SSH transactions'
t 'needs a terminal' has 'real terminal' g --yes ssh port 50022
t 'declined change fails' no tx decline 50022 deploy ssh port 50022; t 'rolled back: old port works' login 48222 deploy; t 'rolled back: new port closed' no login 50022 deploy; t 'rolled back: firewall' hasnt 50022 ufw status
t 'VERIFIED without a login is refused' no tx nologin 50022 deploy ssh port 50022; t 'still on the old port' login 48222 deploy
GURU_ROLLBACK_AFTER=12s tx hang 50022 deploy ssh port 50022 >/dev/null; t 'installer killed mid-change: both ports open' login 50022 deploy; sleep 16
t 'timer restored the old port by itself' login 48222 deploy; t 'timer closed the new port' no login 50022 deploy
t 'verified change succeeds' tx verify 50022 deploy ssh port 50022; t 'new port works' login 50022 deploy; t 'old port closed' no login 48222 deploy
t 'fail2ban followed' grep -q '^port = 50022$' /etc/fail2ban/jail.d/sshd.local; t 'firewall followed' hasnt 48222 ufw status; t 'no rollback timer left' hasnt guru-ssh-rollback systemctl list-timers --no-pager
t 'hardening survived the port change' has 'passwordauthentication no' sshd -T
echo '-- users and keys'
key2=$(ssh-keygen -q -t ed25519 -N '' -f /root/k2; cat /root/k2.pub)
t 'add user' g user add bob --sudo --key "$key2" --no-password; t 'bob not yet admitted' no ssh -p 50022 -o BatchMode=yes -o StrictHostKeyChecking=no -i /root/k2 bob@127.0.0.1 true
t 'allow bob' tx verify 50022 deploy ssh allow bob; t 'bob admitted' ssh -p 50022 -o BatchMode=yes -o StrictHostKeyChecking=no -i /root/k2 bob@127.0.0.1 true
t 'disallow bob' tx verify 50022 deploy ssh disallow bob; t 'bob shut out' no ssh -p 50022 -o BatchMode=yes -o StrictHostKeyChecking=no -i /root/k2 bob@127.0.0.1 true
t 'second key' g ssh add-key deploy "$key2"; t 'duplicate key ignored' has 'already has' g ssh add-key deploy "$key2"; t 'private key refused' no g ssh add-key deploy "$(cat /root/k2)"
t 'remove second key' g --yes ssh remove-key deploy 2; t 'last key protected' no g --yes ssh remove-key deploy 1; t 'login still works' login 50022 deploy
t 'key file ownership' eq "$(stat -c '%U %a' /home/deploy/.ssh/authorized_keys)" 'deploy 600'
t 'delete needs --force' no g --yes user delete bob; t 'delete bob' g --force user delete bob --home; t 'bob gone' no id bob; t 'last admin protected' has 'last sudo user' g --force user delete deploy; t 'root protected' no g --force user delete root
echo '-- firewall and bans'
t 'allow with source' g firewall allow 9000/tcp --from 10.0.0.0/8 --comment 'app port'; t 'rule present' has '10.0.0.0/8' ufw status; t 'range' g firewall allow 6000:6010/udp; t 'deny SSH refused' no g firewall deny 50022; t 'bad port refused' no g firewall allow 70000; t 'injection refused' no g firewall allow '80;id'
n=$(ufw status numbered | grep 50022 | head -1 | sed -E 's/^\[ *([0-9]+)\].*/\1/'); t 'SSH rule protected' no g --yes firewall delete "$n"; n=$(ufw status numbered | grep 9000 | sed -E 's/^\[ *([0-9]+)\].*/\1/'); t 'delete rule' g --yes firewall delete "$n"; t 'rule gone' hasnt 10.0.0.0 ufw status; t 'SSH rule still there' has 50022 ufw status
t 'ban' g fail2ban ban 198.51.100.7; t 'ban reaches the firewall' has 198.51.100.7 ufw status; t 'unban' g fail2ban unban 198.51.100.7; t 'unban reaches the firewall' hasnt 198.51.100.7 ufw status
t 'trust' g fail2ban trust 192.0.2.5; t 'tune' g fail2ban tune 4 15m 2h; t 'trust kept after tune' has 192.0.2.5 cat /etc/fail2ban/jail.d/sshd.local
echo '-- nginx'
(cd /tmp && mkdir -p up && echo upstream-ok > up/index.html && exec python3 -m http.server 3005 --bind 127.0.0.1 -d up >/dev/null 2>&1) & web=$!; sleep 1
t 'proxy site' g nginx add app.example.com --proxy 3005 --www; t 'proxy serves' soon has upstream-ok curl -s -H 'Host: www.app.example.com' http://127.0.0.1; t 'duplicate refused' no g nginx add app.example.com --proxy 1
t 'static site' g nginx add site.example.com --static /var/www/site; t 'static serves' soon has 'is ready' curl -s -H 'Host: site.example.com' http://127.0.0.1; echo s > /var/www/site/.env; chmod 644 /var/www/site/.env; t 'dotfiles blocked' soon has 403 curl -s -H 'Host: site.example.com' http://127.0.0.1/.env
t 'redirect site' g nginx add old.example.com --redirect https://new.example.com; t 'redirects' soon has 'https://new.example.com/a' curl -sI -H 'Host: old.example.com' http://127.0.0.1/a
t 'version hidden' hasnt 'nginx/1' curl -sI http://127.0.0.1; t 'injection refused' no g nginx add 'x.com;}' --proxy 80
echo 'bogus_directive on;' > /etc/nginx/conf.d/zz.conf; t 'broken config: add fails' no g nginx add bad.example.com --proxy 80; t 'broken config: site rolled back' test ! -e /etc/nginx/sites-available/bad.example.com; t 'broken config: audit notices' has 'Nginx configuration is broken' g audit; rm /etc/nginx/conf.d/zz.conf
t 'disable' g --yes nginx disable old.example.com; t 'enable' g nginx enable old.example.com; t 'remove' g --yes nginx remove old.example.com; t 'removed' test ! -e /etc/nginx/sites-available/old.example.com; t 'undo removal' g --yes undo; t 'site back' soon has new.example.com curl -sI -H 'Host: old.example.com' http://127.0.0.1/; t 'traffic summary' has 'Requests by address' g nginx top
mkdir -p /etc/letsencrypt/live/soon.example.com; openssl req -x509 -newkey rsa:2048 -nodes -days 5 -subj /CN=x -keyout /dev/null -out /etc/letsencrypt/live/soon.example.com/cert.pem 2>/dev/null; t 'certificate expiry listed' has 'soon.example.com ' g ssl list; t 'audit flags it' has 'soon.example.com expires in' g audit; rm -r /etc/letsencrypt/live/soon.example.com; t 'issue refuses unresolvable domain' no g ssl issue app.example.com
echo '-- docker'
t 'defaults idempotent' has 'already set' g docker defaults; t 'self-test' g docker test; docker run -d --name leaky -p 0.0.0.0:8099:80 nginx:alpine >/dev/null; t 'exposed container found' has leaky g docker exposed; t 'audit warns about it' has 'past the firewall: leaky' g audit
t 'mirror set' g docker mirror https://mirror.example; t 'mirror kept other settings' jq -e '."live-restore" and .ip=="127.0.0.1" and ."registry-mirrors"==["https://mirror.example"]' /etc/docker/daemon.json; t 'container survived restart' has running docker inspect -f '{{.State.Status}}' leaky
mkdir -p /etc/systemd/system/docker.service.d; printf '[Service]\nExecStartPre=/bin/sh -c "! grep -q breakme /etc/docker/daemon.json"\n' > /etc/systemd/system/docker.service.d/t.conf; systemctl daemon-reload
t 'rejected settings fail' no g docker mirror https://breakme.example; t 'rejected settings restored' grep -q mirror.example /etc/docker/daemon.json; t 'docker back up' docker ps; rm -r /etc/systemd/system/docker.service.d; systemctl daemon-reload
t 'undo mirror' g --yes undo; t 'mirror undone' jq -e 'has("registry-mirrors")|not' /etc/docker/daemon.json; t 'logs' g docker logs leaky 5; t 'restart container' g docker restart leaky; t 'unknown container' no g docker stop nope
mkdir -p /root/stack; printf 'services:\n  w:\n    image: nginx:alpine\n' > /root/stack/compose.yml; t 'compose update' g --yes docker update /root/stack; docker compose --project-directory /root/stack down >/dev/null 2>&1; docker rm -f leaky >/dev/null
echo '-- backups'
mkdir -p /opt/app; echo v1 > /opt/app/data; mkdir -p /etc/server-guru/backup.d; echo 'echo dump > "$GURU_DUMP_DIR/db.sql"' > /etc/server-guru/backup.d/db.sh
t 'create' g backup create; t 'verify' g backup verify latest; t 'hook dump included' has dumps/db.sql g backup contents latest; t 'backup excludes itself' hasnt lib/server-guru/backups g backup contents latest; echo v2 > /opt/app/data
t 'side restore' g backup restore latest --to /tmp/r; t 'side restore content' eq "$(cat /tmp/r/opt/app/data)" v1; t 'live file untouched' eq "$(cat /opt/app/data)" v2
t 'in-place needs --force' no g --yes backup restore latest --in-place opt/app; t 'in-place restore' g --force backup restore latest --in-place opt/app; t 'in-place content' eq "$(cat /opt/app/data)" v1
g config set BACKUP_KEEP 1 >/dev/null; sleep 1; g backup create >/dev/null; t 'retention' eq "$(ls /var/lib/server-guru/backups/*.tar.gz | wc -l)" 1; t 'add path' g backup add-path /srv; t 'pseudo fs refused' no g backup add-path /proc
t 'schedule' g backup schedule 02:30; t 'timer armed' has 02:30 systemctl list-timers --no-pager server-guru-backup.timer; t 'service runs a backup' systemctl start server-guru-backup.service
echo x >> "$(ls /var/lib/server-guru/backups/*.tar.gz)"; t 'tampering detected' no g backup verify latest; t 'tampered restore refused' no g backup restore latest; echo 'exit 3' > /etc/server-guru/backup.d/db.sh; t 'failing hook stops the backup' no g backup create; rm /etc/server-guru/backup.d/db.sh
echo '-- monitoring'
cat > /tmp/hook.py <<'P'
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(s):
        open('/tmp/hooks','ab').write(s.path.encode()+b' '+s.rfile.read(int(s.headers['Content-Length']))+b'\n'); s.send_response(200); s.end_headers()
    def log_message(s,*a): pass
http.server.HTTPServer(('127.0.0.1',3006),H).serve_forever()
P
python3 /tmp/hook.py & hook=$!; sleep 1; systemctl stop server-guru-monitor.timer
t 'test without channel fails' no g monitor test; t 'webhook' g monitor webhook http://127.0.0.1:3006/hook json; t 'test message' g monitor test; t 'webhook JSON valid' bash -c 'tail -1 /tmp/hooks | cut -d" " -f2- | jq -e .text'
t 'telegram' g monitor telegram 123:abc -100; g config set TELEGRAM_API http://127.0.0.1:3006 >/dev/null; g monitor test >/dev/null; t 'telegram request' grep -q '/bot123:abc/sendMessage chat_id=-100&text=' /tmp/hooks; t 'token hidden in config list' hasnt 123:abc g config list; t 'token not logged' hasnt 123:abc cat /var/log/server-guru.log; g config unset TELEGRAM_TOKEN >/dev/null
g config set ALERT_AFTER 1 >/dev/null; t 'watch URL' g monitor watch http://127.0.0.1:1/; systemctl stop nginx; g monitor run; t 'service alert' grep -q 'Service nginx is down' /tmp/hooks; t 'URL alert' grep -q '127.0.0.1:1/ answered' /tmp/hooks; systemctl start nginx; g monitor run; t 'recovery alert' grep -q 'RECOVERED: service-nginx' /tmp/hooks; t 'unwatch' g monitor unwatch http://127.0.0.1:1/
t 'history' has CPU g monitor history 24; t 'bad limit refused' no g config set ALERT_CPU abc; t 'unknown key refused' no g config set FOO 1
echo '-- system'
t 'hostname' g system hostname box2; t 'hostname applied' eq "$(hostname)" box2; t 'hosts updated' has '127.0.1.1 box2' cat /etc/hosts; t 'bad hostname' no g system hostname 'a b'; t 'ssh cannot be stopped' no g --yes service stop ssh; t 'service restart' g service restart fail2ban
(exec 5>/run/server-guru.lock; flock 5; t 'second change is locked out' has 'Another Server Guru' g docker defaults)
mkdir /tmp/stub; for c in swapon swapoff mkswap sysctl; do printf '#!/bin/sh\necho %s "$@" >> /tmp/stub.log\n' $c > /tmp/stub/$c; done; printf '#!/bin/sh\nexit 1\n' > /tmp/stub/systemd-detect-virt; chmod +x /tmp/stub/*
t 'swap refused in containers' has 'host controls swap' g --yes swap set 1G; cp /etc/fstab /tmp/fstab0; PATH=/tmp/stub:$PATH t 'swap set (stubbed kernel)' g --yes swap set 64M; t 'swap file size and mode' eq "$(stat -c '%s %a' /swapfile-guru)" '67108864 600'; t 'fstab entry once' eq "$(grep -c swapfile-guru /etc/fstab)" 1
PATH=/tmp/stub:$PATH t 'swap remove' g --yes swap remove; t 'fstab back' cmp /etc/fstab /tmp/fstab0; PATH=/tmp/stub:$PATH t 'tune apply (stubbed kernel)' g --yes tune apply; t 'tune file' test -f /etc/sysctl.d/99-server-guru.conf; t 'tune remove' g tune remove
printf '#!/bin/sh\nexit 1\n' > /tmp/stub/sysctl; PATH=/tmp/stub:$PATH t 'rejected tuning fails' no g --yes tune apply; t 'rejected tuning removed' test ! -e /etc/sysctl.d/99-server-guru.conf
cp -a /etc/apt/sources.list.d /tmp/src0; printf 'Types: deb\nURIs: http://archive.ubuntu.com/ubuntu/\nSuites: noble\nComponents: main\nArchitectures: amd64\nSigned-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg\n' > /etc/apt/sources.list.d/t.sources; cp /etc/apt/sources.list.d/t.sources /tmp/t.sources
t 'bad APT mirror fails' no g system apt-mirror https://127.0.0.1:9/ubuntu; t 'APT sources restored' cmp /etc/apt/sources.list.d/t.sources /tmp/t.sources; rm /etc/apt/sources.list.d/t.sources
echo '-- terminal UI'; expect /root/tests/tui.exp > /root/tui.log 2>&1; rc=$?; t 'dashboard and menu' eq "$rc" 0; t 'snapshot view' has 'Needs attention' g dashboard --once; t 'no leftover collector' no pgrep -f 'server-guru.sh dashboard'
echo '-- setup again on a running server'; expect /root/tests/resetup.exp > /root/resetup.log 2>&1; rc=$?; t 'setup is safe to re-run' eq "$rc" 0; ((rc==0)) || tail -30 /root/resetup.log; t 'sites kept' soon has upstream-ok curl -s -H 'Host: app.example.com' http://127.0.0.1; t 'SSH unchanged' login 50022 deploy
t 'uninstall' g --yes uninstall; t 'command gone' test ! -e /usr/local/sbin/guru; t 'backups kept' test -d /var/lib/server-guru/backups
kill $web $hook; finish
