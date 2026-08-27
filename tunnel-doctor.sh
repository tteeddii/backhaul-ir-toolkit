#!/usr/bin/env bash
# ==============================================================================
#  tunnel-doctor.sh — عیب‌یاب تانل Backhaul (ایران ↔ خارج)
#  ------------------------------------------------------------------
#  نقش سرور را خودش تشخیص می‌دهد و همه‌چیز را چک می‌کند:
#  کانفیگ، سرویس، پورت‌های شنود، سلامت pool، MTU، هندشیک TLS از داخل تانل،
#  فایروال، تیونینگ کرنل و لاگ خطاها.
#
#  استفاده:
#     bash tunnel-doctor.sh              # چکاپ کامل (روی هر دو سرور بزن)
#     bash tunnel-doctor.sh serve        # (خارج) سرور تست موقت روی 8899
#     bash tunnel-doctor.sh speed        # (ایران) تست سرعت واقعی از داخل تانل
#     bash tunnel-doctor.sh stopserve    # (خارج) بستن سرور تست
#     bash tunnel-doctor.sh fix-mux      # تبدیل tcp به tcpmux (روی هر دو بزن)
#     bash tunnel-doctor.sh addport 8899 # افزودن پورت به تانل (فقط ایران)
#     bash tunnel-doctor.sh rollback     # برگرداندن آخرین بکاپ
# ==============================================================================

BH_DIR="/etc/backhaul"
TEST_PORT=8899
SNI="${SNI:-}"   # اختیاری:  SNI=tun.example.com bash tunnel-doctor.sh
C_R=$'\033[0;31m'; C_G=$'\033[0;32m'; C_Y=$'\033[1;33m'; C_B=$'\033[0;36m'; C_D=$'\033[2m'; C_N=$'\033[0m'

PASS=0; WARN=0; FAIL=0
ok()   { echo -e "  ${C_G}✔${C_N} $*"; PASS=$((PASS+1)); }
warn() { echo -e "  ${C_Y}▲${C_N} $*"; WARN=$((WARN+1)); }
bad()  { echo -e "  ${C_R}✘${C_N} $*"; FAIL=$((FAIL+1)); }
note() { echo -e "  ${C_D}·${C_N} $*"; }
head1(){ echo; echo -e "${C_B}━━ $* ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${C_N}"; }

[[ $EUID -eq 0 ]] || { echo "با root اجرا کن (sudo -i)"; exit 1; }

# ------------------------------------------------------------------ تشخیص نقش
CFG=""; ROLE=""; SVC=""
for f in "$BH_DIR"/*.toml; do
  [[ -f $f ]] || continue
  if grep -q '^\[server\]' "$f"; then ROLE=iran; CFG=$f; break; fi
  if grep -q '^\[client\]' "$f"; then ROLE=kharej; CFG=$f; break; fi
done
[[ -n $CFG ]] || { echo "هیچ کانفیگ backhaul در $BH_DIR پیدا نشد."; exit 1; }

SVC=$(systemctl list-unit-files --no-legend 2>/dev/null | awk '{print $1}' | grep -E '^backhaul.*\.service$' | head -1)
[[ -n $SVC ]] || SVC="backhaul.service"

# ------------------------------------------------------------- خواندن کانفیگ
val() { grep -E "^$1[[:space:]]*=" "$CFG" | head -1 | sed 's/^[^=]*=[[:space:]]*//; s/^"//; s/"$//'; }
TRANSPORT=$(val transport)
TOKEN=$(val token)
MSS=$(val mss)
LOGLEVEL=$(val log_level)
NODELAY=$(val nodelay)
POOL=$(val connection_pool)
MUXVER=$(val mux_version)

if [[ $ROLE == iran ]]; then
  BIND=$(val bind_addr); TUN_PORT="${BIND##*:}"
  mapfile -t FWD < <(sed -n '/^ports[[:space:]]*=/,/\]/p' "$CFG" | grep -oE '"[^"]+"' | tr -d '"')
  PEER=""
else
  REMOTE=$(val remote_addr); PEER="${REMOTE%%:*}"; TUN_PORT="${REMOTE##*:}"
  FWD=()
fi

