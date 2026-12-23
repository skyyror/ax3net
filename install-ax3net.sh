#!/data/data/com.termux/files/usr/bin/bash
#  ax3net 1.2 :: pemasang + pembaru  ::  jalankan: bash <(curl -fsSL <url-raw>)
set -uo pipefail

AX3NET_URL="https://raw.githubusercontent.com/skyyror/ax3net/main/install-ax3net.sh"

R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; D=$'\e[2m'; X=$'\e[0m'
DIR="$HOME/ax3net"
LAUNCH=1
for a in "$@"; do
  case $a in
    --no-launch) LAUNCH=0;;
    --update) LAUNCH=1;;
  esac
done

command -v pkg >/dev/null || { printf '%sini bukan Termux%s\n' "$R" "$X"; exit 1; }

printf '%s\n' "${D}menyiapkan dependensi...${X}"
pkg update -y >/dev/null 2>&1 || true
pkg install -y jq curl python termux-api >/dev/null 2>&1 || pkg install -y jq curl python
python -m pip install -q --upgrade telethon 2>/dev/null || {
  pkg install -y python-pip >/dev/null 2>&1 || true
  python -m pip install -q --upgrade telethon || {
    printf '%sGagal memasang telethon.%s\n' "$R" "$X"; exit 1; }
}

mkdir -p "$DIR/sessions" "$DIR/data"
[ -f "$DIR/ax3net.sh" ] && cp "$DIR/ax3net.sh" "$DIR/ax3net.sh.bak.$(date +%s)"

cat > "$DIR/engine.py" <<'AX3_ENGINE'
#!/usr/bin/env python3
"""ax3net engine - bagian telethon, dipanggil ax3net.sh."""
import asyncio, json, sys, time, warnings
from pathlib import Path

warnings.filterwarnings("ignore", message=".*force_sms.*")

from telethon import TelegramClient
from telethon.errors import (ApiIdInvalidError, AuthRestartError, FloodWaitError,
                             PhoneCodeExpiredError, PhoneCodeInvalidError,
                             PhoneNumberBannedError, PhoneNumberFloodError,
                             PhoneNumberInvalidError, SessionPasswordNeededError)

BASE = Path.home() / "ax3net"
SESS = BASE / "sessions"
SESS.mkdir(parents=True, exist_ok=True)
TRANSIENT = (ConnectionError, OSError, asyncio.TimeoutError)


def cfg():
    d, f = {}, BASE / "config.conf"
    if f.exists():
        for line in f.read_text().splitlines():
            if "=" in line and not line.lstrip().startswith("#"):
                k, v = line.split("=", 1)
                d[k.strip()] = v.strip()
    return d


CFG = cfg()


def proxy():
    p = CFG.get("TG_PROXY", "")
    if ":" not in p:
        return None
    host, port = p.rsplit(":", 1)
    try:
        return {"proxy_type": "socks5", "addr": host, "port": int(port), "rdns": True}
    except ValueError:
        return None


def client(phone):
    return TelegramClient(str(SESS / phone.lstrip("+")), int(CFG["API_ID"]), CFG["API_HASH"],
                          proxy=proxy(), connection_retries=8, retry_delay=2,
                          auto_reconnect=True, request_retries=8, timeout=30,
                          use_ipv6=False, flood_sleep_threshold=30)


async def retry(fn, tries=3, base=1.5):
    for i in range(tries):
        try:
            return await fn()
        except TRANSIENT as e:
            if i == tries - 1:
                raise
            print(f"NOTE=koneksi putus ({type(e).__name__}), ulang {i + 1}", flush=True)
            await asyncio.sleep(base * (i + 1))


async def ensure(cl):
    if not cl.is_connected():
        await retry(cl.connect, tries=4)


def profile(u):
    return {"id": u.id, "username": u.username, "first_name": u.first_name,
            "last_name": u.last_name, "phone": u.phone,
            "premium": bool(getattr(u, "premium", False)),
            "verified": bool(getattr(u, "verified", False)),
            "dc": getattr(getattr(u, "photo", None), "dc_id", None),
            "status": type(getattr(u, "status", None)).__name__.replace("UserStatus", ""),
            "twofa": False, "created_at": time.strftime("%Y-%m-%d %H:%M:%S")}


def emit(user):
    print("OK=1")
    print("USER=" + json.dumps(user, ensure_ascii=False))


async def cmd_probe(*_):
    cl = TelegramClient(None, int(CFG["API_ID"]), CFG["API_HASH"], proxy=proxy(),
                        connection_retries=4, retry_delay=1, timeout=20, use_ipv6=False)
    t0 = time.time()
    try:
        await retry(cl.connect, tries=3)
        if not cl.is_connected():
            print("ERR=tidak terhubung")
            return
        await retry(cl.get_me)
        print(f"OK={int((time.time() - t0) * 1000)}ms")
    except ApiIdInvalidError:
        print("ERR=api_id / api_hash salah")
    except Exception as e:
        print(f"ERR={type(e).__name__}")
    finally:
        try:
            await cl.disconnect()
        except Exception:
            pass


