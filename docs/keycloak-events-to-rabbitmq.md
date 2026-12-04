# Keycloak olayları RabbitMQ'ya (ADR-0071 karar 8, RabbitMQ R07)

İmajdaki `keycloak-to-rabbitmq` olay dinleyicisi (`rabbitmq-provider/`,
`keycloak-to-rabbit-3.5.0.jar`) Keycloak'ın kullanıcı ve yönetici olaylarından
**yalnız olay kataloğundakileri**, **yalnız kimliklerle** RabbitMQ'ya yayımlar.
Tüketici core'dur: her kullanıcı olayında `usersync.Wake()` çağırır, verinin
kendisini Keycloak'tan okur (ADR-0008, core-backend #270). Olay yalnız
eşitlemeyi hızlandırır; 5 dakikalık tur kaçanı yine yakalar.

## Ne yayımlanır

| Olay | Routing key | Ne zaman |
| --- | --- | --- |
| `REGISTER` | `KK.EVENT.CLIENT.<realm>.SUCCESS.<clientId>.REGISTER` | Kayıt (Keycloak'ın kendi kaydı, ilk YTÜ girişi, SPI'nin e-posta koduyla kaydı) |
| `UPDATE_EMAIL` | `KK.EVENT.CLIENT.<realm>.SUCCESS.<clientId>.UPDATE_EMAIL` | Birincil e-posta değişti |
| `UPDATE_PROFILE` | `KK.EVENT.CLIENT.<realm>.SUCCESS.<clientId>.UPDATE_PROFILE` | Ad, soyad ya da profil alanı değişti |
| `DELETE_ACCOUNT` | `KK.EVENT.CLIENT.<realm>.SUCCESS.<clientId>.DELETE_ACCOUNT` | Hesap konsolundan silme (bizde kapalı olmalı; gelirse core uyarı yazar) |
| admin `USER` `CREATE`, `UPDATE`, `DELETE` | `KK.EVENT.ADMIN.<realm>.SUCCESS.USER.<CREATE\|UPDATE\|DELETE>` | Admin API'siyle kullanıcı yazımı |
| admin `GROUP` yalnız `DELETE` | `KK.EVENT.ADMIN.<realm>.SUCCESS.GROUP.DELETE` | Konsoldan ya da Admin API'siyle grup (alt grup dahil) silindi |
| admin `GROUP_MEMBERSHIP` `CREATE`, `DELETE` | `KK.EVENT.ADMIN.<realm>.SUCCESS.GROUP_MEMBERSHIP.<CREATE\|DELETE>` | Konsoldan ya da Admin API'siyle kullanıcı gruba eklendi ya da gruptan çıkarıldı |

- **Katalog kaynak başına işlem kümesidir** (`RabbitMqConfig.CATALOG_ADMIN_OPERATIONS`):
  `USER` → `CREATE`, `UPDATE`, `DELETE`; `GROUP` → yalnız `DELETE`;
  `GROUP_MEMBERSHIP` → `CREATE` (katıldı), `DELETE` (ayrıldı). `GROUP`
  `CREATE`/`UPDATE` çıkmaz: core her grup yazımında (öznitelik, rol, ad) `GROUP
  UPDATE` üretir, bağı olmadığı için `unrouted`'a düşer ve R06 alarmı çalardı.