# ================================================================= زیربرنامه‌ها
do_serve() {
  [[ -f /tmp/bhtest.bin ]] || dd if=/dev/zero of=/tmp/bhtest.bin bs=1M count=50 status=none
  pkill -f "http.server $TEST_PORT" 2>/dev/null
  cd /tmp && nohup python3 -m http.server "$TEST_PORT" --bind 127.0.0.1 >/dev/null 2>&1 &
  sleep 1
  if ss -ltn "( sport = :$TEST_PORT )" 2>/dev/null | grep -q ":$TEST_PORT"; then
    echo -e "${C_G}سرور تست روی 127.0.0.1:$TEST_PORT بالا آمد (فایل bhtest.bin ، ۵۰ مگابایت).${C_N}"
    echo "حالا روی سرور ایران بزن:  bash tunnel-doctor.sh speed"
    echo "بعد از تست حتماً:          bash tunnel-doctor.sh stopserve"
  else
    echo -e "${C_R}بالا نیامد. python3 نصب است؟${C_N}"
  fi
  exit 0
}

do_stopserve() {
  pkill -f "http.server $TEST_PORT" 2>/dev/null && echo "سرور تست بسته شد." || echo "چیزی در حال اجرا نبود."
  rm -f /tmp/bhtest.bin
  exit 0
}

do_speed() {
  [[ $ROLE == iran ]] || { echo "این را روی سرور ایران بزن."; exit 1; }
  printf '%s\n' "${FWD[@]}" | grep -qx "$TEST_PORT" || {
    echo -e "${C_R}پورت $TEST_PORT در آرایه ports کانفیگ نیست.${C_N}"
    echo "اول بزن:  bash tunnel-doctor.sh addport $TEST_PORT"
    exit 1; }
  echo "دانلود ۵۰ مگابایت از داخل تانل…"
  curl -s -o /dev/null -m 60 \
    -w "  حجم: %{size_download} بایت | زمان: %{time_total}s | سرعت: %{speed_download} B/s\n" \
    "http://127.0.0.1:${TEST_PORT}/bhtest.bin"
  echo
  echo "اگر حجم ۵۲۴۲۸۸۰۰ بود و سرعت قابل قبول، تانل سالم است و مشکل سمت Xray است."
  echo "اگر وسط راه گیر کرد یا حجم ناقص بود، خودِ تانل دیتای حجیم را رد نمی‌کند."
  exit 0
}

do_addport() {
  local p="${1:?پورت را بده}"
  [[ $ROLE == iran ]] || { echo "این فقط روی سرور ایران معنی دارد."; exit 1; }
  grep -q "\"$p\"" "$CFG" && { echo "پورت $p از قبل هست."; exit 0; }
  cp "$CFG" "$CFG.bak.$(date +%s 2>/dev/null || echo bak)"
  sed -i "0,/^ports[[:space:]]*=[[:space:]]*\[/s//ports = [\n    \"$p\",/" "$CFG"
  systemctl restart "$SVC"; sleep 2
  systemctl is-active --quiet "$SVC" && echo "پورت $p اضافه شد و سرویس بالا آمد." || echo "سرویس بالا نیامد — rollback بزن."
  exit 0
}

do_fixmux() {
  [[ $TRANSPORT == tcp ]] || { echo "ترنسپورت الان '$TRANSPORT' است، نه tcp. تغییری لازم نیست."; exit 0; }
  cp "$CFG" "$CFG.bak.mux"
  sed -i 's/^transport[[:space:]]*=[[:space:]]*"tcp"$/transport = "tcpmux"/' "$CFG"
  local common=('mux_version = 2' 'mux_framesize = 32768' 'mux_recievebuffer = 4194304' 'mux_streambuffer = 262144')
  if [[ $ROLE == iran ]]; then
    for kv in 'mux_con = 8' "${common[@]}"; do
      k="${kv%% *}"; grep -qE "^${k}[[:space:]]*=" "$CFG" || sed -i "0,/^ports[[:space:]]*=[[:space:]]*\[/s//${kv}\nports = [/" "$CFG"
    done
    # صف کوچک یعنی زیر بار مرورگر کانکشن‌ها بی‌صدا دور ریخته می‌شوند
    if grep -qE '^channel_size[[:space:]]*=' "$CFG"; then
      sed -i 's/^channel_size[[:space:]]*=[[:space:]]*[0-9]\+$/channel_size = 8192/' "$CFG"
    else
      sed -i "0,/^ports[[:space:]]*=[[:space:]]*\[/s//channel_size = 8192\nports = [/" "$CFG"
    fi
  else
    for kv in "${common[@]}"; do
      k="${kv%% *}"; grep -qE "^${k}[[:space:]]*=" "$CFG" || echo "$kv" >> "$CFG"
    done
    if grep -qE '^connection_pool[[:space:]]*=' "$CFG"; then
      sed -i 's/^connection_pool[[:space:]]*=[[:space:]]*[0-9]\+$/connection_pool = 24/' "$CFG"
    else
      echo 'connection_pool = 24' >> "$CFG"
    fi
    # استخر را تهاجمی پر می‌کند تا زیر بار خالی نماند
    if grep -qE '^aggressive_pool[[:space:]]*=' "$CFG"; then
      sed -i 's/^aggressive_pool[[:space:]]*=.*/aggressive_pool = true/' "$CFG"
    else
      echo 'aggressive_pool = true' >> "$CFG"
    fi
  fi
  systemctl restart "$SVC"; sleep 3
  if systemctl is-active --quiet "$SVC"; then
    echo -e "${C_G}به tcpmux تبدیل شد و سرویس بالا آمد.${C_N}"
    echo -e "${C_Y}یادت باشد: تا وقتی هر دو سرور tcpmux نشوند، تانل وصل نمی‌شود.${C_N}"
  else
    echo -e "${C_R}سرویس بالا نیامد.${C_N}  bash tunnel-doctor.sh rollback"
  fi
  exit 0
}

