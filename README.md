# Muse

<img src="./Docs/Muse-icon.png" width="96" height="96" alt="Muse 应用图标">

Muse 是面向 Apple Silicon Mac 的本地音乐播放器，支持 macOS 27 及以上版本。支持 FLAC、MP3、DSF、DFF 和 SACD ISO，按专辑、艺术家或文件夹组织曲库，不修改源文件。解码工具随应用提供，无需另装。

播放器支持 macOS 媒体键。除常规 PCM 播放外，Muse 还支持 DSD 转 PCM，以及在兼容 USB DAC 上进行 DoP 和 FLAC 原样输出。

Muse 启动时会主动查询局域网中的 RAAT 端点，并持续监听 SOOD 设备消息；目前仅支持发现，不支持 RAAT 网络播放。

两台 Mac 上的 Muse 可通过 Bonjour 配对。远端资料库按设备名称或自定义名称显示专辑墙和艺术家，元数据与封面缩略图缓存在本机，音频只在点播时传输。网络 DSD 默认仅通过接收端已确认能力的 USB DAC 独占 DoP 播放，支持立体声 DSF、未压缩 DFF 和 SACD ISO 立体声曲目。接收端也可开启「优先 DoP，允许转 PCM」：当 DoP 无法启动且双方均支持转换时，源 Mac 解码为 88.2 kHz 双声道 PCM，送到接收端所选输出。启用网络自适应后，此授权也允许正在播放的 DSD 因持续带宽不足或网络欠载转为 PCM/AAC；设备断开、失去授权或硬件格式异常仍会停止，不自动切到其他输出。

认证后的双方协商发送/接收编码（PCM、原生 FLAC、AAC-LC、原始 DSD）、采样率、声道数、AAC 码率、接收缓冲上限，以及接收端已确认的 DoP 能力。每次请求携带最新接收能力，服务器验证实际选择；直接推送也经同一协商流程。没有共同格式时明确报错，不自动混音、折叠声道或绕过 DSD 转换授权。协议扩展通过可选 hello 字段声明，不支持扩展的现有 TCP 协议对端继续使用固定音质，并显示提示。

「根据网络状况调整音质」默认开启，也可在输出设置中关闭。优先原始格式；网络抖动先将约 5 秒缓冲增加到 10/15 秒，持续不足再降低 PCM 采样率或改用 48 kHz AAC-LC，保留源声道数，最低总目标码率 192 kbps（立体声依次支持 320/256/192 kbps，单声道 192 kbps）。实际压缩载荷可随内容低于目标码率。接收端测量有效请求期间的吞吐和实际音频码率，不把主动停发请求的满缓冲时间当作网络变慢；在降级且缓冲健康时，每隔至少 15 秒进行一次有上限的小型带宽探测，以发现链路恢复。持续稳定且距上次切换至少 30 秒后逐级恢复质量。暂停和 EOF 不触发切换；最低允许质量仍无法维持时停止并提示原因。切换通过从当前播放位置重新请求实现，保留队列，可能短暂中断，并非无缝切换。
macOS 27 版使用 Network.framework 的 Bonjour 发现和 TCP 控制通道，不再使用 MultipeerConnectivity。两端必须升级到此版，不能与旧协议互连；钥匙串中的设备身份、已信任设备和缓存资料库保持不变。连接需通过原有密钥握手验证，后续控制记录加密并检查顺序，防止重放；握手记录上限为 4 KiB，认证后的单条记录上限为 64 MiB。

远端封面使用与本地相同的缩略图尺寸（最长边 480 像素），以无损 PNG 传输，不再额外压缩为 JPEG。

若服务器的原始 DSD 读取器无法打开 DSF（例如数据块数量不符），开启「优先 DoP，允许转 PCM」的客户端仍可请求服务器尝试解码；未开启时不会转换。远端点播失败的原因显示在发起播放的客户端主窗口，无需查看服务器屏幕。