async def cmd_send(phone):
    cl = client(phone)
    try:
        await ensure(cl)
        try:
            sent = await retry(lambda: cl.send_code_request(phone))
        except PhoneNumberBannedError:
            print("ERR=nomor diblokir")
            return
        except PhoneNumberInvalidError:
            print("ERR=nomor tidak valid")
            return
        except (FloodWaitError, PhoneNumberFloodError) as e:
            print(f"ERR=flood {getattr(e, 'seconds', '?')}s")
            return
        kind = type(sent.type).__name__
        if kind == "SentCodeTypeApp":
            print("NOTE=telegram kirim ke aplikasi, minta ulang via sms", flush=True)
            try:
                from telethon.tl.functions.auth import ResendCodeRequest
                sent = await retry(lambda: cl(ResendCodeRequest(phone, sent.phone_code_hash)))
                kind = type(sent.type).__name__
            except Exception as e:
                print(f"NOTE=resend gagal ({type(e).__name__})", flush=True)
        print(f"TYPE={kind}")
        print(f"HASH={sent.phone_code_hash}")
    finally:
        try:
            await cl.disconnect()
        except Exception:
            pass


async def cmd_signin(phone, phash, code):
    cl = client(phone)
    try:
        await ensure(cl)
        try:
            await retry(lambda: cl.sign_in(phone, code, phone_code_hash=phash))
        except SessionPasswordNeededError:
            print("NEED2FA")
            return
        except (PhoneCodeInvalidError, PhoneCodeExpiredError):
            print("ERR=kode ditolak")
            return
        except AuthRestartError:
            print("ERR=perlu ulang")
            return
        emit(profile(await retry(cl.get_me)))
    finally:
        try:
            await cl.disconnect()
        except Exception:
            pass


async def cmd_pass(phone, pw, setpw):
    cl = client(phone)
    try:
        await ensure(cl)
        try:
            await retry(lambda: cl.sign_in(password=pw))
        except Exception as e:
            print(f"ERR=sandi 2FA ditolak ({type(e).__name__})")
            return
        d = profile(await retry(cl.get_me))
        if setpw == "1":
            try:
                await cl.edit_2fa(new_password=pw)
                d["twofa"] = True
                print("TWOFA=1", flush=True)
            except Exception as e:
                print(f"NOTE=2fa tidak terpasang ({type(e).__name__})", flush=True)
        emit(d)
    finally:
        try:
            await cl.disconnect()
        except Exception:
            pass


async def cmd_me(phone):
    cl = client(phone)
    try:
        await ensure(cl)
        if not await cl.is_user_authorized():
            print("ERR=sesi mati")
            return
        emit(profile(await retry(cl.get_me)))
    finally:
        try:
            await cl.disconnect()
        except Exception:
            pass


CMDS = {"probe": cmd_probe, "send": cmd_send, "signin": cmd_signin,
        "pass": cmd_pass, "me": cmd_me}

if __name__ == "__main__":
    try:
        asyncio.run(CMDS[sys.argv[1]](*sys.argv[2:]))
    except KeyError:
        print(f"ERR=perintah tidak dikenal: {sys.argv[1:]}")
    except Exception as e:
        print(f"ERR={type(e).__name__}: {str(e)[:80]}")
AX3_ENGINE

cat > "$DIR/ax3net.sh" <<'AX3_EOF'
#!/data/data/com.termux/files/usr/bin/bash
set -uo pipefail

R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; D=$'\e[2m'; X=$'\e[0m'
DIR="$HOME/ax3net"; CFG="$DIR/config.conf"; ENG="$DIR/engine.py"
SESS="$DIR/sessions"; DATA="$DIR/data"
USED="$DATA/used.txt"; COOL="$DATA/cooldown"; STATE="$DATA/state"
LOG="$DATA/run.log"; ACC="$DATA/accounts.jsonl"
SAAPP="https://api.sms-activate.app"
STWINS="https://smstwins.com/v1/partner/free-numbers"
OTP_TIMEOUT=180; GOT=0; TRIES=0
mkdir -p "$SESS" "$DATA"

BANNER=$'\n _   __  __ ___  _  _ ___ _____\n| | / / / |__ \\| \\| | __|_   _|\n| |/ /  / /  ) | .` | _|  | |\n|_|/  /_/|____/|_|\\_|___| |_|\n'

have() { command -v "$1" >/dev/null 2>&1; }
vib() { have termux-vibrate && termux-vibrate -d "${1:-140}" 2>/dev/null; }
clip() { have termux-clipboard-set && printf '%s' "$1" | termux-clipboard-set 2>/dev/null; }
toast() { have termux-toast && termux-toast "$1" 2>/dev/null; }
log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" >>"$LOG"; }
banner() { printf '%s%s%s\n' "$Y" "$BANNER" "$X"; [ -n "${1-}" ] && printf '%s%s%s\n' "$D" "$1" "$X"; echo; }

