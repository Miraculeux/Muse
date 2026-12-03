# Muse

<img src="./Docs/Muse-icon.png" width="96" height="96" alt="Muse 应用图标">

Muse 是面向 Apple Silicon Mac 的本地音乐播放器，支持 macOS 14 及以上版本。支持 FLAC、MP3、DSF、DFF 和 SACD ISO，按专辑、艺术家或文件夹组织曲库，不修改源文件。解码工具随应用提供，无需另装。

播放器支持 macOS 媒体键。除常规 PCM 播放外，Muse 还支持 DSD 转 PCM，以及在兼容 USB DAC 上进行 DoP 和 FLAC 原样输出。

Muse 启动时会主动查询局域网中的 RAAT 端点，并持续监听 SOOD 设备消息；目前仅支持发现，不支持 RAAT 网络播放。

两台 Mac 上的 Muse 也可通过 Bonjour 互相发现，经确认后通过加密连接双向投送或点播音乐。局域网模式以单声道或双声道 PCM 分块传输，通过接收端系统音频输出播放，不依赖 Roon，不提供 DSD、独占或多房间同步。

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
