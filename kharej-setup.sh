#!/usr/bin/env bash
# ==============================================================================
#  kharej-setup.sh  —  سرور خارج (نقش CLIENT در Backhaul + پنل 3x-ui)
#  ------------------------------------------------------------------
#  ۱) پنل 3x-ui (ثنایی) را با گواهی واقعی روی دامنه شما نصب می‌کند
#  ۲) سه کلاینت Backhaul (tcpmux / ws / wss) به سرور ایران وصل می‌کند
#  ۳) اینباندهای Xray فقط از داخل تانل قابل دسترسی‌اند (ضد اسکن و پروب)
#
#  Ubuntu 20.04 / 22.04 / 24.04  —  اجرا با کاربر root
#  استفاده:  bash kharej-setup.sh
#            bash kharej-setup.sh install --iran-ip 5.6.7.8 --token XYZ \
#                 --panel-domain panel.example.com --email me@example.com
#            bash kharej-setup.sh status | logs | restart | panel | uninstall
# ==============================================================================
set -Eeuo pipefail

BH_VERSION="v0.7.2"
BH_BIN="/usr/local/bin/backhaul"
BH_DIR="/etc/backhaul"
ENVF="$BH_DIR/tunnel.env"

DEF_PORT_TCPMUX=3080
DEF_PORT_WS=3090
DEF_PORT_WSS=3443
DEF_XRAY_START=2001
DEF_XRAY_COUNT=20
DEF_SSH_PORT=22
DEF_PANEL_PORT=54321

C_R='\033[0;31m'; C_G='\033[0;32m'; C_Y='\033[1;33m'; C_B='\033[0;36m'; C_N='\033[0m'
info() { echo -e "${C_G}==>${C_N} $*"; }
warn() { echo -e "${C_Y}[!]${C_N} $*"; }
err()  { echo -e "${C_R}[x]${C_N} $*" >&2; }
die()  { err "$*"; exit 1; }
trap 'err "خطا در خط $LINENO. اجرا متوقف شد."' ERR

need_root() { [[ $EUID -eq 0 ]] || die "این اسکریپت باید با root اجرا شود (sudo -i)"; }

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64)  echo amd64 ;;
    aarch64|arm64) echo arm64 ;;
    *) die "معماری $(uname -m) پشتیبانی نمی‌شود" ;;
  esac
}