do_rollback() {
  local b
  b=$(ls -1t "$CFG".bak* 2>/dev/null | head -1)
  [[ -n $b ]] || { echo "بکاپی پیدا نشد."; exit 1; }
  cp "$b" "$CFG"; systemctl restart "$SVC"; sleep 2
  echo "برگشت به $b — سرویس: $(systemctl is-active "$SVC")"
  exit 0
}

case "${1:-check}" in
  serve)     do_serve ;;
  stopserve) do_stopserve ;;
  speed)     do_speed ;;
  addport)   do_addport "${2:-$TEST_PORT}" ;;
  fix-mux)   do_fixmux ;;
  rollback)  do_rollback ;;
  check)     ;;
  *) echo "دستور نامعتبر. راهنما را بالای فایل ببین."; exit 1 ;;
esac

# ==================================================================== چکاپ
echo
echo -e "${C_B}╔══════════════════════════════════════════════════╗${C_N}"
if [[ $ROLE == iran ]]; then
  echo -e "${C_B}║${C_N}  عیب‌یاب تانل — نقش: ${C_Y}سرور ایران (SERVER)${C_N}"
else
  echo -e "${C_B}║${C_N}  عیب‌یاب تانل — نقش: ${C_Y}سرور خارج (CLIENT)${C_N}"
fi
echo -e "${C_B}╚══════════════════════════════════════════════════╝${C_N}"
note "کانفیگ: $CFG"
note "سرویس : $SVC"

# ---------------------------------------------------------------- ۱ کانفیگ
head1 "۱. کانفیگ"
note "ترنسپورت: ${TRANSPORT:-؟}"
[[ -n $TOKEN ]] && note "توکن: ${TOKEN:0:6}…${TOKEN: -4} (${#TOKEN} کاراکتر)"
case "$TRANSPORT" in
  tcpmux|wsmux|wssmux) ok "ترنسپورت مالتی‌پلکس است — برای تعداد کانکشن بالا مناسب" ;;
  tcp)  warn "ترنسپورت 'tcp' ساده است. هر کانکشن کاربر یک TCP جدا می‌خواهد؛ زیر بار مرورگر pool خالی می‌شود و کانفیگ «پینگ می‌دهد ولی دیتا رد نمی‌شود». پیشنهاد: fix-mux" ;;
  ws|wss) ok "ترنسپورت وب‌سوکت" ;;
  *) warn "ترنسپورت ناشناخته: $TRANSPORT" ;;
esac
[[ -n $MSS ]] && ok "mss = $MSS" || warn "mss تنظیم نشده — روی مسیرهای NAT دار می‌تواند بسته‌های بزرگ را بخورد"
[[ $NODELAY == true ]] && ok "nodelay روشن" || warn "nodelay خاموش یا تنظیم‌نشده — تأخیر اضافه می‌کند"
[[ $LOGLEVEL == debug || $LOGLEVEL == trace ]] && warn "log_level = $LOGLEVEL — journald را پر می‌کند، برای production بگذار info" || note "log_level = ${LOGLEVEL:-info}"
if [[ $ROLE == kharej ]]; then
  if [[ -n $POOL ]]; then
    (( POOL >= 16 )) && ok "connection_pool = $POOL" || warn "connection_pool = $POOL — برای چند کاربر همزمان کم است، ۱۶ تا ۳۲ بهتر است"
  else warn "connection_pool تنظیم نشده (پیش‌فرض ۸)"; fi
