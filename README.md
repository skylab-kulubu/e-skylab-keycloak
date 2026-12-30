<div align="center">
  <a href="https://yildizskylab.com">
    <img src="https://raw.githubusercontent.com/skylab-kulubu/skylab-assets/main/logos/skylab/skylab-colored.svg" alt="SKY LAB Logosu" width="120" />
  </a>

  <h1>SKY LAB Keycloak</h1>

  <p>
    SKY LAB kimlik altyapısının güvenli çalışma zamanı,<br />
    giriş teması ve kulübe özel kimlik uzantıları.
  </p>

  <p>
    <a href="https://github.com/skylab-kulubu/e-skylab-keycloak/actions/workflows/ci.yml"><img src="https://github.com/skylab-kulubu/e-skylab-keycloak/actions/workflows/ci.yml/badge.svg" alt="Sürekli Entegrasyon" /></a>
    <img src="https://img.shields.io/badge/Keycloak-26.8.3-4D4D4D?style=flat-square&logo=keycloak" alt="Keycloak 26.8.3" />
    <img src="https://img.shields.io/badge/Java-21-ED8B00?style=flat-square&logo=openjdk&logoColor=white" alt="Java 21" />
    <img src="https://img.shields.io/badge/SPI-1.31.0-1F6FEB?style=flat-square" alt="SKY LAB SPI 1.31.0" />
    <img src="https://img.shields.io/badge/Keycloakify-11.16.0-61DAFB?style=flat-square&logo=react&logoColor=white" alt="Keycloakify 11.16.0" />
    <a href="https://github.com/skylab-kulubu/e-skylab-keycloak/pkgs/container/e-skylab-keycloak"><img src="https://img.shields.io/badge/GHCR-e--skylab--keycloak-2496ED?style=flat-square&logo=docker&logoColor=white" alt="GHCR imajı" /></a>
  </p>
</div>

---

## Hızlı başlangıç

Hazır imaj GHCR'de herkese açıktır, giriş yapmadan çekilir:

```bash
docker pull ghcr.io/skylab-kulubu/e-skylab-keycloak:production
```

| Etiket | Anlamı |
| --- | --- |
| `production` | Canlıda çalışan imaj; `production` dalının her yayınında güncellenir |
| `sha-<commit>` | `production` dalının tek bir commit'inin değişmez imajı |
| `vX.Y.Z`, `vX.Y`, `vX`, `latest` | GitHub Release yayımlanınca var olan imaja eklenir (`vX.Y`, `vX` ve `latest` yalnız kendi dizisinin en yeni kararlı sürümüne); deponun kendi sürümüdür, Keycloak'ınki değil |

Bilgisayarında denemek için [`examples/docker-compose.yml`](examples/docker-compose.yml)
imajı kendi PostgreSQL ve RabbitMQ'suyla ve entegrasyon testlerinin örnek realm'iyle
(`e-skylab-test`, [`tests/fixture-realm.json`](tests/fixture-realm.json)) açar.
Bağımlılık sürümleri CI'dakilerle aynıdır (PostgreSQL 17.6, RabbitMQ 4.2, digest ile sabit).

```bash
git clone https://github.com/skylab-kulubu/e-skylab-keycloak.git
cd e-skylab-keycloak
export KC_BOOTSTRAP_ADMIN_PASSWORD='yerel-yonetici-parolasi'
export POSTGRES_PASSWORD='yerel-veritabani-parolasi'
export RABBITMQ_PASSWORD='yerel-rabbitmq-parolasi'
docker compose -f examples/docker-compose.yml up -d
```

| Değişken | Zorunlu | Anlamı | Örnek |
| --- | --- | --- | --- |
| `KC_BOOTSTRAP_ADMIN_PASSWORD` | evet | master realm'in ilk yöneticisi (`admin`) için yerel parola | `yerel-yonetici-parolasi` |
| `POSTGRES_PASSWORD` | evet | Örnek PostgreSQL'in parolası | `yerel-veritabani-parolasi` |
| `RABBITMQ_PASSWORD` | evet | Örnek RabbitMQ'nun parolası | `yerel-rabbitmq-parolasi` |
| `KEYCLOAK_TAG` | hayır | İmaj etiketi (varsayılan `production`) | `sha-4bf1bc6941b2a6650e2679cfe5730a8a7a0ba6dd` |

Açıldıktan sonra:

| Adres | Ne |
| --- | --- |
| `http://localhost:9000/health/ready` | Hazırlık (yönetim arayüzü; `/health/live` ve `/metrics` de burada) |
| `http://localhost:8080/` | e-SKY LAB tanıtım sayfası (Keycloak'ın karşılama sayfasının yerine) |
| `http://localhost:8080/admin/` | Admin Console: kullanıcı `admin`, parola `KC_BOOTSTRAP_ADMIN_PASSWORD` |
| `http://localhost:8080/realms/e-skylab-test/account` | SKY LAB giriş temasıyla hesap konsolu girişi |
| `http://localhost:15672/` | RabbitMQ yönetimi (kullanıcı `keycloak`) |

İlk giriş için örnek realm'in test kullanıcılarından birini (ör. `account-fixture`;
parolası `tests/fixture-realm.json`'daki test değeri) kullanın ya da Admin Console'dan
kullanıcı açın. Bir uygulamayı bu Keycloak'a bağlamak için realm'de bir OIDC istemcisi
(Authorization Code + PKCE `S256`) ve uygulamanın beklediği istemci rolleri gerekir;
SKY LAB'in istemci sözleşmeleri [docs/clients-and-operator-scripts.md](docs/clients-and-operator-scripts.md)'dedir.

Bu örnek production sözleşmesi değildir: production [`docker-compose.yml`](docker-compose.yml)
ile digest'e sabitli imajı ortak PostgreSQL ve RabbitMQ'ya, ters vekilin arkasında, ön kontrol
(`keycloak-preflight`) ve sürekli uzlaştırıcıyla (`keycloak-config`) çalıştırır; uzlaştırıcının
kimliği bir kez [`docker-compose.bootstrap.yml`](docker-compose.bootstrap.yml) ile kurulur
([upgrade runbook](docs/keycloak-26.7.4-upgrade-runbook.md) §4). Bütün platformun birlikte
kurulumu: [e-skylab](https://github.com/skylab-kulubu/e-skylab).

## Projenin amacı

Bu depo, `e.yildizskylab.com` üzerinde çalışan SKY LAB kimlik sisteminin tek
kaynak deposudur. Keycloak imajını, markalı giriş ekranını, kulübe özel
kimlik sağlayıcılarını, geçiş anahtarı akışlarını ve Hesap Merkezi
yapılandırmasını birlikte ve sürümlü biçimde üretir.

Amaç; bütün SKY LAB ürünlerinin aynı kullanıcı, grup, oturum ve yetki
sözleşmesini kullanmasını sağlarken üretimde elle kopyalanmış JAR, tema veya
realm ayarı bırakmamaktır.

## Platformdaki yeri

SKY LAB platformunun kimlik kaynağıdır ([e-skylab mimarisi](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/architecture.md),
[depo kataloğu](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/repositories.md)).
Giriş yapan her uygulama buradaki realm'e (`e-skylab`; sandbox'ı `e-skylab-sandbox`) OIDC ile
bağlanır; kullanıcı, grup (ekip yapısı) ve istemci rolleri yalnız burada tutulur.

```mermaid
flowchart LR
  subgraph Uygulamalar
    AC["Hesap Merkezi<br/>my.yildizskylab.com"]
    APP["SkyApp"]
    ADM["Admin paneli<br/>(core-frontend)"]
    WEB["Siteler ve editörler<br/>(inscribed tenant'ları)"]
    OTHER["SkyForms, SkyNotify,<br/>SkyMail, Place"]
  end
  KC["Keycloak<br/>e.yildizskylab.com"]
  CORE["core-backend"]
  SN["SkyNotify"]
  SM["SkyMail"]
  MQ[("RabbitMQ")]
  PG[("PostgreSQL")]

  AC -- "OIDC + sky-account" --> KC
  APP -- "OIDC + sky-handoff" --> KC
  ADM -- "OIDC, token exchange" --> KC
  WEB -- OIDC --> KC
  OTHER -- OIDC --> KC
  SM -- "sky-club-email (servis hesabı)" --> KC
  CORE -- "Admin REST, introspection" --> KC
  KC -- "sistem postası" --> SN
  KC -- "olaylar (keycloak-to-rabbitmq)" --> MQ
  MQ --> CORE
  KC --> PG
```

## Teknoloji

| Katman | Teknoloji | Sürüm (kaynak) |
| --- | --- | --- |
| Kimlik sunucusu | Keycloak, PostgreSQL için optimize imaj (`kc.sh build`) | 26.8.3, digest ile sabit (`Dockerfile`) |
| Özellikler | `account-api:v1`, `account:v3`, `par:v1`, `passkeys:v1`, `web-authn:v1` | `Dockerfile` `KC_FEATURES` |
| Uzantılar | SKY LAB SPI (`spi/`) | 1.31.0, Java 21 (`spi/pom.xml`) |
| Olay yayını | `keycloak-to-rabbitmq` (`rabbitmq-provider/`) | 3.8.0, Java 21 (`rabbitmq-provider/pom.xml`) |
| Giriş teması | Keycloakify + React, `@skylab-kulubu/skylcn-ui` token'ları | tema 2.0.1, Keycloakify 11.16.0, React 19.2.3 (`theme/package.json`) |
| Derleme | Maven (Temurin 21), Node.js | 3.9.16, 22.22.1 (`Dockerfile`) |
| Veritabanı | PostgreSQL | production: ortak PostgreSQL 18; CI: 17.6 |
| Mesajlaşma | RabbitMQ | CI: 4.2 |
| Test | JUnit 5 + Mockito, Vitest, Playwright, bash harness | `spi/pom.xml`, `theme/package.json`, `tests/` |

## Mimari

```text
.
├── Dockerfile                    # SPI + RabbitMQ sağlayıcısı + tema → optimize Keycloak imajı
├── docker-compose.yml            # production sözleşmesi: preflight, keycloak, keycloak-config
├── docker-compose.bootstrap.yml  # uzlaştırıcı istemcisinin bir kezlik kurulumu
├── docker-compose.build.yml      # yalnız yerel imaj derlemesi
├── .env.example                  # production compose değişkenleri (örnek değerler)
├── examples/                     # hızlı başlangıç compose'u
├── spi/                          # SKY LAB Keycloak sağlayıcıları (spi/README.md)
├── rabbitmq-provider/            # olay dinleyicisi + asyncapi.json (rabbitmq-provider/README.md)
├── theme/                        # Keycloakify giriş teması ve tanıtım sayfası (theme/README.md)
├── password-blacklists/          # realm parola politikasının kara listesi
├── config/                       # uzlaştırıcı, operatör betikleri, realm/istemci JSON'ları
├── tests/                        # entegrasyon harness'i, sözleşme betikleri, fixture realm
├── docs/                         # ayrıntılı belgeler
└── .github/workflows/            # ci.yml, full-ci.yml, integration-all.yml, cluster.yml, release.yml, surum.yml, pr.yml, tarama.yml
```

| Parça | Sorumluluğu |
| --- | --- |
| İmaj (`Dockerfile`) | `providers` aşaması SPI'yı ve RabbitMQ sağlayıcısını Maven ile derleyip test eder; `theme` aşaması temayı test edip JAR'a, tanıtım sayfasını klasör temasına çevirir; `builder` aşaması `kc.sh build` ile optimize imajı üretir; son aşama `config/` ve parola kara listesini ekler |
| Sağlayıcılar (`spi/`) | Giriş adımları, gerekli eylemler, token mapper'ları, SkyNotify posta sağlayıcıları ve `sky-account` / `sky-handoff` / `sky-club-email` REST uçları ([spi/README.md](spi/README.md)) |
| Tema (`theme/`) | Keycloak'ın bütün giriş sayfaları tek tasarım sisteminde; `/` için durağan tanıtım sayfası |
| Uzlaştırıcı (`config/reconcile-account-center.sh`) | Realm, istemci, kapsam, rol ve akış ayarlarını kaynak kontrolündeki duruma getirir; yalnız farklı alanları yazar, değişiklik yoksa admin olayı üretmez ([docs/reconciler.md](docs/reconciler.md)) |
| Operatör betikleri (`config/*.sh`) | Kullanıcı yetkisi gerektiren ya da bir kezlik adımlar (istemci kurulumu, rol tohumları, göçler); varsayılan kuru koşu, `--apply` yazar ([docs/clients-and-operator-scripts.md](docs/clients-and-operator-scripts.md)) |

Çalışma zamanı kuralları (sabit imaj, digest, sağlayıcı listesi, güvenilen vekiller, tema) ve
tanıtım sayfası: [docs/runtime-contract.md](docs/runtime-contract.md).

## Ana kavramlar

Terimler e-skylab [CONTEXT.md](https://github.com/skylab-kulubu/e-skylab/blob/main/CONTEXT.md)'dekilerdir.

| Terim | Bu depodaki karşılığı |
| --- | --- |
| **User** / **Member** | Keycloak'ta giriş yapabilen kişi; Member, `UYELER` ağacındaki User'dır (ayrı bayrak yok) |
| **Group**, **Privileged**, **Privileged reader** | Ekip yapısı Keycloak grup ağacıdır; `/ADMIN`, `/YK`, `/DK` kökleri; DK okur, yazmaz ([roller ve gruplar](docs/roles-and-groups.md)) |
| **Client role**, **Role group**, **Application permission** | Uygulama izinleri istemci rolleridir; gruba `/ROLLER/<UYGULAMA>-<ROL>` ile, servise servis hesabında doğrudan verilir |
| **Account center** / **sky-account SPI** | `my.` Hesap Merkezi; kişinin kendi kimlik değişiklikleri `sky-account` uçlarından geçer |
| **Sudo mode** | Hassas işlemden önce beş dakikalık taze kanıt (parola, TOTP, passkey, e-posta kodu ya da Microsoft) |
| **School / Personal / Primary / Club e-mail** | `schoolEmail`, `personalEmail`, Keycloak `email` ve `clubEmail` öznitelikleri; dördü de giriş tanımlayıcısıdır, posta yalnız Primary'ye gider |
| **Verified YTÜ account** | YTÜ Microsoft kimlik sağlayıcısına (`OBS`) bağlı hesap; adı ve okul adresi kilitlidir |
| **Login code**, **Self-registration** | "E-postayla devam et": 6 haneli tek kullanımlık giriş kodu ve e-postayla kayıt ([giriş akışları](docs/login-flows.md)) |
| **Web handoff**, **Handoff target** | SkyApp'in bir siteyi WebView'de oturum açık açması (`sky-handoff`) |
| **Passkey RP ID** | Bütün SKY LAB kökenleri için `yildizskylab.com` |
| **Group overage** | 30 grubun üstünde token'da liste yerine işaret |
| **Sign-in session** | Keycloak SSO oturumu ve üstündeki uygulama oturumları ("giriş oturumu") |

## API

- **OIDC / OAuth 2.0**: Keycloak'ın standart uçları,
  `https://e.yildizskylab.com/realms/e-skylab/.well-known/openid-configuration`. İstemciler
  Authorization Code + PKCE (`S256`) kullanır; Hesap Merkezi ayrıca PAR zorunlu tutar.
- **Servisler arası çağrılar** ([ADR 0101](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0101-service-to-service-endpoints-are-public-v1-routes-guarded-by-application-permissions.md)): servis, kendi servis hesabının client
  credentials token'ıyla ve çağrılan uygulamanın istemci rolüyle (Uygulama izni) gelir; kişinin
  token'ı rol taşısa da reddedilir. Bu depodaki örneği `sky-club-email`'dir.
- **SKY LAB REST uzantıları** (OpenAPI dosyası yok; sözleşmeler `docs/`'tadır):

| Uzantı | Taban yol | Ne yapar | Sözleşme |
| --- | --- | --- | --- |
| `sky-account` | `/realms/{realm}/sky-account/v1` | Hesap Merkezi'nin kişi adına yaptığı kimlik ve kimlik bilgisi değişikliklerini Keycloak içinde uygular | [docs/sky-account-api.md](docs/sky-account-api.md) |
| `sky-handoff` | `/realms/{realm}/sky-handoff/v1` | SkyApp'in bir SKY LAB sitesini WebView'inde oturum açık açmasını sağlar ([ADR 0048](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0048-skyapp-to-web-handoff-lives-in-keycloak.md)) | [docs/sky-handoff-api.md](docs/sky-handoff-api.md) |
| `sky-club-email` | `/realms/{realm}/sky-club-email/v1` | SkyMail'in verdiği etkin kulüp adresini kişinin hesabına `clubEmail` olarak yazar ([ADR 0100](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0100-skymail-gives-yk-members-a-club-address-as-an-alias-of-info-and-runs-as-its-own-product.md)) | [docs/sky-club-email-api.md](docs/sky-club-email-api.md) |

Platformun ortak API belge sayfası (Scalar) `https://api.yildizskylab.com` kökündedir.

## Olaylar

`keycloak-to-rabbitmq` dinleyicisi realm'de açıkken (uzlaştırıcıda
`KEYCLOAK_RABBITMQ_EVENTS=on`) olay kataloğundaki başarılı olayları, yalnız kimliklerle,
CloudEvents 1.0 ikili kipinde yayımlar. Exchange production'da `keycloak.events`'tir (topic).

| Routing key | Olaylar |
| --- | --- |
| `KK.EVENT.CLIENT.{realm}.SUCCESS.{clientId}.{eventType}` | `REGISTER`, `UPDATE_EMAIL`, `UPDATE_PROFILE`, `DELETE_ACCOUNT`, `UPDATE_CREDENTIAL`, `REMOVE_CREDENTIAL`, `FEDERATED_IDENTITY_LINK`, `REMOVE_FEDERATED_IDENTITY` |
| `KK.EVENT.ADMIN.{realm}.SUCCESS.USER.{operation}` | Admin API'siyle kullanıcı `CREATE`, `UPDATE`, `DELETE` |
| `KK.EVENT.ADMIN.{realm}.SUCCESS.GROUP.DELETE` | Grup silme |
| `KK.EVENT.ADMIN.{realm}.SUCCESS.GROUP_MEMBERSHIP.{operation}` | Gruba ekleme `CREATE`, gruptan çıkarma `DELETE`; `KK_TO_RMQ_ADMIN_RESOURCES` yoksa yayımlanır, ayar listeyi daraltır |

Tüketici core'dur. Sözleşme [`rabbitmq-provider/asyncapi.json`](rabbitmq-provider/asyncapi.json)
(AsyncAPI 3.0.0); gövde, başlıklar, metrikler ve ayarlar:
[docs/keycloak-events-to-rabbitmq.md](docs/keycloak-events-to-rabbitmq.md). Keycloak hiçbir
kuyruktan tüketmez.

## Yerel geliştirme

Araçlar: Docker, `bash`, `curl`, `jq`, `openssl`, Node.js 22 (tema ve TOTP yardımcıları);
yalnız sağlayıcıları derlemek için Java 21 + Maven 3.9.

```bash
# İmajı derle ve gerçek Keycloak'a karşı bütün sözleşmeleri koş (uzun sürer)
docker build --platform linux/amd64 -t account-keycloak:test .
KEYCLOAK_TEST_IMAGE=account-keycloak:test bash tests/run-integration.sh

# Tek bir grup
INTEGRATION_GROUP=login KEYCLOAK_TEST_IMAGE=account-keycloak:test bash tests/run-integration.sh

# Yalnız yerel imaj (production compose'unu devralmaz)
docker compose -f docker-compose.build.yml build

# Tema sayfalarını Keycloak'sız önizle: http://localhost:5173/?page=login.ftl
cd theme && npm ci --ignore-scripts && npx vite
```

Production compose'unun değişkenleri ([`.env.example`](.env.example)):

| Değişken | Anlamı | Örnek |
| --- | --- | --- |
| `KEYCLOAK_HOSTNAME` | Keycloak'ın genel adresi | `https://e.yildizskylab.com` |
| `KEYCLOAK_IMAGE_DIGEST` | Yayımlanmış imajın manifest digest'i (`sha256:` öneki olmadan, 64 karakter) | `0123…cdef` |
| `KEYCLOAK_PROXY_TRUSTED_ADDRESSES` | `X-Forwarded-*` başlıklarına güvenilen ters vekil IP'leri ya da CIDR'ları | ters vekilin Docker ağındaki aralığı |
| `KEYCLOAK_DB_HOST`, `KEYCLOAK_DB_PORT`, `KEYCLOAK_DB_NAME`, `KEYCLOAK_DB_SCHEMA` | Ortak PostgreSQL bağlantısı | `postgres`, `5432`, `keycloak`, `public` |
| `KEYCLOAK_DB_USERNAME`, `KEYCLOAK_DB_PASSWORD` | Veritabanı kullanıcısı (parola sır deposundan) | `keycloak`, `<sır deposunda>` |
| `ACCOUNT_CENTER_BASE_URL` | Hesap Merkezi'nin adresi | `https://my.yildizskylab.com` |
| `KEYCLOAK_CONFIG_CLIENT_ID`, `KEYCLOAK_CONFIG_CLIENT_SECRET` | Uzlaştırıcının dar yetkili istemcisi | `account-center-config`, `<sır deposunda>` |
| `KEYCLOAK_BOOTSTRAP_ADMIN_USERNAME`, `KEYCLOAK_BOOTSTRAP_ADMIN_PASSWORD` | Yalnız bir kezlik bootstrap için geçici yönetici | `<geçici>` |
| `RABBITMQ_HOST`, `RABBITMQ_PORT`, `RABBITMQ_VHOST`, `RABBITMQ_EXCHANGE`, `RABBITMQ_USE_TLS` | Olay yayını (`KK_TO_RMQ_*`'a aktarılır); port boşsa TLS kapalıyken `5672`, açıkken `5671` | `rabbitmq`, boş, `/`, `keycloak.events`, `false` |
| `RABBITMQ_CA_CERT_FILE` | TLS'te broker'ın CA dosyasının (PEM) konteynerdeki yolu; boşsa JVM'in varsayılan güven deposu | boş |
| `RABBITMQ_USERNAME`, `RABBITMQ_PASSWORD` | RabbitMQ kullanıcısı | `<sır deposunda>` |
| `SKYNOTIFY_ENABLED`, `SKYNOTIFY_BASE_URL`, `SKYNOTIFY_CLIENT_ID`, `SKYNOTIFY_CLIENT_SECRET_HOST_FILE`, `SKYNOTIFY_TIMEOUT_MILLISECONDS` | Sistem postası SkyNotify üzerinden; kapalıyken realm SMTP'si | `false`, `https://api.yildizskylab.com/api/skynotify`, `keycloak-mailer`, `/path/to/mailer-client.secret`, `5000` |

Sağlayıcıların kendi ortam değişkenleri: [spi/README.md](spi/README.md#ortam-değişkenleri).
Uzlaştırıcının `KEYCLOAK_*` anahtarları (ör. `KEYCLOAK_RECONCILE_ONLY`, `KEYCLOAK_RECONCILE_CHECK`,
özellik açma/kapama anahtarları): [docs/reconciler.md](docs/reconciler.md) ve
[runbook](docs/v2-identity-reconcile-runbook.md). Ayrıntılı geliştirme notları:
[docs/development-and-ci.md](docs/development-and-ci.md).

## Test

| Katman | Nerede | Nasıl |
| --- | --- | --- |
| Sağlayıcı birim testleri | `spi/src/test`, `rabbitmq-provider/src/test` | İmaj derlemesinde ya da `mvn -B -f spi/pom.xml verify` |
| Tema birim, tarayıcı ve ekran görüntüsü testleri | `theme/tests` | İmaj derlemesinde (`npm test`), CI'ın `theme` işinde |
| Statik denetimler | `tests/check-*.sh` | Sürüm sabitleri, compose, iş akışları, tema ve AsyncAPI sözleşmeleri |
| Gerçek Keycloak sözleşmeleri | `tests/run-integration.sh` grupları ve `tests/*.sh` | PostgreSQL, RabbitMQ, Mailpit ve SkyNotify fixture'ıyla ([`tests/docker-compose.integration.yml`](tests/docker-compose.integration.yml)) |
| Passkey ceremony'si | `theme/tests/integration/webauthn-passkey.spec.ts` | Chromium sanal authenticator'ı |

Ayrıntı ve doğrulama sırası: [docs/development-and-ci.md](docs/development-and-ci.md).

## CI

- `ci.yml`: `main`'e açılan PR'larda hızlı küme (statik denetimler, tema, imaj derlemesi ve
  PR süresine sığan sözleşmeler; yalnız değişen yolların etkilediği işler); `main` push'unda
  (ağacı zaten tam yeşil test edilmediyse), her gece (01:23 UTC) ve elle tam takım. Aynı ağaç iki
  kez tam test edilmez. Tek zorunlu kontrol `gate`'tir.
- `realm-lines.yml`: `config/` değişen PR'ın realm'e yazacağı satırları test realm'inde üretir, PR'ın taşıdığı dosyayla karşılaştırır ([kural](config/beklenen/README.md)).
- `full-ci.yml`: `full-ci` etiketli PR'da dalın başında tam koşu başlatır.
- `integration-all.yml`: bütün aşamaları tek Keycloak'ta, haftada bir (pazartesi 03:17 UTC) ve elle.
- `cluster.yml`: `spi` grubu iki düğümlü kümede ve `start-first` deploy; sürüm değişikliğinde, haftada bir ve elle; zorunlu değil ([ayrıntı](docs/cluster-and-health.md)).
- `release.yml`: `production` dalı; derlemez, CI'da test edilmiş aynı imajı yayımlar (`production`, `sha-<40>`, `sha-<7>`).
- `surum.yml`: yayımlanan GitHub Release `vX.Y.Z` aynı imaja `vX.Y.Z`, `vX.Y`, `vX`, `latest` ekler; derlemez ([ADR 0103](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0103-products-are-versioned-with-semver-and-a-release-tags-the-image-built-once-on-main.md)). `pr.yml`: PR başlığı Conventional Commits. `tarama.yml`: haftalık Trivy taraması.
- Dependabot bağımlılık güncellemelerini açar (`.github/dependabot.yml`).

Ayrıntı: [docs/development-and-ci.md](docs/development-and-ci.md).

## Dağıtım

- `main` geliştirme dalıdır; canlıya yalnız `production` dalından çıkılır. Yayın, `main`'in
  ağacını `production`'a tek bir squash commit olarak taşıyan bir PR'dır.
- `production` push'u: aynı ağacın yeşil tam CI koşusundaki aday imaj bulunur, yayın kapısı
  (ortam değişkenleri + commit'e bağlı fiziksel WebAuthn kanıtı) geçilir, imaj GHCR'a
  `production` ve `sha-<commit>` etiketleriyle gönderilir. Production Keycloak bir Dokploy
  uygulamasıdır; imajı digest ile çalıştırır ve dağıtımını yayın betiği yapar.
- Sandbox ayrı bir imaj değildir: aynı Keycloak'taki `e-skylab-sandbox` realm'idir; realm
  ayarları uzlaştırıcı ve operatör betikleriyle realm realm uygulanır.
- Keycloak sürüm yükseltmesi ve geri dönüş: [docs/keycloak-26.8-upgrade.md](docs/keycloak-26.8-upgrade.md) (26.7.4 → 26.8.3); yedek, geri yükleme provası ve uzlaştırıcı kurulumu: [docs/keycloak-26.7.4-upgrade-runbook.md](docs/keycloak-26.7.4-upgrade-runbook.md).

Ayrıntı: [docs/release.md](docs/release.md).

## Güvenlik ve kişisel veri ilkeleri

- Kod, parola, sır ve token günlüğe yazılmaz; REST uçlarının hataları kişisel veri taşımaz
  (RFC 7807).
- Giriş kodları, e-posta doğrulama ve Sudo kodları 6 hanelidir, 10 dakika yaşar, 5 yanlışta
  ölür, tek kullanımlıktır; yalnız tuzlu özetleri saklanır.
- Hız sınırlarında IP adresi saklanmaz: IP sınıfı (IPv4 /24, IPv6 /64) yalnız realm'e özel
  HMAC olarak, saat bitene kadar bellekte tutulur. Giriş kodunun ret olaylarına IP ve yazılan
  tanımlayıcı yazılmaz.
- RabbitMQ olayları yalnız kimlik taşır: IP, oturum, olay ayrıntısı ya da yönetici gösterimi
  yoktur.
- Oturum: SSO 30 dakika hareketsizlikte, en geç 12 saatte biter (NIST SP 800-63B-3 AAL2
  süreleri); "Beni hatırla" seçilirse 7 gün hareketsizlikte, en geç 30 günde;
  erişim token'ı 5 dakika yaşar. Hesap Merkezi token'ı Admin REST'te geçmez
  (`fullScopeAllowed=false`).
- Parola politikası: en az 8 karakter, kullanıcı adı ve e-posta olamaz, yaygın parola kara
  listesi ([password-blacklists/](password-blacklists/README.md)); brute-force koruması açık,
  kalıcı kilit yok.
- Hesap silmede ([ADR 0051](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0051-core-orchestrates-cross-service-erasure.md)) silmeyi core yürütür; Keycloak kimliği en son silinir.
- Güvenlik açığı bulursanız herkese açık issue açmayın; [skylab-kulubu](https://github.com/skylab-kulubu)
  yöneticilerine özel olarak bildirin.

## Katkı

- Değişiklikler `main`'den açılan dallarda yapılır ve `main`'e PR olarak gelir; birleştirme
  squash'tır. `production`'a yalnız yayın PR'ı açılır.
- Commit ve PR başlıkları Türkçedir, kısa ve ne yapıldığını söyler.
- Davranış değişikliği SPI ya da sağlayıcı sürümünü artırır; `Dockerfile`'daki JAR adları ve
  `tests/check-version-consistency.sh` aynı sürümü söylemelidir.
- Realm ayarı elle değil uzlaştırıcıda ya da bir operatör betiğinde yapılır; yeni ayar test
  harness'ine de girer.
- Mimari kararlar e-skylab [ADR'lerindedir](https://github.com/skylab-kulubu/e-skylab/tree/main/docs/adr).

## Ayrıntılı belgeler

| Belge | Konu |
| --- | --- |
| [docs/runtime-contract.md](docs/runtime-contract.md) | Çalışma zamanı sözleşmesi, tema ve tanıtım sayfası |
| [docs/account-center-client.md](docs/account-center-client.md) | `account-center` istemcisi, Group overage mapper'ı, realm oturum/güvenlik/passkey ayarları, User Profile |
| [docs/login-flows.md](docs/login-flows.md) | Parolalı giriş, sıfırlama, ilk YTÜ girişi, giriş kodu, e-postayla kayıt, kişisel e-posta önerisi, "oturumum açık kalsın" |
| [docs/clients-and-operator-scripts.md](docs/clients-and-operator-scripts.md) | `keycloak-mailer`, `core-erasure`, site, Place, admin paneli, SkyApp ve SkyMail istemcileri; operatör betikleri |
| [docs/roles-and-groups.md](docs/roles-and-groups.md) | core, SkyNotify, Forms rolleri ve tohumları; DK salt okur; rol grupları; master konsolu |
| [docs/reconciler.md](docs/reconciler.md) | Uzlaştırıcının çalışma biçimi, oturum JVM'i, kimliği |
| [docs/development-and-ci.md](docs/development-and-ci.md) | Yerel geliştirme, test harness'i, CI, tema önizleme |
| [docs/release.md](docs/release.md) | Sürümleme ve yayın |
| [docs/cluster-and-health.md](docs/cluster-and-health.md) | Tek kopya, `ispn` önbelleği, sağlık denetimi; hangi değişiklikte önce durdurulur |
| [docs/sky-account-api.md](docs/sky-account-api.md) | `sky-account` API sözleşmesi |
| [docs/sky-handoff-api.md](docs/sky-handoff-api.md) | `sky-handoff` API sözleşmesi |
| [docs/sky-club-email-api.md](docs/sky-club-email-api.md) | `sky-club-email` API sözleşmesi |
| [docs/keycloak-mail-via-skynotify.md](docs/keycloak-mail-via-skynotify.md) | Sistem e-postaları SkyNotify üzerinden; SkyMail → SkyNotify ad taşıması |
| [docs/keycloak-events-to-rabbitmq.md](docs/keycloak-events-to-rabbitmq.md) | Keycloak olayları RabbitMQ'ya |
| [docs/after-sign-up-credentials.md](docs/after-sign-up-credentials.md) | Kayıt sonrası YTÜ, passkey ve parola |
| [docs/broker-existing-account.md](docs/broker-existing-account.md) | İlk YTÜ girişinde mevcut hesabı bağlama |
| [docs/email-code-consecutive-failures.md](docs/email-code-consecutive-failures.md) | E-posta kodunda kalıcı ardışık hata sınırı |
| [docs/sudo-email-code-test-plan.md](docs/sudo-email-code-test-plan.md) | E-postayla Sudo kabul planı |
| [docs/v2-identity-reconcile-runbook.md](docs/v2-identity-reconcile-runbook.md) | Kimlik uzlaştırması üretim runbook'u |
| [docs/keycloak-26.8-upgrade.md](docs/keycloak-26.8-upgrade.md) | Keycloak 26.7.4 → 26.8.3 yükseltmesi ve geri dönüş |
| [docs/keycloak-26.7.4-upgrade-runbook.md](docs/keycloak-26.7.4-upgrade-runbook.md) | Keycloak 26.7.4 yükseltmesi ve geri dönüş |
| [spi/README.md](spi/README.md) | SKY LAB sağlayıcıları |
| [rabbitmq-provider/README.md](rabbitmq-provider/README.md) | RabbitMQ olay sağlayıcısı |
| [theme/README.md](theme/README.md) | Giriş teması (İngilizce) |
| [password-blacklists/README.md](password-blacklists/README.md) | Parola kara listesi |

## Lisans

MIT — bkz. [LICENSE](LICENSE).

## Katkıda bulunanlar

Projeye katkı veren kişiler GitHub commit geçmişinden otomatik olarak
listelenir.

<a href="https://github.com/skylab-kulubu/e-skylab-keycloak/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=skylab-kulubu/e-skylab-keycloak" alt="Katkıda bulunanlar" />
</a>

## Geliştiren ekip

<div align="center">
  <p>SKY LAB kimlik altyapısı, kulüp ürün ekiplerinin desteğiyle <strong>WebLab</strong> tarafından geliştirilmektedir.</p>
  <a href="https://github.com/skylab-kulubu">
    <img src="https://raw.githubusercontent.com/skylab-kulubu/skylab-assets/main/logos/arge/weblab/weblab-colored.svg" alt="SKY LAB WebLab" width="150" />
  </a>
</div>
