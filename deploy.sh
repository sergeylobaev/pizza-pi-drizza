#!/usr/bin/env bash
# На Mac: bash deploy.sh --check  или  bash deploy.sh --deploy
# Рядом нужен index.html. На VPS можно запускать из каталога с этими же файлами.
set -Eeuo pipefail
export LC_ALL=C
domain=pizzapidrizza.shop
ip=193.47.33.76
mode=${1:---check}
die(){ echo "Ошибка: $*" >&2; exit 1; }
case "$mode" in --check|--deploy) ;; *) die "Используйте --check или --deploy";; esac

if [[ $(uname -s) == Darwin ]]; then
    cd "$(dirname "$0")"
    [[ -s index.html ]] || die "Рядом со скриптом нужен index.html"
    # На сервер передаются только код и, при --deploy, страница. Пароль не сохраняется.
    {
        if [[ $mode == --deploy ]]; then
            echo 'payload(){ base64 -d <<'\''SITE_DATA'\'''
            base64 <index.html | fold -w 76
            echo
            echo SITE_DATA
            echo '}'
            echo "expected=$(shasum -a 256 index.html | awk '{print $1}')"
        fi
        cat deploy.sh
    } | ssh -T -o StrictHostKeyChecking=yes -o ConnectTimeout=10 "root@$ip" "bash -s -- $mode"
    exit 0
fi

[[ $EUID == 0 ]] || die "На сервере нужен root"
. /etc/os-release
[[ $ID == ubuntu && $VERSION_ID == 26.04 ]] || die "Ожидается Ubuntu 26.04"
acme=/root/.acme.sh/acme.sh
web=/var/www/$domain
tls=/etc/ssl/$domain
conf=/etc/nginx/conf.d/$domain.conf
state=/var/lib/pizzapidrizza-deploy
localurl="https://$domain:9443/"
for c in ss python3 curl openssl socat flock sha256sum apt-get; do command -v "$c" >/dev/null || die "Нет $c"; done
[[ -x $acme ]] || die "Не найден acme.sh"
systemctl is-active --quiet cron || die "cron не активен"
crontab -l | grep -q 'acme.sh.*--cron' || die "Нет задания продления acme.sh"
systemctl is-active --quiet x-ui || die "x-ui не активен"
listeners(){ ss -H -ltnp "sport = :$1"; }
vpn=$(listeners 443)
[[ $vpn == *xray* ]] || die "443 не принадлежит Xray"
[[ -z $(listeners 80) ]] || die "Порт 80 занят. Повторите после завершения продления сертификатов."
python3 - "$domain" "$ip" <<'PY'
import sys,socket,json
domain,ip=sys.argv[1:]
ips={a[4][0] for a in socket.getaddrinfo(domain,80)}
if ips!={ip}:sys.exit("Проверьте DNS A/AAAA: "+str(ips))
with open('/usr/local/x-ui/bin/config.json') as f: data=json.load(f)
if not any(str(i.get('port'))=='443' and i.get('protocol')=='vless' and i.get('streamSettings',{}).get('security')=='reality' for i in data['inbounds']):sys.exit("Ожидался VLESS REALITY на 443")
print("DNS и VLESS REALITY проверены")
PY
port=$(listeners 9443)
if [[ ! -f $state/owned ]]; then
    [[ -z $port ]] || die "9443 занят"
    for path in /etc/nginx "$web" "$tls" "$state" /root/.acme.sh/"${domain}_ecc"; do
        [[ ! -e $path && ! -L $path ]] || die "Уже существует $path. Требуется проверка."
    done
    if command -v nginx >/dev/null || systemctl is-active --quiet nginx; then die "Обнаружен сторонний Nginx"; fi
else
    if [[ -n $port ]]; then
        [[ $port == *127.0.0.1:9443* && $port == *nginx* && $port != *$'\n'* ]] || die "9443 занят другим процессом"
    fi
    if [[ -e $conf ]]; then
        grep -qx '# managed by pizzapidrizza-deploy' "$conf" || die "Конфигурация Nginx не принадлежит скрипту"
    fi
fi
echo "Сервер $ip, 80 свободен, 9443 проверен. Доступность 80 извне проверит Let's Encrypt при выпуске."
if [[ $mode == --check ]]; then
    echo "Проверка завершена. Изменений нет."
    exit 0
fi

