# Tek kopya, küme önbelleği ve sağlık denetimi

README'nin ayrıntı belgelerinden biri; özet ve belge listesi: [README](../README.md).

Keycloak **tek kopya** çalışır, önbelleği `ispn` (keşif `jdbc-ping`), servisinde sağlık denetimi vardır.
Küme, ikinci kopya için değil deploy için: güncelleme sırası `start-first` olunca eski ve yeni konteyner
kısa süre birlikte çalışır. Giriş adımları, handoff, passkey ve e-posta kodu denemeleri veritabanında
değil önbellektedir (`authenticationSessions`, `actionTokens`). Önbellek `local` ise eskide başlayan giriş
yenide yarım kalır, eskiye yapılan Admin API yazımı yeninin önbelleğini tazelemez. `ispn` ile yeni düğüm
kümeye katılır, eski düğüm ayrılırken elindekini bırakır.

Aşağıdaki seçenekler 26.8.3'ün belgesindendir:
[caching](https://www.keycloak.org/server/caching),
[update-compatibility](https://www.keycloak.org/server/update-compatibility),
[health](https://www.keycloak.org/observability/health),
[reverseproxy](https://www.keycloak.org/server/reverseproxy) (kapanış süreleri).

## Çalışan servisin ayarları

| Ayar | Değer | Neden |
| --- | --- | --- |
| `KC_CACHE` | yazılmaz | `start` ile varsayılan `ispn`. Keşif de varsayılan: `jdbc-ping`, veritabanındaki `jgroups_ping` tablosu |
| `KC_CACHE_EMBEDDED_NETWORK_BIND_ADDRESS` | `match-address:` ve ortak ağın önekini tutan düzenli ifade; örnek: `match-address:10\.0\.1\..*` | Varsayılan `SITE_LOCAL` ilk özel adresi seçer; birden çok ağa bağlı konteynerde bu, öbür konteynerin ulaşamadığı bir adres olabilir. Noktalar kaçışlı yazılır: `10.0.1.*` 10.0.10 ile 10.0.19 arasını da tutar |
| Kopya sayısı | 1 | |
| Güncelleme sırası | `start-first`; aşağıdaki durumlarda geçici olarak `stop-first` | |
| Durdurma süresi | 30 sn | `shutdown-delay` (1 sn) + `shutdown-timeout` (10 sn) sığmalı |
| Sağlık denetimi | aşağıda | Yeni konteyner hazır olmadan trafik almaz, eskisi o ana dek durmaz |

Düğümler birbirine 7800 ve 57800 portlarından ulaşır; ikisi de dışarı açılmaz. Aralarındaki trafik
varsayılan olarak mTLS'tir, anahtarı Keycloak veritabanında üretir ve döndürür.

Docker Swarm sağlık denetimi:

```json
{
  "Test": ["CMD-SHELL", "{ printf 'HEAD /health/ready HTTP/1.0\\r\\nHost: localhost\\r\\n\\r\\n' >&0; grep 'HTTP/1.0 200'; } 0<>/dev/tcp/127.0.0.1/9000"],
  "Interval": 5000000000,
  "Timeout": 3000000000,
  "StartPeriod": 300000000000,
  "Retries": 12
}
```

Komut Keycloak belgesininkidir, iki farkla: yönetim portu (9000) konteynerin loopback'inde kaldığı için
adres `127.0.0.1`, istek de `Host: localhost` taşır. Loopback'e bağlı yönetim portu 26.8.3'te başka bir
`Host`'a ya da `Host`'suz isteğe 400 verir; belgedeki komut burada hiç sağlıklı olmazdı.
Swarm sağlıksız konteyneri yeniden başlatır, oysa Keycloak `/health/ready`'yi yeniden başlatma kararı için
önermez: veritabanı kısa süre yokken de 503 verir. `Retries` bu yüzden 12: kapı yine ilk 200'de açılır,
yeniden başlatma bir dakikalık kesintiden sonra gelir. `StartPeriod` şema göçü süren açılışı korur.

**Sağlık denetimi ile `ispn` birlikte gelir.** Denetim tek başına eklenirse iki bağımsız düğüm hazır
sayılıp birlikte trafik alır. İmajda bu yüzden `HEALTHCHECK` yoktur: ilk yayında, önbelleğine bakmadan,
çalışan servise geçerdi.

## Hangi değişiklikte önce durdurulur

| Değişiklik | Sıra |
| --- | --- |
| Aynı sürüm, yeni imaj (tema, SPI, betik) | `start-first` |
| Yama sürümü (26.8.3 → 26.8.4) | `start-first` olabilir; önce `update-compatibility` |
| Küçük sürüm yükseltmesi (26.8 → 26.9) | **`stop-first`** |
| Önbellek seçenekleri (`KC_CACHE`, `KC_CACHE_STACK`, küme mTLS'i, önbellek dosyası) | **`stop-first`** |
| Bazı özelliklerin açılması, kapanması ya da sürüm değiştirmesi | `update-compatibility` 3 derse **`stop-first`** |

Karar Keycloak'ındır: çalışan imajda `kc.sh update-compatibility metadata --file=<dosya>`, yeni imajda
aynı seçeneklerle `kc.sh update-compatibility check --file=<dosya>`. Çıkış kodu 0 birlikte çalışabilir,
3 önce eskisi durmalı; başka kod da durdurur. Kendi SPI'mızın küme mesajı ya da önbellek biçimi değişirse
komut bunu bilmez, sıra yine `stop-first` olur. Küçük sürüm yükseltmesi yayından sonra sırayı
`start-first`'e geri alır.

## Production'da ilk geçiş

`local` → `ispn` bir önbellek seçeneği değişikliğidir: ilk deploy `stop-first`'tür ve kısa bir kesinti
olur. Sırası:

1. Sunucudaki yalıtılmış prova temizdir ve `cluster.yml` (aşağıda) `main`'de yeşildir. Örtüşmede iki
   Keycloak'a yetecek boş bellek vardır; veritabanı iki bağlantı havuzunu taşır
   (`KC_DB_POOL_MAX_SIZE` × 2).
2. Güncelleme sırası `stop-first`, durdurma süresi 30 sn.
3. `KC_CACHE` silinir, `KC_CACHE_EMBEDDED_NETWORK_BIND_ADDRESS` ve sağlık denetimi eklenir; hepsi tek
   deploy'da. İmaj değişmez.
4. Eski konteyner durunca `jgroups_ping`'de kalan eski satırlar 60 saniye sonra sayılmaz ve ilk düğüm
   onları siler; elle silinecekse ancak hiçbir `ispn` düğümü çalışmazken.
5. Doğrulama: günlükte `ISPN000094 … (1)`, `ISPN000079`'daki adres ortak ağdaki konteyner adresi, konteyner
   `healthy`, giriş sayfası açılır.
6. Sıra `start-first`'e alınır ve aynı imaj bir kez daha deploy edilir. Günlükte küme görünümü 2 olur,
   eskisi durunca 1'e iner; bu sırada `well-known` ve token istekleri hatasız kalır.

Görünüm 2 olmuyorsa düğümler birbirini görmüyordur: bağlanma adresi yanlış ağdadır. İki düğüm de kendini
1 görüyorsa kaybeden taraf `/health/ready`'de 503 verir ve deploy takılır.

**Geri dönüş** aynı yolun tersi, tek deploy'da: sıra `stop-first`, sağlık denetimi kaldırılır,
`KC_CACHE=local` eklenir, `KC_CACHE_EMBEDDED_NETWORK_BIND_ADDRESS` silinir. Kaybolan yalnız o an süren girişlerdir; oturumlar veritabanındadır.

## Denetimler

- `tests/check-cache-mode.sh` (`static` işi): imaj, compose dosyaları, örnekler ve iş akışları `KC_CACHE=local` ya da
  `--cache=local` taşımaz (tek başına Keycloak açan test betikleri hariç); `docker-compose.yml`'deki sağlık denetimi bu belgedeki ve iki düğümlü testtekiyle aynıdır;
  imajda `HEALTHCHECK` yoktur. Çalışan servisin ayarına bakmaz, o depoda değildir; geçiş yapılana dek
  yayınlar bugünkü gibi sürer.
- `.github/workflows/cluster.yml`: `tests/run-integration.sh`'ın `spi` grubunu (web handoff, tarayıcıdan
  giriş, TOTP, passkey, e-posta kodu) iki düğümlü kümede koşar; öndeki dağıtıcı ardışık istekleri iki düğüme
  bölüştürür. Sonra `start-first` deploy'u oynatır (`tests/node-handover.sh`): giriş eski düğümde başlar,
  yenisi katılır, handoff'lar verilir, eskisi durur; hepsi yenisinde biter ve aradaki isteklerin tümü 200
  alır. `Dockerfile`'a (Keycloak sürümü) ya da bu dosyalara dokunan PR'da, haftada bir ve elle koşar; zorunlu
  kontrol değildir.