fi
[[ -n $MUXVER ]] && note "mux_version = $MUXVER"

# ---------------------------------------------------------------- ۲ باینری
head1 "۲. باینری و سرویس"
BIN=$(systemctl show "$SVC" -p ExecStart --value 2>/dev/null | grep -oE '/[^ ]*backhaul' | head -1)
[[ -x ${BIN:-} ]] || BIN=$(command -v backhaul)
if [[ -x ${BIN:-} ]]; then
  V=$("$BIN" -v 2>/dev/null | head -1)
  note "مسیر: $BIN  |  نسخه: ${V:-نامشخص}"
  [[ $V == *0.7.2* ]] && ok "آخرین نسخه پایدار" || warn "نسخه $V — آخرین نسخه v0.7.2 است"
else bad "باینری backhaul پیدا نشد"; fi

ST=$(systemctl is-active "$SVC" 2>/dev/null)
[[ $ST == active ]] && ok "سرویس فعال است" || bad "سرویس فعال نیست (وضعیت: $ST)"
NR=$(systemctl show "$SVC" -p NRestarts --value 2>/dev/null)
[[ ${NR:-0} -gt 5 ]] && warn "سرویس $NR بار ری‌استارت شده — یعنی پایدار نیست" || note "تعداد ری‌استارت: ${NR:-0}"
UP=$(systemctl show "$SVC" -p ActiveEnterTimestamp --value 2>/dev/null)
note "بالا آمده از: ${UP:-نامشخص}"

# ---------------------------------------------------------------- ۳ اتصال
head1 "۳. اتصال تانل"
if [[ $ROLE == iran ]]; then
  if ss -ltn "( sport = :$TUN_PORT )" 2>/dev/null | grep -q ":$TUN_PORT"; then
    ok "پورت تانل $TUN_PORT در حال شنود است"
  else bad "پورت تانل $TUN_PORT شنود نمی‌کند"; fi
  EST=$(ss -tn state established "( sport = :$TUN_PORT )" 2>/dev/null | tail -n +2 | wc -l)
  if (( EST > 0 )); then
    ok "$EST اتصال برقرار از سرور خارج"
    REMOTE_IPS=$(ss -tn state established "( sport = :$TUN_PORT )" 2>/dev/null | tail -n +2 | awk '{print $4}' | sed 's/:[0-9]*$//' | sort -u | tr '\n' ' ')
    note "از طرف: $REMOTE_IPS"
    PEER=$(echo "$REMOTE_IPS" | awk '{print $1}')
  else bad "هیچ اتصالی از سرور خارج نیست — کلاینت وصل نشده. توکن و ترنسپورت دو طرف را مقایسه کن."; fi

  echo
  note "پورت‌های فوروارد شده (${#FWD[@]} عدد): ${FWD[*]}"
  for p in "${FWD[@]}"; do
    [[ $p =~ ^[0-9]+$ ]] || { note "$p (بازه یا نگاشت — دستی چک کن)"; continue; }
    if ss -ltn "( sport = :$p )" 2>/dev/null | grep -q ":$p"; then ok "پورت $p شنود می‌کند"
    else bad "پورت $p شنود نمی‌کند"; fi
  done
else
  EST=$(ss -tn state established "( dport = :$TUN_PORT )" 2>/dev/null | tail -n +2 | wc -l)
  note "پورت مقصد: $PEER:$TUN_PORT"
  if (( EST > 0 )); then
    ok "$EST اتصال برقرار به سرور ایران"
    if [[ -n $POOL ]] && (( EST < POOL / 2 )); then
      warn "تعداد اتصال ($EST) خیلی کمتر از connection_pool ($POOL) است — یعنی pool در حال خالی‌شدن است. این دقیقاً همان چیزی است که «دیتا رد نمی‌شود» را می‌سازد."
    fi
  else bad "هیچ اتصالی به $PEER:$TUN_PORT برقرار نیست"; fi
  echo
  note "سرویس‌های محلی که تانل به آن‌ها تحویل می‌دهد:"
  ss -ltnp 2>/dev/null | grep -E "xray|x-ui|sing-box" | awk '{print "      "$4"   "$6}' | sed 's/users:((//; s/))//' | head -12
