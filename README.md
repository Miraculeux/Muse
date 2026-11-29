# Muse

Apple Silicon、macOS 14+ 的本地音乐播放器。界面使用 SwiftUI/AppKit，曲库使用 MediaTagger 的标签读取代码，不会修改音乐文件。应用自带离线解码工具；使用时不需要安装 VLC、Homebrew 或 FFmpeg。

## 开始使用

打开 `build/Release/Muse.app`，按 `⌘O` 添加音乐目录。支持 FLAC、MP3、DSF、DFF、SACD ISO。左侧可以切换专辑、曲目、文件夹。双击曲目从当前可见列表的位置播放；右键可选择下一首播放或加入队尾。点底栏封面回到当前专辑，点信号标记查看实际输出路径。

## DSD 输出与 DAC 验收

- **默认使用 PCM。** 设备列表、UID、物理格式和采样率通过 Core Audio 动态读取，不按型号猜测 DoP 支持。设备名下的载体频率只代表传输的必要条件，不是 DAC 的确认回执。
- **DoP** 仅对用户确认过倍率的 USB 设备启用，并要求当前文件是可直通的双声道 DSD、精确载体频率及整数物理/虚拟格式可用、能取得独占控制。输出绑定具体设备，不将 DoP 缓冲交给系统混音器。此路径不能使用播放器数字音量。上限按设备 UID 记忆，接入后重新检查。软件显示 DoP 表示正在发送，不代表已读取 DAC 锁定状态。
- **PCM 回退**支持 DSD64/128/256/512。播放器流式解码，输出设备当前采样率的双声道浮点 PCM；多声道源在 PCM 路径混为双声道。信号面板显示回退原因。程序不实现厂商专用 Native DSD USB 协议。普通 FLAC/MP3 使用 AVFoundation，连续 PCM 曲目会预排到系统播放队列。
- **SACD ISO** 以专辑和区域曲目呈现。首次播放选定曲目时将其解压/提取到本机 DSF 缓存，不预提取整张碟；大曲目首次播放会等待。源文件改变后缓存失效。支持 DST；不处理物理光盘抓轨、加密镜像或网络播放器协议。单独的 DST 压缩 DFF 不直接进入 DoP 封装器。

**第一次连接 DX5 II 或 mini-i Pro 3：** 先选 PCM 确认设备和声道正确。按对应 USB 输入的 DoP 规格确认倍率，调低硬件音量，从双声道 DSD64 开始。对照 Muse 信号详情和 DAC 面板是否切换到 DSD，再试更高倍率；未锁定立即暂停、回到 PCM。两台设备的 USB 规格均区分 Native DSD512 与 DoP256，不要把 Native 上限填入 DoP 设置。测试 DSD512 时应看到 PCM 回退，而不是 DoP512。请验证暂停、跳转、切歌、拔线：定向输出断开时应停止，不能在扬声器听到 DoP 载体。

曲库索引和缩略图位于 `~/Library/Application Support/Muse/`；可重新生成的 SACD 提取文件位于 `~/Library/Caches/Muse/SACD-v1/`。退出应用后可删除后者释放空间。不同采样率/输出模式之间，以及首次提取 ISO 曲目时，不保证无缝衔接。

## 构建与验证

工程含已生成的 [Muse.xcodeproj](./Muse.xcodeproj) 和两个本地辅助可执行文件。打开工程运行 `Muse` scheme，或在本目录：

```sh
xcodebuild -project Muse.xcodeproj -scheme Muse -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/Xcode \
  CONFIGURATION_BUILD_DIR="$PWD/build/Release" build
open build/Release/Muse.app
xcodebuild -project Muse.xcodeproj -scheme Muse -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath .build/Xcode -parallel-testing-enabled NO test
```

新增源文件或修改 [project.yml](./project.yml) 后用 `xcodegen generate` 重新生成工程。两个 helper 均可从随附源码重建：`bash Scripts/build-decoder.sh` 和 `bash Scripts/build-sacd.sh`。构建脚本核验归档校验值。

[自动化测试](./MuseTests/)包含真实 FLAC/MP3 解码与标签、曲库与队列、从合成 1-bit 正弦信号验证 64–512 倍率 PCM 输出帧数/频率、DoP 字节序/标记/越界保护，以及合成 SACD 镜像的曲目读取、提取、DST、取消与缓存。测试不向 DAC 发送 DoP；真机锁定、驱动兼容性及热插拔仍需按上述步骤验证。

当前为本地签名构建，未经 Apple 公证。对外发布前请检查 [第三方许可证](./Licenses/)，尤其是 [SACD/DST 的发行条件](./Licenses/SACD-README.txt)和对应源码交付义务。
