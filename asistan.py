#!/usr/bin/env python3
"""Daltoncycles sesli asistan ("Dalton").

Yonetici uygulamadan cagirinca sohbet odasina "Asistan" adiyla katilir. Konusulani dinler,
"Dalton ..." diye baslayan sorulara (odada cagirandan baska kimse yoksa her soruya) kisa,
sesli cevap verir. Konusma -> yazi ve cevap Groq'un ucretsiz servisiyle, yazi -> ses
sunucuda Piper ile yapilir. Gruptakilerin konumunu, rotayi, saati ve havayi bilir.

  python3 asistan.py --ayar /etc/livekit/ayar.yaml --ses tr_TR-dfki-medium.onnx --groq-dosya /etc/.../groq
  python3 asistan.py --dene ...    # kurulum sonrasi kendini dener
"""
import argparse
import asyncio
import base64
import datetime
import hashlib
import hmac
import io
import json
import math
import os
import re
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import numpy as np

try:
    from zoneinfo import ZoneInfo
    SAAT_DILIMI = ZoneInfo("Europe/Istanbul")
except Exception:  # pragma: no cover
    SAAT_DILIMI = datetime.timezone(datetime.timedelta(hours=3))

ODA = "daltoncycles"
KIMLIK = "asistan"
# Whisper "Dalton"u ruzgarda farkli yazabiliyor: Daltın, Dalto, Delton, Walton, Daltonu...
UYANMA = re.compile(r"^\W*(?:(?:hey|alo|ey|ya|bak)\W+)?(?:[dtw][aeoı]l?t[oaıuöe]n?\w{0,2}|dalto|asistan\w{0,2})(?=\W|$)[\s,.!?:;'’-]*", re.I)
CIKIS = re.compile(r"^(?:çık|cik|çıkabilirsin|git|gidebilirsin|kapan|kendini kapat|görüşürüz|hoşça kal)\W*$", re.I)

def log(*a):
    print(time.strftime("%H:%M:%S"), *a, flush=True)


# ---------------------------------------------------------------- anahtarlar / jeton

def ayar_oku(yol):
    sonuc = {}
    try:
        satirlar = open(yol, encoding="utf-8", errors="replace").read().splitlines()
    except OSError:
        return sonuc
    icinde = False
    for s in satirlar:
        s = s.replace("\t", "    ").rstrip()
        if re.match(r"^keys:\s*(#.*)?$", s):
            icinde = True
            continue
        if icinde:
            if not s.strip() or s.strip().startswith("#"):
                continue
            if not s.startswith(" "):
                icinde = False
                continue
            m = re.match(r"""^\s+(["']?)([^"':#\s]+)\1\s*:\s*(["']?)(.*?)\3\s*(#.*)?$""", s)
            if m and m.group(4):
                sonuc[m.group(2)] = m.group(4)
    return sonuc