preflight() {
  [ "${AX3NET_SKIP_CHECK:-0}" = 1 ] && return 0
  local bad=0
  cek() {
    if [ "$2" = 1 ]; then printf '%s|%s %-12s %-14s %sok%s\n' "$D" "$X" "$1" "$3" "$G" "$X"
    else printf '%s|%s %-12s %-14s %sgagal%s\n' "$D" "$X" "$1" "$3" "$R" "$X"; bad=1; fi
  }
  printf '\n%s+-- pemeriksaan awal -----------+%s\n' "$D" "$X"
  cek python "$(have python && echo 1 || echo 0)" "$(python -V 2>&1 | cut -d' ' -f2)"
  cek jq "$(have jq && echo 1 || echo 0)" ""
  cek curl "$(have curl && echo 1 || echo 0)" ""
  cek telethon "$(python -c 'import telethon' 2>/dev/null && echo 1 || echo 0)" ""
  printf '%s+-------------------------------+%s\n' "$D" "$X"
  have termux-vibrate || printf '%s catatan: termux-api tidak ada, getar mati%s\n' "$Y" "$X"
  if [ "$bad" = 1 ]; then
    printf '\n%sskrip berhenti. pasang ulang: bash <(curl -fsSL %s)%s\n' "$R" "$(cfg_get SELF_URL 2>/dev/null)" "$X"
    exit 1
  fi
  printf '%s lolos%s\n\n' "$D" "$X"
}

cfg_get() { [ -f "$CFG" ] && sed -n "s/^$1=//p" "$CFG" | head -1; }
cfg_set() {
  local t; t=$(mktemp)
  [ -f "$CFG" ] && grep -v "^$1=" "$CFG" >"$t"
  printf '%s=%s\n' "$1" "$2" >>"$t"
  mv "$t" "$CFG"; chmod 600 "$CFG"
}
need_cfg() {
  [ -f "$CFG" ] && [ -n "$(cfg_get API_ID)" ] && return 0
  printf '%sbelum ada konfigurasi, pilih menu 1%s\n' "$R" "$X"; return 1
}

ask() { local a; read -r -p " $1${2:+ [$2]}: " a; printf '%s' "${a:-${2-}}"; }
askpass() { local a; read -r -s -p " $1: " a; echo; printf '%s' "$a"; }
ask_yn() { local a; read -r -p " $1 [y/n] (${2:-n}): " a; a=${a:-${2:-n}}; [ "${a,,}" = y ] && echo 1 || echo 0; }

curl_json() {
  local m=$1 url=$2 auth=$3; shift 3
  local px=() h=(-H 'Accept: application/json' -H 'User-Agent: ax3net/1.2')
  local p; p=$(cfg_get PROXY); [ -n "$p" ] && px=(--proxy "$p")
  [ -n "$auth" ] && h+=(-H "$auth")
  curl -sS --max-time 25 "${px[@]}" -X "$m" "${h[@]}" "$@" "$url"
}

cool_get() {
  local v; v=$(sed -n "s/^$1 //p" "$COOL" 2>/dev/null | head -1)
  [ -z "$v" ] && { echo 0; return; }
  local l=$(( v - $(date +%s) )); [ "$l" -gt 0 ] && echo "$l" || echo 0
}
cool_set() {
  grep -v "^$1 " "$COOL" 2>/dev/null >"$COOL.t"
  echo "$1 $(( $(date +%s) + $2 ))" >>"$COOL.t"; mv "$COOL.t" "$COOL"; log "cooldown $1 $2"
}

state_save() { printf '%s %s\n' "$GOT" "$TRIES" >"$STATE"; }
state_load() { [ -f "$STATE" ] && read -r GOT TRIES <"$STATE"; }
mark_used() { sed 's/^+//' <<<"$1" >>"$USED"; }
is_used() { [ -f "$USED" ] && grep -Fxq "$(sed 's/^+//' <<<"$1")" "$USED"; }

extract_code() {
  local t c; t=$(tr 'A-Z' 'a-z' <<<"$1")
  c=$(grep -oE 'telegram[^0-9]{0,40}[0-9]{4,6}' <<<"$t" | grep -oE '[0-9]{4,6}' | head -1)
  [ -z "$c" ] && c=$(grep -oE 'code[^0-9]{0,20}[0-9]{4,6}' <<<"$t" | grep -oE '[0-9]{4,6}' | head -1)
  [ -z "$c" ] && c=$(grep -oE '\b[0-9]{5}\b' <<<"$t" | head -1)
  printf '%s' "$c"
}

sa_pool() {
  local r; r=$(curl_json GET "$SAAPP/v1/me/free-numbers" "Authorization: Bearer $(cfg_get SAAPP_KEY)") || return 1
  jq -r '(.items // .data // .) | .[] | [(.id|tostring), (.phone // .number // "")] | @tsv' <<<"$r" 2>/dev/null \
    | awk -F'\t' 'NF>1 && $2!=""' | shuf
}
sa_codes() {
  local r; r=$(curl_json GET "$SAAPP/v1/me/free-numbers/$1/sms" "Authorization: Bearer $(cfg_get SAAPP_KEY)") || return 0
  jq -r '(.items // .data // .) | .[] | [(.id // .code // "" | tostring), (.text // .body // "")] | @tsv' <<<"$r" 2>/dev/null
}

