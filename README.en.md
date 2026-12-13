# Cosmos Music Player (DSP Edition)

[Русский](README.md) | **English**

A lightweight native iOS audio player based on [clquwu/Cosmos-Music-Player](https://github.com/clquwu/Cosmos-Music-Player), tailored for sideloading via **GBox** (without a paid Apple Developer account) and enhanced with a real-time native DSP audio pipeline.

## Key Features

### Native DSP Pipeline & AUv3

Audio is routed through a custom real-time processing chain:

```text
PlayerNode -> AVAudioUnitVarispeed -> AUv3 RoughRider3 -> EQ -> Peak Limiter (-0.5 dB) -> Output
```

- **Clean Varispeed Resampling (`AVAudioUnitVarispeed`):** synchronous speed and pitch adjustment (Rate / Vinyl style) from `0.50x` to `2.00x` with a `0.01x` step and fine-tune `-0.01` / `+0.01` buttons. Automatically engages **Zero-CPU Bypass** at `1.00x`.
- **AUv3 Plugin Hosting (`Audio Damage RoughRider3`):**
  - Full-screen **Landscape** support for the native AUv3 plugin interface.
  - Post-gain **Output Level** control (`-18 dB` to `+12 dB`) and **Bypass** toggle.
- **Anti-Clip Peak Limiter (`-0.5 dB`):** toggleable output peak limiter to prevent digital clipping.

### Local Library & Lyrics

- **Supported Formats:** FLAC, MP3, WAV, M4A, AAC, Opus, Ogg Vorbis, DSD (DSF/DFF).
- **Sideload-Friendly Library Import:** one-tap shortcut to the app's folder (`On My iPhone → CosmosDSP`) in the Files app, automatic library scanning on foreground return, and direct import via the iOS Share Sheet (**Share → CosmosDSP**).
- **`.lrc` Lyrics Editor & Importer:** edit lyrics in-app, import `.lrc` files, and insert `[mm:ss.xx]` timestamps on the fly during playback.
- **Track Number Sorting:** sort tracks by disc & track number (**Track Number**), date added, title, artist, or file size.

### Battery & Memory Optimizations

- Removed/disabled unused extensions and background services (`SiriIntentsExtension`, `PlayerWidget`, `Share`, `CarPlay`, `iCloud`, `App Groups`).
- **Adaptive Audio Buffer:** `23 ms` in the foreground for low-latency DSP controls and `50 ms` in the background to minimize CPU wakeups.
- Suspends high-frequency UI timers on screen lock and optimizes artwork memory usage.

## Installation (GBox / AltStore / SideStore)

1. Open the **Actions** tab and download the latest `CosmosDSP-v1.<run_number>.ipa` artifact from the **Build IPA** workflow.
2. Import the `.ipa` into GBox (or your preferred sideloading tool).
3. *(Optional)* Change the Bundle ID (e.g., `dev.shelt33r.Cosmos-DSP`) and App Name to `Cosmos DSP` if you want to keep the App Store version installed alongside it.
4. Install the free **Audio Damage RoughRider3** app from the App Store to enable the AUv3 compressor.

## Building via GitHub Actions

1. Go to **Actions -> Build IPA**.
2. Click **Run workflow**.
3. Download the compiled `.ipa` from the **Artifacts** section once the build finishes.

## Credits

- Upstream project: [clquwu/Cosmos-Music-Player](https://github.com/clquwu/Cosmos-Music-Player) ([App Store](https://apps.apple.com/app/id6751984723))
- AUv3 Compressor: [Audio Damage RoughRider3](https://www.audiodamage.com/)
