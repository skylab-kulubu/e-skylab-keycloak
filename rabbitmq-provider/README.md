# RabbitMQ olay sağlayıcısı (`keycloak-to-rabbitmq`)

Keycloak'ın kullanıcı ve yönetici olaylarından **yalnız olay kataloğundakileri**, **yalnız
kimliklerle** RabbitMQ'ya yayımlayan olay dinleyicisi. İmajda
`/opt/keycloak/providers/keycloak-to-rabbit-3.8.0.jar` olarak bulunur; realm'de dinleyici adı
`keycloak-to-rabbitmq`'dur. Tüketici core'dur: olayı eşitlemeyi hızlandıran bir uyarı olarak
kullanır, verinin kendisini Keycloak'tan okur. Giriş bilgisi olayları (3.7.0) ve giriş hesabı olayları
(3.8.0) kişiye "parolan değişti" gibi bir bildirim gitsin diyedir.

| | |
| --- | --- |
| Maven koordinatı | `com.skylab.keycloak:keycloak-to-rabbit:3.8.0` |
| Java / Keycloak | 21 / 26.8.3 |
| Köken | [`aznamier/keycloak-event-listener-rabbitmq`](https://github.com/aznamier/keycloak-event-listener-rabbitmq) çatalı, Apache-2.0 ([`LICENSE`](LICENSE), değişiklikler: [`NOTICE.md`](NOTICE.md)) |
| Sözleşme | [`asyncapi.json`](asyncapi.json) (AsyncAPI 3.0.0) |
| Ayrıntılı belge | [`docs/keycloak-events-to-rabbitmq.md`](../docs/keycloak-events-to-rabbitmq.md) |

## Ne yayımlar

| Kanal (`asyncapi.json`) | Routing key |
| --- | --- |
| `userEvents` | `KK.EVENT.CLIENT.{realm}.SUCCESS.{clientId}.{eventType}` (`REGISTER`, `UPDATE_EMAIL`, `UPDATE_PROFILE`, `DELETE_ACCOUNT`, `UPDATE_CREDENTIAL`, `REMOVE_CREDENTIAL`, `FEDERATED_IDENTITY_LINK`, `REMOVE_FEDERATED_IDENTITY`) |
| `adminUserEvents` | `KK.EVENT.ADMIN.{realm}.SUCCESS.USER.{operation}` (`CREATE`, `UPDATE`, `DELETE`) |
| `adminGroupDelete` | `KK.EVENT.ADMIN.{realm}.SUCCESS.GROUP.DELETE` |
| `adminGroupMembership` | `KK.EVENT.ADMIN.{realm}.SUCCESS.GROUP_MEMBERSHIP.{operation}` (`CREATE`, `DELETE`) |

- Her mesaj CloudEvents 1.0 olayıdır (AMQP bağlamasının ikili kipi): gövde olayın verisidir,
  öznitelikler `cloudEvents_*` başlıklarıdır.
- Gövdede IP adresi, oturum, olay ayrıntısı ve yönetici gösterimi yoktur; yalnız kimlikler, giriş
  bilgisi olaylarında bir de türü (`credentialType`: `password`, `otp`, `webauthn-passwordless`,
  `webauthn`, `other`).
- Giden kutusu (3.6.0): olay, onu doğuran Keycloak işleminde `SKY_EVENT_OUTBOX` tablosuna yazılır
  (sağlayıcının Liquibase değişiklik seti, Keycloak açılışta uygular); işlem geri alınırsa olay da
  gider. Yazım başarısızsa değişiklik geri alınır ve istek sunucu hatasıyla (5xx) biter (3.6.1).
  Arka plandaki aktarıcı satırları publisher confirms ve `mandatory` ile yayımlar, broker
  onaylayınca siler; onaylanmayan satır 1 sn'den 5 dk'ya katlanarak yeniden denenir, broker kapalı
  ya da engelliyken bekler. Keycloak isteği broker'ı beklemez. Aktarıcı hiçbir satırdan vazgeçmez:
  onaylanmayan satır kalır, en eski bekleyenin yaşı alarm verir. Metrikler `skylab_outbox_*`
  ailesindedir (`outbox="sky_event_outbox"`, yönetim arayüzünde `/metrics`).

## Ayarlar

`KK_TO_RMQ_URL` (yalnız ana makine adı), `KK_TO_RMQ_PORT`, `KK_TO_RMQ_USERNAME`,
`KK_TO_RMQ_PASSWORD`, `KK_TO_RMQ_VHOST`, `KK_TO_RMQ_EXCHANGE`, `KK_TO_RMQ_USE_TLS`,
`KK_TO_RMQ_CA_CERT_FILE` ve TLS deposu değişkenleri; katalogu daraltan `KK_TO_RMQ_EVENT_TYPES` ve
`KK_TO_RMQ_ADMIN_RESOURCES`.

TLS (3.5.0): `KK_TO_RMQ_USE_TLS` yalnız `true` ya da `false` alır. `true` iken port ayarlanmamışsa
5671'dir; `5672` Keycloak'ı açmaz. Broker'ın zinciri `KK_TO_RMQ_CA_CERT_FILE`'daki CA'ya (bir ya da
daha çok sertifikalı PEM) göre doğrulanır; dosya boşsa `KK_TO_RMQ_TRUST_STORE` (JKS), o da boşsa
JVM'in varsayılan deposu kullanılır. Sunucu adı her zaman doğrulanır: `KK_TO_RMQ_URL` sertifikanın
SAN'ında olmalıdır. Yalnız TLS 1.3 ve 1.2 sunulur. Bozuk TLS ayarı (okunamayan CA dosyası, açılmayan
depo, geçersiz port) Keycloak'ı açmaz; ulaşılamayan broker açar, olaylar giden kutusunda bekler.
Varsayılanlar ve anlamları: [ayarlar tablosu](../docs/keycloak-events-to-rabbitmq.md#ayarlar-kk_to_rmq_).
Realm'de açıp kapatmayı uzlaştırıcı yapar (`KEYCLOAK_RABBITMQ_EVENTS=on|off|keep`).

## Derleme ve test

İmaj derlemesi modülü de derler ve test eder (`Dockerfile`'ın `providers` aşaması). Yalnız JAR
için depo kökünden:

```bash
mvn -B -f rabbitmq-provider/pom.xml verify
```

`AsyncApiContractTest` `asyncapi.json`'daki her örneği sağlayıcıdan ve giden kutusu satırından
geçirir; gerçek Keycloak ve RabbitMQ'ya karşı sözleşme `tests/run-integration.sh` içindedir,
AsyncAPI belgesinin doğrulaması `tests/check-asyncapi.sh`'tadır. Giden kutusunun SQL'i, Liquibase
değişiklik seti ve aktarıcı gerçek PostgreSQL ve RabbitMQ'ya karşı `OutboxPostgresBrokerTest`'tedir;
ikisi verilince koşar (sınıfın açıklamasındaki ortam değişkenleri), imaj derlemesinde atlanır.