st_pool() {
  local k r n i
  k=$(cfg_get STWINS_KEY)
  r=$(curl_json GET "$STWINS/apps" "Authorization: Bearer $k") || return 1
  n=$(jq -r '(.apps // .)[] | select((.name|ascii_downcase)|contains("telegram")) | .name' <<<"$r" 2>/dev/null | head -1)
  [ -z "$n" ] && { echo "telegram tidak ada di daftar app" >&2; return 1; }
  for i in 1 2 3; do
    curl_json POST "$STWINS/claim" "Authorization: Bearer $k" \
      -H 'Content-Type: application/json' -d "{\"appName\":\"$n\"}" \
      | jq -r '[(.id|tostring), (.phone // ""), (.token // "")] | @tsv' 2>/dev/null
    sleep 1
  done
}
st_codes() {
  local k; k=$(cfg_get STWINS_KEY)
  curl_json GET "$STWINS/sessions/$1" "Authorization: Bearer $k" --get --data-urlencode "token=$2" \
    | jq -r '.sms | select(.!=null) | [(.id // .code // "" | tostring), (.text // "")] | @tsv' 2>/dev/null
}
st_done() {
  local k; k=$(cfg_get STWINS_KEY)
  curl_json POST "$STWINS/sessions/$1/release" "Authorization: Bearer $k" \
    -H 'Content-Type: application/json' -d "{\"token\":\"$2\"}" >/dev/null 2>&1
}

otp_country() {
  case ${1^^} in
    US|USA|UNITED*) echo USA;;
    UK|GB|BRITAIN*) echo UK;;
    CA|CANADA) echo Canada;;
    DE|GERMANY) echo Germany;;
    FR|FRANCE) echo France;;
    ES|SPAIN) echo Spain;;
    NL|NETHERLANDS) echo Netherlands;;
    IN|INDIA) echo India;;
    ID|INDONESIA) echo Indonesia;;
    UA|UKRAINE) echo Ukraine;;
    MD|MOLDOVA) echo Moldova;;
    *) echo "${1^^}";;
  esac
}
otp_pool() {
  local b c; b=$(cfg_get OTPAPI_BASE); b=${b%/}; c=$(otp_country "$1")
  curl_json GET "$b/list/$c" "" \
    | jq -r '(.phones // .)[] | if type=="string" then . else (.value // .phone // "") end' 2>/dev/null \
    | awk 'NF' | shuf | head -8
}
otp_codes() {
  local b c p; b=$(cfg_get OTPAPI_BASE); b=${b%/}
  c=$(otp_country "$(cfg_get COUNTRY)"); p=${1#+}
  curl_json GET "$b/$c/$p" "" --get --data-urlencode 'match=Telegram' --data-urlencode 'ago=3m' \
    | jq -r 'if .result.otp then [(.result.url // .result.otp), (.result.message // "")] | @tsv else empty end' 2>/dev/null
}

engine() { python "$ENG" "$@" 2>&1; }
engine_retry() {
  local i out
  for i in 1 2 3; do
    out=$(engine "$@") && { printf '%s\n' "$out"; return 0; }
    [ "$i" -lt 3 ] && sleep "$i"
  done
  printf '%s\n' "$out"; return 1
}

wait_code() {
  local src=$1 item=$2 token=${3-} end=$(( $(date +%s) + OTP_TIMEOUT ))
  local seen=$'\n' batch key text code
  while [ "$(date +%s)" -lt "$end" ]; do
    case $src in
      saapp) batch=$(sa_codes "$item");;
      smstwins) batch=$(st_codes "$item" "$token");;
      otpapi) batch=$(otp_codes "$item");;
    esac
    while IFS=$'\t' read -r key text; do
      [ -z "${key:-}" ] && continue
      grep -qxF -- "$key" <<<"$seen" && continue
      seen+="$key"$'\n'
      code=$(extract_code "$text")
      [ -n "$code" ] && { printf '%s' "$code"; return 0; }
    done <<<"$batch"
    printf '.' >&2
    sleep 4
  done
  return 1
}

bar() {
  local p=$(( $1 * 100 / $2 )) f=$(( $1 * 20 / $2 ))
  printf '[%s%s] %3d%%  %d/%d' "$(printf '#%.0s' $(seq 1 "$f" 2>/dev/null))" \
    "$(printf '.%.0s' $(seq 1 $(( 20 - f )) 2>/dev/null))" "$p" "$1" "$2"
}

show_user() {
  jq -r '"   @\(.username // .phone)  id=\(.id)  premium=\(.premium)  dc=\(.dc // "-")  \(.created_at)"' <<<"$1" 2>/dev/null
}

