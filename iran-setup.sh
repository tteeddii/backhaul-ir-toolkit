#!/usr/bin/env bash
# ==============================================================================
#  iran-setup.sh  —  سرور ایران (نقش SERVER در Backhaul)
#  ------------------------------------------------------------------
#  سه تانل مجزا روی سه پورت مختلف بالا می‌آورد: tcpmux / ws / wss
#  ترافیک کاربر روی IP ایران گرفته و از تانل به سرور خارج تحویل می‌شود.
#  پنل 3x-ui روی سرور خارج نصب می‌شود (اسکریپت kharej-setup.sh)
#
#  Ubuntu 20.04 / 22.04 / 24.04  —  اجرا با کاربر root
#  استفاده:   bash iran-setup.sh            (منوی تعاملی)
#             bash iran-setup.sh install --kharej-ip 1.2.3.4 --token XYZ
#             bash iran-setup.sh status | logs | restart | show | uninstall
# ==============================================================================
set -Eeuo pipefail

BH_VERSION="v0.7.2"
BH_BIN="/usr/local/bin/backhaul"
BH_DIR="/etc/backhaul"
ENVF="$BH_DIR/tunnel.env"
LOGTAG="[iran-setup]"

# ---------- پیش‌فرض‌ها (همه قابل تغییر با فلگ یا سوال تعاملی) ----------
DEF_PORT_TCPMUX=3080     # پورتی که سرور خارج برای تانل tcpmux به آن وصل می‌شود
DEF_PORT_WS=3090         # پورت تانل ws
DEF_PORT_WSS=3443        # پورت تانل wss  (TLS)
DEF_XRAY_START=2001      # اولین پورتِ اینباند Xray روی سرور خارج
DEF_XRAY_COUNT=20        # تعداد پورت‌های رزرو شده برای اینباندها
DEF_OFFSET_TCPMUX=0      # پورت ورودی کاربر = 2001..2020
DEF_OFFSET_WS=1000       # پورت ورودی کاربر = 3001..3020
DEF_OFFSET_WSS=2000      # پورت ورودی کاربر = 4001..4020
DEF_SSH_PORT=22

C_R='\033[0;31m'; C_G='\033[0;32m'; C_Y='\033[1;33m'; C_B='\033[0;36m'; C_N='\033[0m'
info() { echo -e "${C_G}==>${C_N} $*"; }
warn() { echo -e "${C_Y}[!]${C_N} $*"; }
err()  { echo -e "${C_R}[x]${C_N} $*" >&2; }
die()  { err "$*"; exit 1; }
trap 'err "خطا در خط $LINENO. اجرا متوقف شد."' ERR

need_root() { [[ $EUID -eq 0 ]] || die "این اسکریپت باید با root اجرا شود (sudo -i)"; }

# ------------------------------------------------------------------ helpers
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

rand_token() { head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24; }

ask() { # ask VAR "متن سوال" "پیش‌فرض"
  local __v=$1 __p=$2 __d=$3 __in=''
  if [[ -t 0 ]]; then
    read -rp "$(echo -e "${C_B}?${C_N} ${__p} [${__d}]: ")" __in || true
  fi
  printf -v "$__v" '%s' "${__in:-$__d}"
}

# ---------------------------------------------------------------- base setup
install_base() {
  info "نصب پیش‌نیازها…"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq curl tar ufw openssl ca-certificates jq iproute2 >/dev/null
}

