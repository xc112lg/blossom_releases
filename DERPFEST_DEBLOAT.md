# DerpFest 17 debloat inventory

The December 17, 2026 Blossom build removed **31 app directories** with a combined original installed size of **1,457.90 MiB**. The build recipe applies these exclusions to DerpFest. [build19_a.sh](build19_a.sh)

The sizes come from the original build's installed-file manifests. Each row includes the APK or compressed APK payload and any accompanying installed files in that app directory. The first pass was checked against the archived OTA images. The final build log confirms that all 11 second-pass exclusions were absent. Earlier Blossom exclusions are recorded in the [device tree's debloater list](https://github.com/xc112lg/android_device_xiaomi_blossom-5/blob/920d6384b0647ea4dd3ee852efa3cc21bb729a8b/remove_packages/Android.bp).

## Google and Pixel apps

| App or build module | Partition | Installed size (MiB) |
|---|---|---:|
| Google Photos (`Photos`) | `product` | 179.71 |
| Google Messages (`PrebuiltBugle`) | `product` | 160.27 |
| `DevicePersonalizationAiAiPrebuiltPixel2025` | `product` | 114.31 |
| `PixelWallpapers2025` | `product` | 84.90 |
| Gboard (`LatinIMEGooglePrebuilt`) | `product` | 84.53 |
| Google Phone (`GoogleDialer`) | `product` | 83.13 |
| `PixelLiveWallpaperPrebuilt-26000013` | `product` | 62.27 |
| `MagicPortraitWallpapers` | `system_ext` | 54.09 |
| `DeviceIntelligenceNetworkPrebuiltAstrea` | `product` | 35.86 |
| Google Contacts (`GoogleContacts`) | `product` | 32.20 |
| `Chrome` | `product` | 25.36 |
| Files by Google (`FilesPrebuilt`) | `product` | 24.92 |
| Google Device Policy (`DevicePolicyPrebuilt-v10572820`) | `product` | 23.06 |
| Google Clock (`PrebuiltDeskClockGoogle_76042511`) | `product` | 17.58 |
| `WallpaperAIPrebuilt_10000372` | `product` | 16.88 |
| `WallpaperEmojiPrebuilt-foldable-wallpaper` | `product` | 10.42 |
| `WallpaperEffect` | `product` | 7.76 |
| `SoundPickerPrebuilt_33000242` | `product` | 6.87 |
| `EmergencyInfoGoogleNoUi` | `system_ext` | 3.60 |
| `PixelThemesStub2025` | `product` | 0.10 |
| **Total** | | **1,027.83** |

## DerpFest extras

| App or build module | Partition | Installed size (MiB) |
|---|---|---:|
| Fingerprint animations (`UdfpsAnimations`) | `system_ext` | 145.21 |
| `Accord` | `product` | 97.08 |
| `OmniStyle` | `system_ext` | 63.72 |
| DerpFest Words clock (`DerpFestClocks-Words`) | `system_ext` | 29.56 |
| `GameSpace` | `system_ext` | 27.07 |
| LMO lock-screen clocks (`LMOSystemUIClock`) | `system_ext` | 24.87 |
| `BatteryStatsViewer` | `system_ext` | 11.96 |
| Fingerprint icons (`UdfpsIcons`) | `system_ext` | 10.08 |
| `AxThemeStore` | `system_ext` | 8.90 |
| `DerpWalls` | `product` | 7.84 |
| `Changelog` | `product` | 3.79 |
| **Total** | | **430.07** |

## OTA partition allocation

| Build | Dynamic partitions (MiB) |
|---|---:|
| Original | 6,172.06 |
| After Google and Pixel cleanup | 5,004.10 |
| After DerpFest extras cleanup | 4,567.37 |
| Limit | 4,606.00 |
| **Space remaining** | **38.63** |

The partition change also reflects removed font packs, wallpaper media, speech and keyboard data, replacement apps, and filesystem overhead. The final build retained AOSP LatinIME, Fossify Gallery, AOSP Contacts, AOSP Dialer and Messaging, Google Play Services, Play Store, Google Services Framework, and WebView with Trichrome.
