# ARJ Video Downloader (Flutter + Codemagic TestFlight)

Aplikasi browser in-app berbasis Flutter untuk mendeteksi dan mengunduh video streaming non-DRM (`.mp4`, `.webm`, HLS `.m3u8`, MPEG-DASH `.mpd`, termasuk URL tanpa ekstensi), dibangun tanpa perlu install Xcode di MacBook menggunakan **Codemagic** dan diuji langsung di iPhone melalui **TestFlight**.

## Fitur Lengkap (v0.2.0)
- **In-App Browser Multi-Tab (`flutter_inappwebview`)** dengan:
  - **Multi-Tab** (`IndexedStack` agar tab lain tetap aktif tanpa reload) + **Tab Switcher**
  - **Long-Press Link → Buka di Tab Baru** (aktif atau latar belakang), Simpan ke Bookmark, dan Salin Link
  - **Bookmark URL** persisten (ikon bintang di address bar + daftar bookmark lengkap)
  - **Riwayat URL (History)** persisten dengan pencarian, buka di tab baru, dan hapus riwayat
  - Ad-blocker (`ContentBlocker`), toggle **Mobile / Desktop User-Agent**, dukungan popup player (`onCreateWindow`), dan tombol **Scan Ulang**.
- **7-Layer Universal Non-DRM Media Sniffer** (injeksi `AT_DOCUMENT_START`, mendukung `iframe` & Shadow DOM):
  1. Hook `window.fetch` (URL, custom headers, `Content-Type`, `Content-Range`, dan *manifest body sniffing* `#EXTM3U` / `<MPD` untuk URL tanpa ekstensi)
  2. Hook `XMLHttpRequest` (`open`, `setRequestHeader`, `send`, dan *manifest sniffing*)
  3. Hook `HTMLMediaElement.prototype.src` & `setAttribute`
  4. `PerformanceObserver` + entri `performance.getEntriesByType('resource')`
  5. Deep DOM + Open Shadow DOM `<video>` / `<source>` + `MutationObserver` + event media
  6. Trigger manual `window.__arjRescanMedia()`
  7. Native WebView `onLoadResource` + **Dart HEAD/Range Magic-Bytes Prober** (`MediaProbeService`) & filter otomatis iklan/clip kecil
- **Full HLS (`.m3u8`) Engine:**
  - Pemilihan kualitas Master Playlist + dukungan **track audio terpisah** (`#EXT-X-MEDIA:TYPE=AUDIO`)
  - Dekripsi **AES-128** (`#EXT-X-KEY:METHOD=AES-128`) murni di Dart (termasuk key rotation & RFC 8216 IV)
  - Dukungan fMP4 (`#EXT-X-MAP`) dan `#EXT-X-BYTERANGE`
  - Deteksi DRM (`SAMPLE-AES` / FairPlay / Widevine)
- **Full MPEG-DASH (`.mpd`) Engine:**
  - Parser XML untuk `SegmentTemplate` + `SegmentTimeline`, `SegmentTemplate` durasi, `SegmentList`, dan single-file `BaseURL`
  - Pemilihan resolusi video + penggabungan otomatis dengan track audio terbaik
  - Deteksi DRM (`ContentProtection`)
- **Parallel Download Engine + FFmpeg MP4 Muxer:**
  - Unduh 6 segmen paralel + retry otomatis (3x) + *wakelock* agar layar tidak mati saat download panjang
  - Remux/mux otomatis tanpa *re-encoding* (`-c copy -movflags +faststart`) ke file **`.mp4` native iOS** via `ffmpeg_kit_flutter_new_min`
  - Tombol **Coba Lagi** jika unduhan gagal
- **Menu Video Privat (In-App Vault) & Built-in Video Player:**
  - Semua video hasil unduhan disimpan privat di `Application Support/ARJPrivateVault` dengan `UIFileSharingEnabled = false` (tersembunyi dari Apple Files dan Apple Photos)
  - Kontrol player lengkap: waktu, skip ±10 detik, mute, dan kecepatan putar (`0.75x` – `2.0x`)
  - Opsi manual (opsional) di menu video jika suatu saat ingin **Ekspor Salinan ke Photos** atau **Bagikan**, plus Ubah Nama dan Hapus.

---

## Panduan Setup Pertama Kali (Codemagic $\rightarrow$ TestFlight)

### 1. Siapkan App di Apple Developer & App Store Connect
1. Buka **Apple Developer Portal** $\rightarrow$ **Certificates, Identifiers & Profiles** $\rightarrow$ **Identifiers** $\rightarrow$ buat **App ID** baru dengan Bundle ID:
   ```
   com.arj.videodownloader
   ```
   *(Jika ingin pakai Bundle ID lain, cukup ubah di `codemagic.yaml`).*
2. Buka **App Store Connect** $\rightarrow$ **Apps** $\rightarrow$ **+** $\rightarrow$ **New App**:
   - Platform: **iOS**
   - Name: **ARJ Video Downloader**
   - Bundle ID: pilih `com.arj.videodownloader`
3. Masuk ke halaman **App Information** $\rightarrow$ catat angka **Apple ID** (misal `6741234567`).
4. Masukkan angka tersebut ke `APP_STORE_APPLE_ID` di file `codemagic.yaml`.

### 2. Buat App Store Connect API Key (untuk Codemagic)
1. Di **App Store Connect** $\rightarrow$ **Users and Access** $\rightarrow$ tab **Integrations** $\rightarrow$ **App Store Connect API**.
2. Klik **Generate API Key** (Role: **App Manager**).
3. Download file `.p8` dan catat **Issuer ID** serta **Key ID**.

### 3. Hubungkan ke Codemagic
1. Push repository `arj_video_downloader` ke GitHub (boleh Private).
2. Login ke [codemagic.io](https://codemagic.io) dengan GitHub, lalu tambahkan repository tersebut.
3. Di Codemagic, buka **Teams / User Settings** $\rightarrow$ **Integrations** $\rightarrow$ **Developer Portal** $\rightarrow$ **Connect**:
   - Beri nama integrasi persis: `arj_app_store_connect`
   - Masukkan **Issuer ID**, **Key ID**, dan upload file `.p8`.
4. Kembali ke halaman aplikasi di Codemagic $\rightarrow$ pilih workflow **ARJ Video Downloader (iOS TestFlight)** $\rightarrow$ klik **Start new build**.

### 4. Install di iPhone via TestFlight
1. Setelah build Codemagic selesai (hijau), buka **App Store Connect** $\rightarrow$ **TestFlight**.
2. Buat grup **Internal Testing** dan tambahkan Apple ID-mu sendiri.
3. Buka aplikasi **TestFlight** di iPhone $\rightarrow$ **Install** `ARJ Video Downloader`.