本地 DSD 转 PCM 解码出首块即播放，提前读取约 5 秒。新协议的自适应网络 PCM/DoP 先预留约 0.5 秒再启动，随后滚动预读，不等待 5–15 秒缓冲填满。关闭自适应或连接旧协议对端时保留原有 PCM 首包起播、DoP 少量帧起播和约 5 秒预读行为。
远端 PCM 缓冲耗尽后默认等待约 500 毫秒的音频再恢复；自适应增大缓冲时恢复门槛可增至 2–3 秒，曲末不足则直接播完。在播放端执行 `/usr/bin/log show --last 20m --style compact --predicate 'subsystem == "app.muse.local-player" AND category == "LAN.PCM"'`，按同一 `stream` 对照 `start` 的实际传输采样率与请求窗口、`underrun` 的在途请求数及 `resumed` 的实际恢复耗时。`maxGapMs` 是相邻音频包进入接收回调的最大间隔，`maxHandlingMs` 是接收回调入口到主线程处理音频包的最大耗时；两者自起播或上次恢复起累计，不记录曲名或设备地址。
两端的 `LAN.PCM` 日志每秒按同一 `stream` 记录 `tx`（服务器成功提交给传输层的 PCM 帧）和 `rx`（客户端排入播放器的 PCM 帧）。`fps` 按本机实际采样间隔计算，`totalFrames` 从这次流开始累计。对比连续几秒与 `targetFps` 的差距，同时查看 `queuedMs`、暂停和 EOF 状态；缓存已满时低于目标是正常的，提交成功也不代表对端已经收到。
手动暂停远端 PCM 时，播放进度冻结，接收端继续填充当前协商的 5–15 秒缓冲或至曲末，不会自动出声。点播放会沿用已有缓冲；跳转、切歌或更改网络策略则丢弃旧缓冲。独占 DoP 的暂停仍会释放 DAC。
从远端曲库点播 FLAC 时，若双方支持且网络允许，服务器按需读取文件中已有的 FLAC 压缩帧，不重新编码；客户端边收边无损解码，不下载整首。播放路径显示 `LAN · FLAC → PCM`；对端不支持原生 FLAC 或服务器无法打开原始压缩帧时，可协商相同采样率和声道数的 PCM。新协议的直接推送也优先 FLAC。`LAN.PCM` 日志的 `payloadBps` 是每秒音频载荷字节数，不含网络协议开销。对比同一首歌时，可在客户端用 `defaults write app.muse.local-player lanForcePCMForFLAC -bool YES` 禁用原生 FLAC，测完用 `defaults delete app.muse.local-player lanForcePCMForFLAC` 恢复；严格对比原速 PCM 时还应关闭网络自适应。
MP3、WAV、AIFF、M4A 仍按实际 PCM 采样率提前读取和解码；DSD 转 PCM 按 88.2 kHz 预解码，原生 DSD 则按 DoP 载波帧率预读原始位流。传输窗口约一秒（192 kHz PCM 为 24 包，DSD64 至 DSD512 为 22 至 173 包），在总预读上限内为网络往返延迟留出余量；不支持窗口协商的旧服务器仍使用 4 包窗口，不改变音质或起播门槛。
本地独占 DoP 先准备约 0.25 秒音频再启动 DAC；起播后单独在后台滚动预读最多 5 秒的原始 DSD，抵御短时磁盘读取波动，不增加起播等待。
本地 FLAC 原样输出也在后台滚动预读最多 5 秒，文件读取和解码不会阻塞输出补充队列或播放进度查询。
独占 DoP / FLAC 的文件打开、起播填充、DAC 协商和停止恢复均在后台执行。暂停或切歌立即使旧输出失效，新播放（包括转 PCM）等待旧 DAC 恢复并释放后再启动；退出应用也会异步等待恢复完成，不阻塞界面。
DSD 转 PCM 跳转先在输入端定位，再解码约 1–2 秒的预滚音频；重采样前对齐采样起点，最后精确裁剪输出，避免从曲首重新解码。此路径同时用于本地播放和局域网 DSD 转 PCM。
内置解码器对 DSF 和未压缩 DFF 按数据块直接定位，不再为深度跳转读取整段前缀；DST 压缩 DFF 保留原有索引跳转方式。
从远端资料库播放时，共用本地播放栏、队列和媒体键。两台 Mac 都更新后，可暂停、从原位继续或拖动进度；DoP 仍由硬件控制音量。
正常退出后，已配对服务器的当前曲目、播放队列和进度也会保留。重启后保持暂停，服务器离线也能看到上次曲目；同一服务器连上后，点击播放即可续播。不会保存音频或自动出声。
系统从睡眠唤醒时，Muse 按原来的网络角色重新广播或发现设备，并使用新的加密会话重连；不需要忘记已配对设备，也不会因为重连而自动播放。
配对的双方均支持时，FLAC 音频改走一条持续 TCP 连接，播放栏显示 `LAN · TCP · FLAC → PCM`，`nativeFLAC` 日志显示 `tcp=true`。服务器通过已认证的控制连接发送本机的 `.local` 名称和本轨临时端口，不再额外发布 Bonjour 服务。对端必须用已配对会话密钥认证，音频记录加密并校验轨道和顺序，不公开文件路径。播放控制仍走原连接，客户端按剩余空间成批放行，遵守当前起播门槛和预读上限。客户端设置布尔偏好 `lanFLACUseMultipeer` 可在下次点播同一首歌时仅将音频切回原可靠消息通道；`lanLegacyFLACCredits` 可进一步切回逐包请求。`LAN.PCM` 的 `flow` 日志按采样间隔记录控制消息数 `controls` 和音频包数 `packets`。
点播原生 DSD 时，已配对的双方也通过独立加密 TCP 顺序传输原始位流与曲尾标记，按剩余容量和帧数成批请求。接收端仍需已确认支持 DoP 的 USB DAC；例如 DSD128 显示 `LAN · TCP · DSD128 → DoP`。旧协议直接推送或接收端设置 `lanDSDUseMultipeer=true` 时使用配对控制通道传输。`lanFLACUseMultipeer` 和 `lanDSDUseMultipeer` 保留旧偏好名称，但现在均指新的 TCP 控制通道。AAC 和 PCM 使用加密控制通道；连接断开本身不会触发转 PCM。
服务器在送流期间阻止系统因空闲而休眠，显示器仍可熄灭。读完文件或停止后保留「接收缓冲上限 + 10 秒」的交接时间（自适应对端最多 25 秒，旧对端 15 秒）：下一轨复用同一防睡请求；无后续播放则自动释放，断开连接时立即释放。只广播曲库时不申请防睡。