tune_kernel() {
  info "بهینه‌سازی کرنل (BBR + بافرها + محدودیت فایل)…"
  modprobe tcp_bbr 2>/dev/null || true
  grep -qx tcp_bbr /etc/modules-load.d/bbr.conf 2>/dev/null || echo tcp_bbr > /etc/modules-load.d/bbr.conf

  cat > /etc/sysctl.d/99-backhaul.conf <<'SYSCTL'
# --- Backhaul / Xray tuning ---
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 250000
net.ipv4.tcp_rmem = 4096 87380 67108864
net.ipv4.tcp_wmem = 4096 65536 67108864
net.ipv4.tcp_max_syn_backlog = 65535
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.ip_local_port_range = 10240 65000
net.ipv4.ip_forward = 1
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
    info "Backhaul ${BH_VERSION} از قبل نصب است."
    return
  fi
  info "دانلود Backhaul ${BH_VERSION} (${arch})…"
  local url="https://github.com/Musixal/Backhaul/releases/download/${BH_VERSION}/backhaul_linux_${arch}.tar.gz"
  local tmp; tmp=$(mktemp -d)
  curl -fL --retry 3 --retry-delay 2 -o "$tmp/bh.tar.gz" "$url" \
    || die "دانلود Backhaul ناموفق بود. اتصال سرور به گیت‌هاب را بررسی کنید."
  tar -xzf "$tmp/bh.tar.gz" -C "$tmp"
  install -m 0755 "$tmp/backhaul" "$BH_BIN"
  rm -rf "$tmp"
  info "Backhaul نصب شد: $($BH_BIN -v 2>/dev/null || echo ok)"
}

# ------------------------------------------------------- config generation
# ساخت آرایه ports:  "پورت‌ایران=پورت‌خارج"
gen_ports() { # $1=offset  $2=xray_start  $3=count
  local off=$1 start=$2 cnt=$3 i ip kp out=''
  for ((i=0; i<cnt; i++)); do
    kp=$(( start + i )); ip=$(( kp + off ))
    if [[ $ip -eq $kp ]]; then out+="  \"$ip\","$'\n'; else out+="  \"$ip=$kp\","$'\n'; fi
  done
  printf '%s' "${out%,$'\n'}"$'\n'
}

make_selfsigned_cert() {
  local dir="$BH_DIR/certs" cn="$1"
  mkdir -p "$dir"; chmod 700 "$dir"
  [[ -s $dir/server.crt && -s $dir/server.key ]] && return
  info "ساخت گواهی self-signed برای تانل wss…"
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$dir/server.key" -out "$dir/server.crt" \
    -subj "/CN=${cn}" \
    -addext "subjectAltName=DNS:${cn},DNS:www.${cn}" >/dev/null 2>&1
  chmod 600 "$dir/server.key"
}

write_toml() { # $1=transport  $2=bind_port  $3=offset
  local tr=$1 port=$2 off=$3
  local f="$BH_DIR/${tr}.toml"
  {
    echo "# ساخته‌شده توسط iran-setup.sh — نقش: SERVER (سرور ایران)"
    echo "[server]"
    echo "bind_addr = \"0.0.0.0:${port}\""
    echo "transport = \"${tr}\""
    echo "token = \"${TOKEN}\""
    echo "keepalive_period = 75"
    echo "nodelay = true"
    echo "channel_size = 4096"
    echo "heartbeat = 20"
    echo "sniffer = false"
    echo "web_port = 0"
    echo "log_level = \"info\""
    case $tr in
      tcpmux)
        echo "mux_con = 12"
        echo "mux_version = 2"
        echo "mux_framesize = 32768"
        echo "mux_recievebuffer = 4194304"
        echo "mux_streambuffer = 262144"
        echo "mss = 1360"
        echo "so_rcvbuf = 4194304"
        echo "so_sndbuf = 4194304"
        ;;
      wss)
        echo "tls_cert = \"${BH_DIR}/certs/server.crt\""
        echo "tls_key  = \"${BH_DIR}/certs/server.key\""
        ;;
    esac
    echo "ports = ["
    gen_ports "$off" "$XRAY_START" "$XRAY_COUNT"
    echo "]"
  } > "$f"
  chmod 600 "$f"
}

