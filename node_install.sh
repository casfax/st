#!/usr/bin/env bash
# SAFETY Node Setup — мастер установки ноды Remnawave (Self-steal с nginx) и Psiphon.
# Запуск под root:  bash node_install.sh
set -euo pipefail

VERSION=1.0
OUT_DIR=${OUT_DIR:-/root/node-profile}
NODE_DIR=/opt/remnanode
DECOY_DIR=/var/www/decoy
DECOY_SOCK=/dev/shm/nginx.sock
PSIPHON_URL=https://raw.githubusercontent.com/Chara-Freedom/vps-psiphon/main/psiphon_install.sh

# ---------------------------------------------------------------- оформление --
R=$'\033[0m'; B=$'\033[1m'; RED=$'\033[1;31m'; GRN=$'\033[1;32m'; YEL=$'\033[1;33m'; CYA=$'\033[1;36m'; DIM=$'\033[2m'
line() { printf '%s────────────────────────────────────────────────────────%s\n' "$DIM" "$R"; }
info() { printf '%s[INFO]%s %s\n' "$CYA" "$R" "$*"; }
ok()   { printf '%s[ OK ]%s %s\n' "$GRN" "$R" "$*"; }
warn() { printf '%s[ !! ]%s %s\n' "$YEL" "$R" "$*"; }
die()  { printf '%s[ОШИБКА]%s %s\n' "$RED" "$R" "$*" >&2; exit 1; }
step() { echo; line; printf '%sШаг %s. %s%s\n' "$B" "$1" "$2" "$R"; line; }
pause() { echo; read -r -p "$CYA${1:-Нажмите Enter, чтобы продолжить}$R " _ || die "ввод прерван"; }

# ask ПЕРЕМЕННАЯ "вопрос" [по умолчанию] [regex]
ask() {
  local __v=$1 q=$2 def=${3:-} re=${4:-.+} __a
  while :; do
    read -r -p "$CYA$q$R${def:+ [$def]}: " __a || die "ввод прерван"
    __a=${__a:-$def}
    [[ $__a =~ $re ]] && { printf -v "$__v" '%s' "$__a"; return; }
    warn "не подходит, попробуйте ещё раз"
  done
}
yes_no() { local yn; ask yn "$1 (y/n)" "${2:-y}" '^[yYnN]$'; [[ $yn =~ [yY] ]]; }

DOMAIN_RE='^([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$'
PORT_RE='^([1-9][0-9]{0,3}|[1-5][0-9]{4}|6[0-4][0-9]{3}|65[0-4][0-9]{2}|655[0-2][0-9]|6553[0-5])$'
IP_RE='^([0-9]{1,3}\.){3}[0-9]{1,3}$'

# ------------------------------------------------- ответы между запусками --
SNI="" EMAIL="" TAG="" NODE_PORT="" PANEL_IP="" REGION="" PUBLIC_KEY="" SHORT_ID="" PRIVATE_KEY=""
SAVED="SNI EMAIL TAG NODE_PORT PANEL_IP REGION"
load_answers() { if [ -s "$OUT_DIR/answers.env" ]; then . "$OUT_DIR/answers.env"; fi; }
save_answers() {
  local v; mkdir -p "$OUT_DIR"; chmod 700 "$OUT_DIR"
  (umask 077; for v in $SAVED; do printf '%s=%q\n' "$v" "${!v}"; done >"$OUT_DIR/answers.env")
}

b64url() { base64 -w0 | tr '+/' '-_' | tr -d '='; }

