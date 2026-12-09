#!/usr/bin/env bash
# Daltoncycles: ucretsiz guvenlik sertifikasi (Let's Encrypt) ile sifreli baglanti.
#   wss://<ip-tireli>.sslip.io        -> ses sunucusu (LiveKit, 127.0.0.1:7880)
#   https://<ip-tireli>.sslip.io:8443 -> aile sayfasi (127.0.0.1:8090)
#   https://<ip-tireli>.sslip.io:8444 -> sesli asistan (127.0.0.1:8091)
# Eski sifresiz adresler (7880, 8090, 8091) eski surumler icin acik kalir.
#   curl -fsSL https://raw.githubusercontent.com/Drutheil/daltoncycles-surum/main/tls-kur.sh | bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
[ "$(id -u)" = 0 ] || { echo "root olarak calistir"; exit 1; }

if [ -n "${TEST_HOST:-}" ]; then HOST="$TEST_HOST"; else
  IP=$(curl -4 -fsS https://api.ipify.org 2>/dev/null || hostname -I | awk '{print $1}')
  HOST="$(echo "$IP" | tr . -).sslip.io"
fi
echo; echo "  Adres: $HOST"

if ! command -v caddy >/dev/null; then
  echo "  Caddy (sertifika sunucusu) kuruluyor..."
  apt-get update -qq >/dev/null
  apt-get install -y -qq debian-keyring debian-archive-keyring apt-transport-https curl gnupg >/dev/null
  curl -1sLf https://dl.cloudsmith.io/public/caddy/stable/gpg.key | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -1sLf https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt > /etc/apt/sources.list.d/caddy-stable.list
  apt-get update -qq >/dev/null
  apt-get install -y -qq caddy >/dev/null
fi

if [ -n "${TEST_HOST:-}" ]; then TLS="tls internal"; ISSUER=""; else TLS=""; ISSUER="cert_issuer acme {
		disable_http_challenge
	}"; fi
cat > /etc/caddy/Caddyfile <<C
{
	auto_https disable_redirects
	$ISSUER
}
$HOST {
	$TLS
	reverse_proxy 127.0.0.1:7880
}
$HOST:8443 {
	$TLS
	reverse_proxy 127.0.0.1:8090
}
$HOST:8444 {
	$TLS
	reverse_proxy 127.0.0.1:8091
}
C
caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1 || { echo "  Ayar hatali"; caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile; exit 1; }
if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
  for p in 443 8443 8444; do ufw allow $p/tcp >/dev/null; done
fi
systemctl enable -q caddy
systemctl restart caddy

echo "  Sertifika alınıyor (1 dakikaya kadar sürebilir)..."
K=""; [ -n "${TEST_HOST:-}" ] && K="-k --resolve $HOST:443:127.0.0.1 --resolve $HOST:8443:127.0.0.1"
for i in $(seq 1 45); do
  curl $K -fsS --max-time 5 "https://$HOST:8443/saglik" >/dev/null 2>&1 && break; sleep 2
done
ok=1
curl $K -fsS --max-time 5 "https://$HOST/" >/dev/null 2>&1 && echo "  [TAMAM]  Ses sunucusu: wss://$HOST" || { echo "  [HATA]   Ses sunucusuna şifreli bağlanılamadı"; ok=0; }
curl $K -fsS --max-time 5 "https://$HOST:8443/saglik" >/dev/null 2>&1 && echo "  [TAMAM]  Aile sayfası: https://$HOST:8443" || { echo "  [HATA]   Aile sayfasına şifreli bağlanılamadı"; ok=0; }
curl $K -fsS --max-time 5 "https://$HOST:8444/saglik" >/dev/null 2>&1 && echo "  [TAMAM]  Asistan: https://$HOST:8444" || echo "  [BİLGİ]  Asistan kurulu değil ya da kapalı (sorun değil)"
if [ $ok = 1 ]; then echo; echo "  Şifreli bağlantı hazır. Claude'a 'sertifika tamam' yaz."; else
  echo; echo "  Bir sorun oldu, ekranın fotoğrafını Claude'a gönder."; journalctl -u caddy -n 15 --no-pager -o cat | cut -c1-200; exit 1; fi
echo