资料库扫描结束时的排序、缓存保存，以及专辑、艺术家和文件夹索引构建都在后台进行；新的扫描结果会取消过时的界面索引任务。
专辑搜索使用预建搜索字段，在后台筛选并取消过时查询；文件夹筛选和歌曲表排序也在后台执行，结果按输入缓存，改变选中歌曲不会重新排序。查询期间显示等待状态或暂时禁用旧结果，避免操作过时的列表。局域网曲库消息的编码、解码和加解密使用后台顺序队列，保持控制消息顺序；断开连接后丢弃旧会话的待处理结果。
SACD ISO 提取的 DSF 音频按最近使用顺序清理，磁盘缓存预算为 10 GB（十进制）。正在播放、通过局域网发送或准备下一轨的文件不会被清理；受保护文件本身超过预算时允许暂时超限，释放后继续清理。缓存命中不会改变音频文件的修改时间，以保留预解码缓存。

在「网络配对 → 这台 Mac 的角色」中，存放音乐的 Mac 选「服务器」，只负责广播和共享；播放音乐的笔记本选「客户端」，只查找和连接，不广播或共享自己的资料库。需要互相点播时，两台都选「双向」。选择立即生效，每次启动 Muse 自动沿用；新安装默认关闭。首次在客户端选择服务器，在服务器上「允许并记住」，以后双方在线时自动重连。设备身份通过密钥验证，不依赖名称或 IP；已配对设备可在面板中移除。

## 开发

构建需要 Xcode 27 或更新版本及 macOS 27 SDK。Swift 与 C 编译警告仍按错误处理。

工程：[Muse.xcodeproj](./Muse.xcodeproj)（scheme：`Muse`）。新增源文件或修改 [project.yml](./project.yml) 后，运行 `xcodegen generate` 重新生成工程。

重建内置 FFmpeg：运行 `bash Scripts/build-decoder.sh`。脚本校验本地源码归档，使用 Git 应用 [DSD 跳转补丁](./Scripts/decoder-seek.patch)，再构建并更新 `Helpers/muse-decoder`；无需联网（归档已包含在仓库中）。

首次构建前，在 `Config/Signing.local.xcconfig` 写入一行 `DEVELOPMENT_TEAM = 你的团队标识`。此文件仅供本机使用，Git 会忽略它；CI 可改为向 `xcodebuild` 传入 `DEVELOPMENT_TEAM` 构建设置。

```sh
xcodebuild -project Muse.xcodeproj -scheme Muse -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/Xcode \
  CONFIGURATION_BUILD_DIR="$PWD/build/Release" build
xcodebuild -project Muse.xcodeproj -scheme Muse -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath .build/Xcode -parallel-testing-enabled NO test
```

Debug 和 Release 默认使用构建机钥匙串中的 `Apple Development` 证书及其私钥签名，内置音频工具使用同一身份。请在同一开发团队下构建更新版本以保持应用身份稳定。此开发签名不等于 Apple 公证。分发前请查阅[第三方许可证](./Licenses/)及 [SACD/DST 的发行条件](./Licenses/SACD-README.txt)。