# Ключи сохраняются: повторный запуск не ломает уже созданный в панели хост.
make_keys() {
  mkdir -p "$OUT_DIR"; chmod 700 "$OUT_DIR"
  if [ -s "$OUT_DIR/keys.env" ]; then
    # shellcheck disable=SC1091
    . "$OUT_DIR/keys.env"
    say "Использую ключи прошлого запуска ($OUT_DIR/keys.env)"
    return
  fi
  local pem; pem=$(openssl genpkey -algorithm X25519)
  PRIVATE_KEY=$(openssl pkey -outform DER <<<"$pem" | tail -c 32 | b64url)
  PUBLIC_KEY=$(openssl pkey -pubout -outform DER <<<"$pem" | tail -c 32 | b64url)
  SHORT_ID=$(openssl rand -hex 8)
  (umask 077; printf 'PRIVATE_KEY=%s\nPUBLIC_KEY=%s\nSHORT_ID=%s\n' \
     "$PRIVATE_KEY" "$PUBLIC_KEY" "$SHORT_ID" >"$OUT_DIR/keys.env")
}

# Шаблон из статьи VPN-HUB «Self-steal с nginx» (23-selfsteal-nginx).
# Добавлены только свой shortId и маршрут Gemini через Psiphon.
write_profile() {
  TAG=$TAG SNI=$SNI DECOY_SOCK=$DECOY_SOCK PRIVATE_KEY=$PRIVATE_KEY SHORT_ID=$SHORT_ID REGION=$REGION \
  python3 - >"$OUT_DIR/profile.json" <<'PY'
import json, os
e = os.environ
profile = {
    "log": {"loglevel": "none"},
    "inbounds": [{
        "tag": e["TAG"],
        "port": 443, "protocol": "vless",
        "settings": {"clients": [], "decryption": "none"},
        "sniffing": {"enabled": True, "destOverride": ["http", "tls", "quic"]},
        "streamSettings": {
            "network": "raw",
            "security": "reality",
            "realitySettings": {
                "xver": 1,
                "target": e["DECOY_SOCK"],
                "spiderX": "",
                "shortIds": [e["SHORT_ID"]],
                "privateKey": e["PRIVATE_KEY"],
                "serverNames": [e["SNI"]],
            },
        },
    }],
    "outbounds": [
        {"tag": "DIRECT", "protocol": "freedom"},
        {"tag": "BLOCK", "protocol": "blackhole"},
    ],
    "routing": {"rules": [
        {"ip": ["geoip:private"], "outboundTag": "BLOCK"},
        {"protocol": ["bittorrent"], "outboundTag": "BLOCK"},
    ]},
}
if e["REGION"]:
    # режим packet (по умолчанию в psiphon_install.sh): привязка к tun-устройству, не SOCKS
    profile["outbounds"].append({"tag": "psiphon-out", "protocol": "freedom", "streamSettings": {
        "sockopt": {"interface": "vps-psiphon", "domainStrategy": "ForceIPv4v6"}}})
    profile["routing"]["rules"].append({"outboundTag": "psiphon-out", "domain": [
        "domain:gemini.google.com", "domain:generativelanguage.googleapis.com",
        "domain:ai.google.dev", "domain:aistudio.google.com",
        "domain:alkalimakersuite-pa.clients6.google.com", "geosite:google-deepmind"]})
print(json.dumps(profile, ensure_ascii=False, indent=2))
PY
  chmod 600 "$OUT_DIR/profile.json"
}

