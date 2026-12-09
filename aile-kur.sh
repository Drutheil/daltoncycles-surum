#!/bin/bash
# Daltoncycles aile takip sayfasi kurulumu (Ubuntu). root olarak:
#   curl -fsSL https://raw.githubusercontent.com/Drutheil/daltoncycles-surum/main/aile-kur.sh | bash
# Ses sunucusuna (LiveKit) dokunmaz; sadece onun anahtarini okuyup davetleri dogrular.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "root olarak calistir"; exit 1; }
DIZIN=/opt/daltoncycles-aile
AYAR=${AYAR:-/etc/livekit/ayar.yaml}
[ -f "$AYAR" ] || AYAR=$(ls /etc/livekit/*.yaml 2>/dev/null | head -1 || true)
[ -n "$AYAR" ] && [ -f "$AYAR" ] || { echo "LiveKit ayar dosyasi bulunamadi (/etc/livekit/*.yaml)"; exit 1; }

command -v python3 >/dev/null || { apt-get update -qq && apt-get install -y -qq python3 >/dev/null; }
mkdir -p "$DIZIN"
if [ -n "${AILE_PY:-}" ]; then cp "$AILE_PY" "$DIZIN/aile.py"; else
  curl -fsSL "https://raw.githubusercontent.com/Drutheil/daltoncycles-surum/main/aile.py?t=$(date +%s)" -o "$DIZIN/aile.py"
fi
python3 -c "import ast,sys; ast.parse(open('$DIZIN/aile.py').read())"

cat > /etc/systemd/system/daltoncycles-aile.service <<EOF
[Unit]
Description=Daltoncycles aile takip sayfasi
After=network-online.target

[Service]
ExecStart=/usr/bin/python3 $DIZIN/aile.py --port 8090 --ayar /etc/daltoncycles-aile/anahtar.yaml
Restart=always
RestartSec=3
User=dcaile
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes

[Install]
WantedBy=multi-user.target
EOF
# Anahtarin bir kopyasi sadece bu servisin kullanicisina acik
id dcaile >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin dcaile
mkdir -p /etc/daltoncycles-aile
install -m 600 -o dcaile -g dcaile "$AYAR" /etc/daltoncycles-aile/anahtar.yaml
systemctl daemon-reload
systemctl enable -q daltoncycles-aile
systemctl restart daltoncycles-aile
if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then ufw allow 8090/tcp >/dev/null; fi
sleep 2
if curl -fsS http://127.0.0.1:8090/saglik >/dev/null; then
  echo -e "\n\033[1;32mAile sayfasi calisiyor (port 8090). Uygulamadan 'Aile linki' ile deneyebilirsin.\033[0m"
else
  echo "Calismadi. Kayit:"; journalctl -u daltoncycles-aile -n 30 --no-pager; exit 1
fi