hunt_one() {
  local src=$1 phone=$2 item=$3 token=${4-} out hash type code pw user
  printf ' + %s  %s(via %s)%s\n' "$phone" "$D" "$src" "$X"
  out=$(engine_retry send "$phone") || { echo "   x mesin gagal"; return 1; }
  sed -n 's/^NOTE=/   ! /p' <<<"$out"
  if grep -q '^ERR=' <<<"$out"; then echo "   x $(sed -n 's/^ERR=//p' <<<"$out" | head -1)"; return 1; fi
  hash=$(sed -n 's/^HASH=//p' <<<"$out" | head -1)
  type=$(sed -n 's/^TYPE=//p' <<<"$out" | head -1)
  [ -z "$hash" ] && { echo "   x tanpa hash"; return 1; }
  [ "$type" = "SentCodeTypeApp" ] && echo "   ! kode ke aplikasi"

  code=$(wait_code "$src" "$item" "$token") || { echo "   x OTP tidak masuk"; return 1; }
  vib 240; printf '   + kode %s\n' "$code"; clip "$code"; log "otp $phone $code"

  out=$(engine_retry signin "$phone" "$hash" "$code")
  if grep -q '^NEED2FA' <<<"$out"; then
    pw=$(cfg_get PASS2FA)
    if [ -n "$pw" ]; then out=$(engine_retry pass "$phone" "$pw" 1)
    else
      pw=$(askpass "sandi 2FA")
      [ -z "$pw" ] && { echo "   x butuh 2FA"; return 1; }
      out=$(engine_retry pass "$phone" "$pw" 0)
    fi
  fi
  if ! grep -q '^OK=1' <<<"$out"; then echo "   x $(sed -n 's/^ERR=//p' <<<"$out" | head -1)"; return 1; fi

  user=$(sed -n 's/^USER=//p' <<<"$out" | head -1)
  [ -n "$user" ] && printf '%s\n' "$user" >>"$ACC"
  show_user "$user"
  vib 420; toast "akun bertambah"
  return 0
}

pick_source() {
  local s
  for s in "${SRCS[@]}"; do [ "$(cool_get "$s")" -eq 0 ] && { echo "$s"; return; }; done
  echo "${SRCS[$(( RANDOM % ${#SRCS[@]} ))]}"
}

hunt() {
  need_cfg || return 1
  local country count per delay strict resume maks cur entry item token phone out
  country=$(ask "negara" "$(cfg_get COUNTRY)"); country=${country^^}
  count=$(ask "jumlah akun" 1)
  per=$(ask "percobaan per akun" 8)
  delay=$(ask "jeda antar nomor (detik)" 3)
  strict=$(ask_yn "mode ketat (cooldown saat otp kosong)" n)
  resume=$(ask_yn "lanjutkan progres terakhir" n)
  cfg_set COUNTRY "$country"

  banner "buru $count akun dari $country"
  out=$(engine probe)
  if grep -q '^OK=' <<<"$out"; then printf ' %stelegram siap (%s)%s\n' "$D" "$(sed -n 's/^OK=//p' <<<"$out")" "$X"
  else printf '%slogin belum siap: %s - jalankan menu 2%s\n' "$R" "$(sed -n 's/^ERR=//p' <<<"$out" | head -1)" "$X"; return 1; fi

  SRCS=()
  [ -n "$(cfg_get SAAPP_KEY)" ] && SRCS+=(saapp)
  [ -n "$(cfg_get STWINS_KEY)" ] && SRCS+=(smstwins)
  [ -n "$(cfg_get OTPAPI_BASE)" ] && SRCS+=(otpapi)
  [ "${#SRCS[@]}" -eq 0 ] && { printf '%stidak ada sumber aktif%s\n' "$R" "$X"; return 1; }

  GOT=0; TRIES=0; [ "$resume" = 1 ] && state_load
  maks=$(( count * per ))
  local pool=() t0; t0=$(date +%s)

  while [ "$GOT" -lt "$count" ] && [ "$TRIES" -lt "$maks" ]; do
    if [ "${#pool[@]}" -eq 0 ]; then
      cur=$(pick_source)
      case $cur in
        saapp) mapfile -t pool < <(sa_pool | awk -F'\t' '{printf "%s\t\t%s\n", $1, $2}');;
        smstwins) mapfile -t pool < <(st_pool | awk -F'\t' 'NF>2 {printf "%s\t%s\t%s\n", $1, $3, $2}');;
        otpapi) mapfile -t pool < <(otp_pool "$country" | awk '{printf "%s\t\t%s\n", $1, $1}');;
      esac
      if [ "${#pool[@]}" -eq 0 ]; then
        cool_set "$cur" 120; printf '%s%s: pool kosong%s\n' "$R" "$cur" "$X"
        TRIES=$(( TRIES + 1 )); state_save; sleep 3; continue
      fi
    fi

    entry=${pool[-1]}; unset 'pool[-1]'
    IFS=$'\t' read -r item token phone <<<"$entry"
    TRIES=$(( TRIES + 1 )); state_save
    is_used "$phone" && continue

    printf '\n%s%s%s  %s#%d%s\n' "$D" "$(bar "$GOT" "$count")" "$X" "$D" "$TRIES" "$X"
    if hunt_one "$cur" "$phone" "$item" "$token"; then
      GOT=$(( GOT + 1 )); mark_used "$phone"; state_save
      printf '%s   BERHASIL  %d/%d%s\n' "$G" "$GOT" "$count" "$X"; log "ok $phone"
    else
      mark_used "$phone"; log "gagal $phone"
      [ "$strict" = 1 ] && cool_set "$cur" 90
    fi
    [ "$cur" = smstwins ] && st_done "$item" "$token"
    sleep "$delay"
  done

  printf '\n%s-- selesai --%s\n' "$D" "$X"
  printf '%s%d akun / %d percobaan / %d detik%s\n' "$G" "$GOT" "$TRIES" "$(( $(date +%s) - t0 ))" "$X"
  [ "$GOT" -gt 0 ] && printf '%sdata: %s%s\n' "$D" "$ACC" "$X"
  return 0
}

