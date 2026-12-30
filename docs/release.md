# Sürümleme ve yayın

README'nin ayrıntı belgelerinden biri; özet ve belge listesi: [README](../README.md).

`main` geliştirme ve entegrasyon dalıdır. Canlı adayları yalnız `production`
dalından çıkar. `production` dalına gönderilen her commit tam doğrulamadan sonra
`production` ve değişmez `sha-<commit>` imaj etiketlerini üretir.

Yayın iş akışı (`release.yml`) yalnız `production` dalında koşar; git etiketiyle koşmaz.
`vX.Y.Z` adlı bir GitHub Release yayımlanınca `surum.yml` o commit'in var olan imajına
`vX.Y.Z` etiketini ekler; `vX.Y`, `vX` ve `latest` yalnız kendi
dizisinin en yeni kararlı sürümüne eklenir. Yeniden derlemez. Bu sürüm deponun
kendi sürümüdür, Keycloak'ınki değildir. Kesin geri dönüş noktası bu etiketler ve
`sha-<commit>`'tir.

Derleme ve paketleme işleri (`keycloak-build`, `keycloak-package`) registry yazma
yetkisi almaz. İmajı yeniden derlemez ve test etmez: aynı ağacın yeşil tam CI
koşusundaki test edilmiş adayı alır, fiziksel WebAuthn kapısını doğrular ve imaj
kimliği, commit SHA'sı, tema JAR'ı ile checksum'ları üç günlük kısa ömürlü artefakta
koyar ([ayrıntı](development-and-ci.md)). Yalnız ona bağlı yayın işi
`packages: write` yetkisi alır; aktarılan aynı imajı `sha-<commit>` ve `production`
etiketleriyle GHCR'a gönderir. `main` adlı imaj etiketi yayınlanmaz.

Production dağıtımını yayın betiği, iş akışının yayımladığı digest'le yapar; iş akışı dağıtım
yapmaz.

Küçük sürüm yükseltmesinde (26.8 → 26.9) ve önbellek seçeneği değişince eski Keycloak önce durur;
kural ve tablo: [cluster-and-health.md](cluster-and-health.md#hangi-değişiklikte-önce-durdurulur).

Üretim kurulumu değişebilir etiketle değil, iş akışının kaydettiği değişmez
manifest digest'iyle yapılır. Ayrıntılı geçiş ve geri dönüş adımları
[`docs/keycloak-26.8-upgrade.md`](keycloak-26.8-upgrade.md) belgesindedir.
