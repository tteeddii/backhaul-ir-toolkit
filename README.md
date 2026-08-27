# Backhaul IR Toolkit

راه‌اندازی، مانیتور و عیب‌یابی تانل معکوس بین **سرور ایران** و **سرور خارج** روی [Backhaul](https://github.com/Musixal/Backhaul)، به‌همراه نصب خودکار پنل [3x-ui](https://github.com/MHSanaei/3x-ui).

> Reverse-tunnel setup, health-check and troubleshooting toolkit for an Iran ↔ abroad VPS pair, built on Backhaul + 3x-ui. Docs are in Persian.

اوبونتو ۲۰.۰۴ / ۲۲.۰۴ / ۲۴.۰۴ · اجرا با `root` · بدون وابستگی جز `curl` و `tar`

---

## چه چیزی اینجاست

| فایل | کارش |
|---|---|
| [`tunnel-doctor.sh`](tunnel-doctor.sh) | **عیب‌یاب.** نقش سرور را خودش تشخیص می‌دهد و هشت بخش را چک می‌کند. اگر تانل داری، از اینجا شروع کن. |
| [`iran-setup.sh`](iran-setup.sh) | نصب از صفر روی سرور ایران — سه تانل `tcpmux` / `ws` / `wss` همزمان |
| [`kharej-setup.sh`](kharej-setup.sh) | نصب از صفر روی سرور خارج — کلاینت Backhaul + پنل 3x-ui با گواهی واقعی |
| [`docs/guide.html`](docs/guide.html) | راهنمای کامل تصویری (در مرورگر باز کن) |

---

## شروع سریع

### اگر از قبل تانل داری — اول عیب‌یابی

روی **هر دو** سرور:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/tteeddii/backhaul-ir-toolkit/main/tunnel-doctor.sh)
```

### اگر از صفر شروع می‌کنی

اول سرور ایران (توکن تولید می‌کند)، بعد سرور خارج:

```bash
# سرور ایران
curl -fsSLO https://raw.githubusercontent.com/tteeddii/backhaul-ir-toolkit/main/iran-setup.sh
bash iran-setup.sh install --kharej-ip 1.2.3.4

# سرور خارج
curl -fsSLO https://raw.githubusercontent.com/tteeddii/backhaul-ir-toolkit/main/kharej-setup.sh
bash kharej-setup.sh install --iran-ip 5.6.7.8 --token <TOKEN> \
  --panel-domain panel.example.com --email you@example.com
```

---

## عیب‌یاب چه چیزهایی را چک می‌کند

۱. **کانفیگ** — ترنسپورت، `mss`، `nodelay`، `log_level`، اندازه استخر کانکشن
۲. **باینری و سرویس** — نسخه، وضعیت، تعداد ری‌استارت
۳. **اتصال تانل** — پورت‌های شنود، تعداد اتصال برقرار، **سلامت استخر**
۴. **مسیر شبکه** — MTU مسیر، پینگ، پکت‌لاس
۵. **هندشیک TLS از داخل تانل** — ثابت می‌کند زنجیره تا Xray سالم است
۶. **فایروال و امنیت** — پورت تانل باز به روی اینترنت؟ طول توکن؟
۷. **تیونینگ کرنل** — BBR، fq، `tcp_mtu_probing`، `LimitNOFILE`
۸. **خطاهای لاگ** نیم‌ساعت اخیر

### دستورهای دیگر

```bash
bash tunnel-doctor.sh fix-mux      # tcp → tcpmux (روی هر دو سرور بزن)
bash tunnel-doctor.sh addport 8899 # افزودن پورت به تانل (فقط ایران)
bash tunnel-doctor.sh serve        # (خارج) سرور تست موقت
bash tunnel-doctor.sh speed        # (ایران) تست سرعت واقعی از داخل تانل
bash tunnel-doctor.sh stopserve    # (خارج) بستن سرور تست
bash tunnel-doctor.sh rollback     # برگرداندن آخرین بکاپ
```

---

## «کانفیگ پینگ می‌دهد ولی دیتا رد نمی‌شود»

شایع‌ترین شکایت، و معمولاً یک علت دارد: **`transport = "tcp"` ساده**.

در حالت tcp خام، Backhaul یک استخر از کانکشن‌های از پیش‌آماده نگه می‌دارد و هر کانکشن کاربر یکی از آن‌ها را مصرف می‌کند. استخر پیش‌فرض ۸ تاست. مرورگر برای یک صفحه ده‌ها کانکشن موازی باز می‌کند — استخر ته می‌کشد و بقیه معطل می‌مانند. تست کانفیگ که یک کانکشن است رد می‌شود؛ مرور واقعی نه.

`tcpmux` همان کاری را می‌کند که SSH می‌کند: چند استریم روی چند کانکشن، بدون گره‌خوردن به اندازه استخر.

```bash
bash tunnel-doctor.sh fix-mux    # روی هر دو سرور
```

این دستور بکاپ می‌گیرد، ترنسپورت را عوض می‌کند، `channel_size` را به ۸۱۹۲، استخر را به ۲۴ و `aggressive_pool` را روشن می‌کند. اگر بد شد: `rollback`.

---

## معماری نصب از صفر

```
کاربر ──► IP سرور ایران : پورت ورودی
              │
              │  تانل Backhaul (tcpmux / ws / wss)
              ▼
      سرور خارج ──► 127.0.0.1 : اینباند Xray ──► اینترنت آزاد
```

کلاینت Backhaul روی سرور خارج ترافیک را به **لوپ‌بک** تحویل می‌دهد، پس هیچ پورت اینباندی از بیرون باز نیست — نه اسکن می‌شود، نه Active Probing جواب می‌گیرد.

### نگاشت پورت‌ها

یک اینباند در پنل، سه ورودی مجزا روی IP ایران:

| اینباند (سرور خارج) | tcpmux | ws | wss |
|---|---|---|---|
| `2001` | `IRAN:2001` | `IRAN:3001` | `IRAN:4001` |
| `2005` | `IRAN:2005` | `IRAN:3005` | `IRAN:4005` |

`tcpmux = X` · `ws = X + 1000` · `wss = X + 2000`

---

## نکات

- برای کانفیگ‌ها **Reality** بهترین گزینه است — دامنه و گواهی لازم ندارد و از داخل تانل بی‌دردسر کار می‌کند.
- دامنه فقط برای گواهی معتبر خودِ پنل مصرف می‌شود.
- ترافیک UDP از این تانل عبور نمی‌کند؛ VLESS TCP و Reality کاملاً TCP هستند و مشکلی ندارند.
- `.gitignore` فایل‌های `*.toml` را نادیده می‌گیرد تا کانفیگ‌های حاوی توکن اشتباهی کامیت نشوند.

## لایسنس

[MIT](LICENSE)