setup() {
  banner "konfigurasi cepat"
  printf ' 3 langkah, sisanya otomatis.\n\n'

  printf '%s1. kredensial telegram%s\n' "$Y" "$X"
  printf '   buka %shttps://my.telegram.org%s -> API development tools\n\n' "$D" "$X"
  local id hash
  while :; do
    id=$(ask "api_id" "$(cfg_get API_ID)")
    [ -n "$id" ] && [ -z "${id//[0-9]/}" ] && break
    printf '   %sapi_id harus angka%s\n' "$R" "$X"
  done
  while :; do
    hash=$(ask "api_hash" "$(cfg_get API_HASH)")
    [ ${#hash} -ge 30 ] && break
    printf '   %sapi_hash 32 karakter%s\n' "$R" "$X"
  done
  cfg_set API_ID "$id"; cfg_set API_HASH "$hash"

  printf '\n%s2. sumber nomor gratis%s\n' "$Y" "$X"
  printf '   %s[1]%s sms-activate.app  kunci langsung jadi, tercepat\n' "$G" "$X"
  printf '   %s[2]%s smstwins         perlu di-approve admin, lebih stabil\n' "$G" "$X"
  printf '   %s[3]%s otp-api sendiri  tanpa kunci, butuh docker\n' "$G" "$X"
  printf '   %s[4]%s lewati           isi nanti\n\n' "$G" "$X"
  local pick k
  pick=$(ask "pilihan" "1")
  case $pick in
    1) k=$(askpass "tempel kunci sms-activate.app")
       [ -n "$k" ] && cfg_set SAAPP_KEY "$k" || printf '   %skunci kosong, diisi nanti%s\n' "$R" "$X";;
    2) k=$(askpass "tempel kunci smstwins")
       [ -n "$k" ] && cfg_set STWINS_KEY "$k" || printf '   %skunci kosong, diisi nanti%s\n' "$R" "$X";;
    3) k=$(ask "base otp-api" "$(cfg_get OTPAPI_BASE)")
       [ -n "$k" ] && cfg_set OTPAPI_BASE "${k%/}";;
    *) printf '   %sdilewati%s\n' "$D" "$X";;
  esac

  [ -z "$(cfg_get COUNTRY)" ] && cfg_set COUNTRY ID
  [ -f "$CFG" ] && chmod 600 "$CFG"

  printf '\n%s3. ringkasan%s\n' "$Y" "$X"
  local n=0
  printf '   api_id      %s\n' "$(cfg_get API_ID)"
  [ -n "$(cfg_get SAAPP_KEY)" ] && { printf '   saapp       %s\n' "aktif"; n=$(( n + 1 )); }
  [ -n "$(cfg_get STWINS_KEY)" ] && { printf '   smstwins    %s\n' "aktif"; n=$(( n + 1 )); }
  [ -n "$(cfg_get OTPAPI_BASE)" ] && { printf '   otp-api     %s\n' "$(cfg_get OTPAPI_BASE)"; n=$(( n + 1 )); }
  printf '   negara      %s\n' "$(cfg_get COUNTRY)"
  printf '   sumber      %s%d%s\n' "$([ "$n" -gt 0 ] && printf '%s' "$G" || printf '%s' "$R")" "$n" "$X"

  if [ "$n" -eq 0 ]; then
    printf '\n%sbelum ada sumber. hunt tidak akan jalan sebelum diisi.%s\n' "$R" "$X"
  fi
  if [ "$(ask_yn "atur lanjutan (proxy / 2fa)?" n)" = 1 ]; then lanjutan; fi
  printf '\n%sselesai. lanjut menu 2 untuk periksa sistem.%s\n' "$G" "$X"
}

