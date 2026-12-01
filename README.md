# Muse

<img src="./Docs/Muse-icon.png" width="96" height="96" alt="Muse 应用图标：唱片纹路上的 M 形波形">

Apple Silicon、macOS 14+ 的本地音乐播放器。界面使用 SwiftUI/AppKit，曲库使用 MediaTagger 的标签读取代码，不会修改音乐文件。应用自带离线解码工具；使用时不需要安装 VLC、Homebrew 或 FFmpeg。

## 开始使用

**界面语言：** 默认按 macOS 首选语言顺序匹配中文或英文；均不匹配时使用英文。通过 **Muse → 设置…（⌘,）→ 界面语言** 可选择「跟随系统」、English 或简体中文。Muse 界面立即更新，不会中断播放。部分由 macOS 提供的菜单和对话框在下次启动时更新。歌曲标签、文件名和设备名保持原样。

打开 `build/Release/Muse.app`，按 `⌘O` 添加音乐目录。支持 FLAC、MP3、DSF、DFF、SACD ISO。左侧可通过专辑墙或音乐文件夹浏览曲目。双击曲目从当前可见列表的位置播放；右键可选择下一首播放或加入队尾。点底栏封面回到当前专辑，点信号标记查看实际输出路径。

启动、添加或移除音乐目录、按 `⌘R` 时，Muse 会在后台递归扫描已添加的根目录，不实时监听文件或磁盘插拔。第一首识别到的歌曲立即显示，后续新曲目分批加入，可以边扫描边浏览、搜索或播放。重扫时保留当前列表，结束后统一更新变动的标签并移除已删除或离线的曲目。离线根目录仍保留在侧栏；磁盘接回原路径后按 `⌘R` 即可恢复显示，未变化的文件复用缓存。

专辑墙按专辑目录和专辑名归组，不按每首曲目的演奏者拆分。`CD1`、`Disc 2` 等分碟子目录归入上一级专辑；缺少碟号标签时使用目录中的碟号排序。不同目录中的同名版本各自保留，SACD ISO 仍按镜像文件区分。

专辑墙右上角的「排序」可按专辑名（默认）、目录名或专辑艺术家排列，重启后保留选择。目录名使用专辑所在文件夹的名称，而不是分碟子目录名。

右键曲目或文件夹，选择「在 Seeker 中打开」可用已安装的 Seeker 定位它。多选曲目时定位列表中第一项选中的曲目。
扫描提示也提供「在 Seeker 中打开」链接；若有多项提示，可按完整路径选择对应的文件或目录。

点击播放进度条会跳到当前曲目对应的时间；拖动时可预览时间，松开后定位。共享 PCM 播放 FLAC 或 MP3 时直接在当前播放项内定位，不重新打开文件。暂停时定位不会开始播放。点到最右端会停在当前曲目的末尾，不会切到下一首。
焦点只标在进度条的圆形滑块上；获得焦点时，左右方向键可后退或前进 5 秒。

## DSD 输出与 DAC 验收

- **默认使用 PCM。** 设备列表、UID、物理格式和采样率通过 Core Audio 动态读取，不按型号猜测 DoP 支持。设备名下的载体频率只代表传输的必要条件，不是 DAC 的确认回执。
- **DoP** 仅对用户确认过倍率的 USB 设备启用，并要求当前文件是可直通的双声道 DSD、精确载体频率及整数物理/虚拟格式可用、能取得独占控制。输出绑定具体设备，不将 DoP 缓冲交给系统混音器。此路径不能使用播放器数字音量。上限按设备 UID 记忆，接入后重新检查。软件显示 DoP 表示正在发送，不代表已读取 DAC 锁定状态。
- **PCM 回退**支持 DSD64/128/256/512。外接 USB DAC 默认优先请求 176.4 kHz，不支持或切换失败则尝试 88.2 kHz，再回退到设备当前采样率。此过程不独占设备。内置输出或关闭「DSD 转 PCM 时优先使用 176.4 kHz」时不请求切换。播放器按实际输出格式流式生成双声道 PCM，多声道源混为双声道；信号面板显示转换采样率和回退原因。程序不实现厂商专用 Native DSD USB 协议。普通 FLAC/MP3 使用 AVFoundation。
- **SACD ISO** 以专辑和区域曲目呈现。首次播放选定曲目时将其解压/提取到本机 DSF 缓存，不预提取整张碟；大曲目首次播放会等待。源文件改变后缓存失效。支持 DST；不处理物理光盘抓轨、加密镜像或网络播放器协议。单独的 DST 压缩 DFF 不直接进入 DoP 封装器。

**首次连接 USB DAC：** 先用 PCM 确认设备和声道正确，再按说明书中该输入的 **DoP 上限**设置倍率，不要使用 Native DSD 上限。调低硬件音量，从双声道 DSD64 开始，对照 Muse 信号详情和 DAC 面板确认已切换到 DSD；未锁定就暂停并切回 PCM。播放超出 DoP 上限的文件时，信号详情应显示 PCM 回退。播放中拔线时，原设备的 DoP 数据不应转到内置扬声器。

DSD 转 PCM 在开始播放前预缓冲约 0.3 秒音频（更短的曲目不会等待凑满），以减少高采样率输出时的断续。默认不自动补偿 DSD 音量；不同母带的峰值和听感响度可能不同。

曲库索引和缩略图位于 `~/Library/Application Support/Muse/`；可重新生成的 SACD 提取文件位于 `~/Library/Caches/Muse/SACD-v1/`。退出应用后可删除后者释放空间。不同采样率/输出模式之间，以及首次提取 ISO 曲目时，不保证无缝衔接。

**USB DAC 播放 FLAC / MP3：** 默认请求设备匹配源采样率。例如从 192 kHz 自动切到 44.1 kHz 曲目时，Muse 会先请求新采样率，并读回设备设置。设备不支持、拒绝或超时，仍按当前设置播放；点底栏信号标记查看原因及设备报告的采样率。这不是逐位一致保证。切换会影响使用同一设备的其他应用；可在「音频输出 → PCM 输出」关闭「USB DAC 采样率跟随曲目」。关闭后不再请求切换，不会重设系统原采样率。内置输出和 DSD 两条路径不受此开关影响。

「音频输出 → PCM 输出」中的 **优先独占 USB DAC** 默认开启，手动关闭后会记住选择。FLAC、MP3 和 DSD 转 PCM 都会先请求 Core Audio 设备独占；这不等于独占整个 USB 总线，也不保证 bit-perfect。信号详情标明实际模式。未获得独占时尝试共享播放；若其他应用已独占该 DAC，可能连共享播放也不可用。暂停、切换输出、播放结束或退出会释放 Muse 持有的设备。DoP 仍须独占，不会把 DoP 帧发送到共享输出。

## 构建与验证

**在 VS Code 中运行：** 用 VS Code 打开 Muse 仓库根目录，安装工作区推荐的 **CodeLLDB** 扩展，并确保 `xcodebuild` 使用完整的 Xcode。在「运行和调试」中选择 **Run Muse**，再点击 **运行 → 开始调试**（`F5`），或 **运行 → 以非调试模式运行**。两种方式都会先构建 Debug 版，再启动 Muse，无需先打开 Xcode。应用及测试在 Debug 和 Release 配置中均将 Swift、Clang 编译警告及链接器警告视为错误。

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