public_ip() {
  local ip
  for u in https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com; do
    ip=$(curl -fsSL --max-time 6 "$u" 2>/dev/null | tr -d '[:space:]') || true
    [[ $ip =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && { echo "$ip"; return; }
  done
  echo "SERVER_IP"
}

rand_str() { head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c "${1:-16}"; }

ask() {
  local __v=$1 __p=$2 __d=$3 __in=''
  if [[ -t 0 ]]; then read -rp "$(echo -e "${C_B}?${C_N} ${__p} [${__d}]: ")" __in || true; fi
  printf -v "$__v" '%s' "${__in:-$__d}"
}

# ---------------------------------------------------------------- base
install_base() {
  info "نصب پیش‌نیازها…"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq curl tar ufw openssl ca-certificates jq socat iproute2 >/dev/null
}

tune_kernel() {
  info "بهینه‌سازی کرنل (BBR + بافرها)…"
  modprobe tcp_bbr 2>/dev/null || true
  grep -qx tcp_bbr /etc/modules-load.d/bbr.conf 2>/dev/null || echo tcp_bbr > /etc/modules-load.d/bbr.conf
  cat > /etc/sysctl.d/99-backhaul.conf <<'SYSCTL'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 250000
net.ipv4.tcp_rmem = 4096 87380 67108864
net.ipv4.tcp_wmem = 4096 65536 67108864
net.ipv4.tcp_max_syn_backlog = 65535
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.ip_local_port_range = 10240 65000
fs.file-max = 2097152
SYSCTL
  sysctl --system >/dev/null 2>&1 || true
  cat > /etc/security/limits.d/99-backhaul.conf <<'LIM'
* soft nofile 1048576
* hard nofile 1048576
root soft nofile 1048576
root hard nofile 1048576
LIM
}

install_backhaul() {
  local arch; arch=$(detect_arch)
  if [[ -x $BH_BIN ]] && "$BH_BIN" -v 2>/dev/null | grep -q "${BH_VERSION#v}"; then
    info "Backhaul ${BH_VERSION} از قبل نصب است."; return
  fi
  info "دانلود Backhaul ${BH_VERSION} (${arch})…"
  local url="https://github.com/Musixal/Backhaul/releases/download/${BH_VERSION}/backhaul_linux_${arch}.tar.gz"
  local tmp; tmp=$(mktemp -d)
  curl -fL --retry 3 --retry-delay 2 -o "$tmp/bh.tar.gz" "$url" || die "دانلود Backhaul ناموفق بود."
  tar -xzf "$tmp/bh.tar.gz" -C "$tmp"
  install -m 0755 "$tmp/backhaul" "$BH_BIN"
  rm -rf "$tmp"
}

# ------------------------------------------------------------- 3x-ui panel
install_panel() {
  if command -v x-ui >/dev/null 2>&1 && systemctl list-unit-files | grep -q '^x-ui.service'; then
    info "پنل 3x-ui از قبل نصب است — از نصب مجدد صرف‌نظر شد."
    local cur_port cur_path
    cur_port=$(x-ui setting -show true 2>/dev/null | grep -Eo 'port: .+' | awk '{print $2}' | tr -d '[:space:]') || true
    cur_path=$(x-ui setting -show true 2>/dev/null | grep -Eo 'webBasePath: .+' | awk '{print $2}' | tr -d '[:space:]' | sed 's#^/##') || true
    [[ -n ${cur_port:-} ]] && PANEL_PORT="$cur_port"
    [[ -n ${cur_path:-} ]] && PANEL_PATH="$cur_path"
    warn "پورت واقعی پنل: ${PANEL_PORT} — همین در فایروال باز می‌شود."
    return 0
  fi
  info "نصب پنل 3x-ui (ثنایی)…"

  export XUI_NONINTERACTIVE=1
  export XUI_USERNAME="$PANEL_USER"
  export XUI_PASSWORD="$PANEL_PASS"
  export XUI_PANEL_PORT="$PANEL_PORT"
  export XUI_WEB_BASE_PATH="$PANEL_PATH"
  export XUI_SERVER_IP="$KHAREJ_IP"
  if [[ -n ${PANEL_DOMAIN:-} ]]; then
    export XUI_SSL_MODE=domain
    export XUI_DOMAIN="$PANEL_DOMAIN"
    [[ -n ${ACME_EMAIL:-} ]] && export XUI_ACME_EMAIL="$ACME_EMAIL"
  else
    export XUI_SSL_MODE=ip
  fi

  # پورت ۸۰ باید برای اعتبارسنجی acme آزاد باشد
  ufw allow 80/tcp >/dev/null 2>&1 || true

  bash <(curl -Ls https://raw.githubusercontent.com/MHSanaei/3x-ui/main/install.sh) \
    || warn "نصب پنل با خطا برگشت — با 'x-ui' دستی بررسی کنید."
}

# --------------------------------------------------------- backhaul client
write_toml() { # $1=transport  $2=remote_port
  local tr=$1 port=$2
  local f="$BH_DIR/${tr}.toml"
  {
    echo "# ساخته‌شده توسط kharej-setup.sh — نقش: CLIENT (سرور خارج)"
    echo "[client]"
    echo "remote_addr = \"${IRAN_IP}:${port}\""
    echo "transport = \"${tr}\""
    echo "token = \"${TOKEN}\""
    echo "connection_pool = 16"
    echo "aggressive_pool = false"
    echo "keepalive_period = 75"
    echo "dial_timeout = 10"
    echo "retry_interval = 3"
    echo "nodelay = true"
    echo "sniffer = false"
    echo "web_port = 0"
    echo "log_level = \"info\""
    case $tr in
      tcpmux)
        echo "mux_version = 2"
        echo "mux_framesize = 32768"
        echo "mux_recievebuffer = 4194304"
        echo "mux_streambuffer = 262144"
        echo "mss = 1360"
        echo "so_rcvbuf = 4194304"
        echo "so_sndbuf = 4194304"
        ;;
      ws|wss)
        echo "edge_ip = \"${EDGE_IP:-}\""
        ;;
    esac
  } > "$f"
  chmod 600 "$f"
}

write_service() {
  local tr=$1
  cat > "/etc/systemd/system/backhaul-${tr}.service" <<SVC
[Unit]
Description=Backhaul tunnel (client / ${tr})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${BH_BIN} -c ${BH_DIR}/${tr}.toml
Restart=always
RestartSec=3
LimitNOFILE=1048576
Nice=-10

[Install]
WantedBy=multi-user.target
SVC
}

write_watchdog() {
  cat > /usr/local/bin/backhaul-watchdog <<'WD'
#!/usr/bin/env bash
source /etc/backhaul/tunnel.env 2>/dev/null || exit 0
for tr in tcpmux ws wss; do
  systemctl is-active --quiet "backhaul-${tr}.service" || systemctl restart "backhaul-${tr}.service"
done
WD
  chmod +x /usr/local/bin/backhaul-watchdog
  cat > /etc/systemd/system/backhaul-watchdog.service <<'S'
[Unit]
Description=Backhaul watchdog
[Service]
Type=oneshot
ExecStart=/usr/local/bin/backhaul-watchdog
S
  cat > /etc/systemd/system/backhaul-watchdog.timer <<'T'
[Unit]
Description=Run Backhaul watchdog every minute
[Timer]
OnBootSec=60
OnUnitActiveSec=60
[Install]
WantedBy=timers.target
T
}

setup_firewall() {
  info "تنظیم فایروال (ufw)…"
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  ufw allow "${SSH_PORT}/tcp" >/dev/null
  ufw allow 80/tcp  >/dev/null      # تمدید خودکار گواهی
  ufw allow "${PANEL_PORT}/tcp" >/dev/null

  local e_end=$(( XRAY_START + XRAY_COUNT - 1 ))
  if [[ ${OPEN_DIRECT:-0} == 1 ]]; then
    warn "پورت‌های اینباند به‌صورت مستقیم هم باز می‌شوند (${XRAY_START}-${e_end})."
    ufw allow "${XRAY_START}:${e_end}/tcp" >/dev/null
  else
    # فقط از داخل تانل (loopback) در دسترس‌اند → اسکن و Active Probing جواب نمی‌گیرد
    ufw deny "${XRAY_START}:${e_end}/tcp" >/dev/null 2>&1 || true
  fi
  ufw --force enable >/dev/null
}

save_env() {
  mkdir -p "$BH_DIR"; chmod 700 "$BH_DIR"
  cat > "$ENVF" <<E
ROLE=kharej
TOKEN=${TOKEN}
IRAN_IP=${IRAN_IP}
KHAREJ_IP=${KHAREJ_IP}
PORT_TCPMUX=${PORT_TCPMUX}
PORT_WS=${PORT_WS}
PORT_WSS=${PORT_WSS}
XRAY_START=${XRAY_START}
XRAY_COUNT=${XRAY_COUNT}
PANEL_PORT=${PANEL_PORT}
PANEL_PATH=${PANEL_PATH}
PANEL_DOMAIN=${PANEL_DOMAIN:-}
SSH_PORT=${SSH_PORT}
OFF_WS=${OFF_WS}
OFF_WSS=${OFF_WSS}
E
  chmod 600 "$ENVF"
}

load_env() { [[ -f $ENVF ]] && source "$ENVF" || die "هنوز نصب نشده. اول 'bash $0 install' را بزنید."; }

# ------------------------------------------------------------------ actions
do_install() {
  need_root
  KHAREJ_IP=$(public_ip)

  [[ -z ${IRAN_IP:-} ]] && ask IRAN_IP "IP سرور ایران" ""
  [[ -z ${IRAN_IP:-} ]] && die "IP سرور ایران الزامی است."
  [[ -z ${TOKEN:-}   ]] && ask TOKEN "توکن تانل (همانی که سرور ایران نشان داد)" ""
  [[ -z ${TOKEN:-}   ]] && die "توکن الزامی است و باید دقیقاً با سرور ایران یکی باشد."

  ask PORT_TCPMUX "پورت تانل tcpmux روی سرور ایران" "${PORT_TCPMUX:-$DEF_PORT_TCPMUX}"
  ask PORT_WS     "پورت تانل ws روی سرور ایران"     "${PORT_WS:-$DEF_PORT_WS}"
  ask PORT_WSS    "پورت تانل wss روی سرور ایران"    "${PORT_WSS:-$DEF_PORT_WSS}"
  ask XRAY_START  "اولین پورت اینباند Xray"          "${XRAY_START:-$DEF_XRAY_START}"
  ask XRAY_COUNT  "تعداد پورت‌های رزرو شده"          "${XRAY_COUNT:-$DEF_XRAY_COUNT}"
  ask SSH_PORT    "پورت SSH این سرور"                "${SSH_PORT:-$DEF_SSH_PORT}"
  ask PANEL_DOMAIN "دامنه پنل (A رکورد آن باید به ${KHAREJ_IP} اشاره کند؛ خالی = بدون دامنه)" "${PANEL_DOMAIN:-}"
  [[ -n ${PANEL_DOMAIN:-} ]] && ask ACME_EMAIL "ایمیل برای Let's Encrypt" "${ACME_EMAIL:-admin@${PANEL_DOMAIN}}"
  ask PANEL_PORT  "پورت پنل" "${PANEL_PORT:-$DEF_PANEL_PORT}"
  OFF_WS=1000; OFF_WSS=2000
  if (( XRAY_COUNT > 900 )); then OFF_WS=10000; OFF_WSS=20000; fi
  PANEL_USER="${PANEL_USER:-$(rand_str 10)}"
  PANEL_PASS="${PANEL_PASS:-$(rand_str 16)}"
  PANEL_PATH="${PANEL_PATH:-$(rand_str 14)}"

  install_base
  tune_kernel
  install_backhaul
  mkdir -p "$BH_DIR"; chmod 700 "$BH_DIR"

  info "نوشتن کانفیگ کلاینت‌ها…"
  write_toml tcpmux "$PORT_TCPMUX"
  write_toml ws     "$PORT_WS"
  write_toml wss    "$PORT_WSS"
  for tr in tcpmux ws wss; do write_service "$tr"; done
  write_watchdog

  install_panel
  save_env
  setup_firewall

  systemctl daemon-reload
  for tr in tcpmux ws wss; do systemctl enable --now "backhaul-${tr}.service" >/dev/null 2>&1 || true; done
  systemctl enable --now backhaul-watchdog.timer >/dev/null 2>&1 || true

  sleep 3
  print_summary
}

print_summary() {
  load_env
  local u p url
  if [[ -f /etc/x-ui/install-result.env ]]; then
    # shellcheck disable=SC1091
    source /etc/x-ui/install-result.env
    u="${XUI_USERNAME:-?}"; p="${XUI_PASSWORD:-?}"; url="${XUI_ACCESS_URL:-}"
  fi
  [[ -z ${url:-} ]] && url="https://${PANEL_DOMAIN:-$KHAREJ_IP}:${PANEL_PORT}/${PANEL_PATH}"

  echo
  echo -e "${C_G}══════════════════════════════════════════════════════════${C_N}"
  echo -e "${C_G}  سرور خارج آماده است${C_N}"
  echo -e "${C_G}══════════════════════════════════════════════════════════${C_N}"
  echo -e "  آدرس پنل   : ${C_Y}${url}${C_N}"
  echo -e "  یوزرنیم    : ${C_Y}${u:-${PANEL_USER:-?}}${C_N}"
  echo -e "  پسورد      : ${C_Y}${p:-${PANEL_PASS:-?}}${C_N}"
  echo -e "  ${C_R}این‌ها را همین حالا جایی ذخیره کنید.${C_N}"
  echo
  echo -e "  ${C_B}اینباند در پنل بساز روی پورتی از بازه ${XRAY_START}-$((XRAY_START+XRAY_COUNT-1))${C_N}"
  echo -e "  سپس کاربر با IP سرور ایران وصل می‌شود:"
  echo -e "    اینباند پورت X  →  tcpmux: ${IRAN_IP}:X  |  ws: ${IRAN_IP}:X+${OFF_WS:-1000}  |  wss: ${IRAN_IP}:X+${OFF_WSS:-2000}"
  echo -e "    مثال: اینباند ${C_Y}$((XRAY_START+4))${C_N} →  ${C_Y}${IRAN_IP}:$((XRAY_START+4))${C_N} · ${C_Y}${IRAN_IP}:$((XRAY_START+4+${OFF_WS:-1000}))${C_N} · ${C_Y}${IRAN_IP}:$((XRAY_START+4+${OFF_WSS:-2000}))${C_N}"
  echo
  do_status
  echo -e "${C_B}دستورات:${C_N} bash $0 status | logs | restart | panel | uninstall   |   مدیریت پنل: x-ui"
}

do_status() {
  load_env
  echo -e "${C_B}وضعیت سرویس‌ها:${C_N}"
  for s in backhaul-tcpmux backhaul-ws backhaul-wss x-ui; do
    local st; st=$(systemctl is-active "${s}.service" 2>/dev/null || echo dead)
    if [[ $st == active ]]; then echo -e "  ${s}\t${C_G}${st}${C_N}"; else echo -e "  ${s}\t${C_R}${st}${C_N}"; fi
  done
  echo -e "${C_B}اتصال تانل به ${IRAN_IP}:${C_N}"
  ss -tnp 2>/dev/null | grep backhaul | awk '{print "  "$5"  "$1}' | sort -u | head -20 || echo "  (اتصالی دیده نشد)"
}

do_logs()    { load_env; journalctl -u "backhaul-${1:-tcpmux}.service" -n 80 --no-pager -f; }
do_restart() { load_env; for tr in tcpmux ws wss; do systemctl restart "backhaul-${tr}.service"; done; systemctl restart x-ui 2>/dev/null || true; info "ری‌استارت شد."; do_status; }
do_panel()   { x-ui settings 2>/dev/null || cat /etc/x-ui/install-result.env 2>/dev/null || die "اطلاعات پنل پیدا نشد."; }

do_uninstall() {
  need_root
  for tr in tcpmux ws wss; do
    systemctl disable --now "backhaul-${tr}.service" >/dev/null 2>&1 || true
    rm -f "/etc/systemd/system/backhaul-${tr}.service"
  done
  systemctl disable --now backhaul-watchdog.timer >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/backhaul-watchdog.{service,timer} /usr/local/bin/backhaul-watchdog
  systemctl daemon-reload
  rm -rf "$BH_DIR" "$BH_BIN"
  info "تانل‌ها حذف شدند. برای حذف پنل: x-ui uninstall"
}

# ------------------------------------------------------------------- main
CMD="${1:-menu}"; shift || true
ARG1=""
[[ ${1:-} != --* && -n ${1:-} ]] && { ARG1="$1"; shift; }
while [[ $# -gt 0 ]]; do
  case $1 in
    --iran-ip)      IRAN_IP="$2"; shift 2 ;;
    --token)        TOKEN="$2"; shift 2 ;;
    --tcpmux)       PORT_TCPMUX="$2"; shift 2 ;;
    --ws)           PORT_WS="$2"; shift 2 ;;
    --wss)          PORT_WSS="$2"; shift 2 ;;
    --xray-start)   XRAY_START="$2"; shift 2 ;;
    --xray-count)   XRAY_COUNT="$2"; shift 2 ;;
    --panel-domain) PANEL_DOMAIN="$2"; shift 2 ;;
    --panel-port)   PANEL_PORT="$2"; shift 2 ;;
    --email)        ACME_EMAIL="$2"; shift 2 ;;
    --ssh-port)     SSH_PORT="$2"; shift 2 ;;
    --edge-ip)      EDGE_IP="$2"; shift 2 ;;
    --open-direct)  OPEN_DIRECT=1; shift ;;
    *) shift ;;
  esac
done

case "$CMD" in
  install)   do_install ;;
  status)    do_status ;;
  logs)      do_logs "${ARG1:-tcpmux}" ;;
  restart)   do_restart ;;
  panel)     do_panel ;;
  summary)   print_summary ;;
  uninstall) do_uninstall ;;
  menu|*)
    echo -e "${C_B}سرور خارج — Backhaul + 3x-ui${C_N}"
    echo "  1) نصب / پیکربندی مجدد"
    echo "  2) وضعیت"
    echo "  3) ری‌استارت"
    echo "  4) اطلاعات پنل"
    echo "  5) لاگ زنده (tcpmux)"
    echo "  6) خلاصه اتصال"
    echo "  7) حذف تانل‌ها"
    echo "  0) خروج"
    read -rp "انتخاب: " ch
    case "$ch" in
      1) do_install ;; 2) do_status ;; 3) do_restart ;; 4) do_panel ;;
      5) do_logs tcpmux ;; 6) print_summary ;; 7) do_uninstall ;; *) exit 0 ;;
    esac ;;
esac
