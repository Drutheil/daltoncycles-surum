#!/usr/bin/env bash
# Daltoncycles sunucusunu sikilastirir: fail2ban, otomatik guvenlik guncellemesi, root sifresi degisimi,
# (anahtar varsa ve onaylanirsa) sifreyle SSH girisini kapatma. Ses sunucusuna ve portlara dokunmaz.
set -u
export DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8
Y=$'\033[1;32m'; S=$'\033[1;33m'; N=$'\033[0m'
[ "$(id -u)" = 0 ] || { echo "root olarak calistir"; exit 1; }

echo; echo "${S}1) fail2ban ve otomatik güvenlik güncellemesi kuruluyor...${N}"
apt-get update -qq >/dev/null 2>&1
apt-get install -y -qq fail2ban unattended-upgrades >/dev/null 2>&1
cat > /etc/fail2ban/jail.d/daltoncycles.conf <<'J'
[sshd]
enabled = true
maxretry = 5
findtime = 10m
bantime = 1h
J
systemctl enable -q --now fail2ban && systemctl restart fail2ban
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'A'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
A
systemctl is-active -q fail2ban && echo "  ${Y}✔${N} fail2ban çalışıyor: 5 yanlış şifre deneyen 1 saat engellenir"
dpkg -l unattended-upgrades | grep -q '^ii' && echo "  ${Y}✔${N} Güvenlik güncellemeleri artık her gün kendiliğinden kurulacak"

echo; echo "${S}2) Bekleyen güvenlik güncellemeleri kuruluyor (birkaç dakika sürebilir)...${N}"
unattended-upgrade >/dev/null 2>&1 && echo "  ${Y}✔${N} Güncellemeler kuruldu" || echo "  ! Güncelleme sırasında sorun oldu, yarın kendisi tekrar dener"

echo; echo "${S}3) root şifresini değiştir${N}"
echo "   Eski şifre bir ekran görüntüsünde göründüğü için değiştirmen gerekiyor."
echo "   Yeni şifreyi iki kez yaz (yazarken ekranda görünmez). En az 12 karakter olsun."
if [ -t 0 ]; then
  for i in 1 2 3; do passwd root && break; done
else
  echo "   ! Bu ekranda şifre sorulamıyor, menüden tekrar dene."
fi

echo; echo "${S}4) Şifreyle girişi kapatma${N}"
if [ -s /root/.ssh/authorized_keys ] && [ -t 0 ]; then
  echo "   Bilgisayarındaki şifresiz anahtarla (menüde 5) giriş zaten çalışıyorsa, şifreyle girişi kapatmak"
  echo "   internetteki şifre deneme saldırılarını tamamen bitirir."
  echo "   DİKKAT: Sadece Sunucu.bat şifre sormadan bağlanıyorsa 'e' de. Emin değilsen 'h' de."
  read -rp "   Şifreyle giriş kapatılsın mı? (e/h): " c
  if [ "$c" = "e" ] || [ "$c" = "E" ]; then
    printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\nPermitRootLogin prohibit-password\n' > /etc/ssh/sshd_config.d/00-daltoncycles.conf
    if sshd -t 2>/dev/null; then systemctl reload ssh 2>/dev/null || systemctl reload sshd; echo "  ${Y}✔${N} Şifreyle giriş kapatıldı, sadece senin anahtarınla girilir"
    else rm -f /etc/ssh/sshd_config.d/00-daltoncycles.conf; echo "  ! Ayar doğrulanamadı, hiçbir şey değiştirilmedi"; fi
  else echo "   Değiştirilmedi."; fi
else
  echo "   Şifresiz anahtar kurulu değil, şifreyle giriş açık bırakıldı. Önce menüde 5'i yap."
fi
echo; echo "${Y}Bitti.${N}"; echo