write_service() { # $1=transport
  local tr=$1
  cat > "/etc/systemd/system/backhaul-${tr}.service" <<SVC
[Unit]
Description=Backhaul tunnel (server / ${tr})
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
# اگر پورت تانل شنونده نبود سرویس را ری‌استارت می‌کند
source /etc/backhaul/tunnel.env 2>/dev/null || exit 0
check() { # $1=service  $2=port
  systemctl is-active --quiet "$1" || { systemctl restart "$1"; return; }
  ss -ltn "( sport = :$2 )" 2>/dev/null | grep -q ":$2" || systemctl restart "$1"
}
[[ -n "${PORT_TCPMUX:-}" ]] && check backhaul-tcpmux.service "$PORT_TCPMUX"
[[ -n "${PORT_WS:-}"     ]] && check backhaul-ws.service     "$PORT_WS"
[[ -n "${PORT_WSS:-}"    ]] && check backhaul-wss.service    "$PORT_WSS"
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
  # عمداً reset نمی‌کنیم تا قوانین قبلی شما پاک نشود
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  ufw allow "${SSH_PORT}/tcp" >/dev/null

  # پورت‌های تانل فقط از IP سرور خارج قابل دسترس باشند (ضد اسکن)
  for p in "$PORT_TCPMUX" "$PORT_WS" "$PORT_WSS"; do
    [[ -n $p ]] && ufw allow from "$KHAREJ_IP" to any port "$p" proto tcp >/dev/null
  done

  # پورت‌های ورودی کاربران از همه جا باز
  local e_start e_end
  for off in "$OFF_TCPMUX" "$OFF_WS" "$OFF_WSS"; do
    e_start=$(( XRAY_START + off )); e_end=$(( e_start + XRAY_COUNT - 1 ))
    ufw allow "${e_start}:${e_end}/tcp" >/dev/null
  done
  ufw --force enable >/dev/null
}

save_env() {
  mkdir -p "$BH_DIR"; chmod 700 "$BH_DIR"
  cat > "$ENVF" <<E
ROLE=iran
TOKEN=${TOKEN}
KHAREJ_IP=${KHAREJ_IP}
IRAN_IP=${IRAN_IP}
PORT_TCPMUX=${PORT_TCPMUX}
PORT_WS=${PORT_WS}
PORT_WSS=${PORT_WSS}
XRAY_START=${XRAY_START}
XRAY_COUNT=${XRAY_COUNT}
OFF_TCPMUX=${OFF_TCPMUX}
OFF_WS=${OFF_WS}
OFF_WSS=${OFF_WSS}
SSH_PORT=${SSH_PORT}
BH_VERSION=${BH_VERSION}
E
  chmod 600 "$ENVF"
}

load_env() { [[ -f $ENVF ]] && source "$ENVF" || die "هنوز نصب نشده. اول 'bash $0 install' را بزنید."; }

validate_ports() {
  local off s e t
  for t in "$PORT_TCPMUX" "$PORT_WS" "$PORT_WSS"; do
    for off in "$OFF_TCPMUX" "$OFF_WS" "$OFF_WSS"; do
      s=$(( XRAY_START + off )); e=$(( s + XRAY_COUNT - 1 ))
      if (( t >= s && t <= e )); then
        die "تداخل پورت: پورت تانل ${t} داخل بازه فورواردِ ${s}-${e} افتاده است. پورت تانل یا --xray-start / --xray-count را عوض کنید."
      fi
    done
  done
  if (( SSH_PORT >= XRAY_START && SSH_PORT <= XRAY_START + XRAY_COUNT - 1 + OFF_WSS )); then
    warn "پورت SSH (${SSH_PORT}) نزدیک بازه‌های فوروارد است — بررسی کنید تداخل نداشته باشد."
  fi
}

