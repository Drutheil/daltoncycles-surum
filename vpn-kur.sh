#!/bin/bash
# Daltoncycles sunucusu: WireGuard VPN + AdGuard Home reklam engelleyici
# Ubuntu 24.04 icin. root olarak calistir:  bash vpn-kur.sh
# Ses sunucusuna (LiveKit) dokunmaz.
set -euo pipefail

AG=10.8.0.1          # sunucunun VPN icindeki adresi
AG_AG=10.8.0.0/24
PORT=51820
DIZIN=/etc/wireguard
KISILER=$DIZIN/kisiler
AGH=/opt/AdGuardHome

[ "$(id -u)" = 0 ] || { echo "root olarak calistir"; exit 1; }
yaz() { echo -e "\n\033[1;33m== $* ==\033[0m"; }

# ---- Yonetim sifresi (ekrana yazilmaz) ----
if [ -z "${SIFRE:-}" ]; then
  while true; do
    read -rsp "Reklam engelleyici yonetim sifresi (en az 8 karakter): " SIFRE; echo
    read -rsp "Tekrar: " S2; echo
    [ "$SIFRE" = "$S2" ] && [ ${#SIFRE} -ge 8 ] && break
    echo "Sifreler ayni degil ya da kisa, tekrar."
  done
fi

yaz "Paketler kuruluyor"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq wireguard qrencode curl iptables python3 >/dev/null

# ---- Dis arayuz ve adres ----
ARAYUZ=$(ip -4 route show default | awk '{print $5; exit}')
if [ -z "${DIS_IP:-}" ]; then
  DIS_IP=$(ip -4 addr show "$ARAYUZ" | awk '/inet /{sub(/\/.*/,"",$2); print $2; exit}')
  case "$DIS_IP" in 10.*|192.168.*|172.1[6-9].*|172.2?.*|172.3[01].*) DIS_IP=$(curl -4 -s https://api.ipify.org || echo "$DIS_IP");; esac
fi
echo "Arayuz: $ARAYUZ  Adres: $DIS_IP"

yaz "WireGuard"
mkdir -p "$KISILER"; chmod 700 "$DIZIN"
if [ ! -f "$DIZIN/sunucu.key" ]; then
  umask 077; wg genkey > "$DIZIN/sunucu.key"; wg pubkey < "$DIZIN/sunucu.key" > "$DIZIN/sunucu.pub"
fi
echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/90-vpn.conf
sysctl -q -p /etc/sysctl.d/90-vpn.conf
cat > "$DIZIN/wg0.conf" <<EOF
[Interface]
Address = $AG/24
ListenPort = $PORT
PrivateKey = $(cat "$DIZIN/sunucu.key")
PostUp = iptables -t nat -A POSTROUTING -s $AG_AG -o $ARAYUZ -j MASQUERADE; iptables -A FORWARD -i wg0 -j ACCEPT; iptables -A FORWARD -o wg0 -m state --state RELATED,ESTABLISHED -j ACCEPT
PostDown = iptables -t nat -D POSTROUTING -s $AG_AG -o $ARAYUZ -j MASQUERADE; iptables -D FORWARD -i wg0 -j ACCEPT; iptables -D FORWARD -o wg0 -m state --state RELATED,ESTABLISHED -j ACCEPT
EOF
# eski kisileri geri ekle
for f in "$KISILER"/*.peer; do [ -f "$f" ] && cat "$f" >> "$DIZIN/wg0.conf"; done
chmod 600 "$DIZIN/wg0.conf"
echo "$DIS_IP" > "$DIZIN/dis_ip"
systemctl enable -q wg-quick@wg0
systemctl restart wg-quick@wg0

# Guvenlik duvari (ufw aciksa)
if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
  ufw allow $PORT/udp >/dev/null
  ufw allow in on wg0 >/dev/null
  ufw route allow in on wg0 out on "$ARAYUZ" >/dev/null
fi

yaz "AdGuard Home"
if [ ! -x "$AGH/AdGuardHome" ]; then
  T=$(mktemp -d)
  curl -fsSL -o "$T/agh.tgz" https://github.com/AdguardTeam/AdGuardHome/releases/latest/download/AdGuardHome_linux_amd64.tar.gz
  tar xzf "$T/agh.tgz" -C /opt
  rm -rf "$T"
fi
# VPN arayuzu acilmadan baslamasin
mkdir -p /etc/systemd/system/AdGuardHome.service.d
cat > /etc/systemd/system/AdGuardHome.service.d/vpn.conf <<EOF
[Unit]
After=wg-quick@wg0.service
Requires=wg-quick@wg0.service
EOF
# Panel portu: 80 bossa 80, degilse 8080 (kurulum ekrani 3000'i kullaniyor)
if [ -f "$DIZIN/panel_port" ]; then PANEL=$(cat "$DIZIN/panel_port")
elif ss -ltnH | awk '{print $4}' | grep -qE '(^|:)80$'; then PANEL=8080
else PANEL=80; fi
echo "$PANEL" > "$DIZIN/panel_port"
YENI=0
if [ ! -f "$AGH/AdGuardHome.yaml" ]; then
  YENI=1
  # Ilk kurulum ekrani disaridan acilmasin
  iptables -I INPUT -p tcp --dport 3000 ! -i lo -j DROP
  "$AGH/AdGuardHome" -s install >/dev/null 2>&1 || true
fi
systemctl daemon-reload
systemctl restart AdGuardHome

if [ "$YENI" = 1 ]; then
  for i in $(seq 1 30); do curl -s -o /dev/null http://127.0.0.1:3000/ && break; sleep 1; done
  SIFRE="$SIFRE" AG="$AG" PANEL="$PANEL" python3 - <<'PY'
import json, os, urllib.request, urllib.error
def gonder(yol, veri):
    r = urllib.request.Request("http://127.0.0.1:3000" + yol, data=json.dumps(veri).encode(),
                               headers={"Content-Type": "application/json"}, method="POST")
    try:
        urllib.request.urlopen(r, timeout=20).read()
    except urllib.error.HTTPError as e:
        print("kurulum hatasi:", e.code, e.read().decode(errors="replace"))
        raise
gonder("/control/install/configure", {
    "web": {"ip": os.environ["AG"], "port": int(os.environ["PANEL"])},
    "dns": {"ip": os.environ["AG"], "port": 53},
    "username": "emre", "password": os.environ["SIFRE"],
})
PY
  iptables -D INPUT -p tcp --dport 3000 ! -i lo -j DROP || true
  sleep 3
fi

# Ayarlar: sifreli ust sunucular + listeler (API ile, her calistirmada guncel)
for i in $(seq 1 30); do curl -s -o /dev/null "http://$AG:$PANEL/" && break; sleep 1; done
SIFRE="$SIFRE" AG="$AG" PANEL="$PANEL" python3 - <<'PY'
import base64, json, os, urllib.request, urllib.error
ana = "http://%s:%s" % (os.environ["AG"], os.environ["PANEL"])
kimlik = base64.b64encode(("emre:" + os.environ["SIFRE"]).encode()).decode()
def istek(yol, veri=None):
    r = urllib.request.Request(ana + yol, data=None if veri is None else json.dumps(veri).encode(),
                               headers={"Content-Type": "application/json", "Authorization": "Basic " + kimlik},
                               method="GET" if veri is None else "POST")
    return urllib.request.urlopen(r, timeout=60).read()
istek("/control/dns_config", {
    "upstream_dns": ["https://dns.quad9.net/dns-query", "https://cloudflare-dns.com/dns-query"],
    "bootstrap_dns": ["9.9.9.9", "1.1.1.1"],
    "upstream_mode": "parallel",
})
mevcut = {f["url"] for f in json.loads(istek("/control/filtering/status")).get("filters") or []}
listeler = {
    "AdGuard DNS filter": "https://adguardteam.github.io/HostlistsRegistry/assets/filter_1.txt",
    "Turk reklam listesi": "https://adguardteam.github.io/HostlistsRegistry/assets/filter_26.txt",
    "Turkish Ad Hosts": "https://adguardteam.github.io/HostlistsRegistry/assets/filter_40.txt",
    "Dolandiricilik (phishing)": "https://adguardteam.github.io/HostlistsRegistry/assets/filter_30.txt",
    "Zararli siteler (URLHaus)": "https://adguardteam.github.io/HostlistsRegistry/assets/filter_11.txt",
    "HaGeZi tehdit listesi": "https://adguardteam.github.io/HostlistsRegistry/assets/filter_44.txt",
}
for ad, url in listeler.items():
    if url not in mevcut:
        try:
            istek("/control/filtering/add_url", {"name": ad, "url": url, "whitelist": False})
        except urllib.error.HTTPError as e:
            print("liste eklenemedi:", ad, e.code)
print("reklam engelleyici ayarlandi")
PY

yaz "Yardimci komutlar"
cat > /usr/local/bin/vpn-ekle <<'EOF'
#!/bin/bash
# Kullanim: vpn-ekle <ad>   (ornek: vpn-ekle emre-telefon)
set -e
AD=${1:?Kullanim: vpn-ekle <ad>}
AD=$(echo "$AD" | tr -cd 'a-zA-Z0-9_-')
D=/etc/wireguard; K=$D/kisiler
if [ ! -f "$K/$AD.conf" ]; then
  SON=$(ls "$K"/*.ip 2>/dev/null | xargs -r cat | sort -n | tail -1)
  NO=$(( ${SON:-1} + 1 ))
  [ $NO -le 254 ] || { echo "yer kalmadi"; exit 1; }
  umask 077
  OZEL=$(wg genkey); ACIK=$(echo "$OZEL" | wg pubkey)
  echo $NO > "$K/$AD.ip"
  printf "\n[Peer]\n# %s\nPublicKey = %s\nAllowedIPs = 10.8.0.%s/32\n" "$AD" "$ACIK" "$NO" > "$K/$AD.peer"
  cat "$K/$AD.peer" >> $D/wg0.conf
  wg set wg0 peer "$ACIK" allowed-ips 10.8.0.$NO/32
  cat > "$K/$AD.conf" <<C
[Interface]
PrivateKey = $OZEL
Address = 10.8.0.$NO/32
DNS = 10.8.0.1
MTU = 1280

[Peer]
PublicKey = $(cat $D/sunucu.pub)
Endpoint = $(cat $D/dis_ip):51820
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 25
C
fi
echo
echo "== $AD =="
qrencode -t ansiutf8 < "$K/$AD.conf"
echo "Telefonda WireGuard uygulamasi -> + -> QR kodu tara"
echo "Bilgisayar icin dosya: $K/$AD.conf"
EOF
cat > /usr/local/bin/vpn-sil <<'EOF'
#!/bin/bash
set -e
AD=${1:?Kullanim: vpn-sil <ad>}; K=/etc/wireguard/kisiler
[ -f "$K/$AD.peer" ] || { echo "$AD yok"; exit 1; }
ACIK=$(awk '/PublicKey/{print $3}' "$K/$AD.peer")
wg set wg0 peer "$ACIK" remove
rm -f "$K/$AD".*
python3 - <<PY
import re
p="/etc/wireguard/wg0.conf"; s=open(p).read()
s=re.sub(r"\n\[Peer\]\n# $AD\n[^\[]*", "\n", s); open(p,"w").write(s)
PY
echo "$AD silindi"
EOF
cat > /usr/local/bin/vpn-liste <<'EOF'
#!/bin/bash
for f in /etc/wireguard/kisiler/*.ip; do [ -f "$f" ] && echo "$(basename "$f" .ip)  10.8.0.$(cat "$f")"; done
echo; wg show wg0 latest-handshakes
EOF
chmod +x /usr/local/bin/vpn-ekle /usr/local/bin/vpn-sil /usr/local/bin/vpn-liste

yaz "Kontrol"
systemctl is-active --quiet wg-quick@wg0 && echo "VPN calisiyor"
systemctl is-active --quiet AdGuardHome && echo "Reklam engelleyici calisiyor"
systemctl is-active --quiet livekit 2>/dev/null && echo "Ses sunucusu calisiyor (dokunulmadi)"

if [ -z "${TEST:-}" ]; then
  ls /etc/wireguard/kisiler/*.conf >/dev/null 2>&1 || vpn-ekle telefon
fi
cat <<EOF

KURULUM TAMAM
- Yeni cihaz eklemek:   vpn-ekle <ad>     (ornek: vpn-ekle emre-bilgisayar)
- Cihaz silmek:         vpn-sil <ad>
- Cihazlari gormek:     vpn-liste
- Reklam engelleyici paneli (VPN acikken): http://10.8.0.1:$PANEL   kullanici: emre
EOF
