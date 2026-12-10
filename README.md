# Muse

<img src="./Docs/Muse-icon.png" width="96" height="96" alt="Muse 应用图标">

Muse 是面向 Apple Silicon Mac 的音乐播放器，需要 macOS 27 或更新版本。可播放本地或 NAS 上的 FLAC、MP3、WAV、AIFF、M4A（AAC / ALAC）、DSF、DFF 和 SACD ISO。解码器随应用提供，扫描和播放不会修改源文件。

## 开始播放

添加音乐文件夹后，按专辑、艺术家或文件夹浏览曲库。点击专辑封面中央的 ▶ 可直接播放整张专辑。文件夹内容变化后，Muse 会自动更新曲库。

右键曲目可加入收藏或歌单，歌单支持 M3U / M3U8 导入和 M3U8 导出。将同名的 `.lrc` 文件放在歌曲旁即可显示同步歌词。

## 音频输出

在输出设置的「信号路径」中可查看实际设备和播放模式。本地 PCM 默认优先独占内置扬声器、3.5 mm 耳机孔或 USB DAC；蓝牙使用共享输出。点击播放栏的闭锁可暂停并释放设备，保留队列和进度。

- **音量接管**：耳机和内置扬声器可分别开启。接管耳机孔时，滑杆前半段用于调节 0–1% 的设备音量，在此范围内可用音量键按 0.01 个百分点微调。Muse 按耳机孔而非耳机型号记忆音量，正常释放后恢复系统设置；无法按接管音量播放时会停止，不自动改用共享音量。**开启内置扬声器接管前，请先调低播放器音量**：独占时扬声器会解除静音，设备音量会设为 100%。
- **耳机 EQ 与 ReplayGain**：可在「EQ」菜单选择预设、查找 [AutoEq](https://autoeq.app/) 参数或导入本地预设。在输出设置中可按曲目或专辑启用 ReplayGain，使用文件已有的响度标签。
- **DSD 与原样输出**：支持 DSD 转 PCM。兼容的 USB DAC 也可使用 DoP 或严格 FLAC 整数输出；这两种模式绕过软件音量、EQ 和 ReplayGain。

## 局域网播放

**两台 Mac 之间**：在「网络配对」中，将存放音乐的 Mac 设为「服务器」，播放端设为「客户端」。在客户端选择服务器，并在服务器上点「允许并记住」，即可浏览远端曲库并点播，无需挂载共享文件夹。

**UPnP / DLNA 播放器**：在「网络配对」中开启「共享当前曲库并控制网络播放器」，再从曲目菜单选择「在网络设备上播放」。**仅在可信局域网开启**：UPnP 不使用 Muse 配对或加密，同一子网中的设备可浏览和下载共享音乐。支持的格式取决于接收设备，Muse 不做实时转码。

## 开发

需要 Xcode 27 或更新版本及 macOS 27 SDK。打开 [Muse.xcodeproj](./Muse.xcodeproj)，选择 `Muse` scheme。首次构建前，在 `Config/Signing.local.xcconfig` 中设置 `DEVELOPMENT_TEAM = 你的团队标识`。

```sh
xcodebuild -project Muse.xcodeproj -scheme Muse -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/Xcode \
  CONFIGURATION_BUILD_DIR="$PWD/build/Release" build
xcodebuild -project Muse.xcodeproj -scheme Muse -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath .build/Xcode -parallel-testing-enabled NO test
```

新增源文件或修改 [project.yml](./project.yml) 后，运行 `xcodegen generate`。如需重建内置解码器，运行 `bash Scripts/build-decoder.sh`。分发前请查阅[第三方许可证](./Licenses/)和 [SACD/DST 发行条件](./Licenses/SACD-README.txt)。