# ----------------------------------------------------------------------- шаги --
my_ip() { curl -4 -fsS -m 10 https://api.ipify.org || true; }
port_owner() { ss -tlnpH "( sport = :$1 )" | grep -o 'users:(("[^"]*' | head -1 | cut -d'"' -f2 || true; }
node_up() { [ "$(docker inspect -f '{{.State.Running}}' remnanode 2>/dev/null)" = true ]; }

do_docker() {
  cat <<T
Будут установлены (что уже есть, то не переустанавливается):
  curl, openssl, python3, ca-certificates, ufw, Docker с Compose
T
  yes_no "Установить?" y || die "без этих пакетов продолжить нельзя"
  info "Обновляю список пакетов и ставлю нужное…"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq curl openssl python3 ufw ca-certificates >/dev/null
  if command -v docker >/dev/null; then ok "Docker уже установлен"; else
    info "Ставлю Docker…"
    local f; f=$(mktemp); curl -fsSL -m 60 https://get.docker.com -o "$f"; sh "$f"; rm -f "$f"
  fi
  docker compose version >/dev/null 2>&1 || die "нет docker compose"
  ok "Пакеты готовы"
}

ask_domain() {
  local ip; ip=$(my_ip); [ -n "$ip" ] || die "не удалось узнать IP сервера"
  cat <<T
Нужен свой домен или поддомен. В DNS создайте запись:

    тип A    имя: ваш-поддомен    значение: ${B}$ip${R}

В Cloudflare — только «DNS only» (серое облако).
T
  while :; do
    ask SNI "Домен ноды" "$SNI" "$DOMAIN_RE"
    if getent ahostsv4 "$SNI" | awk '{print $1}' | grep -qxF "$ip"; then ok "$SNI указывает на $ip"; break; fi
    warn "$SNI пока не указывает на $ip. Поправьте DNS, подождите пару минут."
    yes_no "Проверить ещё раз?" y || die "без DNS сертификат не выпустить"
  done
  ask EMAIL "Email для сертификата Let's Encrypt" "$EMAIL" '^[^@ ]+@[^@ ]+\.[^@ ]+$'
  save_answers
}

nginx_conf() {
  cat <<N
server {
    listen unix:$DECOY_SOCK ssl proxy_protocol;
    server_name $SNI;
    ssl_certificate     /etc/letsencrypt/live/$SNI/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$SNI/privkey.pem;
    ssl_protocols TLSv1.3;
    set_real_ip_from unix:;
    real_ip_header proxy_protocol;
    server_tokens off;
    root $DECOY_DIR;
    location / { try_files \$uri /index.html; }
}
N
}

# Заглушки свои, без чужих названий и логотипов и без форм ввода: это обычный сайт, не подделка.
page() { # page "заголовок вкладки" "стили" "тело"
  cat >"$DECOY_DIR/index.html" <<H
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>$1</title><style>*{box-sizing:border-box;margin:0;padding:0}body{font:16px/1.6 system-ui,-apple-system,Segoe UI,sans-serif}$2</style></head>
<body>$3</body></html>
H
}

choose_decoy() {
  mkdir -p "$DECOY_DIR"
  local c src def=1 name=${SNI%%.*}
  [ -s "$DECOY_DIR/index.html" ] && def=0
  cat <<M
Какую страницу показывать на $SNI?
  1. Скоро открытие   — тёмная, одна фраза по центру
  2. Блог             — светлая, несколько заметок
  3. Портфолио        — фотограф, цветные плитки
  4. Документация     — боковое меню и текст
  5. Техработы        — сервис временно недоступен
  6. Своя страница    — путь к HTML-файлу или папке на этом сервере
  0. Оставить как есть
M
  ask c "Заглушка" "$def" '^[0-6]$'
  if [ "$c" = 0 ] && [ ! -s "$DECOY_DIR/index.html" ]; then c=1; fi
  if [ "$c" != 0 ] && [ -s "$DECOY_DIR/index.html" ]; then
    cp -a "$DECOY_DIR" "$DECOY_DIR.bak.$(date +%s)"
  fi
  case $c in
    1) page "$name — coming soon" 'body{min-height:100vh;display:grid;place-items:center;background:#0f1115;color:#e8e8e8;text-align:center;padding:2rem}h1{font-weight:300;font-size:2.4rem;letter-spacing:.3em;text-transform:uppercase}p{color:#8a909a;margin-top:1rem}' \
         "<main><h1>$name</h1><p>Something new is on the way.</p></main>" ;;
    2) page "$name — notes" 'body{background:#faf8f4;color:#2b2b2b;max-width:42rem;margin:auto;padding:3rem 1.2rem}h1{font:600 1.8rem Georgia,serif;border-bottom:2px solid #2b2b2b;padding-bottom:.6rem}article{margin-top:2.4rem}h2{font:600 1.25rem Georgia,serif}small{color:#8a857c}footer{margin-top:3rem;color:#8a857c;font-size:.85rem}' \
         "<h1>$name · notes</h1><article><h2>A slower morning routine</h2><small>Home</small><p>I stopped checking the phone before coffee. It is a small change, but the first hour of the day now feels twice as long.</p></article><article><h2>Keeping houseplants alive</h2><small>Garden</small><p>Most of mine suffered from too much water, not too little. Now I wait until the top of the soil is dry.</p></article><article><h2>Notes on walking</h2><small>Outdoors</small><p>A route you already know is a good place to think. A new one is a good place to stop thinking.</p></article><footer>Written for fun.</footer>" ;;
    3) page "$name — photography" 'body{background:#161616;color:#eee;padding:2.5rem 1.2rem;max-width:60rem;margin:auto}h1{font-weight:300;font-size:2rem}p{color:#999}.g{display:grid;grid-template-columns:repeat(auto-fill,minmax(14rem,1fr));gap:.8rem;margin-top:2rem}.g div{aspect-ratio:4/3;border-radius:6px}' \
         "<h1>$name</h1><p>Landscapes and quiet places.</p><div class=\"g\"><div style=\"background:linear-gradient(160deg,#f2b880,#7d4f6d)\"></div><div style=\"background:linear-gradient(200deg,#8ec5d6,#2f4858)\"></div><div style=\"background:linear-gradient(150deg,#b7c99a,#3f5e45)\"></div><div style=\"background:linear-gradient(180deg,#d9d4cc,#6b6b73)\"></div><div style=\"background:linear-gradient(130deg,#e8a0a0,#4a3b5c)\"></div><div style=\"background:linear-gradient(210deg,#f4d58d,#8c5e34)\"></div></div>" ;;
    4) page "$name — documentation" 'body{display:flex;flex-wrap:wrap;min-height:100vh;color:#222}nav{background:#f3f5f7;padding:1.5rem;flex:1 0 13rem;max-width:100%}nav b{display:block;margin-bottom:.8rem}nav span{display:block;color:#556;padding:.2rem 0}main{flex:999 1 20rem;padding:2rem;max-width:46rem}h1{font-size:1.7rem}h2{font-size:1.15rem;margin-top:1.8rem}code,pre{background:#f3f5f7;border-radius:4px;padding:.1rem .35rem}pre{padding:1rem;overflow:auto}' \
         "<nav><b>$name docs</b><span>Introduction</span><span>Installation</span><span>Configuration</span><span>FAQ</span></nav><main><h1>Introduction</h1><p>A small toolkit for organising local files and notes.</p><h2>Installation</h2><pre>unzip toolkit.zip\ncd toolkit</pre><h2>Configuration</h2><p>Settings live in <code>config.ini</code> next to the program.</p></main>" ;;
    5) page "$name — maintenance" 'body{min-height:100vh;display:grid;place-items:center;background:#eef1f5;color:#24303f;padding:1.5rem}main{background:#fff;border-radius:12px;padding:2.5rem;max-width:30rem;text-align:center;box-shadow:0 8px 30px rgba(0,0,0,.07)}h1{font-size:1.4rem}p{color:#6a7686;margin-top:.8rem}' \
         "<main><h1>Scheduled maintenance</h1><p>The service is temporarily unavailable while we carry out planned work. Please try again later.</p></main>" ;;
    6) ask src "Путь к HTML-файлу или папке с index.html"
       if [ -f "$src" ]; then cp "$src" "$DECOY_DIR/index.html"
       elif [ -f "$src/index.html" ]; then cp -a "$src/." "$DECOY_DIR/"
       else die "нет такого файла и нет index.html в папке: $src"; fi ;;
  esac
  chmod -R a+rX "$DECOY_DIR"
  ok "Заглушка готова"
}