fi

# ---------------------------------------------------------------- ۴ مسیر شبکه
head1 "۴. مسیر شبکه"
if [[ -n ${PEER:-} && $PEER =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  IFMTU=$(ip -o link show 2>/dev/null | grep -v ' lo:' | grep -oE 'mtu [0-9]+' | awk '{print $2}' | head -1)
  if [[ -z ${IFMTU:-} ]]; then
    for n in /sys/class/net/*/mtu; do [[ $n == */lo/mtu ]] && continue; IFMTU=$(cat "$n" 2>/dev/null); break; done
  fi
  note "MTU اینترفیس: ${IFMTU:-؟}"
  BEST=0
  for s in 1472 1452 1412 1372 1332 1272 1200; do
    if ping -M do -s $s -c 2 -W 2 "$PEER" >/dev/null 2>&1; then BEST=$((s+28)); break; fi
  done
  if (( BEST >= 1500 )); then ok "MTU مسیر کامل است (${BEST}) — بسته‌های بزرگ سالم رد می‌شوند"
  elif (( BEST > 0 )); then warn "MTU مسیر ${BEST} است، کمتر از ۱۵۰۰. mss را حدود $((BEST-140)) بگذار"
  else bad "هیچ اندازه‌ای رد نشد — ICMP مسدود است یا مسیر خراب است"; fi
  RTT=$(ping -c 4 -W 3 "$PEER" 2>/dev/null | tail -1 | awk -F'/' '{print $5}')
  [[ -n $RTT ]] && note "میانگین پینگ تا طرف مقابل: ${RTT} ms"
  LOSS=$(ping -c 20 -i 0.2 -W 2 "$PEER" 2>/dev/null | grep -oE '[0-9]+% packet loss' | head -1)
  if [[ -n $LOSS ]]; then
    n=${LOSS%\%*}
    (( n == 0 )) && ok "بدون پکت‌لاس (۲۰ بسته)" || warn "پکت‌لاس: $LOSS — روی کیفیت تانل اثر مستقیم دارد"
  fi
else note "IP طرف مقابل مشخص نشد؛ تست مسیر رد شد."; fi

# ---------------------------------------------------------------- ۵ هندشیک
head1 "۵. هندشیک TLS از داخل تانل"
if [[ $ROLE == iran ]]; then
  TESTED=0
  for p in "${FWD[@]}"; do
    [[ $p =~ ^[0-9]+$ ]] || continue
    [[ $p == "$TEST_PORT" ]] && continue
    TESTED=1
    if [[ -n $SNI ]]; then OUT=$(timeout 15 openssl s_client -connect "127.0.0.1:$p" -servername "$SNI" </dev/null 2>&1)
    else OUT=$(timeout 15 openssl s_client -connect "127.0.0.1:$p" </dev/null 2>&1); fi
    if echo "$OUT" | grep -q "^subject="; then
      SUBJ=$(echo "$OUT" | grep -m1 "^subject=" | sed 's/^subject=//')
      ok "پورت $p: هندشیک کامل شد — گواهی: $SUBJ"
      note "     یعنی زنجیره ایران → تانل → Xray خارج سالم است."
    elif echo "$OUT" | grep -qi "no peer certificate\|handshake failure\|wrong version"; then
      warn "پورت $p: اتصال برقرار شد ولی TLS نداد (شاید Reality یا اینباند بدون TLS باشد — لزوماً خطا نیست)"
    elif echo "$OUT" | grep -qi "connection refused"; then
      bad "پورت $p: اتصال refused شد — روی این سرور چیزی این پورت را نگرفته"
    else
      bad "پورت $p: از داخل تانل جوابی نیامد — یعنی تانل این پورت را به سرویس مقصد تحویل نمی‌دهد"
      note "     اگر اینباند مقصد Reality است این طبیعی است؛ با  SNI=دامنه‌ات  دوباره اجرا کن."
    fi
  done
  (( TESTED )) || note "پورت قابل تستی نبود."
