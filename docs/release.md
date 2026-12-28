# Sürümleme ve yayın

README'nin ayrıntı belgelerinden biri; özet ve belge listesi: [README](../README.md).

`main` geliştirme ve entegrasyon dalıdır. Canlı adayları yalnız `production`
dalından çıkar. `production` dalına gönderilen her commit tam doğrulamadan sonra
`production` ve değişmez `sha-<commit>` imaj etiketlerini üretir.

`vX.Y.Z` etiketi yalnız güncel `production` commit'ini gösteriyorsa ve etiket
sürümü Dockerfile içindeki Keycloak sürümüyle eşleşiyorsa kabul edilir. Bu etiket
aynı test edilmiş imajı `X.Y.Z` ve `latest` adlarıyla da yayınlar. Böylece dal
tabanlı canlı dağıtım korunurken kesin geri dönüş noktaları kaybolmaz.

Derleme ve paketleme işleri (`keycloak-build`, `keycloak-package`) registry yazma
yetkisi almaz. İmajı yeniden derlemez ve test etmez: aynı ağacın yeşil tam CI
koşusundaki test edilmiş adayı alır, fiziksel WebAuthn kapısını doğrular ve imaj
kimliği, commit SHA'sı, tema JAR'ı ile checksum'ları üç günlük kısa ömürlü artefakta
koyar ([ayrıntı](development-and-ci.md)). Yalnız ona bağlı yayın işi
`packages: write` yetkisi alır; aktarılan aynı imajı yayın türüne göre
`sha-<commit>`, `production`, `X.Y.Z` ve `latest` etiketleriyle GHCR'a gönderir.
`main` adlı imaj etiketi yayınlanmaz. (GHCR'de görünen `main`, `latest` ve `26.7.4`
etiketleri 2026-09-20'deki eski bir yayından kalmadır; güncel imaj `production`'dır.)

`production` imajı başarıyla yayımlandıktan sonra iş akışı
`DOKPLOY_DEPLOY_HOOK` GitHub secret'ını çağırır. Secret eksikse veya Dokploy
2xx dışında yanıt verirse yayın işi bunu sessizce geçmez. Webhook adresini
sohbete ya da diske yazmadan kurmak veya döndürmek için:

```bash
./scripts/setup-production-webhook.sh
```

Sihirbaz adresi yalnız terminalde gizli olarak alır, hedefi onaylatır ve
`skylab-kulubu/e-skylab-keycloak` deposunun GitHub Actions secret'ına kaydeder.
Webhook'u kurulum sırasında çağırmaz; ilk çağrı sonraki `production` yayınında
yapılır.

Küçük sürüm yükseltmesinde (26.8 → 26.9) ve önbellek seçeneği değişince eski Keycloak önce durur;
kural ve tablo: [cluster-and-health.md](cluster-and-health.md#hangi-değişiklikte-önce-durdurulur).

Üretim kurulumu değişebilir etiketle değil, iş akışının kaydettiği değişmez
manifest digest'iyle yapılır. Ayrıntılı geçiş ve geri dönüş adımları
[`docs/keycloak-26.7.4-upgrade-runbook.md`](keycloak-26.7.4-upgrade-runbook.md)
belgesindedir.