do_nginx() {
  [ -n "$SNI" ] && [ -n "$EMAIL" ] || ask_domain
  local o; o=$(port_owner 80); [ -z "$o" ] || [ "$o" = nginx ] || die "порт 80 занят: $o"
  info "Ставлю nginx и certbot…"
  apt-get install -y -qq nginx certbot >/dev/null
  rm -f /etc/nginx/sites-enabled/default
  ufw allow 80/tcp >/dev/null
  info "Выпускаю сертификат для $SNI…"
  systemctl stop nginx
  certbot certonly --standalone -n --agree-tos -m "$EMAIL" -d "$SNI" --keep-until-expiring \
    --pre-hook "systemctl stop nginx" --post-hook "systemctl start nginx" \
    || { systemctl start nginx || true; die "сертификат не выпущен: проверьте DNS и что порт 80 открыт у хостера"; }
  choose_decoy
  nginx_conf >/etc/nginx/sites-available/decoy
  # после аварийной остановки файл сокета остаётся и мешает запуску
  mkdir -p /etc/systemd/system/nginx.service.d
  printf '[Service]\nExecStartPre=/bin/rm -f %s\n' "$DECOY_SOCK" >/etc/systemd/system/nginx.service.d/decoy-sock.conf
  systemctl daemon-reload
  ln -sf /etc/nginx/sites-available/decoy /etc/nginx/sites-enabled/decoy
  nginx -t
  systemctl enable nginx >/dev/null 2>&1
  systemctl restart nginx
  ok "Сайт-обманка работает. Сменить страницу — пункт 10 меню"
}

