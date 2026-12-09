#!/usr/bin/env bash
# Daltoncycles sunucu guvenlik / arka kapi taramasi. Hicbir seyi degistirmez, sadece raporlar.
#   curl -fsSL https://raw.githubusercontent.com/Drutheil/daltoncycles-surum/main/guvenlik-tara.sh | bash
export LC_ALL=C.UTF-8
# Windows ekraninda renk kodlari ve ozel isaretler bozuk gorundugu icin duz yazi kullanilir.
Y=""; S=""; K=""; N=""
uyari=0; tehlike=0
iyi()  { echo "  [TAMAM]   $*"; }
dikkat(){ echo "  [DİKKAT]  $*"; uyari=$((uyari+1)); }
kotu() { echo "  [TEHLİKE] $*"; tehlike=$((tehlike+1)); }
baslik(){ echo; echo "${S}== $* ==${N}"; }

echo; echo "  DALTONCYCLES SUNUCU GÜVENLİK TARAMASI  ($(hostname), $(date '+%d.%m.%Y %H:%M'))"

baslik "1. Dışarıya açık portlar"
BILINEN='sshd|livekit|python3?|wireguard|AdGuardHome|systemd-resolve|chronyd|dhclient|systemd-network|unbound|caddy'
while read -r proto adres surec; do
  if echo "$surec" | grep -Eq "$BILINEN"; then echo "    $proto $adres  $surec"
  elif [ -z "$surec" ] && echo "$adres" | grep -Eq ':51820$'; then echo "    $proto $adres  wireguard (VPN)"
  elif echo "$adres" | grep -Eq '^(127\.|\[::1\])'; then echo "    $proto $adres  $surec (sadece içeriden)"
  else kotu "Tanınmayan açık port: $proto $adres  $surec"; fi
done < <(ss -Htulpn 2>/dev/null | awk '{p=$7; sub(/.*\(\("/,"",p); sub(/".*/,"",p); print $1, $5, p}' | sort -u)
[ "$(ss -Htulpn 2>/dev/null | wc -l)" -gt 0 ] || dikkat "Port listesi alınamadı"

baslik "2. Giriş anahtarları (authorized_keys)"
n=""
for d in /root $(awk -F: '$3>=1000 && $7!~/(nologin|false)/{print $6}' /etc/passwd); do
  f="$d/.ssh/authorized_keys"; [ -s "$f" ] || continue
  n=$(grep -cEv '^\s*(#|$)' "$f"); toplamAnahtar=1
  echo "    $f: $n anahtar"
  grep -Ev '^\s*(#|$)' "$f" | awk '{print "      - " $1 " ..." substr($2,length($2)-11) "  " $3}'
  grep -Eq 'command=|from=' "$f" && dikkat "$f içinde özel komutlu anahtar var, sen eklemediysen sil"
done
[ "${toplamAnahtar:-}" ] || iyi "Hiç anahtar yok (sadece şifreyle giriliyor)"
echo "    (Listede tanımadığın bir anahtar varsa birisi arka kapı bırakmış olabilir.)"

baslik "3. Kullanıcılar"
r=$(awk -F: '$3==0 && $1!="root"{print $1}' /etc/passwd); [ -n "$r" ] && kotu "root yetkili gizli kullanıcı: $r" || iyi "root yetkisi sadece root'ta"
awk -F: '$7!~/(nologin|false|sync|halt|shutdown)$/{print "    giriş yapabilen: " $1 " (" $7 ")"}' /etc/passwd
s=$(grep -rhEv '^\s*(#|$|Defaults|@include)' /etc/sudoers /etc/sudoers.d 2>/dev/null | grep -Ev '^(root|%sudo|%admin)\s' | grep -Ev '^\s*$'); [ -n "$s" ] && dikkat "Ek sudo yetkisi: $s" || iyi "Ek sudo yetkisi yok"

