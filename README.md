# Muse

<img src="./Docs/Muse-icon.png" width="96" height="96" alt="Muse 应用图标">

Muse 是面向 Apple Silicon Mac 的音乐播放器，需要 macOS 27 或更新版本。可播放本地或 NAS 上的 FLAC、MP3、WAV、AIFF、M4A（AAC / ALAC）、DSF、DFF 和 SACD ISO。解码器随应用提供，扫描和播放不会修改源文件。

## 开始播放

添加音乐文件夹后，按专辑、艺术家或文件夹浏览曲库。鼠标移到专辑卡片上时，封面中央会显示 ▶，点击即可播放；右键本地专辑可在 Seeker 中打开专辑文件夹，或将专辑加入队尾。文件夹内容变化后，Muse 会自动更新曲库。

右键曲目可加入收藏或歌单，歌单支持 M3U / M3U8 导入和 M3U8 导出。将同名的 `.lrc` 文件放在歌曲旁即可显示同步歌词。

已播放、当前和待播放曲目按顺序显示在同一队列中，播完后仍会保留。双击任意一行即可从该曲开头继续播放；每行的菜单都可移动或移除该曲。调整顺序不会打断当前歌曲。移除当前歌曲会切到下一首，暂停时仍保持暂停；没有下一首则停止。

随机播放时也可以编辑队列。切回顺序播放后，未移动或移除的曲目仍保持原来的相对顺序。

启动时即使 NAS 或移动硬盘暂未连接，已缓存的曲目也会保留在上次的队列中。重新连接后即可从该曲继续播放。

## 音频输出

主工具栏的音频输出、播放偏好、耳机 EQ 和网络配对均打开独立的 macOS 窗口，可同时打开；再次点击会回到已有窗口。播放栏的设备按钮也可直达「音频输出」：在这里选择设备、确认其 DoP 上限，并在下方的「信号路径」查看实际设备、播放模式和可用的网络状态。播放栏设备名旁显示的是设备当前的采样率，而非曲目文件的采样率；DoP 模式下显示载波采样率。「播放偏好」用于调整独占输出、音量管理、采样率匹配和网络播放策略。本地 PCM 默认优先独占内置扬声器、3.5 mm 耳机孔或 USB DAC；蓝牙使用共享输出。点击播放栏的闭锁可暂停并释放设备，保留队列和进度。

曲名旁的徽标描述源文件，不代表输出模式或认证：**Hi-Res** 图标表示至少 24 bit / 88.2 kHz，青绿色的 **DSD64/128/…** 徽标表示 DSD 倍率（未知时显示 DSD），**MQA** 图标仅表示 FLAC 带有明确的 MQA 标签或编码器标记，不表示 Muse 已展开或认证该文件。

例如，播放栏的 `USB 48 kHz` 是 USB 设备当前的传输采样率。「信号路径」会单独列出 MQA FLAC 的文件规格；只有文件带有效的 `ORIGINALSAMPLERATE` 标签时，才显示「MQA 标注的原始采样率」（例如 96 kHz）。DAC 是否识别为 MQA Studio，以 DAC 自身的指示为准。

本地资料库在「全部曲目」下方提供 **Hi-Res、DSD、MQA** 三个专辑入口。只要有一首曲目带对应徽标，专辑就会出现在该入口；打开或播放时保留完整专辑及原有曲序。从播放栏打开当前专辑时，如果它属于正在浏览的格式，返回后仍会看到原来的格式墙。

- **音量接管**：接管耳机孔时，主滑杆右侧调硬件音量；降到 0.01% 后继续向左，按 1 dB 增加软件衰减，最多 30 dB，最左端静音。Muse 按耳机孔记忆设置，释放后恢复系统音量；接管失败时不会改用共享音量。**内置扬声器接管独立设置，开启前请先调低播放器音量**：独占时扬声器会解除静音，设备音量会设为 100%。
- **耳机 EQ 与 ReplayGain**：可在「EQ」菜单选择预设、查找 [AutoEq](https://autoeq.app/) 参数或导入本地预设。在「播放偏好」窗口可按曲目或专辑启用 ReplayGain，使用文件已有的响度标签。
- **DSD 与原样输出**：支持 DSD 转 PCM。兼容的 USB DAC 也可使用 DoP 或严格 FLAC 整数输出；这两种模式绕过软件音量、EQ 和 ReplayGain。本地原样播放切歌时，软件音量保持锁定；切回普通 PCM 后可重新调节。若系统解码器提前读到 FLAC 文件末尾，Muse 会用内置解码器无损补读最后一个音频块；读不全仍会报错，不用静音补齐。

**DSD 专辑无缝播放**：顺序播放现场录音或多乐章作品时，无需另开选项。对于队列中相邻、同采样率的双声道 DSF、未压缩 DFF 或可提取的立体声 SACD ISO 分轨，Muse 可在同一次 DoP 独占输出中连续送样，不加静音、不交叉淡化，也不改变音量。播放栏、历史记录和进度仍按分轨更新。仅在上一曲结束于完整 DoP 帧时拼接；原录音自带的静音会保留。

每组最多 64 轨，开始前需打开各轨（未缓存的 ISO 分轨需先提取）。遇到规格变化、不兼容曲目、组尾或单曲循环时，按正常流程重新开流。手动跳曲、改变已预备的播放顺序或切换设备时，会按新的位置重新准备。

## 局域网播放

**两台 Mac 之间**：在「网络配对」中，将存放音乐的 Mac 设为「服务器」，播放端设为「客户端」。在客户端选择服务器，并在服务器上点「允许并记住」，即可浏览远端曲库并点播，无需挂载共享文件夹。

两端均支持连续 DSD 且协商为原始 DSD 时，Muse LAN 也可将同规格分轨作为一条流传输，再由客户端连续输出 DoP。等待 DoP 数据时，客户端会锁定软件音量，但只有设备成功启动后才显示独占。与旧版配对仍可逐曲播放。此功能不改变第三方 UPnP 播放器的行为。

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