do_psiphon() {
  cat <<T
Psiphon выпускает Gemini и AI Studio через другую страну.
Это сторонний скрипт Chara-Freedom/vps-psiphon.
Страны: AT AU BE BR CA CH CZ DE DK ES FR GB ID IE IN IT JP NL NO PL RS SE SG US
T
  ask REGION "Страна выхода" "${REGION:-US}" '^[A-Za-z]{2}$'; REGION=${REGION^^}
  local f; f=$(mktemp)
  curl -fsSL -m 60 "$PSIPHON_URL" -o "$f" || die "не скачался psiphon_install.sh"
  if bash "$f" --region "$REGION"; then ok "Psiphon установлен ($REGION)"; else
    REGION=""; save_answers; rm -f "$f"; die "Psiphon не установился"
  fi
  rm -f "$f"; save_answers
}

do_profile() {
  [ -n "$SNI" ] || ask_domain
  echo "Тег инбаунда должен быть уникальным в панели, например VLESS_SELFSTEAL_US."
  ask TAG "Тег инбаунда" "${TAG:-VLESS_SELFSTEAL${REGION:+_$REGION}}" '^[A-Za-z0-9_-]{2,40}$'
  save_answers; make_keys; write_profile
  chmod 600 "$OUT_DIR/profile.json"
  echo; line; cat "$OUT_DIR/profile.json"; line
  cat <<T

Что сделать в панели:
  1. ${B}Config Profiles → Create Config Profile${R}
  2. Имя — любое, например $TAG
  3. Удалите всё в редакторе и вставьте профиль выше
  4. ${B}Save${R}

Профиль сохранён в $OUT_DIR/profile.json. В нём приватный ключ — не пересылайте его.
T
  pause "Вставили и сохранили? Нажмите Enter"
}