lanjutan() {
  banner "pengaturan lanjutan"
  printf ' %skosongkan = biarkan seperti sekarang%s\n\n' "$D" "$X"
  local v
  v=$(askpass 'sandi 2FA yang dipasang'); [ -n "$v" ] && cfg_set PASS2FA "$v"
  v=$(ask 'proxy http' "$(cfg_get PROXY)"); cfg_set PROXY "$v"
  v=$(ask 'proxy socks5 telegram host:port' "$(cfg_get TG_PROXY)"); cfg_set TG_PROXY "$v"
  v=$(ask 'negara default' "$(cfg_get COUNTRY)"); cfg_set COUNTRY "${v^^}"
  printf '\n%stersimpan%s\n' "$G" "$X"
}

doctor() {
  need_cfg || return 1
  banner "pemeriksaan sistem"
  local out n k
  out=$(engine probe)
  if grep -q '^OK=' <<<"$out"; then printf ' telegram     %slolos%s %s\n' "$G" "$X" "$(sed -n 's/^OK=//p' <<<"$out")"
  else printf ' telegram     %sgagal%s %s\n' "$R" "$X" "$(sed -n 's/^ERR=//p' <<<"$out" | head -1)"; fi

  for s in saapp smstwins otpapi; do
    case $s in saapp) k=$(cfg_get SAAPP_KEY);; smstwins) k=$(cfg_get STWINS_KEY);; otpapi) k=$(cfg_get OTPAPI_BASE);; esac
    if [ -z "$k" ]; then printf ' sumber %-7s %skosong%s\n' "$s" "$D" "$X"; continue; fi
    case $s in
      saapp) n=$(sa_pool 2>/dev/null | wc -l);;
      smstwins) n=$(st_pool 2>/dev/null | wc -l);;
      otpapi) n=$(otp_pool "$(cfg_get COUNTRY)" 2>/dev/null | wc -l);;
    esac
    if [ "$n" -gt 0 ]; then printf ' sumber %-7s %slolos%s %d nomor\n' "$s" "$G" "$X" "$n"
    else printf ' sumber %-7s %sgagal%s kosong\n' "$s" "$R" "$X"; fi
  done
}

sources() {
  need_cfg || return 1
  banner "status sumber"
  local s k
  for s in saapp smstwins otpapi; do
    case $s in saapp) k=$(cfg_get SAAPP_KEY);; smstwins) k=$(cfg_get STWINS_KEY);; otpapi) k=$(cfg_get OTPAPI_BASE);; esac
    printf ' %-8s %s  cooldown %ss\n' "$s" "$([ -n "$k" ] && printf '%ssiap%s' "$G" "$X" || printf '%skosong%s' "$D" "$X")" "$(cool_get "$s")"
  done
}

login_manual() {
  need_cfg || return 1
  banner "login manual"
  local phone out hash code pw user
  phone=$(ask "nomor lengkap (+62...)")
  out=$(engine_retry send "$phone")
  sed -n 's/^NOTE=/   ! /p' <<<"$out"
  hash=$(sed -n 's/^HASH=//p' <<<"$out" | head -1)
  if [ -z "$hash" ]; then printf '   x %s\n' "$(sed -n 's/^ERR=//p' <<<"$out" | head -1)"; return 1; fi
  printf '   kode dikirim. buka Telegram di perangkat lain bila perlu.\n'
  code=$(ask "kode OTP")
  out=$(engine_retry signin "$phone" "$hash" "$code")
  if grep -q '^NEED2FA' <<<"$out"; then
    pw=$(askpass "sandi 2FA"); [ -z "$pw" ] && { printf '   x butuh 2FA\n'; return 1; }
    out=$(engine_retry pass "$phone" "$pw" 0)
  fi
  user=$(sed -n 's/^USER=//p' <<<"$out" | head -1)
  if [ -n "$user" ]; then printf '%s\n' "$user" >>"$ACC"; show_user "$user"
  else printf '%s%s%s\n' "$R" "$(sed -n 's/^ERR=//p' <<<"$out" | head -1)" "$X"; fi
}