def b64(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def b64coz(s):
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def jeton_uret(anahtar, gizli, kimlik, ad, sure=6 * 3600):
    bas = b64(json.dumps({"alg": "HS256", "typ": "JWT"}).encode())
    simdi = int(time.time())
    g = {"iss": anahtar, "sub": kimlik, "name": ad, "nbf": simdi - 60, "exp": simdi + sure,
         "video": {"roomJoin": True, "room": ODA, "canPublish": True, "canSubscribe": True, "canPublishData": True}}
    govde = b64(json.dumps(g).encode())
    imza = b64(hmac.new(gizli.encode(), f"{bas}.{govde}".encode(), hashlib.sha256).digest())
    return f"{bas}.{govde}.{imza}"


def yonetici_mi(jeton, anahtarlar):
    """Sadece yoneticinin (metadata=yonetici) gecerli jetonu kabul edilir."""
    try:
        bas, govde, imza = jeton.split(".")
        g = json.loads(b64coz(govde))
        iss = g.get("iss", "")
        adaylar = ([anahtarlar[iss]] if iss in anahtarlar else []) + [v for k, v in anahtarlar.items() if k != iss]
        for gizli in adaylar:
            if hmac.compare_digest(hmac.new(gizli.encode(), f"{bas}.{govde}".encode(), hashlib.sha256).digest(), b64coz(imza)):
                return g if g.get("exp", 0) > time.time() and g.get("metadata") == "yonetici" else None
    except Exception:
        pass
    return None


# ---------------------------------------------------------------- yardimcilar

def wav_yap(pcm16, hiz=16000):
    b = io.BytesIO()
    with wave.open(b, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(hiz)
        w.writeframes(pcm16.astype(np.int16).tobytes())
    return b.getvalue()


def sesi_ac(pcm):
    """Kisik gelen sesi yukseltir (tepe ~ -3 dBFS), Whisper daha iyi anlasin."""
    x = pcm.astype(np.float32)
    x -= x.mean() if len(x) else 0
    tepe = np.percentile(np.abs(x), 99.5) if len(x) else 0
    if tepe < 1:
        return pcm
    k = min(12.0, 23000.0 / tepe)
    return np.clip(x * k, -32767, 32767).astype(np.int16)


def mesafe(a, b):
    r = 6371000.0
    f1, f2 = math.radians(a[0]), math.radians(b[0])
    df, dl = f2 - f1, math.radians(b[1] - a[1])
    h = math.sin(df / 2) ** 2 + math.cos(f1) * math.cos(f2) * math.sin(dl / 2) ** 2
    return 2 * r * math.asin(min(1.0, math.sqrt(h)))


def yon(a, b):
    f1, f2 = math.radians(a[0]), math.radians(b[0])
    dl = math.radians(b[1] - a[1])
    x = math.sin(dl) * math.cos(f2)
    y = math.cos(f1) * math.sin(f2) - math.sin(f1) * math.cos(f2) * math.cos(dl)
    d = (math.degrees(math.atan2(x, y)) + 360) % 360
    return ["kuzey", "kuzeydoğu", "doğu", "güneydoğu", "güney", "güneybatı", "batı", "kuzeybatı"][int((d + 22.5) // 45) % 8]


def metre_metni(m):
    return f"{int(round(m / 10) * 10)} metre" if m < 1000 else f"{m / 1000:.1f} km".replace(".", ",")


def coz5(s):
    """Google polyline (5 hane) cozucu."""
    sonuc, i, lat, lon = [], 0, 0, 0
    while i < len(s):
        deg = []
        for _ in range(2):
            sonuc_b, kay = 0, 0
            while True:
                b = ord(s[i]) - 63
                i += 1
                sonuc_b |= (b & 0x1F) << kay
                kay += 5
                if b < 0x20:
                    break
            deg.append(~(sonuc_b >> 1) if sonuc_b & 1 else sonuc_b >> 1)
        lat += deg[0]
        lon += deg[1]
        sonuc.append((lat / 1e5, lon / 1e5))
    return sonuc


def http_json(adres, veri=None, basliklar=None, zaman=15):
    istek = urllib.request.Request(adres, data=json.dumps(veri).encode() if veri is not None else None,
                                   headers={"User-Agent": "Daltoncycles-Asistan/1.0", **(basliklar or {})})
    if veri is not None:
        istek.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(istek, timeout=zaman) as c:
        return json.loads(c.read())


HAVA_KODU = {0: "açık", 1: "az bulutlu", 2: "parçalı bulutlu", 3: "kapalı", 45: "sisli", 48: "kırağılı sis",
             51: "hafif çisenti", 53: "çisenti", 55: "yoğun çisenti", 61: "hafif yağmurlu", 63: "yağmurlu",
             65: "kuvvetli yağmurlu", 66: "dondurucu yağmur", 67: "dondurucu yağmur", 71: "hafif kar", 73: "karlı",
             75: "yoğun kar", 77: "kar taneli", 80: "sağanak", 81: "sağanak", 82: "şiddetli sağanak",
             85: "kar sağanağı", 86: "kar sağanağı", 95: "gök gürültülü fırtına", 96: "dolu ile fırtına", 99: "dolu ile fırtına"}


class Bilgi:
    """Yer adi ve hava durumu (onbellekli; internet yoksa bos)."""

    def __init__(self):
        self.yerler = {}
        self.havalar = {}

    def yer(self, n):
        k = (round(n[0], 2), round(n[1], 2))
        if k in self.yerler:
            return self.yerler[k]
        try:
            d = http_json("https://nominatim.openstreetmap.org/reverse?" + urllib.parse.urlencode(
                {"lat": n[0], "lon": n[1], "format": "json", "zoom": 16, "accept-language": "tr"}), zaman=6)
            a = d.get("address", {})
            parca = [a.get(x) for x in ("road", "neighbourhood", "suburb", "town", "city_district", "city", "province")]
            s = ", ".join(dict.fromkeys(p for p in parca if p))
        except Exception as e:
            log("yer bulunamadi:", e)
            s = ""
        self.yerler[k] = s
        return s

    def hava(self, n):
        k = (round(n[0], 1), round(n[1], 1))
        o = self.havalar.get(k)
        if o and time.time() - o[0] < 600:
            return o[1]
        try:
            d = http_json("https://api.open-meteo.com/v1/forecast?" + urllib.parse.urlencode({
                "latitude": n[0], "longitude": n[1], "timezone": "Europe/Istanbul", "forecast_hours": 6,
                "current": "temperature_2m,apparent_temperature,weather_code,wind_speed_10m,wind_gusts_10m,precipitation",
                "hourly": "precipitation_probability,weather_code"}), zaman=6)
            c = d["current"]
            s = (f"{HAVA_KODU.get(c['weather_code'], 'bilinmiyor')}, {round(c['temperature_2m'])} derece "
                 f"(hissedilen {round(c['apparent_temperature'])}), rüzgâr {round(c['wind_speed_10m'])} km/s, "
                 f"hamleler {round(c['wind_gusts_10m'])} km/s")
            h = d.get("hourly", {})
            olas = h.get("precipitation_probability") or []
            if olas:
                s += f"; önümüzdeki 6 saatte yağış ihtimali en fazla yüzde {max(olas)}"
        except Exception as e:
            log("hava alinamadi:", e)
            s = ""
        self.havalar[k] = (time.time(), s)
        return s


# ---------------------------------------------------------------- Groq

class Groq:
    YAZI_MODELLERI = ["whisper-large-v3", "whisper-large-v3-turbo"]
    SOHBET_MODELLERI = ["openai/gpt-oss-120b", "llama-3.3-70b-versatile", "openai/gpt-oss-20b", "llama-3.1-8b-instant"]

    def __init__(self, anahtar, adres="https://api.groq.com/openai/v1"):
        self.anahtar = anahtar
        self.adres = adres.rstrip("/")
        self.yazi_modeli = self.YAZI_MODELLERI[0]
        self.sohbet_modelleri = list(self.SOHBET_MODELLERI)
        self.secildi = False
        self.modelleri_sec()

    def dene(self, anahtar):
        try:
            istek = urllib.request.Request(self.adres + "/models", headers={
                "Authorization": "Bearer " + anahtar, "User-Agent": "Daltoncycles-Asistan/1.0"})
            with urllib.request.urlopen(istek, timeout=15) as c:
                return c.status == 200
        except Exception as e:
            log("anahtar denemesi:", e)
            return False

    def modelleri_sec(self):
        if not self.anahtar:
            return
        """Groq'ta su an acik modellere gore secer (modeller zamanla degisiyor)."""
        try:
            istek = urllib.request.Request(self.adres + "/models", headers={
                "Authorization": "Bearer " + self.anahtar, "User-Agent": "Daltoncycles-Asistan/1.0"})
            with urllib.request.urlopen(istek, timeout=15) as c:
                var = [m.get("id", "") for m in json.loads(c.read()).get("data", [])]
        except Exception as e:
            log("model listesi alinamadi:", e)
            return
        if not var:
            return
        self.secildi = True
        yazi = [m for m in self.YAZI_MODELLERI if m in var] + [m for m in var if "whisper" in m and m not in self.YAZI_MODELLERI]
        if yazi:
            self.yazi_modeli = yazi[0]
        sohbet = [m for m in self.SOHBET_MODELLERI if m in var]
        sohbet += [m for m in var if m not in sohbet and not re.search(r"whisper|guard|tts|orpheus|playai|distil|compound", m)]
        if sohbet:
            self.sohbet_modelleri = sohbet[:4]
        log("modeller:", self.yazi_modeli, "/", ", ".join(self.sohbet_modelleri))

    def _istek(self, yol, govde, tur):
        istek = urllib.request.Request(self.adres + yol, data=govde, headers={
            "Authorization": "Bearer " + self.anahtar, "Content-Type": tur, "User-Agent": "Daltoncycles-Asistan/1.0"})
        with urllib.request.urlopen(istek, timeout=30) as c:
            return json.loads(c.read())

    def yaziya(self, wav):
        if not self.secildi:
            self.modelleri_sec()
        try:
            return self._yaziya(wav)
        except urllib.error.HTTPError as e:
            if e.code not in (400, 404):
                raise
            log("yazi modeli calismadi, modeller yeniden seciliyor:", self.yazi_modeli, e.code)
            self.modelleri_sec()
            return self._yaziya(wav)

    def _yaziya(self, wav):
        sinir = "----dc" + uuid.uuid4().hex
        parca = []
        for ad, deger in (("model", self.yazi_modeli), ("language", "tr"), ("response_format", "verbose_json"), ("temperature", "0"),
                          ("prompt", "Dalton, saat kaç? Dalton, hava nasıl? Dalton, bana bir fıkra anlat. Dalton, Ali nerede? Motorcu grubu, rota, mola, benzin.")):
            parca.append(f'--{sinir}\r\nContent-Disposition: form-data; name="{ad}"\r\n\r\n{deger}\r\n'.encode())
        parca.append(f'--{sinir}\r\nContent-Disposition: form-data; name="file"; filename="ses.wav"\r\nContent-Type: audio/wav\r\n\r\n'.encode()
                     + wav + b"\r\n")
        parca.append(f"--{sinir}--\r\n".encode())
        d = self._istek("/audio/transcriptions", b"".join(parca), "multipart/form-data; boundary=" + sinir)
        metin = d.get("text", "").strip()
        parcalar = d.get("segments") or []
        if parcalar:
            # Konusma yok sanilan ya da cok emin olunmayan parcalari ayikla
            iyi = [p for p in parcalar if p.get("no_speech_prob", 0) < 0.6]
            if not iyi:
                return ""
            ort = sum(p.get("avg_logprob", 0) for p in iyi) / len(iyi)
            metin = " ".join(p.get("text", "").strip() for p in iyi).strip()
            if ort < -1.0:
                return "?" + metin  # emin degil
        return metin

    def cevap(self, mesajlar):
        if not self.secildi:
            self.modelleri_sec()
        son = None
        for model in self.sohbet_modelleri:
            try:
                govde = {"model": model, "messages": mesajlar, "max_tokens": 220, "temperature": 0.6}
                if "gpt-oss" in model:  # dusunen model: dusunmeyi kisa tut, cevaba yer kalsin
                    govde.update({"max_tokens": 1200, "reasoning_effort": "low"})
                d = self._istek("/chat/completions", json.dumps(govde).encode(), "application/json")
                metin = (d["choices"][0]["message"].get("content") or "").strip()
                if metin:
                    return metin
                log("bos cevap:", model)
            except urllib.error.HTTPError as e:
                son = e
                if e.code in (401, 403):
                    raise
                log("model hatasi", model, e.code)
        raise son


# ---------------------------------------------------------------- ses (Piper)

class Ses:
    def __init__(self, yol):
        self.ses = None
        if yol:
            try:
                from piper import PiperVoice  # piper-tts
            except ImportError:
                from piper_tts import PiperVoice
            self.ses = PiperVoice.load(yol)
            log("ses yuklendi:", os.path.basename(yol))

    def uret(self, metin):
        """48 kHz mono int16."""
        if self.ses is None:  # test: metin uzunlugunda bip
            sure = min(3.0, 0.4 + len(metin) * 0.03)
            t = np.arange(int(48000 * sure)) / 48000
            return (np.sin(2 * np.pi * 440 * t) * 9000).astype(np.int16)
        b = io.BytesIO()
        with wave.open(b, "wb") as w:
            self.ses.synthesize_wav(metin, w)
        b.seek(0)
        with wave.open(b, "rb") as w:
            hiz = w.getframerate()
            x = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16).astype(np.float32)
        if hiz != 48000 and len(x):
            yeni = np.arange(int(len(x) * 48000 / hiz)) * hiz / 48000
            x = np.interp(yeni, np.arange(len(x)), x)
        return np.clip(x * 1.15, -32767, 32767).astype(np.int16)


SISTEM = """Senin adın Dalton. Daltoncycles adlı motorcu grubunun neşeli, esprili sesli asistanısın.
Motor süren birine kaskındaki interkomdan cevap veriyorsun; cevabın sesli okunacak.
Her türlü soruya cevap ver: genel kültür, fıkra, espri, sohbet, tavsiye, tarih, motor ve yol bilgisi. Fıkra istenirse hemen kısa bir fıkra anlat.
Kurallar:
- Türkçe, sıcak, samimi ve kısa konuş: genelde iki üç cümle (fıkrada biraz daha uzun olabilir).
- Markdown, liste, emoji, parantez kullanma. Sayıları ve birimleri okunacak gibi yaz.
- Konum, hava, saat, arkadaşların yeri ve rota için aşağıdaki "şu anki durum" bilgisini kullan.
- Sadece anlık değişen ve sende olmayan bir bilgi sorulursa (canlı trafik, açık dükkân, son dakika haberi) bunu bilmediğini söyle; başka her şeyi bildiğin kadarıyla cevapla.
- Soru biraz bozuk duyulmuş olabilir (rüzgâr, motor sesi); ne kastedildiğini tahmin edip cevap ver.
- Güvenlik gerektiren bir durumda (yağış, rüzgâr, yorgunluk) kısa bir uyarı ekleyebilirsin ama nutuk çekme.
- Kendini tanıtman istenirse: Ben Dalton, grubun asistanıyım.
"""


# ---------------------------------------------------------------- asistan

class Asistan:
    def __init__(self, sunucu, anahtarlar, ses, groq, sure=3600):
        self.sunucu = sunucu
        self.anahtarlar = anahtarlar
        self.ses = ses
        self.groq = groq
        self.sure = sure
        self.bilgi = Bilgi()
        self.loop = None
        self.gorev = None
        self.dur = None
        self.oda = None

    @property
    def odada(self):
        return self.gorev is not None and not self.gorev.done()

    def cagir(self, cagiran):
        if self.odada:
            return
        self.gorev = asyncio.run_coroutine_threadsafe(self.calis(cagiran), self.loop)

    def gonder(self):
        if self.odada and self.dur:
            self.loop.call_soon_threadsafe(self.dur.set)

    async def calis(self, cagiran):
        from livekit import rtc
        self.dur = asyncio.Event()
        self.veda = False
        self.konumlar = {}  # kimlik -> (lat, lon, zaman, hiz km/s)
        self.gecmis = []
        self.konusuyor_bitis = 0.0
        self.bekleyen = {}  # kimlik -> zaman ("Efendim?" sonrasi soru beklenir)
        self.kuyruk = asyncio.Queue()
        self.cagiran = cagiran
        oda = rtc.Room()
        self.oda = oda
        gorevler = set()

        @oda.on("track_subscribed")
        def _iz(track, pub, kisi):
            if track.kind == rtc.TrackKind.KIND_AUDIO:
                g = asyncio.ensure_future(self.dinle(rtc, track, kisi))
                gorevler.add(g)
                g.add_done_callback(gorevler.discard)

        @oda.on("data_received")
        def _veri(paket):
            if paket.topic != "konum" or paket.participant is None:
                return
            try:
                j = json.loads(bytes(paket.data))
                kimlik = paket.participant.identity
                if j.get("t") == "k":
                    n = (float(j["a"]), float(j["o"]))
                    eski = self.konumlar.get(kimlik)
                    hiz = 0.0
                    if eski and time.time() - eski[2] > 1:
                        hiz = mesafe(eski[:2], n) / (time.time() - eski[2]) * 3.6
                        hiz = eski[3] * 0.5 + hiz * 0.5
                    self.konumlar[kimlik] = (n[0], n[1], time.time(), hiz)
                elif j.get("t") == "g":
                    self.konumlar.pop(kimlik, None)
            except Exception:
                pass

        @oda.on("disconnected")
        def _koptu(*a):
            self.dur.set()

        try:
            await oda.connect(self.sunucu, jeton_uret(*next(iter(self.anahtarlar.items())), KIMLIK, "Asistan"))
            log("odaya girdi")
            self.kaynak = rtc.AudioSource(48000, 1)
            iz = rtc.LocalAudioTrack.create_audio_track("asistan", self.kaynak)
            await oda.local_participant.publish_track(iz, rtc.TrackPublishOptions(source=rtc.TrackSource.SOURCE_MICROPHONE))
            isci = asyncio.ensure_future(self.isci(rtc))
            await asyncio.sleep(1.5)
            await self.soyle(rtc, "Selam, ben Dalton. Bana bir şey sormak için cümleye Dalton diye başla. Dalton demezsen karışmam.")
            try:
                await asyncio.wait_for(self.dur.wait(), self.sure)
            except asyncio.TimeoutError:
                await self.soyle(rtc, "Bir saat doldu, ben çıkıyorum. Görüşürüz.")
            if oda.connection_state == rtc.ConnectionState.CONN_CONNECTED and not getattr(self, "veda", False):
                await self.soyle(rtc, "Görüşürüz, iyi yolculuklar.")
            isci.cancel()
        except Exception as e:
            log("asistan hatasi:", repr(e))
        finally:
            for g in list(gorevler):
                g.cancel()
            try:
                await oda.disconnect()
            except Exception:
                pass
            self.oda = None
            log("odadan cikti")

    def insanlar(self):
        o = self.oda
        return [] if o is None else [p for p in o.remote_participants.values() if p.identity != KIMLIK]

    async def dinle(self, rtc, iz, kisi):
        """Basit ses algilayici: konusma basinda kayda baslar, 0,8 sn sessizlikte keser."""
        akis = rtc.AudioStream(iz, sample_rate=16000, num_channels=1)
        taban = 300.0
        kayit, once, sessiz, konusma = [], [], 0, 0
        try:
            async for olay in akis:
                x = np.frombuffer(olay.frame.data, dtype=np.int16)
                if time.time() < self.konusuyor_bitis:
                    kayit, once, sessiz, konusma = [], [], 0, 0
                    continue
                rms = float(np.sqrt(np.mean(x.astype(np.float32) ** 2))) if len(x) else 0.0
                ses_var = rms > max(450.0, taban * 3.0)
                if not ses_var:
                    taban = taban * 0.995 + rms * 0.005
                if not kayit:
                    once = (once + [x])[-50:]  # ~0,5 sn on kayit (ilk hece kesilmesin)
                    if ses_var:
                        konusma += 1
                        if konusma >= 3:
                            kayit = list(once)
                            sessiz = 0
                    else:
                        konusma = 0
                    continue
                kayit.append(x)
                sessiz = 0 if ses_var else sessiz + 1
                uzunluk = sum(len(p) for p in kayit) / 16000
                if sessiz * len(x) / 16000 >= 1.1 or uzunluk > 15:
                    if uzunluk >= 0.7:
                        await self.kuyruk.put((kisi.identity, kisi.name or kisi.identity, np.concatenate(kayit)))
                    kayit, once, sessiz, konusma = [], [], 0, 0
        except asyncio.CancelledError:
            pass
        finally:
            try:
                await akis.aclose()
            except Exception:
                pass

    async def isci(self, rtc):
        while True:
            kimlik, ad, pcm = await self.kuyruk.get()
            if time.time() < self.konusuyor_bitis:
                continue
            try:
                await self.isle(rtc, kimlik, ad, pcm)
            except Exception as e:
                log("isleme hatasi:", repr(e))

    def baglam(self, kimlik, ad):
        simdi = datetime.datetime.now(SAAT_DILIMI)
        gunler = ["Pazartesi", "Salı", "Çarşamba", "Perşembe", "Cuma", "Cumartesi", "Pazar"]
        satir = [f"Tarih ve saat: {simdi.day}.{simdi.month}.{simdi.year} {gunler[simdi.weekday()]}, saat {simdi:%H:%M}.",
                 f"Soran: {ad}."]
        adlar = {p.identity: (p.name or p.identity) for p in self.insanlar()}
        satir.append("Sohbetteki kişiler: " + (", ".join(adlar.values()) or "yok") + ".")
        ben = self.konumlar.get(kimlik)
        if ben and time.time() - ben[2] < 120:
            n = ben[:2]
            yer = self.bilgi.yer(n)
            if yer:
                satir.append(f"{ad} şu an burada: {yer}.")
            if ben[3] > 3:
                satir.append(f"{ad} yaklaşık {round(ben[3])} km/s ile gidiyor.")
            hava = self.bilgi.hava(n)
            if hava:
                satir.append(f"Bulunduğu yerde hava: {hava}.")
            for k, v in self.konumlar.items():
                if k == kimlik or time.time() - v[2] > 300:
                    continue
                m = mesafe(n, v[:2])
                satir.append(f"{adlar.get(k, k)}, {ad}'a göre {metre_metni(m)} {yon(n, v[:2])} yönünde.")
            try:
                bilgi = json.loads(self.oda.metadata or "{}")
                rota = bilgi.get("rota") if bilgi.get("v") == 2 else (bilgi if bilgi.get("v") == 1 else None)
                if rota:
                    duraklar = coz5(rota.get("d", ""))
                    durak_ad = rota.get("n", [])
                    parca = []
                    for i, d in enumerate(duraklar):
                        isim = durak_ad[i] if i < len(durak_ad) and durak_ad[i] else f"{i + 1}. durak"
                        parca.append(f"{isim} (kuş uçuşu {metre_metni(mesafe(n, d))})")
                    satir.append(f"Grubun rotası: {rota.get('ad', 'rota')}, lider {rota.get('liderAd', '')}. Duraklar sırayla: " + "; ".join(parca) + ".")
            except Exception:
                pass
        else:
            satir.append(f"{ad} konumunu paylaşmıyor; yer, hava ve uzaklık bilinmiyor.")
        return "\n".join(satir)

    async def isle(self, rtc, kimlik, ad, pcm):
        loop = asyncio.get_running_loop()
        try:
            metin = await loop.run_in_executor(None, self.groq.yaziya, wav_yap(sesi_ac(pcm)))
        except Exception as e:
            log("yaziya cevrilemedi:", e)
            if kimlik == self.cagiran and len(self.insanlar()) <= 1:
                await self.soyle(rtc, self.hata_metni(e))
            return
        log(f"duydum ({ad}): {metin}")
        emin_degil = metin.startswith("?")
        metin = metin.lstrip("?").strip()
        if not metin or len(metin) < 2:
            return
        m = UYANMA.match(metin)
        beklenen = time.time() - self.bekleyen.get(kimlik, 0) < 10
        if m:
            soru = metin[m.end():].strip()
            if not soru:
                self.bekleyen[kimlik] = time.time()
                await self.soyle(rtc, "Efendim?")
                return
        elif beklenen:
            soru = metin.strip()
        else:
            return  # "Dalton" denmedi: dinleme, karisma
        if emin_degil and len(soru.split()) < 2:
            self.bekleyen[kimlik] = time.time()
            await self.soyle(rtc, "Tam anlayamadım, tekrar söyler misin?")
            return
        self.bekleyen.pop(kimlik, None)
        if CIKIS.match(soru) and kimlik == self.cagiran:
            self.veda = True
            await self.soyle(rtc, "Tamam, çıkıyorum. İyi yolculuklar.")
            self.dur.set()
            return
        # Whisper sessizlikte bazen bunlari uydurur
        if re.fullmatch(r"\W*(altyazı.*|abone ol.*|izlediğiniz için teşekkürler.*|teşekkürler\W*)", soru, re.I) and not m:
            return
        mesajlar = [{"role": "system", "content": SISTEM + "\nŞu anki durum:\n" + await loop.run_in_executor(None, self.baglam, kimlik, ad)}]
        mesajlar += self.gecmis[-6:]
        mesajlar.append({"role": "user", "content": f"{ad}: {soru}"})
        try:
            cevap = await loop.run_in_executor(None, self.groq.cevap, mesajlar)
        except Exception as e:
            log("cevap alinamadi:", e)
            await self.soyle(rtc, self.hata_metni(e))
            return
        cevap = re.sub(r"[*_#`>\[\]]", "", cevap).replace("\n", " ").strip()
        if len(cevap) > 700:
            cevap = cevap[:700].rsplit(".", 1)[0] + "."
        log("cevap:", cevap)
        self.gecmis += [{"role": "user", "content": f"{ad}: {soru}"}, {"role": "assistant", "content": cevap}]
        await self.soyle(rtc, cevap)

    @staticmethod
    def hata_metni(e):
        if isinstance(e, urllib.error.HTTPError) and e.code == 429:
            return "Biraz fazla soru geldi, bir dakika sonra tekrar sor."
        if isinstance(e, urllib.error.HTTPError) and e.code in (401, 403):
            return "Groq anahtarım çalışmıyor, yöneticinin anahtarı yenilemesi lazım."
        return "Şu an internete ulaşamıyorum, birazdan tekrar dene."

    async def soyle(self, rtc, metin):
        loop = asyncio.get_running_loop()
        x = await loop.run_in_executor(None, self.ses.uret, metin)
        x = np.concatenate([x, np.zeros(48000 // 5, dtype=np.int16)])
        sure = len(x) / 48000
        self.konusuyor_bitis = time.time() + sure + 1.5
        for i in range(0, len(x), 480):
            p = x[i:i + 480]
            if len(p) < 480:
                p = np.pad(p, (0, 480 - len(p)))
            await self.kaynak.capture_frame(rtc.AudioFrame(p.tobytes(), 48000, 1, 480))
        await asyncio.sleep(0.3)
        self.konusuyor_bitis = time.time() + 0.8


# ---------------------------------------------------------------- kontrol (HTTP)

def sunucu_baslat(port, asistan):
    class Isleyici(BaseHTTPRequestHandler):
        server_version = "Daltoncycles"

        def log_message(self, *a):
            pass

        def gonder(self, kod, veri):
            g = json.dumps(veri).encode()
            self.send_response(kod)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(g)))
            self.end_headers()
            self.wfile.write(g)

        def do_GET(self):
            if self.path in ("/", "/saglik", "/durum"):
                return self.gonder(200, {"daltoncycles": "asistan", "odada": asistan.odada, "anahtar": bool(asistan.groq.anahtar)})
            self.gonder(404, {"hata": "yok"})

        def do_POST(self):
            n = int(self.headers.get("Content-Length") or 0)
            try:
                istek = json.loads(self.rfile.read(min(n, 20000)) or b"{}")
            except Exception:
                istek = {}
            if self.path not in ("/cagir", "/gonder", "/anahtar"):
                return self.gonder(404, {"hata": "yok"})
            g = yonetici_mi(str(istek.get("jeton", "")), asistan.anahtarlar)
            if not g:
                log("yetkisiz istek reddedildi")
                return self.gonder(403, {"hata": "sadece yonetici"})
            if self.path == "/anahtar":
                yeni = re.sub(r"\s+", "", str(istek.get("anahtar", "")))
                if not yeni or not asistan.groq.dene(yeni):
                    log("gecersiz groq anahtari reddedildi")
                    return self.gonder(400, {"hata": "anahtar gecersiz"})
                try:
                    gecici = asistan.groq_dosya + ".yeni"
                    with open(gecici, "w") as f:
                        f.write(yeni)
                    os.chmod(gecici, 0o600)
                    os.replace(gecici, asistan.groq_dosya)
                except OSError as e:
                    log("anahtar kaydedilemedi:", e)
                    return self.gonder(500, {"hata": "kaydedilemedi"})
                asistan.groq.anahtar = yeni
                asistan.groq.secildi = False
                asistan.groq.modelleri_sec()
                log("groq anahtari uygulamadan guncellendi")
                return self.gonder(200, {"tamam": True})
            if self.path == "/cagir":
                if not asistan.groq.anahtar:
                    return self.gonder(409, {"hata": "anahtar yok"})
                log("cagirildi:", g.get("name"))
                asistan.cagir(g.get("sub", ""))
            else:
                log("gonderildi")
                asistan.gonder()
            self.gonder(200, {"tamam": True})

    s = ThreadingHTTPServer(("0.0.0.0", port), Isleyici)
    threading.Thread(target=s.serve_forever, daemon=True).start()
    return s


def main():
    a = argparse.ArgumentParser()
    a.add_argument("--ayar", action="append", default=[])
    a.add_argument("--anahtar", action="append", default=[], help="KEY:SECRET (test)")
    a.add_argument("--sunucu", default="ws://127.0.0.1:7880")
    a.add_argument("--port", type=int, default=8091)
    a.add_argument("--ses", default="", help="Piper .onnx (bos: test bipi)")
    a.add_argument("--groq-dosya", default="/etc/daltoncycles-asistan/groq")
    a.add_argument("--groq-adres", default=os.environ.get("GROQ_ADRES", "https://api.groq.com/openai/v1"))
    a.add_argument("--sure", type=int, default=3600)
    a.add_argument("--dene", action="store_true", help="Groq ve sesi dene, cik")
    x = a.parse_args()

    anahtarlar = {}
    for y in x.ayar or ["/etc/livekit/ayar.yaml"]:
        anahtarlar.update(ayar_oku(y))
    for s in x.anahtar:
        k, _, v = s.partition(":")
        anahtarlar[k] = v
    try:
        groq_anahtar = open(x.groq_dosya).read().strip()
    except OSError:
        groq_anahtar = os.environ.get("GROQ_ANAHTAR", "")
    if not groq_anahtar:
        log("Groq anahtari yok; uygulamadan (Ayarlar > Yonetici) girilebilir")
    groq = Groq(groq_anahtar, x.groq_adres)
    ses = Ses(x.ses)

    if x.dene:
        t = time.time()
        pcm = ses.uret("Dalton, bugün hava nasıl?")
        k = pcm.astype(np.float32)
        on6 = np.interp(np.arange(int(len(k) / 3)) * 3, np.arange(len(k)), k).astype(np.int16)
        print("1/3 ses uretildi:", round(len(pcm) / 48000, 1), "sn,", round(time.time() - t, 1), "sn surdu", flush=True)
        print("   modeller:", groq.yazi_modeli, "/", ", ".join(groq.sohbet_modelleri), flush=True)
        duydu = groq.yaziya(wav_yap(on6))
        print("2/3 yaziya cevrildi:", duydu, flush=True)
        c = groq.cevap([{"role": "system", "content": SISTEM}, {"role": "user", "content": "Emre: Kendini bir cümleyle tanıtır mısın?"}])
        print("3/3 cevap:", c, flush=True)
        print("DENEME TAMAM", flush=True)
        return
    if not anahtarlar:
        raise SystemExit("LiveKit anahtari bulunamadi")

    asistan = Asistan(x.sunucu, anahtarlar, ses, groq, x.sure)
    asistan.groq_dosya = x.groq_dosya

    async def ana():
        asistan.loop = asyncio.get_running_loop()
        sunucu_baslat(x.port, asistan)
        log(f"asistan hazir :{x.port} -> {x.sunucu}")
        await asyncio.Event().wait()

    asyncio.run(ana())


if __name__ == "__main__":
    main()
