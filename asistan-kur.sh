#!/bin/bash
# Daltoncycles sesli asistan kurulumu (Ubuntu). root olarak:
#   curl -fsSL https://raw.githubusercontent.com/Drutheil/daltoncycles-surum/main/asistan-kur.sh -o /tmp/a.sh && bash /tmp/a.sh
# Ucretsiz Groq anahtari ister (console.groq.com -> API Keys). Anahtar sadece sunucuda saklanir.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "root olarak calistir"; exit 1; }
DIZIN=/opt/daltoncycles-asistan
AYARDIZ=/etc/daltoncycles-asistan
KAYNAK=https://raw.githubusercontent.com/Drutheil/daltoncycles-surum/main
SES_ADRES=https://huggingface.co/rhasspy/piper-voices/resolve/main/tr/tr_TR/dfki/medium
YESIL='\033[1;32m'; SARI='\033[1;33m'; NORMAL='\033[0m'

# Ses sunucusunun anahtar dosyalari (aile-kur.sh ile ayni yontem)
ADAY=$( ((systemctl show -p ExecStart livekit 2>/dev/null | grep -oE -- "--config[= ][^ ;]+" | sed -E "s/--config[= ]//") || true; ls /etc/livekit/*.yaml /etc/livekit.yaml 2>/dev/null; true) | sort -u)
[ -n "${AYAR:-}" ] && ADAY="$AYAR"
ADAY=$(for f in $ADAY; do [ -f "$f" ] && grep -q '^keys:' "$f" && echo "$f"; done)
[ -n "$ADAY" ] || { echo "LiveKit anahtari bulunamadi (keys: iceren ayar dosyasi yok)"; exit 1; }
PORT=$(grep -hoE '^port:\s*[0-9]+' $ADAY | head -1 | grep -oE '[0-9]+' || true); PORT=${PORT:-7880}

echo "1/5 Paketler kuruluyor (ilk seferde birkac dakika surebilir)..."
export DEBIAN_FRONTEND=noninteractive
dpkg -s python3-venv >/dev/null 2>&1 || { apt-get update -qq && apt-get install -y -qq python3-venv >/dev/null; }
mkdir -p "$DIZIN/ses" "$AYARDIZ"
[ -x "$DIZIN/venv/bin/python" ] || python3 -m venv "$DIZIN/venv"
"$DIZIN/venv/bin/pip" install -q --upgrade pip >/dev/null
"$DIZIN/venv/bin/pip" install -q --upgrade livekit numpy piper-tts

echo "2/5 Turkce ses indiriliyor..."
for f in tr_TR-dfki-medium.onnx tr_TR-dfki-medium.onnx.json; do
  [ -s "$DIZIN/ses/$f" ] || curl -fsSL "$SES_ADRES/$f" -o "$DIZIN/ses/$f"
done
if [ -n "${ASISTAN_PY:-}" ]; then cp "$ASISTAN_PY" "$DIZIN/asistan.py"; else
  curl -fsSL "$KAYNAK/asistan.py?t=$(date +%s)" -o "$DIZIN/asistan.py"
fi

echo "3/5 Groq anahtari"
GROQ="$AYARDIZ/groq"
if [ -n "${GROQ_ANAHTAR:-}" ]; then
  printf '%s' "$GROQ_ANAHTAR" > "$GROQ"
elif [ -s "$GROQ" ]; then
  read -r -p "  Kayitli anahtar var. Degistirmek ister misin? (e/H): " C </dev/tty || C=""
  [ "${C,,}" = "e" ] && rm -f "$GROQ"
fi
while [ ! -s "$GROQ" ]; do
  echo "  console.groq.com -> API Keys -> Create API Key. Anahtari kopyala."
  read -r -s -p "  Anahtari buraya yapistir (ekranda gorunmez) ve Enter'a bas: " K </dev/tty; echo
  K=$(printf '%s' "$K" | tr -d '[:space:]')
  KOD=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $K" "${GROQ_ADRES:-https://api.groq.com/openai/v1}/models" || true)
  if [ "$KOD" = 200 ]; then printf '%s' "$K" > "$GROQ"; echo -e "  ${YESIL}Anahtar calisiyor.${NORMAL}"
  else echo -e "  ${SARI}Anahtar kabul edilmedi (kod $KOD). Tekrar dene.${NORMAL}"; fi
done

echo "4/5 Servis kuruluyor..."
id dcasistan >/dev/null 2>&1 || useradd --system --home-dir "$DIZIN" --no-create-home --shell /usr/sbin/nologin dcasistan
rm -f "$AYARDIZ"/anahtar*.yaml
ARG=""; n=0
for f in $ADAY; do n=$((n+1)); install -m 600 -o dcasistan -g dcasistan "$f" "$AYARDIZ/anahtar$n.yaml"; ARG="$ARG --ayar $AYARDIZ/anahtar$n.yaml"; done
chown dcasistan:dcasistan "$GROQ"; chmod 600 "$GROQ"
chown -R dcasistan:dcasistan "$DIZIN"
cat > /etc/systemd/system/daltoncycles-asistan.service <<EOF
[Unit]
Description=Daltoncycles sesli asistan
After=network-online.target livekit.service

[Service]
ExecStart=$DIZIN/venv/bin/python $DIZIN/asistan.py --port 8091 --sunucu ws://127.0.0.1:$PORT --ses $DIZIN/ses/tr_TR-dfki-medium.onnx --groq-dosya $GROQ$ARG
Environment=RUST_LOG=error
Environment=HOME=$DIZIN
Restart=always
RestartSec=5
User=dcasistan
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths=$DIZIN
MemoryMax=900M

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q daltoncycles-asistan
systemctl restart daltoncycles-asistan
if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then ufw allow 8091/tcp >/dev/null; fi

echo "5/5 Deneme (ses -> yazi -> cevap)..."
if runuser -u dcasistan -- env RUST_LOG=error HOME=$DIZIN "$DIZIN/venv/bin/python" "$DIZIN/asistan.py" --dene \
     --ses "$DIZIN/ses/tr_TR-dfki-medium.onnx" --groq-dosya "$GROQ" ${GROQ_ADRES:+--groq-adres "$GROQ_ADRES"} $ARG; then
  sleep 2
  if curl -fsS http://127.0.0.1:8091/saglik >/dev/null; then
    echo -e "\n${YESIL}Asistan hazir. Uygulamada Ayarlar > Yonetici > 'Asistani cagir'.${NORMAL}"
    exit 0
  fi
fi
echo "Bir sorun var. Kayit:"; journalctl -u daltoncycles-asistan -n 30 --no-pager; exit 1
