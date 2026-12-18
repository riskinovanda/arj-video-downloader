# ARJ Video Downloader (Flutter + Codemagic TestFlight)

Aplikasi browser in-app berbasis Flutter untuk mendeteksi dan mengunduh video streaming non-DRM (`.mp4`, `.webm`, dan HLS `.m3u8`), dibangun tanpa perlu install Xcode di MacBook menggunakan **Codemagic** dan diuji langsung di iPhone melalui **TestFlight**.

## Fitur MVP (v0.1.0)
- **In-App Browser (`flutter_inappwebview`)** dengan ad-blocker dasar (`ContentBlocker`), navigasi, dan address/search bar.
- **Multi-Layer JS Media Sniffer** (injeksi `AT_DOCUMENT_START`, mendukung `iframe`):
  1. Hook `window.fetch`
  2. Hook `XMLHttpRequest`
  3. `PerformanceObserver` (`resource`)
  4. DOM `<video>` / `<source>` + `MutationObserver` + event `play`
- **HLS Parser (`.m3u8`)** dengan pemilihan kualitas (Master Playlist) dan deteksi DRM otomatis.
- **Download Manager** untuk video progresif (`.mp4`/`.webm`) dan segmen HLS dengan sinkronisasi `Cookie`, `Referer`, dan `User-Agent`.
- **Offline Library & Built-in Video Player** + fitur **Simpan / Bagikan** ke Files/Photos.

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
1. Push folder `arj_video_downloader` ini ke repository GitHub (boleh Private).
2. Login ke [codemagic.io](https://codemagic.io) dengan GitHub, lalu tambahkan repository tersebut.
3. Di Codemagic, buka **Teams / User Settings** $\rightarrow$ **Integrations** $\rightarrow$ **Developer Portal** $\rightarrow$ **Connect**:
   - Beri nama integrasi persis: `arj_app_store_connect`
   - Masukkan **Issuer ID**, **Key ID**, dan upload file `.p8`.
4. Kembali ke halaman aplikasi di Codemagic $\rightarrow$ pilih workflow **ARJ Video Downloader (iOS TestFlight)** $\rightarrow$ klik **Start new build**.

### 4. Install di iPhone via TestFlight
1. Setelah build Codemagic selesai (hijau), buka **App Store Connect** $\rightarrow$ **TestFlight**.
2. Buat grup **Internal Testing** dan tambahkan Apple ID-mu sendiri.
3. Buka aplikasi **TestFlight** di iPhone $\rightarrow$ **Install** `ARJ Video Downloader`.
