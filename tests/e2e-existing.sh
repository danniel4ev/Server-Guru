#!/usr/bin/env bash
# Servers Server Guru did not build: one left by vps-bootstrap.sh 1.0.0, and one customized by hand.
. /root/tests/lib.sh; tx(){ expect /root/tests/tx.exp "$@"; }
ssh-keygen -q -t ed25519 -N '' -f /root/client_key; for u in deploy alice; do adduser --disabled-password --gecos '' $u >/dev/null; install -d -m 700 -o $u -g $u /home/$u/.ssh; install -m 600 -o $u -g $u /root/client_key.pub /home/$u/.ssh/authorized_keys; done; usermod -aG sudo deploy
echo '-- hand-made configuration'
sed -i '1i Port 2222\nAllowUsers alice deploy' /etc/ssh/sshd_config; printf 'Match User alice\n    X11Forwarding no\n' >> /etc/ssh/sshd_config; echo 'PasswordAuthentication yes' > /etc/ssh/sshd_config.d/50-cloud-init.conf; systemctl daemon-reload; systemctl restart ssh.socket 2>/dev/null; systemctl restart ssh; sleep 1
t 'starts on 2222' login 2222 deploy; cp -a /etc/ssh /tmp/ssh0
t 'declined hardening' no tx decline 2222 deploy ssh harden --user deploy; t 'every SSH file restored exactly' diff -r /etc/ssh /tmp/ssh0
t 'harden' tx verify 2222 deploy ssh harden --user deploy; t 'existing users kept' has 'AllowUsers alice deploy' cat /etc/ssh/sshd_config.d/00-server-guru.conf; t 'alice still gets in' login 2222 alice; t 'passwords off despite cloud-init' has 'passwordauthentication no' sshd -T
t 'move port' tx verify 2300 deploy ssh port 2300; t 'Match block survived' grep -q '^Match User alice' /etc/ssh/sshd_config; t '2222 closed' no login 2222 deploy; t '2300 open' login 2300 alice
echo '-- v1 server'
rm -rf /etc/ssh; cp -a /tmp/ssh0 /etc/ssh; sed -i '/^Port/d;/^AllowUsers/d' /etc/ssh/sshd_config; rm /etc/ssh/sshd_config.d/*
printf 'Port 48222\nPermitRootLogin no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nPubkeyAuthentication yes\nAuthenticationMethods publickey\nAllowUsers deploy\nMaxAuthTries 3\n' > /etc/ssh/sshd_config.d/00-vps-bootstrap.conf; systemctl daemon-reload; systemctl restart ssh.socket 2>/dev/null; systemctl restart ssh; sleep 1
t 'v1 recognized' has 'vps-bootstrap 1.0.0' g ssh status; t 'v1 port change' tx verify 48333 deploy ssh port 48333; t 'v1 file replaced' test ! -e /etc/ssh/sshd_config.d/00-vps-bootstrap.conf; t 'v1 policy carried over' has 'maxauthtries 3' sshd -T; t 'works' login 48333 deploy
for i in 1 2 3 4 5 6 7; do tx decline 48444 deploy ssh port 48444 >/dev/null; done; t 'seven quick rollbacks in a row: still reachable' login 48333 deploy; t 'ssh units healthy' hasnt ssh systemctl --failed --no-legend
echo '-- firewall on a server without one'
t 'enable keeps SSH' g --yes firewall enable; t 'active' has 'Status: active' ufw status; t 'SSH allowed' has 48333 ufw status; t 'still reachable' login 48333 deploy; t 'fail2ban install' g fail2ban install; t 'monitor enable' g monitor enable; t 'official Docker repository' g docker install official; t 'docker runs' docker run --rm hello-world
finish