# ------------------------------------------------------------------ actions
do_install() {
  need_root
  IRAN_IP=$(public_ip)

  # ---- ورودی‌ها
  [[ -z ${KHAREJ_IP:-} ]] && ask KHAREJ_IP "IP سرور خارج" ""
  [[ -z ${KHAREJ_IP:-} ]] && die "IP سرور خارج الزامی است. با --kharej-ip بدهید."
  [[ -z ${TOKEN:-} ]] && { local t; t=$(rand_token); ask TOKEN "توکن مشترک تانل (عیناً در سرور خارج هم وارد شود)" "$t"; }

  ask PORT_TCPMUX  "پورت تانل tcpmux" "${PORT_TCPMUX:-$DEF_PORT_TCPMUX}"
  ask PORT_WS      "پورت تانل ws"     "${PORT_WS:-$DEF_PORT_WS}"
  ask PORT_WSS     "پورت تانل wss"    "${PORT_WSS:-$DEF_PORT_WSS}"
  ask XRAY_START   "اولین پورت اینباند Xray روی سرور خارج" "${XRAY_START:-$DEF_XRAY_START}"
  ask XRAY_COUNT   "تعداد پورت‌های رزرو شده برای اینباندها" "${XRAY_COUNT:-$DEF_XRAY_COUNT}"
  ask SSH_PORT     "پورت SSH این سرور" "${SSH_PORT:-$DEF_SSH_PORT}"
  OFF_TCPMUX=${OFF_TCPMUX:-$DEF_OFFSET_TCPMUX}
  OFF_WS=${OFF_WS:-$DEF_OFFSET_WS}
  OFF_WSS=${OFF_WSS:-$DEF_OFFSET_WSS}
  # اگر بازه بزرگ خواستی، آفست‌ها خودکار بزرگ می‌شوند تا تداخل پیش نیاید
  if (( XRAY_COUNT > 900 )); then OFF_WS=10000; OFF_WSS=20000; fi

  validate_ports

  install_base
  tune_kernel
  install_backhaul
  mkdir -p "$BH_DIR"; chmod 700 "$BH_DIR"
  make_selfsigned_cert "$(openssl rand -hex 6).cloudfront.net"

  info "نوشتن کانفیگ‌ها…"
  write_toml tcpmux "$PORT_TCPMUX" "$OFF_TCPMUX"
  write_toml ws     "$PORT_WS"     "$OFF_WS"
  write_toml wss    "$PORT_WSS"    "$OFF_WSS"

  for tr in tcpmux ws wss; do write_service "$tr"; done
  write_watchdog
  save_env
  setup_firewall

  systemctl daemon-reload
  for tr in tcpmux ws wss; do
    systemctl enable --now "backhaul-${tr}.service" >/dev/null 2>&1 || true
  done
  systemctl enable --now backhaul-watchdog.timer >/dev/null 2>&1 || true

  sleep 2
  print_summary
}

print_summary() {
  load_env
  echo
  echo -e "${C_G}══════════════════════════════════════════════════════════${C_N}"
  echo -e "${C_G}  سرور ایران آماده است${C_N}"
  echo -e "${C_G}══════════════════════════════════════════════════════════${C_N}"
  echo -e "  IP ایران       : ${C_Y}${IRAN_IP}${C_N}"
  echo -e "  IP خارج        : ${KHAREJ_IP}"
  echo -e "  توکن تانل      : ${C_Y}${TOKEN}${C_N}   ${C_R}(همین را در سرور خارج بزنید)${C_N}"
  echo
  echo -e "  پورت تانل‌ها (سرور خارج به این‌ها وصل می‌شود):"
  printf "    tcpmux : %s\n    ws     : %s\n    wss    : %s\n" "$PORT_TCPMUX" "$PORT_WS" "$PORT_WSS"
  echo
  echo -e "  ${C_B}نگاشت پورت‌ها:${C_N}  اینباند پنل روی پورت X (بازه ${XRAY_START}-$((XRAY_START+XRAY_COUNT-1)))"
  printf "    از مسیر tcpmux → %s:%s\n" "$IRAN_IP" "X"
  printf "    از مسیر ws     → %s:%s\n" "$IRAN_IP" "X+${OFF_WS}"
  printf "    از مسیر wss    → %s:%s\n" "$IRAN_IP" "X+${OFF_WSS}"
  echo
  echo -e "  مثال: اینباند VLESS-TCP-Reality روی پورت ${C_Y}$((XRAY_START+4))${C_N} در پنل بساز، بعد:"
  echo -e "    tcpmux → ${C_Y}${IRAN_IP}:$((XRAY_START+4))${C_N}"
  echo -e "    ws     → ${C_Y}${IRAN_IP}:$((XRAY_START+4+OFF_WS))${C_N}"
  echo -e "    wss    → ${C_Y}${IRAN_IP}:$((XRAY_START+4+OFF_WSS))${C_N}"
  echo
  do_status
  echo -e "${C_B}دستورات:${C_N} bash $0 status | logs | restart | show | uninstall"
}