info_akun() {
  need_cfg || return 1
  banner "info akun"
  local p out user list=()
  p=$(ask "nomor (kosong = semua sesi)" "")
  if [ -n "$p" ]; then list=("${p#+}"); else
    for f in "$SESS"/*.session; do [ -e "$f" ] && list+=("$(basename "$f" .session)"); done
  fi
  [ "${#list[@]}" -eq 0 ] && { printf '%skosong%s\n' "$D" "$X"; return 0; }
  for p in "${list[@]}"; do
    out=$(engine me "$p")
    user=$(sed -n 's/^USER=//p' <<<"$out" | head -1)
    if [ -n "$user" ]; then show_user "$user"; else printf ' %s: %s\n' "$p" "$(sed -n 's/^ERR=//p' <<<"$out" | head -1)"; fi
  done
}

daftar_akun() {
  [ -f "$ACC" ] || { printf '%sbelum ada data%s\n' "$D" "$X"; return 0; }
  banner "daftar akun"
  tail -n 30 "$ACC" | jq -r '"\(.phone)\t@\(.username // "-")\t\(.id)\t\(.premium)"' 2>/dev/null \
    | awk -F'\t' '{printf " %-16s %-18s %-12s %s\n", $1, $2, $3, $4}'
}

export_data() {
  [ -f "$ACC" ] || { printf '%sbelum ada data%s\n' "$D" "$X"; return 0; }
  local fmt out
  fmt=$(ask "format (csv/json)" csv)
  out=$(ask "nama berkas" "accounts.$fmt")
  if [ "$fmt" = csv ]; then
    printf 'phone,id,username,first_name,premium,twofa,dc,created_at\n' >"$out"
    jq -r '[.phone, .id, .username, .first_name, .premium, .twofa, .dc, .created_at] | @csv' "$ACC" >>"$out"
  else jq -s '.' "$ACC" >"$out"; fi
  printf '%s%d akun -> %s%s\n' "$G" "$(wc -l <"$ACC")" "$out" "$X"
}

perbarui() {
  local url; url=$(cfg_get SELF_URL)
  [ -z "$url" ] && { printf '%sSELF_URL kosong. isi manual di config.%s\n' "$R" "$X"; return 1; }
  banner "memperbarui"
  bash <(curl -fsSL "$url") --update || { printf '%sgagal memperbarui%s\n' "$R" "$X"; return 1; }
  printf '%sselesai%s\n' "$G" "$X"
}

menu() {
  if [ ! -f "$CFG" ]; then
    banner "pertama kali"
    printf '%s3 langkah singkat, siapkan dulu:%s\n' "$Y" "$X"
    printf ' 1. api_id dan api_hash dari my.telegram.org\n'
    printf ' 2. satu kunci sumber gratis\n\n'
    setup
  fi
  local p
  while :; do
    banner "menu utama"
    printf ' %snegara %s | sumber aktif %s | akun %s%s\n\n' "$D" "$(cfg_get COUNTRY)" \
      "$( [ -n "$(cfg_get SAAPP_KEY)" ] && echo -n 1; [ -n "$(cfg_get STWINS_KEY)" ] && echo -n 1; [ -n "$(cfg_get OTPAPI_BASE)" ] && echo -n 1 )" \
      "$( [ -f "$ACC" ] && wc -l <"$ACC" || echo 0 )" "$X"
    printf '  %s[1]%s konfigurasi (3 langkah)\n' "$Y" "$X"
    printf '  %s[2]%s periksa sistem\n' "$Y" "$X"
    printf '  %s[3]%s status sumber\n' "$Y" "$X"
    printf '  %s[4]%s buru akun\n' "$Y" "$X"
    printf '  %s[5]%s login manual\n' "$Y" "$X"
    printf '  %s[6]%s info akun\n' "$Y" "$X"
    printf '  %s[7]%s daftar akun\n' "$Y" "$X"
    printf '  %s[8]%s export data\n' "$Y" "$X"
    printf '  %s[9]%s perbarui skrip\n' "$Y" "$X"
    printf '  %s[L]%s pengaturan lanjutan\n' "$Y" "$X"
    printf '  %s[0]%s keluar\n' "$Y" "$X"
    read -r -p $'\n nomor: ' p
    case ${p,,} in
      0) printf '\n%sselesai%s\n' "$D" "$X"; return 0;;
      1) setup;; 2) doctor;; 3) sources;; 4) hunt;;
      5) login_manual;; 6) info_akun;; 7) daftar_akun;; 8) export_data;; 9) perbarui;; l) lanjutan;;
      *) printf ' %spilihan salah%s\n' "$R" "$X";;
    esac
    read -r -p $'\n enter untuk kembali ' _
  done
}

main() { preflight; menu; }
trap 'printf "\n%sdihentikan%s\n" "$D" "$X"; exit 130' INT
main
AX3_EOF

if ! bash -n "$DIR/ax3net.sh"; then
  printf '%sSintaks skrip rusak, symlink tidak dibuat.%s\n' "$R" "$X"; exit 1
fi
python -c "import ast;ast.parse(open('$DIR/engine.py').read())" || {
  printf '%sSintaks mesin rusak.%s\n' "$R" "$X"; exit 1; }
chmod +x "$DIR/ax3net.sh" "$DIR/engine.py"

mkdir -p "$PREFIX/bin"
ln -sf "$DIR/ax3net.sh" "$PREFIX/bin/ax3net"
[ -f "$DIR/config.conf" ] && chmod 600 "$DIR/config.conf"

grep -q '^SELF_URL=' "$DIR/config.conf" 2>/dev/null \
  && sed -i "s|^SELF_URL=.*|SELF_URL=$AX3NET_URL|" "$DIR/config.conf" \
  || printf 'SELF_URL=%s\n' "$AX3NET_URL" >>"$DIR/config.conf"

printf '\n\033[1;32mTERPASANG\033[0m  ->  perintah: ax3net\n'
printf '  konfigurasi, sesi, dan data lama tetap utuh.\n\n'
[ "$LAUNCH" = 1 ] && [ -t 0 ] && exec ax3net
printf '  jalankan: ax3net\n'
