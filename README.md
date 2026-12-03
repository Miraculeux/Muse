# Muse

<img src="./Docs/Muse-icon.png" width="96" height="96" alt="Muse 应用图标">

Muse 是面向 Apple Silicon Mac 的本地音乐播放器，支持 macOS 14 及以上版本。支持 FLAC、MP3、DSF、DFF 和 SACD ISO，按专辑、艺术家或文件夹组织曲库，不修改源文件。解码工具随应用提供，无需另装。

播放器支持 macOS 媒体键。除常规 PCM 播放外，Muse 还支持 DSD 转 PCM，以及在兼容 USB DAC 上进行 DoP 和 FLAC 原样输出。

Muse 启动时会主动查询局域网中的 RAAT 端点，并持续监听 SOOD 设备消息；目前仅支持发现，不支持 RAAT 网络播放。

两台 Mac 上的 Muse 可通过 Bonjour 配对。远端资料库按设备名称或自定义名称显示专辑墙和艺术家，元数据与封面缩略图缓存在本机，音频只在点播时传输。网络 DSD 默认仅通过接收端已确认能力的 USB DAC 独占 DoP 播放，支持立体声 DSF、未压缩 DFF 和 SACD ISO 立体声曲目。接收端也可开启「优先 DoP，允许转 PCM」：当 DoP 无法启动且双方均支持转换时，源 Mac 解码为 88.2 kHz 双声道 PCM，送到接收端所选输出；已开始的 DoP 播放不会在故障后自动外放。

首次连接新版 Muse 时可选择「允许并记住」。双方开启发现即可自动重连；网络配对面板可选「启动 Muse 时自动开启发现」，默认关闭。设备身份通过密钥验证，不依赖名称或 IP。旧版仍需逐次确认，已配对设备可在配对面板中移除。

## 开发

工程：[Muse.xcodeproj](./Muse.xcodeproj)（scheme：`Muse`）。新增源文件或修改 [project.yml](./project.yml) 后，运行 `xcodegen generate` 重新生成工程。

```sh
xcodebuild -project Muse.xcodeproj -scheme Muse -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/Xcode \
  CONFIGURATION_BUILD_DIR="$PWD/build/Release" build
xcodebuild -project Muse.xcodeproj -scheme Muse -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath .build/Xcode -parallel-testing-enabled NO test
```

当前构建为本地签名，未经 Apple 公证。分发前请查阅[第三方许可证](./Licenses/)及 [SACD/DST 的发行条件](./Licenses/SACD-README.txt)。