do_status() {
  load_env
  echo -e "${C_B}وضعیت سرویس‌ها:${C_N}"
  for tr in tcpmux ws wss; do
    local st; st=$(systemctl is-active "backhaul-${tr}.service" 2>/dev/null || echo dead)
    if [[ $st == active ]]; then echo -e "  backhaul-${tr}\t${C_G}${st}${C_N}"
    else echo -e "  backhaul-${tr}\t${C_R}${st}${C_N}"; fi
  done
  echo -e "${C_B}پورت‌های در حال شنود:${C_N}"
  ss -ltnp 2>/dev/null | grep -E "backhaul" | awk '{print "  "$4}' | sort -u || true
}

do_logs()    { load_env; journalctl -u "backhaul-${1:-tcpmux}.service" -n 80 --no-pager -f; }
do_restart() { load_env; for tr in tcpmux ws wss; do systemctl restart "backhaul-${tr}.service"; done; info "همه تانل‌ها ری‌استارت شدند."; do_status; }
do_show()    { load_env; for tr in tcpmux ws wss; do echo -e "\n${C_B}--- ${tr}.toml ---${C_N}"; cat "$BH_DIR/${tr}.toml"; done; }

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
  info "حذف شد. (قوانین ufw دست‌نخورده ماند)"
}

# ------------------------------------------------------------------- main
CMD="${1:-menu}"; shift || true
ARG1=""
[[ ${1:-} != --* && -n ${1:-} ]] && { ARG1="$1"; shift; }
while [[ $# -gt 0 ]]; do
  case $1 in
    --kharej-ip) KHAREJ_IP="$2"; shift 2 ;;
    --token)     TOKEN="$2"; shift 2 ;;
    --tcpmux)    PORT_TCPMUX="$2"; shift 2 ;;
    --ws)        PORT_WS="$2"; shift 2 ;;
    --wss)       PORT_WSS="$2"; shift 2 ;;
    --xray-start) XRAY_START="$2"; shift 2 ;;
    --xray-count) XRAY_COUNT="$2"; shift 2 ;;
    --ssh-port)  SSH_PORT="$2"; shift 2 ;;
    *) shift ;;
  esac
done

case "$CMD" in
  install)   do_install ;;
  status)    do_status ;;
  logs)      do_logs "${ARG1:-tcpmux}" ;;
  restart)   do_restart ;;
  show)      do_show ;;
  summary)   print_summary ;;
  uninstall) do_uninstall ;;
  menu|*)
    echo -e "${C_B}سرور ایران — Backhaul${C_N}"
    echo "  1) نصب / پیکربندی مجدد"
    echo "  2) وضعیت"
    echo "  3) ری‌استارت تانل‌ها"
    echo "  4) نمایش کانفیگ‌ها"
    echo "  5) لاگ زنده (tcpmux)"
    echo "  6) خلاصه اتصال"
    echo "  7) حذف کامل"
    echo "  0) خروج"
    read -rp "انتخاب: " ch
    case "$ch" in
      1) do_install ;; 2) do_status ;; 3) do_restart ;; 4) do_show ;;
      5) do_logs tcpmux ;; 6) print_summary ;; 7) do_uninstall ;; *) exit 0 ;;
    esac ;;
esac