baslik "4. Zamanlanmış görevler (cron)"
c=$( (crontab -l -u root 2>/dev/null; for u in $(cut -d: -f1 /etc/passwd); do crontab -l -u "$u" 2>/dev/null | sed "s/^/[$u] /"; done; grep -hEv '^\s*(#|$|SHELL|PATH|MAILTO)' /etc/cron.d/* 2>/dev/null) | grep -Ev '^\s*(#|$)' | sort -u)
grep -Eq 'curl|wget|nc |bash -i|/dev/tcp|base64|python.*-c' <<<"$c" && kotu "Şüpheli cron görevi:" || true
[ -n "$c" ] && echo "$c" | sed 's/^/    /' || iyi "Ek cron görevi yok"

baslik "5. Kendi kurulan servisler"
for f in /etc/systemd/system/*.service; do
  [ -f "$f" ] && [ ! -L "$f" ] || continue; ad=$(basename "$f" .service)
  case "$ad" in snap.*) continue;; esac
  dpkg -S "$f" >/dev/null 2>&1 && continue
  case "$ad" in livekit|daltoncycles-aile|daltoncycles-asistan|AdGuardHome|wg-quick*|daltoncycles-*) echo "    $ad (bizim)";;
    *) dikkat "Tanınmayan servis: $ad -> $(grep -m1 ExecStart "$f" | cut -c1-90)";; esac
done

baslik "6. Değiştirilmiş sistem programları (arka kapı belirtisi)"
if command -v dpkg >/dev/null; then
  d=$(dpkg --verify 2>/dev/null | grep -Ev ' c /|^missing|/usr/share/' | grep -E ' /(usr/)?s?bin/|libpam|/security/pam_|libc\.so|/sshd|libkeyutils|libsystemd' | head -20)
  [ -n "$d" ] && { kotu "Paket dosyası sonradan değişmiş:"; echo "$d" | sed 's/^/      /'; } || iyi "Sistem programları orijinal"
fi
[ -s /etc/ld.so.preload ] && kotu "/etc/ld.so.preload dolu (rootkit belirtisi): $(cat /etc/ld.so.preload)" || iyi "ld.so.preload temiz"
p=$(for e in /proc/[0-9]*/exe; do l=$(readlink "$e" 2>/dev/null) || continue; case "$l" in /tmp/*|/dev/shm/*|/var/tmp/*|*" (deleted)") pid=${e#/proc/}; pid=${pid%/exe}; echo "$l (pid $pid: $(tr '\0' ' ' </proc/$pid/cmdline 2>/dev/null | cut -c1-60))";; esac; done | grep -Ev 'memfd:|/usr/lib/|/usr/bin/|/usr/sbin/' | head)
[ -n "$p" ] && { kotu "Geçici klasörden ya da silinmiş dosyadan çalışan program:"; echo "$p" | sed 's/^/      /'; } || iyi "Şüpheli çalışan program yok"
yuk=$(top -bn2 -d1 2>/dev/null | awk '/^top -/{n++} n==2 && $1~/^[0-9]+$/ && $9+0>80 && $12!="top"{print $12" %"$9}'); [ -n "$yuk" ] && dikkat "İşlemciyi çok kullanan (madenci olabilir): $yuk" || iyi "Aşırı işlemci kullanan yok"

baslik "7. Giriş denemeleri"
if command -v journalctl >/dev/null; then
  b=$(journalctl -u ssh -u sshd --since "-24h" -o cat 2>/dev/null | grep -cE 'Failed password|Invalid user')
  echo "    Son 24 saatte başarısız giriş denemesi: $b"
  [ "$b" -gt 50 ] && dikkat "Çok sayıda şifre denemesi var (normal, internetteki botlar). fail2ban ve şifresiz giriş önerilir."
  echo "    Son başarılı girişler:"
  journalctl -u ssh -u sshd --since "-14d" -o short-iso 2>/dev/null | grep -E 'Accepted (publickey|password|keyboard)' | tail -10 \
    | sed -E 's/^([0-9-]+)T([0-9:]+).*Accepted ([a-z-]+) for ([^ ]+) from ([^ ]+) .*/      \1 \2  \4  \5  (\3)/'
  echo "    Giriş yapılan farklı IP adresleri (14 gün):"
  journalctl -u ssh -u sshd --since "-14d" -o cat 2>/dev/null | grep -oE 'Accepted [a-z-]+ for [^ ]+ from [0-9a-f.:]+' | awk '{print $6" ("$2")"}' | sort | uniq -c | sort -rn | sed 's/^/      /'
  journalctl -u ssh -u sshd --since "-14d" -o cat 2>/dev/null | grep -q 'Accepted password' && dikkat "Şifreyle yapılmış başarılı giriş var, yukarıdaki IP'ler senin mi kontrol et"
fi

baslik "8. SSH ve güvenlik ayarları"
sc=$(sshd -T 2>/dev/null)
grep -q '^passwordauthentication yes' <<<"$sc" && dikkat "Şifreyle giriş açık. Şifresiz anahtar kurduysan kapatmak daha güvenli." || iyi "Şifreyle giriş kapalı"
grep -q '^permitrootlogin yes' <<<"$sc" && dikkat "root şifreyle girebiliyor" || true
systemctl is-active -q fail2ban 2>/dev/null && iyi "fail2ban çalışıyor (deneme yapanları engeller)" || dikkat "fail2ban yok (şifre deneyenleri engellemiyor)"
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q active; then iyi "Güvenlik duvarı (ufw) açık"; else dikkat "Güvenlik duvarı (ufw) kapalı"; fi
u=$(apt-get -s upgrade 2>/dev/null | grep -c '^Inst.*security'); [ "$u" -gt 0 ] && dikkat "$u güvenlik güncellemesi bekliyor" || iyi "Güvenlik güncellemeleri tamam"
dpkg -l unattended-upgrades 2>/dev/null | grep -q '^ii' && iyi "Otomatik güvenlik güncellemesi kurulu" || dikkat "Otomatik güvenlik güncellemesi yok"

echo
if [ $tehlike -gt 0 ]; then echo "  ${K}SONUÇ: $tehlike ciddi bulgu, $uyari uyarı. Ekranın fotoğrafını Claude'a gönder.${N}"
elif [ $uyari -gt 0 ]; then echo "  ${S}SONUÇ: Arka kapı belirtisi yok. $uyari öneri var (menüde 9 ile düzeltilir).${N}"
else echo "  ${Y}SONUÇ: Temiz, bir sorun görünmüyor.${N}"; fi
echo