else
  ANYT=0
  for p in 443 2053 2087 8443; do
    ss -ltn "( sport = :$p )" 2>/dev/null | grep -q ":$p" || continue
    if [[ -n $SNI ]]; then OUT=$(timeout 12 openssl s_client -connect "127.0.0.1:$p" -servername "$SNI" </dev/null 2>&1)
    else OUT=$(timeout 12 openssl s_client -connect "127.0.0.1:$p" </dev/null 2>&1); fi
    if echo "$OUT" | grep -q "^subject="; then
      ok "پورت $p محلی: TLS سالم — $(echo "$OUT" | grep -m1 '^subject=' | sed 's/^subject=//')"
    else
      note "پورت $p محلی: TLS معمولی نداد (Reality یا اینباند بدون TLS)"
    fi
    ANYT=1
  done
  (( ANYT )) || note "روی پورت‌های رایج سرویسی پیدا نشد؛ با ss -ltnp دستی نگاه کن."
fi

# ---------------------------------------------------------------- ۶ امنیت
head1 "۶. فایروال و امنیت"
UFW=$(ufw status 2>/dev/null | head -1)
if echo "$UFW" | grep -qi inactive; then
  if [[ $ROLE == iran ]]; then
    warn "ufw خاموش است — پورت تانل $TUN_PORT به روی کل اینترنت باز است. تنها محافظ تو توکن است."
    note "     قانون جراحی (بدون خطر قفل‌شدن SSH):"
    note "     iptables -I INPUT 1 -p tcp --dport $TUN_PORT -s ${PEER:-IP_KHAREJ} -j ACCEPT"
    note "     iptables -I INPUT 2 -p tcp --dport $TUN_PORT -j DROP"
  else
    warn "ufw خاموش است — پورت‌های اینباند Xray مستقیم از اینترنت قابل دسترسی‌اند (Active Probing ممکن است)"
  fi
else note "ufw: $UFW"; fi
[[ ${#TOKEN} -ge 32 ]] && ok "طول توکن مناسب است" || warn "توکن کوتاه است (${#TOKEN} کاراکتر) — حداقل ۳۲ بگذار"

# ---------------------------------------------------------------- ۷ کرنل
head1 "۷. تیونینگ کرنل"
CC=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
[[ $CC == bbr ]] && ok "congestion control = bbr" || warn "congestion control = $CC — bbr بهتر است"
QD=$(sysctl -n net.core.default_qdisc 2>/dev/null)
[[ $QD == fq ]] && ok "qdisc = fq" || warn "qdisc = $QD — fq بهتر است"
MP=$(sysctl -n net.ipv4.tcp_mtu_probing 2>/dev/null)
[[ ${MP:-0} -ge 1 ]] && ok "tcp_mtu_probing روشن" || warn "tcp_mtu_probing خاموش"
NF=$(systemctl show "$SVC" -p LimitNOFILE --value 2>/dev/null)
[[ ${NF:-0} -ge 65535 ]] && ok "LimitNOFILE = $NF" || warn "LimitNOFILE = ${NF:-؟} — برای کاربر زیاد کم است"

# ---------------------------------------------------------------- ۸ لاگ
head1 "۸. خطاهای اخیر لاگ"
ERR=$(journalctl -u "$SVC" --since "30 min ago" --no-pager 2>/dev/null | grep -iE "error|fail|refus|timeout|reset|denied" | tail -12)
if [[ -n $ERR ]]; then
  warn "خطا در نیم‌ساعت اخیر:"
  echo "$ERR" | sed 's/^/      /'
else ok "خطایی در نیم‌ساعت اخیر نبود"; fi

# ---------------------------------------------------------------- جمع‌بندی
head1 "جمع‌بندی"
echo -e "  ${C_G}سالم: $PASS${C_N}   ${C_Y}هشدار: $WARN${C_N}   ${C_R}خطا: $FAIL${C_N}"
echo
if [[ $TRANSPORT == tcp ]]; then
  echo -e "  ${C_Y}مهم‌ترین کاری که می‌توانی بکنی:${C_N} تبدیل ترنسپورت از tcp به tcpmux."
  echo -e "  روی ${C_B}هر دو سرور${C_N} بزن:  ${C_B}bash tunnel-doctor.sh fix-mux${C_N}"
  echo
fi
echo -e "  ${C_D}تست سرعت واقعی از داخل تانل:${C_N}"
echo -e "    خارج: bash tunnel-doctor.sh serve"
echo -e "    ایران: bash tunnel-doctor.sh addport $TEST_PORT  &&  bash tunnel-doctor.sh speed"
echo -e "    خارج: bash tunnel-doctor.sh stopserve"
echo