- **core `GROUP.DELETE` ile ne yapar** (RabbitMQ olayları bilet 06): olayı
  yalnız uyandırıcı olarak kullanır, silinen grubun (`resourcePath` =
  `groups/<id>`) tercih satırlarını temizler; veri yine Keycloak'tan okunur,
  24 saatlik tur kaçanı kapatır (ADR-0071 sapma 4). Bağ:
  `KK.EVENT.ADMIN.{keycloak_realm}.SUCCESS.GROUP.DELETE` → `core.keycloak`
  (bilet 04; production'da dinleyici açılmadan önce kurulu olmalı).
- **`GROUP_MEMBERSHIP` neden var** (RabbitMQ denetimi S3): üyelik değişikliği
  tüketiciye saatlik ya da gecelik tur yerine hemen ulaşsın. Olay uyandırıcıdır,
  kişinin üyeliklerini taşımaz: tüketici yalnız `resourcePath` =
  `users/<kullanıcı id>/groups/<grup id>`'yi alır, kişinin güncel üyeliklerini
  Keycloak'tan (ya da core'dan) okur; periyodik tur kaçanı kapatır (ADR-0071
  sapma 4). Grubun adı ve yolu (`/UYELER/YK` gibi), kullanıcının adı ve
  e-postası gitmez: Keycloak dinleyiciye bütün grubu temsil, kullanıcı adını ve
  e-postayı ayrıntı olarak verir, sağlayıcı ikisini de yayımlamaz. Keycloak
  26.7.4 üyelik olayını yalnız `PUT`/`DELETE users/<id>/groups/<id>` uçlarında
  üretir (konsol da onları çağırır). `PUT` kişi grubun doğrudan üyesiyse olay
  üretmez (`isDirectMember`); yalnız alt grubundaysa doğrudan üyelik ekler ve
  `CREATE` üretir. `DELETE` kişi gruba ne doğrudan ne alt grup yoluyla bağlıysa
  olay üretmez (`isMemberOf`); kişi yalnız bir alt gruptaysa üst gruptan silme
  hiçbir üyeliği değiştirmez (`leaveGroup` doğrudan satır bulamaz) ama yine de
  `DELETE` üretir. Bu boş `DELETE` tüketici için zararsızdır: olay yalnız
  uyandırır, tüketici kişinin üyeliklerini yeniden okur ve aynısını bulur.
  Gruplarıyla açılan kullanıcı yalnız `USER.CREATE`, IdP eşleyicisinin
  girişte verdiği üyelik hiç admin olayı üretmez, grup silinince üyeler için
  ayrıca olay çıkmaz (onu `GROUP.DELETE` söyler); bunları periyodik tur kapatır. Bağ:
  `KK.EVENT.ADMIN.{keycloak_realm}.SUCCESS.GROUP_MEMBERSHIP.*` → `core.keycloak`
  (hub `ops/wizards/rabbitmq/topology.json`); production'da
  `KK_TO_RMQ_ADMIN_RESOURCES`'a eklenmeden önce kurulu olmalı (aşağıda "Ayarlar").
- Keycloak admin olaylarını realm'in admin olay kaydı (`adminEventsEnabled`)
  kapalıyken de dinleyicilere verir; entegrasyon testi silmeyi kayıt kapalıyken
  yapıp mesajı ölçer.

- Başka hiçbir tür çıkmaz: `LOGIN`, `CODE_TO_TOKEN`, `*_ERROR`, admin `REALM`,
  `CLIENT`, `REALM_ROLE_MAPPING`, `CLIENT_ROLE_MAPPING`, `GROUP` `CREATE`/`UPDATE`, `USER ACTION` (eylem postası, parola sıfırlama)
  dinleyicide, kanal açılmadan düşer. Katalog koddadır
  (`RabbitMqConfig.CATALOG_*`); genişletmek kod, inceleme ve ADR işidir.
- Yalnız başarılı olaylar çıkar. Hatalı olayların türü zaten ayrıdır
  (`REGISTER_ERROR`); hata taşıyan admin olayı da düşer. Böylece
  `unrouted` kuyruğuna (R06 alarmı) yalnız gerçek bir bağ eksikliği düşer.
- `<clientId>` ve `<realm>` içindeki noktalar silinir (topic kelimesi tek
  parça kalsın diye); istemcisi olmayan olayda `UNKNOWN` yazılır.

## Zarf: CloudEvents 1.0, ikili kip (3.4.0)

Her mesaj bir CloudEvents 1.0 olayıdır, CloudEvents AMQP bağlamasının **ikili
kipinde** (binary content mode; ADR-0071 eki 2026-12-04): gövde olayın verisidir
(aşağıdaki düz JSON, 3.3.0'dakiyle aynı), `datacontenttype` AMQP
`content-type`'tır (`application/json`), öteki öznitelikler `cloudEvents_`
önekli uygulama başlıklarıdır (değerleri kanonik dize). RabbitMQ 4, AMQP 0-9-1
başlıklarını AMQP 1.0 tüketicisine `application-properties` olarak verir;
bağlamanın beklediği yer orası.

| Başlık | Değer |
| --- | --- |
| `cloudEvents_specversion` | `1.0` |
| `cloudEvents_id` | Keycloak'ın olay kimliği (gövdedeki `id`, `message-id`) |
| `cloudEvents_source` | Realm'in issuer adresi: `https://e.yildizskylab.com/realms/<realm>` (realm'in jetonlarındaki `iss`) |
| `cloudEvents_type` | Ters DNS: kullanıcı olayında `com.yildizskylab.keycloak.<tür>` (`…register`, `…update_email`, `…update_profile`, `…delete_account`), admin olayında `com.yildizskylab.keycloak.admin.<kaynak>.<işlem>` (`…admin.user.create`, `…admin.group.delete`, `…admin.group_membership.create`) |
| `cloudEvents_time` | Olay zamanı, RFC 3339, UTC |
| `cloudEvents_subject` | Kullanıcı olayında `users/<id>`, admin olayında `resourcePath` (`users/<id>`, `groups/<id>`; `GROUP_MEMBERSHIP`'te `users/<id>/groups/<id>`) |
| `cloudEvents_dataschema` | `tag:yildizskylab.com,2026:schema:keycloak.user-event:1` ya da `…:keycloak.admin-event:1` (son sayı şema sürümü) |

Sözleşme makinece okunur: [`rabbitmq-provider/asyncapi.json`](../rabbitmq-provider/asyncapi.json)
(AsyncAPI 3.0, her mesajın örneğiyle). `AsyncApiContractTest` her örneği aynı
Keycloak olayından birebir üretir; CI (`static` işi) belgeyi, örnekleri
şemalarına ve CloudEvents kuralına karşı doğrular (`tests/asyncapi`). Platform
dizini e-skylab'da: `docs/events/README.md`.

Başlıklar gövdeye bir şey eklemez: 3.3.0'ı okuyan tüketici (gövdeyi okur,
başlıkları yok sayar) değişmeden çalışır.

