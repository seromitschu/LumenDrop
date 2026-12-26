# LumenDrop

Apple ekosistemi (macOS, iPadOS ve iOS) için geliştirilen çok platformlu **LumenDrop** projesi. Bu depo, üç platform hedefini tek bir çatı altında toplar ve düzenli geliştirme akışı için yapılandırılmıştır.

![LumenDrop macOS Ekran Görüntüsü](Assets/macOS.png)

---

## Öne Çıkan Özellikler

* **Çok Platformlu Yapı:** macOS, iPadOS ve iOS için ayrı Xcode proje hedefleri tek bir Git deposunda yönetilir.
* **Temiz Depo Mimarisi:** `DerivedData`, `xcuserdata`, `*.xcuserstate` ve `.DS_Store` gibi geçici ve kullanıcıya özel dosyalar `.gitignore` ile hariç tutulur.
* **Modüler Klasör Düzeni:** Her platformun kaynak kodları ve `.xcodeproj` dosyaları kendi dizininde izole edilir.
* **Cihaz & Kamera Uyumluluğu:** Fiziksel iOS cihazlarda kamera ve önizleme katmanı testleri için yapılandırılmış çalışma akışı.

---

## Proje Yapısı

```text
LumenDrop/
├── Assets/
│   └── macOS.png
├── iOS/
│   ├── LumenDrop (iOS)/
│   └── LumenDrop (iOS).xcodeproj
├── iPadOS/
│   ├── LumenDrop (iPadOS)/
│   └── LumenDrop (iPadOS).xcodeproj
├── macOS/
│   ├── LumenDrop/
│   └── LumenDrop.xcodeproj
├── .gitignore
└── README.md
```

---

## Kurulum ve Çalıştırma

1. Depoyu bilgisayarına klonla:
   ```bash
   git clone [https://github.com/Seromitschu/LumenDrop.git](https://github.com/Seromitschu/LumenDrop.git)
   cd LumenDrop
   ```
2. Çalıştırmak istediğin platforma göre ilgili `.xcodeproj` dosyasını **Xcode** ile aç:
   * `iOS/LumenDrop (iOS).xcodeproj`
   * `iPadOS/LumenDrop (iPadOS).xcodeproj`
   * `macOS/LumenDrop.xcodeproj`
3. Xcode üzerinden bir simülatör veya fiziksel cihaz seçip **`⌘R`** ile derle ve çalıştır.

---

## Geliştirme Notları

* Fiziksel iPhone ile kamera testi yaparken, arka planda kamera veya bağlantı çakışması yaratabilecek **Device Hub** gibi yardımcı uygulamaların kapalı olduğundan emin ol.
* Yeni bir geliştirme yaptıktan sonra `xcuserdata` gibi yerel Xcode ayarlarının commit'e girmemesi için kök dizindeki `.gitignore` kurallarını koru.

---

## Lisans

Bu proje şu an özel geliştirme aşamasındadır.