do_node() {
  local ip SECRET_KEY o; ip=$(my_ip)
  cat <<T
Теперь создайте ноду в панели:
  1. ${B}Nodes → Management → + Create new node${R}
  2. Address: ${B}${ip:-IP этого сервера}${R}    Port: любой свободный, обычно 2222
  3. ${B}Select Config Profile${R} → ваш профиль → отметьте инбаунд ${TAG:-}
  4. Скопируйте ${B}SECRET_KEY${R} из блока «Important information»
  5. Нажмите ${B}Create/Save${R}
T
  ask NODE_PORT "Port, который указали в панели (NODE_PORT)" "${NODE_PORT:-2222}" "$PORT_RE"
  while :; do
    read -r -s -p "${CYA}Вставьте SECRET_KEY$R (на экране не виден): " SECRET_KEY || die "ввод прерван"; echo
    SECRET_KEY=${SECRET_KEY#*SECRET_KEY=}; SECRET_KEY=${SECRET_KEY//[\"\' ]/}
    [[ $SECRET_KEY =~ ^[A-Za-z0-9+/=_-]{100,}$ ]] && break
    warn "не похоже на SECRET_KEY, скопируйте ещё раз"
  done
  save_answers
  o=$(port_owner 443); [ -z "$o" ] || [[ $o =~ ^(rw-core|xray)$ ]] || die "порт 443 занят: $o"
  mkdir -p "$NODE_DIR" /var/log/remnanode
  if [ -f "$NODE_DIR/docker-compose.yml" ]; then
    cp -p "$NODE_DIR/docker-compose.yml" "$NODE_DIR/docker-compose.yml.bak.$(date +%s)"
  fi
  (umask 077; cat >"$NODE_DIR/docker-compose.yml" <<C
services:
  remnanode:
    container_name: remnanode
    hostname: remnanode
    image: remnawave/node:latest
    network_mode: host
    restart: always
    cap_add:
      - NET_ADMIN
    ulimits:
      nofile:
        soft: 1048576
        hard: 1048576
    environment:
      - NODE_PORT=$NODE_PORT
      - SECRET_KEY=$SECRET_KEY
    volumes:
      - /var/log/remnanode:/var/log/remnanode
      - /dev/shm:/dev/shm
C
  )
  info "Запускаю remnanode…"
  docker compose -f "$NODE_DIR/docker-compose.yml" up -d
  do_firewall
  ok "Нода запущена"
}

do_firewall() {
  if ! yes_no "Настроить файрвол (ufw)?" y; then warn "Правила файрвола не меняю. Проверьте сами, что порты 443, 80 и порт ноды доступны."; return 0; fi
  [ -n "$NODE_PORT" ] || ask NODE_PORT "NODE_PORT" 2222 "$PORT_RE"
  local ssh_now ssh_ports extra p keep80=y
  ssh_now=$(sshd -T 2>/dev/null | awk '$1=="port"{print $2}' | tr '\n' ' '); ssh_now=${ssh_now% }
  [ -n "$ssh_now" ] || die "не удалось определить порт SSH, файрвол не трогаю"
  echo "Порт SSH (сейчас на сервере: $ssh_now). Текущий открою в любом случае, чтобы вы не потеряли доступ."
  ask ssh_ports "Порты SSH, через пробел" "$ssh_now" '^[0-9 ]+$'
  ask PANEL_IP "IP сервера панели (только ему откроется порт $NODE_PORT)" "$PANEL_IP" "$IP_RE"
  echo "Порт 443 нужен клиентам, открываю всегда."
  echo "Порт 80 нужен для продления сертификата. Ответите n — буду открывать его только на время продления."
  yes_no "Держать порт 80 открытым постоянно?" y || keep80=n
  echo "Другие порты для всех (например 8443 2053). Если не нужны — просто Enter."
  ask extra "Дополнительные TCP-порты, через пробел" "-" '^(-|[0-9 ]+)$'
  [ "$extra" = - ] && extra=""
  for p in $ssh_ports $extra; do [[ $p =~ $PORT_RE ]] || die "неверный порт: $p"; done
  save_answers

  echo; echo "Будет открыто:"
  for p in $(printf '%s\n' $ssh_now $ssh_ports | sort -un); do echo "  $p/tcp — SSH, всем"; done
  echo "  443/tcp — клиенты, всем"
  echo "  80/tcp — $([ $keep80 = y ] && echo "сертификат, всем" || echo "только на время продления")"
  echo "  $NODE_PORT/tcp — нода, только $PANEL_IP"
  for p in $extra; do echo "  $p/tcp — дополнительный, всем"; done
  yes_no "Применить?" y || { warn "Файрвол не менял"; return 0; }

  for p in $ssh_now $ssh_ports $extra; do ufw allow "$p/tcp" >/dev/null; done
  ufw allow 443/tcp >/dev/null
  ufw allow from "$PANEL_IP" to any port "$NODE_PORT" proto tcp >/dev/null
  local pre=/etc/letsencrypt/renewal-hooks/pre/ufw80 post=/etc/letsencrypt/renewal-hooks/post/ufw80
  if [ $keep80 = y ]; then
    rm -f "$pre" "$post"; ufw allow 80/tcp >/dev/null
  else
    mkdir -p "${pre%/*}" "${post%/*}"
    printf '#!/bin/sh\nufw allow 80/tcp >/dev/null\n' >"$pre"
    printf '#!/bin/sh\nufw delete allow 80/tcp >/dev/null\n' >"$post"
    chmod 755 "$pre" "$post"; ufw delete allow 80/tcp >/dev/null 2>&1 || true
  fi
  if ufw status | grep -q '^Status: active'; then ok "Правила добавлены"; return 0; fi
  warn "Файрвол выключен. После включения остальные входящие порты закроются."
  if yes_no "Включить файрвол сейчас?" y; then ufw --force enable >/dev/null; ok "Файрвол включён"; fi
}

do_host() {
  [ -s "$OUT_DIR/keys.env" ] || die "сначала создайте профиль"
  . "$OUT_DIR/keys.env"
  cat >"$OUT_DIR/host.txt" <<H
  Remark       : любое имя для клиента, например страна
  Inbound      : $TAG
  Address      : $SNI
  Port         : 443
  Security     : reality
  SNI          : $SNI
  Public Key   : $PUBLIC_KEY
  Short ID     : $SHORT_ID
  Fingerprint  : firefox
H
  cat <<T
Последнее в панели:
  1. ${B}Hosts → Create${R}, заполните так:

T
  cat "$OUT_DIR/host.txt"
  printf '\n  2. %sInternal Squads%s → ваш сквад → включите инбаунд %s → Save\n' "$B" "$R" "$TAG"
  printf '     (без этого пользователи не увидят локацию)\n'
  pause "Сделали? Нажмите Enter, проверю ноду"
}

check() { if eval "$2" >/dev/null 2>&1; then ok "$1"; else warn "НЕ ПРОШЛО: $1"; BAD=$((BAD+1)); fi; }
do_check() {
  BAD=0
  info "Проверяю…"
  sleep 5
  check "контейнер remnanode запущен" 'node_up'
  check "nginx работает и сокет создан" 'systemctl is-active nginx && [ -S "$DECOY_SOCK" ]'
  check "Xray слушает порт 443 (панель прислала профиль)" '[[ $(port_owner 443) =~ ^(rw-core|xray)$ ]]'
  [ -z "$SNI" ] || check "по https://$SNI открывается сайт-обманка" 'curl -fsS -m 15 --resolve "$SNI:443:127.0.0.1" "https://$SNI/"'
  [ -z "$REGION" ] || check "Psiphon запущен" 'systemctl is-active vps-psiphon'
  if [ "$BAD" = 0 ]; then ok "Нода готова. Обновите подписку в клиенте и подключитесь."; else
    warn "Не прошло проверок: $BAD. Если нода только что добавлена, подождите минуту и повторите (пункт 7)."
  fi
}

do_full() {
  step "1 из 7" "Пакеты и Docker";          do_docker
  step "2 из 7" "Домен и сайт-обманка";     ask_domain; do_nginx
  step "3 из 7" "Psiphon"
  if yes_no "Ставить Psiphon?" y; then
    ( do_psiphon ) || warn "Продолжаю без Psiphon"
    REGION=""; load_answers
  else REGION=""; save_answers; fi
  step "4 из 7" "Профиль в панели";         do_profile
  step "5 из 7" "Нода в панели";            do_node
  step "6 из 7" "Хост и сквад";             do_host
  step "7 из 7" "Проверка";                 do_check
}

do_show() {
  [ -s "$OUT_DIR/profile.json" ] || die "профиля ещё нет"
  cat "$OUT_DIR/profile.json"
  if [ -s "$OUT_DIR/host.txt" ]; then echo; line; echo "Хост:"; cat "$OUT_DIR/host.txt"; fi
}

do_logs() {
  [ -f "$NODE_DIR/docker-compose.yml" ] || die "нода не установлена"
  docker logs --tail 40 remnanode 2>&1
}

do_update() {
  [ -f "$NODE_DIR/docker-compose.yml" ] || die "нода не установлена"
  docker compose -f "$NODE_DIR/docker-compose.yml" pull
  docker compose -f "$NODE_DIR/docker-compose.yml" up -d
  ok "remnanode обновлён"
}

# ----------------------------------------------------------------------- меню --
mark() { if eval "$1" >/dev/null 2>&1; then printf '%s●%s' "$GRN" "$R"; else printf '%s○%s' "$DIM" "$R"; fi; }

banner() {
  clear 2>/dev/null || true
  line
  printf '%s   SAFETY · Node Setup %s%s\n' "$GRN" "$VERSION" "$R"
  printf '   Remnawave · Self-steal с nginx · Psiphon\n'
  line
  printf '   Docker %s   nginx %s   Psiphon %s   Нода %s\n' \
    "$(mark 'command -v docker')" "$(mark 'systemctl is-active nginx')" \
    "$(mark 'systemctl is-active vps-psiphon')" "$(mark node_up)"
  line
}

menu() {
  cat <<M
  1. Полная установка новой ноды (мастер, 7 шагов)
  2. Только нода (remnanode)
  3. Только nginx + self-steal
  4. Только Psiphon
  5. Профиль: создать и показать
  6. Показать готовый профиль и данные хоста
  7. Проверить ноду
  8. Логи remnanode
  9. Обновить remnanode
 10. Сменить заглушку nginx
 11. Порты файрвола
  0. Выход
M
}

# Каждый пункт идёт в подоболочке: ошибка возвращает в меню, а не закрывает скрипт.
run_item() {
  local rc
  set +e
  ( set -e; load_answers; "$@" )
  rc=$?
  set -e
  [ "$rc" = 0 ] || warn "Пункт не выполнен. Исправьте причину и выберите его снова."
  load_answers
  pause "Enter — вернуться в меню"
}

do_decoy() { [ -n "$SNI" ] || ask SNI "Домен ноды" "" "$DOMAIN_RE"; choose_decoy; }
only_node() { do_docker; do_node; do_check; }
only_nginx() { do_docker; ask_domain; do_nginx; }
only_psiphon() { do_docker; do_psiphon; warn "Обновите outbound в панели: создайте профиль заново (пункт 5)."; }

main() {
  [ "$(id -u)" = 0 ] || die "запустите под root"
  command -v apt-get >/dev/null || die "нужен Debian или Ubuntu"
  command -v curl >/dev/null || { apt-get update -qq && apt-get install -y -qq curl >/dev/null; }
  load_answers
  local c
  while :; do
    banner; menu; echo
    ask c "Выберите пункт" "" '^([0-9]|10|11)$'
    case $c in
      1) run_item do_full ;;
      2) run_item only_node ;;
      3) run_item only_nginx ;;
      4) run_item only_psiphon ;;
      5) run_item do_profile ;;
      6) run_item do_show ;;
      7) run_item do_check ;;
      8) run_item do_logs ;;
      9) run_item do_update ;;
      10) run_item do_decoy ;;
      11) run_item do_firewall ;;
      0) exit 0 ;;
    esac
  done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