## Gövde (olayın verisi)

Düz JSON nesnesi. Değeri olmayan alan gövdeye konmaz.

Kullanıcı olayı:

```json
{"id":"8c1f…","type":"REGISTER","realmId":"5b0e…","clientId":"account-center","userId":"0d4a…","time":1792656000000}
```

Admin olayı:

```json
{"id":"41aa…","realmId":"5b0e…","resourceType":"USER","operationType":"CREATE","resourcePath":"users/0d4a…","time":1792656000000}
```

Grup silme aynı biçimdedir; grubun adı ve yolu (`/Ekipler/…`) gitmez:

```json
{"id":"7d02…","realmId":"5b0e…","resourceType":"GROUP","operationType":"DELETE","resourcePath":"groups/9e3c…","time":1792656000000}
```

Grup üyeliği de aynı biçimdedir; yalnız kullanıcının ve grubun kimliği gider
(`asyncapi.json`'daki `group-membership-create` örneği):

```json
{"id":"a3e1f7c9-2d4b-4e8a-b6c0-1f5d9e3a7b28","realmId":"5b0e7c2d-1a3f-4b6e-9d8c-7e2f1a0b3c45","resourceType":"GROUP_MEMBERSHIP","operationType":"CREATE","resourcePath":"users/0d4a6b2e-3c1f-4e8a-9b7d-2f5c8e1a6d30/groups/9e3c1d7a-5b2f-4a6e-8c0d-3f1b7e9a2c54","time":1796385600000}
```

- **Yayımlanmayanlar:** IP adresi, `sessionId`, `details` (kayıtta kullanıcı
  adı ve e-posta, `UPDATE_EMAIL`'de eski ve yeni adres), admin temsili (admin
  olay ayrıntıları açık olduğu için Keycloak dinleyiciye bütün kullanıcıyı
  verir), admin olayının yazarı (`authDetails`: kim, hangi istemciden, hangi
  IP'den), Java tür bilgisi (`@class`, `__TypeId__` başlığı). Kuyruk, DLQ ve
  `unrouted` silme isteğinin (ADR-0051) erişemeyeceği kopyalardır; kişisel veri
  oraya girmez (ADR-0071 karar 5). Keycloak'ın kendi olay deposu 30 gün saklar
  (ADR-0062), o ayrı.
- **`id`:** Keycloak'ın olay kimliği (`Event.getId()`,
  `AdminEvent.getId()`): olay deposunda (`GET …/events`, `…/admin-events`)
  aynı kimlikle durur. Kimliksiz gelen olaya yeni bir UUID verilir.
- **AMQP özellikleri:** `message-id` = `id`, `app-id` = `Keycloak`,
  `content-type` = `application/json` (JSON UTF-8'dir; `content-encoding` yazılmaz:
  o alan gzip gibi bir içerik kodlaması içindir, 3.3.0'daki `UTF-8` kayıtlı bir kodlama
  değildi), `delivery-mode` = 2 (kalıcı),
  `timestamp` = olay zamanı, `headers` = yukarıdaki `cloudEvents_*`. Tüketici
  tekrarı bu kimlikle eler.
- Yayın Keycloak işlemi commit edildikten sonra, giden kutusu ve publisher
  confirms olmadan yapılır (SPEC §3.1 Keycloak istisnası).

## Yayın isteği bekletmez (3.3.0)

İstek thread'i ağa hiç dokunmaz: commit'ten sonra mesajı sınırlı bir kuyruğa
(1000 olay) bırakır ve döner. Broker'la tek bir arka plan thread'i
(`keycloak-to-rabbitmq-publisher`) konuşur; tek bağlantı, tek kanal kullanır.

- **Olay düşer, istek beklemez:** kuyruk doluysa, broker yayını engelliyorsa
  (kaynak alarmı, `connection.blocked`), bağlantı yoksa ya da yayın hata
  verirse olay düşer. Her yeni nedenin ilk düşüşünde ve sonra en çok dakikada
  bir WARN satırı yazılır: `keycloak-to-rabbitmq dropped event <routing key>:
  <neden>; N dropped since start`. Satırda yalnız routing key vardır. 3.4.0'dan
  beri her düşüş nedeniyle birlikte Keycloak metriklerinde de sayılır
  (aşağıda "Metrikler"); bekçi oradan okur. Açığı core'un 5 dakikalık eşitleme
  turu kapatır (ADR-0071 sapma 4 ve 12).
- Bağlantı alarm sürerken koparsa (broker alarmı çözmek için yeniden
  başlatıldıysa, ağ kesildiyse) bloklu durum o bağlantıyla birlikte biter;
  sonraki olay yeni bağlantıdan gider.
- **WARN'sız kayıp:** publisher confirms olmadığı için şu durumlarda olay
  WARN yazılmadan ve sayılmadan kaybolur: exchange yoksa (broker kanalı 404
  ile kapatır; o mesaj ve kapanma fark edilene kadar yayımlananlar), bağlantı
  koptuğunda TCP tamponunda bekleyen mesajlar, hiçbir kuyruğa bağlanmayan
  mesaj (`mandatory` yok; topolojide `unrouted` alternatif exchange'ine düşer,
  R06 alarmı görür).
- **Kısa zaman aşımları:** bağlantı 2 sn, el sıkışma 3 sn, kanal RPC 3 sn,
  kapanış 1 sn, heartbeat 30 sn. İstemcinin otomatik kurtarması kapalıdır;
  yayıncı bağlantıyı kendisi yeniden açar, başarısız denemeden sonra en erken
  5 sn sonra.
- **Kapanış:** Keycloak dururken kuyrukta kalanlar en çok 2 sn yayımlanır,
  kalanı düşer; yanıt vermeyen broker'da bağlantı kesilir (abort).
- Entegrasyon testi broker çalışırken, duraklatılmışken (`docker compose
  pause`: soketini okumayan, yanıtsız broker) ve bellek alarmıyla
  bloklanmışken Admin API kullanıcı güncellemesinin (katalog olayı, kaydın
  `REGISTER`'ıyla aynı yayın yolu) 2 sn'nin altında yanıtlandığını ölçer.
  Bloklu aşamada alarmın açıldığını (`/api/nodes` `mem_alarm`) ve sağlayıcının
  bloklu bağlantıyı görüp olayı düşürdüğünü (Keycloak günlüğü) ve
  `/metrics`'te `reason="blocked"` sayacının arttığını denetler; broker dönünce
  yayının sürdüğünü doğrular.

## Metrikler (3.4.0; bağlantı metrikleri 3.5.0)

Sağlayıcı sayılarını Keycloak'ın kendi metriklerine verir (Micrometer, Keycloak'ın
genel kaydı; imajda `KC_METRICS_ENABLED=true`). Yönetim arayüzündedir:
`http://127.0.0.1:9000/metrics`, konteynerin içinden; yönetim portu Traefik'e
bağlı değildir, dışarıdan okunmaz. Etiketler sabit sözcüklerdir: olay, routing
key, realm ya da kişi yoktur. Sayaçlar düğüm başınadır, Keycloak yeniden
başlayınca 0'dan başlar (Prometheus sayacı; artış `increase()` ile okunur).

| Metrik | Tür | Anlamı |
|---|---|---|
| `keycloak_to_rabbitmq_events_dropped_total{reason}` | sayaç | Düşen olaylar. `reason`: `queue_full` (1000'lik kuyruk dolu), `blocked` (broker kaynak alarmıyla engelliyor), `no_connection` (bağlantı yok ya da yeniden deneme aralığında), `publish_failed` (yayın hata verdi), `stopping` (Keycloak dururken). Her neden açılıştan beri 0'la durur. |
| `keycloak_to_rabbitmq_events_published_total` | sayaç | Broker'a verilen olaylar. |
| `keycloak_to_rabbitmq_queued_events` | gösterge | Şu an kuyrukta bekleyen olaylar. |
| `keycloak_to_rabbitmq_blocked` | gösterge | Broker yayını engellerken 1. |
| `keycloak_to_rabbitmq_connected` | gösterge | Sağlayıcının broker'a açık bağlantısı varken 1 (3.5.0). Sağlayıcı açılışta, ilk olayı beklemeden arka planda bağlanır. |
| `keycloak_to_rabbitmq_connect_failures_total` | sayaç | Başarısız bağlantı denemeleri, açılıştaki dahil (3.5.0): broker kapalı, ulaşılamıyor ya da TLS sertifikası geçmiyor. |

**Alarm eşiği:** `keycloak_to_rabbitmq_events_dropped_total` herhangi bir
nedenle artarsa (`stopping` hariç: Keycloak'ın kendi yeniden başlatması) uyarı;
her düşüş kayıp bir olaydır, eşitleme turu kapatsa da sayısı ve süresi bilinmeli.
Bekçi: `ops/wizards/rabbitmq/watch/skylab-rabbitmq-watch.sh` (15 dakikada bir;
`KEYCLOAK_SERVICE` ayarlıysa düğümlerin `/metrics`'ini konteynerin içinden okur).
WARN'sız kayıplar (yukarıda) bu sayaçta da yoktur.

## Ayarlar (`KK_TO_RMQ_*`)

Sağlayıcı her ayarı önce Keycloak SPI seçeneğinden
(`spi-events-listener--keycloak-to-rabbitmq--<ad>`), yoksa ortamdan
(`KK_TO_RMQ_<AD>`) okur. Açılışta parolalar dışındaki her değeri INFO
satırında yazar (`keycloak-to-rabbitmq configuration: …`) ve hangi olayları
yayımlayacağını bir satırda söyler.

| Değişken | Varsayılan | Production | Not |
| --- | --- | --- | --- |
| `KK_TO_RMQ_URL` | `localhost` | RabbitMQ'nun `sky-lab-production-events` ağındaki servis adı (Dokploy appName) | Ad "URL" ama değer yalnız ana makine adıdır; TLS'te sertifikanın SAN'ı bu addır ve her zaman doğrulanır |
| `KK_TO_RMQ_PORT` | TLS kapalıyken `5672`, açıkken `5671` | Geçişten sonra `5671` (düz değer; KV'deki `5672` referansının yerine) | Boş değer ayarlanmamış sayılır; TLS açıkken `5672` (düz AMQP'nin portu) Keycloak'ı açmaz |
| `KK_TO_RMQ_USERNAME` | `guest` | OpenBao'daki Keycloak ağacından referans (`kv/prod/keycloak/…`, SPEC §4.2): `keycloak_a` ya da `keycloak_b` | `_a`/`_b` dönüşümlü, pazar gecesi (SPEC §4.3) |
| `KK_TO_RMQ_PASSWORD` | `guest` | Aynı ağaçtan referans | Kayda yazılmaz |
| `KK_TO_RMQ_VHOST` | `/` | `skylab` | |
| `KK_TO_RMQ_EXCHANGE` | `amq.topic` | `keycloak.events` | Topolojiyi ops kurar; Keycloak kullanıcısında `configure` izni yok |
| `KK_TO_RMQ_USE_TLS` | `false` | Geçişten sonra `true` | Yalnız `true` ya da `false` (boş: `false`); başka değer Keycloak'ı açmaz. Aşağıda "TLS (3.5.0)" |
| `KK_TO_RMQ_CA_CERT_FILE` | boş | Geçişten sonra `/etc/skylab/rabbitmq/ca.crt` (kök CA; Dokploy File Mount, `ops/wizards/rabbitmq-tls-wizard.sh` ekler) | Bir ya da daha çok sertifikalı PEM; doluysa trust store kullanılmaz |
| `KK_TO_RMQ_TRUST_STORE`, `KK_TO_RMQ_TRUST_STORE_PASS` | boş | — | Yalnız TLS ile ve `KK_TO_RMQ_CA_CERT_FILE` boşken (JKS); ikisi de boşsa JVM'in varsayılan güven deposu |
| `KK_TO_RMQ_KEY_STORE`, `KK_TO_RMQ_KEY_STORE_PASS` | boş | — | Yalnız TLS istemci sertifikasıyla (PKCS12) |
| `KK_TO_RMQ_EVENT_TYPES` | katalog: `REGISTER,UPDATE_EMAIL,UPDATE_PROFILE,DELETE_ACCOUNT` | ayarlanmaz | Virgüllü liste katalogu **daraltır**; boş değer hiçbir kullanıcı olayı göndermez; katalog dışı ad hata satırıyla yok sayılır |
| `KK_TO_RMQ_ADMIN_RESOURCES` | katalog: `USER,GROUP,GROUP_MEMBERSHIP` | Bugün `USER,GROUP`; `GROUP_MEMBERSHIP` bağı production'da kurulunca `USER,GROUP,GROUP_MEMBERSHIP` | Aynı kural (`USER`: yalnız kullanıcı olayları); işlemler kaynağın katalogdaki kümesidir, ayarlanmaz. Varsayılan bütün katalog olduğu için ayarsız açılan dinleyici `GROUP.DELETE` ve `GROUP_MEMBERSHIP` de yayımlar; bağı yokken o mesaj `unrouted`'a düşer (R06 alarmı). Açık liste yeni kaynağı kendiliğinden almaz: `USER,GROUP` yazılı ortamda üyelik olayı, değer değişene kadar çıkmaz |

Production Keycloak bir Dokploy Application'dır: değerler env sekmesine
sır deposu referansıyla (`<secret-store-reference>`) birebir yazılır, repo compose'unun
varsayılanları uygulanmaz. Keycloak'ın olay ağına (`<events-network>`) da
üye olması gerekir (ADR-0061, Dokploy Networks alanı).

## TLS (3.5.0)

RabbitMQ bağlantıları TLS'le şifrelenir (ADR-0071 TLS eki). `KK_TO_RMQ_USE_TLS=true`
iken sağlayıcı:

- broker'ın zincirini `KK_TO_RMQ_CA_CERT_FILE`'daki CA'ya (PEM; bellekte parolasız
  güven deposu) göre doğrular; dosya boşsa eski JKS `KK_TO_RMQ_TRUST_STORE`'a,
  o da boşsa JVM'in varsayılan deposuna;
- sunucu adını **her zaman** doğrular: `KK_TO_RMQ_URL` sertifikanın SAN'ında
  olmalı (RabbitMQ Java istemcisinde ad doğrulaması ayrı bir anahtardır);
  sertifikada olmayan ad ya da IP ile bağlantı kurulmaz;
- port ayarlanmamışsa 5671'e bağlanır; yalnız TLS 1.3 ve 1.2 sunar (kodda sabit,
  JVM'in izin verdiği eski sürümler sunulmaz; broker'ın `ssl_options.versions`'ı da
  bu ikisidir);
- istemci sertifikası istemez (broker'da yok); `KK_TO_RMQ_KEY_STORE` (PKCS12) yine
  desteklenir.

Açılışta INFO satırı yazar: `keycloak-to-rabbitmq connects to <ad>:<port> with
TLS (TLSv1.3, TLSv1.2), verifying the server name <ad> and its chain against CA
file <yol>` (TLS kapalıyken `connects to <ad>:<port> without TLS`).

**Bozuk ayar Keycloak'ı açmaz; ulaşılamayan broker açar.** Ayar hatası her
açılışta aynıdır (deterministik): Keycloak onunla açılırsa bütün olaylar sessizce
düşerdi; açılmazsa yayın sihirbazı deploy anında yakalar ve geri alır. Bu yüzden
şunlar açılışı durdurur: CA dosyası yok, okunamıyor, sertifikasız ya da bozuk;
güven/anahtar deposu açılmıyor (`ERROR … the TLS settings are invalid (<neden>);
Keycloak does not start until they are fixed`, sırsız); `KK_TO_RMQ_USE_TLS`
`true`/`false` dışında; TLS açıkken port `5672`; port sayı değil ya da 1–65535
dışında. Broker'a ulaşılamaması (kapalı, ağ, süresi dolmuş ya da adı tutmayan
sertifika) ise açılışı durdurmaz, girişi bekletmez: sağlayıcı açılışta arka planda
bir kez bağlanmayı dener ve sonucu yazar, olaylar `no_connection` nedeniyle düşüp
sayılır ve core'un 5 dakikalık eşitlemesi açığı kapatır (ADR-0071 sapma 4).

Açılış denemesinin ve sonraki bağlantıların satırları (sihirbaz ve bekçi bunları
arar):

- `INFO  keycloak-to-rabbitmq connected to the broker at start-up` (sonraki
  bağlantılarda `at start-up` olmadan);
- `WARN  keycloak-to-rabbitmq could not connect to the broker at start-up: <neden
  zinciri>; authentication remains available, events are dropped (no_connection)
  until it connects, the next attempt with the next event and not before 5 s`.
  Neden zinciri kısadır: dıştan içe `Tür: ileti`, aynı ileti bir kez, kök neden her
  zaman (ör. `SSLHandshakeException: PKIX path validation failed: … <-
  CertificateExpiredException: NotAfter: …`, `SSLHandshakeException: No subject
  alternative DNS name matching <ad> found. <- CertificateException`,
  `ConnectException: Connection refused`).

Metriklerde `keycloak_to_rabbitmq_connected` ve
`keycloak_to_rabbitmq_connect_failures_total` (yukarıda). Olay sözleşmesi
(`asyncapi.json`) değişmez.

Entegrasyon testi broker'ı 5671'de TLS'le (atılabilir CA, SAN `rabbitmq`) ve
5672'de düz açar; Keycloak TLS'le bağlanır ve sözleşme aşaması broker'daki
bağlantının `ssl=true` olduğunu denetler. Düz yol `tests/sign-up-by-email-code.sh`'te
sınanır.

## Realm'de açma: `KEYCLOAK_RABBITMQ_EVENTS`

Dinleyici realm'in `eventsListeners` alanında olmadan hiçbir şey yayımlamaz.
Alanı reconciler (`config/reconcile-account-center.sh`, tam koşu) yönetir; elle
açılan dinleyici sürüklenir.

| Değer | Ne yapar |
| --- | --- |
| `keep` (varsayılan) | Yalnız raporlar: `realm event listener keycloak-to-rabbitmq: unchanged (on\|off; KEYCLOAK_RABBITMQ_EVENTS=on or off changes it)` |
| `on` | `keycloak-to-rabbitmq`'yu listeye ekler, öteki dinleyicilere (`jboss-logging`) dokunmaz |
| `off` | Yalnız `keycloak-to-rabbitmq`'yu çıkarır (geri alma) |

- Yazım yalnız alan değişecekse, tek realm PUT'uyla olur (manage-realm yeter).
- **Sandbox realm'i hiçbir broker'a bağlanmaz** (Yusuf, 2026-10-21; SPEC §5):
  `KEYCLOAK_REALM=e-skylab-sandbox` ile `on` girişten önce reddedilir (çıkış 2,
  hiçbir şey okunmaz ya da yazılmaz). Sağlayıcının ayarı örnek başınadır ve tek
  Keycloak iki realm'i taşır; sandbox'ta açılan dinleyici olayları production
  broker'ına gönderirdi.
- Varsayılan `keep` olduğu için bu sürümün yayını production'da hiçbir şeyi
  açmaz; production realm'inde bugün yalnız `jboss-logging` var (R02).

## Açılış sırası (R15)

1. Production broker ve `keycloak_a`/`keycloak_b` kullanıcıları hazır (R04, R05);
   `keycloak.events` exchange'i ve `core.keycloak` bağları topolojide.
2. Keycloak env sekmesine yukarıdaki `KK_TO_RMQ_*` referansları
   (`KK_TO_RMQ_ADMIN_RESOURCES=USER`; `USER,GROUP` yalnız bilet 07'de), Keycloak
   olay ağında (`<events-network>`), bu imaj (3.3.0 ya da sonrası) yayında. Keycloak
   sürümü Touch ID kapısından geçer.
3. Reconciler `e-skylab` realm'i için bir kez, koşu başına
   `-e KEYCLOAK_RABBITMQ_EVENTS=on` ile koşar; dinleyici yalnız orada açılır.
   Değer Keycloak'ın kalıcı ortamına **yazılmaz**: production'da reconciler
   Keycloak konteynerinde `docker exec -e KEYCLOAK_REALM=…` ile koşar, kalıcı
   `on` sandbox koşusuna (`KEYCLOAK_REALM=e-skylab-sandbox`) da geçer ve onu her
   seferinde çıkış 2 ile durdurur. Kalıcılık gerekmez: sonraki `keep` koşuları
   girdiyi kaldırmaz, yalnız raporlar.
4. Duman testi: bir profil güncellemesi `core.keycloak` kuyruğuna bir mesaj
   düşürür, `unrouted` boş kalır.

**Geri alma:** reconciler `KEYCLOAK_RABBITMQ_EVENTS=off` ile koşar (dinleyici
kalkar, olay çıkmaz). `KK_TO_RMQ_*` değerleri kalabilir: dinleyici yokken olay
yayımlanmaz; 3.5.0'dan beri sağlayıcı açılışta bağlantıyı yine açar (boşta,
yalnız kalp atışı).

## Testler

- `rabbitmq-provider` birim testleri (imaj derlemesinde koşar): CloudEvents
  başlıkları ve `asyncapi.json`'daki her örneğin birebir üretilmesi
  (`AsyncApiContractTest`, örnekler bütün kataloğu kapsar), katalog,
  daraltma, boş liste, hata olayları, gövdenin alanları, `message-id`, admin
  temsilinin ve yazarının gitmemesi, geri alınan işlemde yayın olmaması;
  `GROUP DELETE` yayımlanır, `GROUP` `CREATE`/`UPDATE`/`ACTION` yayımlanmaz,
  `KK_TO_RMQ_ADMIN_RESOURCES=USER` grup silmeyi kapatır; `GROUP_MEMBERSHIP`
  `CREATE` ve `DELETE` yayımlanır (yalnız `users/<id>/groups/<id>`, grubun adı
  ve yolu yok), öteki işlemleri ve hatalısı yayımlanmaz, `USER,GROUP` listesi
  üyeliği kapatır;
  yayıncı: takılmış broker'a teklif beklemez ve dolu kuyruk düşürür, ulaşılamayan
  broker yeniden deneme aralığından önce denenmez, bloklu broker'a yayın yok,
  başarısız yayın kanalı yeniler, alarm sürerken kopan bağlantının yerine yenisi
  açılır, kapanış kuyruğu boşaltır, takılmış broker'da uzun beklemez ve
  kapanıştan sonra açılan bağlantıyı hemen kapatır; her düşüş nedeniyle sayılır.
  TLS (`RabbitMqTlsTest`, JVM içinde, ağ ve Docker yok): iki sertifikalı PEM iki
  kök verir; doğru adla el sıkışma geçer ve AMQP başlığı TLS'ten akar, SAN'da
  olmayan adla ad doğrulaması, başka CA'yla zincir, süresi dolmuş sertifika
  düşer ve nedenleri WARN satırına girer; yalnız TLS 1.3 ve 1.2 sunulur (ad
  doğrulaması korunur), 1.2'lik sunucuyla 1.2 anlaşılır; boş, metin, bozuk,
  eksik CA dosyası ve dizin, bilinmeyen `use_tls` ve TLS'te 5672 Keycloak'ın
  `init`'ini durdurur; ulaşılamayan broker durdurmaz ve beklemez.
  Ayarlar (`RabbitMqConfigTest`): TLS'te varsayılan port 5671, TLS'siz 5672,
  ayarlanan port korunur, TLS'te 5672 ve `true`/`false` dışı `use_tls` reddedilir.
  Yayıncı: açılış denemesi ilk olaydan önce bağlanır, ulaşamazsa olay düşmeden
  sayılır; neden zinciri kısa ve tekrarsız.
  Metrikler (`RabbitMqMetricsTest`): her neden, bağlantı göstergesi ve
  bağlantı hatası sayacı açılışta 0'la Prometheus çıktısında, başarısız açılış
  denemesi olay düşmeden sayılır, düşüş nedeninin sayacını artırır, çıktıda routing key, realm ya da
  kişi yok, kapanışta sayaçlar kayıttan çıkar.
- `tests/run-integration.sh` RabbitMQ sözleşmesi (her grup): realm güncellemesi
  yayımlanmaz, Admin API'siyle açılan kullanıcı tek bir `USER CREATE` mesajı
  olarak gelir; gövde yalnız kimlik, `message-id` olay deposundaki kimlik,
  `cloudEvents_*` başlıkları (ikili kip),
  adres/ad/IP yok; alt grup açılıp adı değiştirilince kuyruk boş kalır, realm'in
  admin olay kaydı kapalıyken silinen alt grup tek bir `GROUP.DELETE`
  (`resourcePath` = `groups/<silinen id>`) olarak gelir; kullanıcı gruba
  eklenince tek bir `GROUP_MEMBERSHIP.CREATE`, çıkarılınca tek bir
  `GROUP_MEMBERSHIP.DELETE` gelir (`resourcePath` ve `cloudEvents_subject` =
  `users/<id>/groups/<id>`, `message-id` olay deposundaki kimlik, grubun ve
  kullanıcının adı yok); kanal sızıntısı yok.
- `tests/sign-up-by-email-code.sh`: e-posta koduyla kayıt (ADR-0063) tek bir
  `REGISTER` mesajı üretir (`KK.EVENT.CLIENT.e-skylab.SUCCESS.<istemci>.REGISTER`,
  `message-id` = depolanan `REGISTER` olayının kimliği); kayıttan sonraki
  `LOGIN`'ler broker'a gitmez; hiçbir mesajda adres, kullanıcı adı, ad ya da
  istemci IP'si yok.
- `tests/event-retention.sh`: reconciler `off` dinleyiciyi kaldırır, `on`
  geri koyar, `keep` yalnız raporlar; sandbox realm'inde `on` ve geçersiz değer
  reddedilir.