exec 9>/run/lock/pizzapidrizza-deploy.lock
flock -n 9 || die "Установка уже выполняется"
tmp=$(mktemp -d)
masked=0
pending=0
cleanup(){
    status=$?
    set +e
    if ((pending)); then
        if [[ -f $tmp/old.conf ]]; then cp -p "$tmp/old.conf" "$conf"; else rm -f "$conf"; fi
        if [[ -f $tmp/old.html ]]; then cp -p "$tmp/old.html" "$web/index.html"; else rm -f "$web/index.html"; fi
        if systemctl is-active --quiet nginx; then
            if [[ -f $tmp/old.conf ]]; then nginx -t && systemctl reload nginx; else systemctl stop nginx; fi
        fi
    fi
    if ((masked)); then systemctl unmask --runtime nginx.service; fi
    rm -rf -- "$tmp"
    exit "$status"
}
trap cleanup EXIT
if declare -F payload >/dev/null; then
    payload > "$tmp/index.html"
    echo "$expected  $tmp/index.html" | sha256sum -c -
else
    cp "$(dirname "$0")/index.html" "$tmp/index.html"
fi
grep -qi '<!doctype html' "$tmp/index.html" || die "Некорректный index.html"
install -d -m 700 "$state" "$tls"
touch "$state/owned"
# Сначала сертификат. Стандартный HTTP-сайт nginx для этого не нужен.
if ! openssl x509 -in "$tls/fullchain.pem" -noout -checkend 604800 >/dev/null 2>&1 || [[ ! -s $tls/key.pem ]]; then
    if "$acme" --issue --standalone --server letsencrypt --keylength ec-384 -d "$domain" 9>&- </dev/null; then :
    else
        code=$?
        [[ $code == 2 && -s /root/.acme.sh/${domain}_ecc/fullchain.cer ]] || die "Ошибка выпуска. См. сообщение acme.sh выше."
    fi
    touch "$tls/key.pem"
    chmod 600 "$tls/key.pem"
    "$acme" --install-cert --ecc -d "$domain" --key-file "$tls/key.pem" \
      --fullchain-file "$tls/fullchain.pem" \
      --reloadcmd 'if systemctl is-active --quiet nginx; then nginx -t && systemctl reload nginx; fi' 9>&- </dev/null
fi
openssl x509 -in "$tls/fullchain.pem" -checkend 0 -noout
if ! command -v nginx >/dev/null; then
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
    apt-get update </dev/null
    [[ ! -e /etc/systemd/system/nginx.service && ! -L /run/systemd/system/nginx.service ]] || die "Проверьте nginx.service"
    systemctl mask --runtime nginx.service
    masked=1
    apt-get install -y --no-install-recommends --no-remove nginx </dev/null
fi
default=/etc/nginx/sites-enabled/default
if [[ -L $default && $(readlink -f "$default") == /etc/nginx/sites-available/default ]]; then
    mv "$default" "$state/default.disabled"
fi
if ((masked)); then systemctl unmask --runtime nginx.service; masked=0; fi
install -d -m 755 "$web"
[[ ! -e $conf ]] || cp -p "$conf" "$tmp/old.conf"
[[ ! -e $web/index.html ]] || cp -p "$web/index.html" "$tmp/old.html"
cat > "$tmp/site.conf" <<EOF
# managed by pizzapidrizza-deploy
server {
    listen 127.0.0.1:9443 ssl;
    http2 on;
    server_name $domain;
    ssl_certificate $tls/fullchain.pem;
    ssl_certificate_key $tls/key.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    server_tokens off;
    root $web;
    index index.html;
    absolute_redirect off;
    location / { try_files \$uri \$uri/ =404; }
}
EOF
pending=1
install -m 644 "$tmp/site.conf" "$conf"
install -m 644 "$tmp/index.html" "$web/.new"
mv -f "$web/.new" "$web/index.html"
nginx -T > "$tmp/effective"
if grep -E '^[[:space:]]*listen[[:space:]]' "$tmp/effective" | grep -vE '^[[:space:]]*listen 127\.0\.0\.1:9443 ssl;$'; then die "Обнаружены посторонние listen"; fi
if systemctl is-active --quiet nginx; then systemctl reload nginx; else systemctl start nginx; fi
curl --noproxy '*' --resolve "$domain:9443:127.0.0.1" --tlsv1.3 --http2 -fsS --max-time 10 --retry 3 --retry-all-errors \
    -o "$tmp/served" -w '%{http_version}' "$localurl" > "$tmp/http"
grep -qx '2' "$tmp/http" || die "Нет HTTP/2"
cmp "$tmp/index.html" "$tmp/served"
[[ $(listeners 443) == *xray* && -z $(listeners 80) ]] || die "Проверьте порты 443 и 80"
systemctl enable nginx
pending=0
echo "Готово. TLS 1.3, HTTP/2 и index.html проверены на 127.0.0.1:9443. Xray не переключался."
