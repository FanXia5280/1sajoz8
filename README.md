# ScarLog 1.0.9 / build 11：移除原厂 Double- 系统日志抓取

2026-12-10，Asia/Shanghai。

**本轮改动**：彻底删除 iOS 端的原厂 HUD 系统日志抓取（`/logdump?pkg=Double-&n=6000` 及其 `CaDouble-`/`Double-HUDData`/`Double-IPData` 全部内容）。该抓取是早前「主动抢原厂 HUD 电源/视频区域」方案的配套取证逻辑；该方案已被用户否定、HUD 已恢复 0.13.72 的「Scar 只画透明文字层、不碰原厂」，Double- 数据在 Scar 里已无消费者，且每 3 秒轮询会把大量车道级 socket 字节流重复写进导出文件（一次导出 6MB+，其中 90% 是噪声）。本轮删除后，连接期间只采集 Scar 完整运行日志；诊断页的「HUD 有时间」阶段标记保留（那是用户肉眼观察，与抓日志无关）。

**上一版 iOS 1.0.8/build-10**，[未签名IPA](<D:/IPA备份/ScarLog-1.0.8-unsigned.ipa>)已从[GitHub build-10发行](https://github.com/FanXia5280/1sajoz8/releases/tag/build-10)取得并核验；Gitee云更新已完成。云提交 `afe2fcf3a40d922212fd7153c1b43ef9235bb19a`。安装仍需导入LCsgn自签名；可在Scar日志内检查更新。

**当前正式云交付：Scar 0.13.80/225**，[Scar-0.13.80.apk](<D:/IPA备份/Scar-0.13.80.apk>) 已按原platform证书构建并推送现有云更新。车机入口：**设置 → 关于 → 检查更新**。Git清单/APK与客户端请求方式HTTP完整回读一致，云提交 `b1a54d1a5fce2a453d2adb698f6126ce96cc8069`，详见[云端Git与客户端整包回读](<D:/IPA备份/_work/hud_transport_20261209/root/cloud-verification.json>)。ScarLog沿用1.0.8/build-10。

| 产物 | 字节数 | MD5 | SHA-256 |
|---|---:|---|---|
| [Android .80/225正式云包](<D:/IPA备份/Scar-0.13.80.apk>) | 9,552,944 | `2246b80bc7e19e628be1e63f280e8c12` | `4c08f5b5633707f7975c8b57f14cd93d9979d1d0ecd27089e89c5689a06b3967` |
| [ScarLog 1.0.8/build-10 unsigned](<D:/IPA备份/ScarLog-1.0.8-unsigned.ipa>) | 195,967 | `1bcac399497d8c4cef183dc0f2241526` | `d91e88b02c5028a72fd04f042d3aa48cb77d08a21522e966bfac78b7b4835632` |

Android .79新实车反馈未解决非导航显示；.80调整独立VideoReq1，826条主机断言通过，地图和时间实际显示仍待实车。手机继续用本版记录未导航、开始导航、退出导航三阶段；[本轮修复、核验及测试说明](<D:/IPA备份/_work/hud_transport_20261209/root/交付说明.md>)。

<details>
<summary>此前配套Android .79发布记录（历史）</summary>

| 产物 | 字节数 | MD5 | SHA-256 |
|---|---:|---|---|
| [Android .79/224正式云包](<D:/IPA备份/Scar-0.13.79.apk>) | 9,552,944 | `83d948e156c844d70847436eef782a82` | `91f36f6419d9c981012560d7ed5de382b61eb381d81084c1e6967fe92c8aaebc` |
| [ScarLog 1.0.8/build-10 unsigned](<D:/IPA备份/ScarLog-1.0.8-unsigned.ipa>) | 195,967 | `1bcac399497d8c4cef183dc0f2241526` | `d91e88b02c5028a72fd04f042d3aa48cb77d08a21522e966bfac78b7b4835632` |

**Android正式云交付：Scar 0.13.79/224**，正式platform签名包已核验：[Scar-0.13.79.apk](<D:/IPA备份/Scar-0.13.79.apk>)。用户随后明确要求先把.79推云再上车测试，现已完成；入口为车机“设置→关于→检查更新”。Git及客户端同头HTTP清单、完整APK回读一致，云提交 `e8e1d3049d9ce7b2a7944843315b63803bab41c6`，仅改Android清单与APK，iOS1.0.8保持。旧.78包保留；此前“仅本地／OTA仍.78”是追加授权前的历史状态。


</details>

手机端改动：

- 移除启动自动扫描和“自动查找”按钮，输入或保留上次车机 IPv4，直接点“连接车机”。
- 连接期间只采集完整 Scar 运行日志（`/log`）。已移除原厂 `Double-` 系统日志抓取（`/logdump?pkg=Double-`）。
- “诊断”页可记录未导航、开始导航、返回 Scar、结束导航等阶段及肉眼是否看到时间。阶段标记带手机时间。
- “一键诊断”合并运行、崩溃、被杀、桥接诊断/状态/信号摘要/桥接日志及本轮已保存过程。
- 网络采集、完整文件保存及分享文件拼接在后台队列进行；页面仅显示最多500行/64 KiB。分享和复制只读本地已有内容，不触发网络查找或等待新诊断结束。
- 切后台、断连、超时、HTTP错误、权限错误和无匹配均保留明确记录。每份完成的诊断/分享文件有独立名称，后续采样不改它。
- 重开App可以恢复已有文件并直接分享；不会自动联网。Scar日志重启或滚动覆盖时保全旧快照，避免成功读取过的前段被新的短日志替换掉。

配套车机最低本次核对版本为 Scar 0.13.78/223。使用其既有只读接口，不要求为了手机端采集改动车机控制接口。

| 内容 | 地址 |
|---|---|
| 完整运行日志 | `http://车机IP:8889/log` |
| 运行、crash.log、kill.log | `http://车机IP:8889/diag` |
| 桥接信息 | `http://车机IP:8765/diag`、`/state`、`/logcat`、`/log` |

安装新版后，手机与车机保持同网，车机开启Scar。点“连接车机”，保持手机App前台，在“诊断”页按实际现象记录各阶段，复现后点“一键诊断”，完成后点“分享”导出给微信。暂时断网也能分享之前已保存的材料。“文件 → 我的iPhone → Scar日志 → 诊断”保留采集文件；旧轮次不会自动删除。

Scar /log 是车机当前完整缓冲快照，报告的手机时间是抓取时间。每个快照可能重叠，不能据此累加事件次数。权限、日志级别和缓冲覆盖均会影响结果。iOS后台会暂停采集，重新打开无法补回已覆盖的内容。该诊断提高取证完整性，不保证一次就定位所有固件或物理显示问题。

一轮诊断设置60秒网络截止预算，每项请求20秒请求超时、30秒资源超时；磁盘拼接和系统调度可能令最终完成晚于预算。部分端点失败也会导出其余已收到段落。磁盘空间不足会明确报错。完整文本复制仍受iOS剪贴板与目标App容量限制，大日志优先用文件分享。

验证与发布：

- [run10 CI](https://github.com/FanXia5280/1sajoz8/actions/runs/48223541282)在macOS执行11组Foundation行为测试，再完成XcodeGen与xcodebuild，发行build-10。[IPA身份及CI核验](<D:/IPA备份/_work/scarlog_hud_20261209/root/ipa-verification.json>)为passed；Windows解析只属此前语法检查。
- 首轮run9（48222460115）在测试步骤失败，详细失败输出未取得，原因仍未知；随后只改善CI日志与错误可见性，没有业务功能修正，run10（48223541282）成功。不能编造已修复某个未知功能错误。
- [项目配置](<D:/IPA备份/scar-ios/project.yml>)仍记录本地默认build 9；CI以实际run_number覆盖，已核验IPA中的版本是1.0.8/build 10，不能把本地默认值当成交付构建号。
- GitHub提交 `c63f970c4962d8c6a3efe45ca1b87b7baf0b4e48`；Gitee提交 `afe2fcf3a40d922212fd7153c1b43ef9235bb19a`，仅iOS清单和IPA变化，fast-forward且无force，该次iOS发布时Android仍.78；随后追加授权的Android .79推云与完整回读另见当前Android云回执，iOS1.0.8字节保持。[云端Git与客户端HTTP整IPA回读](<D:/IPA备份/_work/scarlog_hud_20261209/root/cloud-verification.json>)为passed。
- 11组覆盖地址切换/迟到回调、单飞、完整文件与旧快照保全、无网络分享、部分失败/总时限、后台缺口、恢复、磁盘失败和marker边界。真实iPhone局域网权限、微信分享与车机网络体验尚未实测。

持续发布要求仍是：获授权的iOS改动push后，跟进对应提交CI与tag，取回并核验unsigned IPA，再完成既有Gitee两目标更新及完整回读。本轮已完成，不按下方旧脚本说明再次发布或force-push。

本轮采集行为说明见[核心说明（此前源码冻结记录）](<D:/IPA备份/_work/scarlog_hud_20261209/core/delivery.md>)；其中“待macOS CI”只描述分支当时状态，当前结果以上述run10和IPA核验为准。Android修复及取证边界见[完整交付说明](<D:/IPA备份/_work/scarlog_hud_20261209/docs/当前交付说明.md>)。

<details>
<summary>2026-12-09构建前源码候选（历史原文；凭据待解决、未出IPA和测试待跑均为当时状态）</summary>

# ScarLog 1.0.8：HUD 诊断与直接连接

2026-12-09，Asia/Shanghai。当前为本地源码候选，尚未生成或发布新版 IPA。GitHub 仓库和 CI 地址已确认，现有 SSH 凭据被拒绝（`Permission denied (publickey)`）；需要对 `FanXia5280/1sajoz8` 有写权限的凭据后才能完成 macOS 编译与发布。

手机端改动：

- 移除启动自动扫描和“自动查找”按钮，输入或保留上次车机 IPv4，直接点“连接车机”。
- 连接期间分别采集完整 Scar 日志与 `Double-` 系统日志快照；`Double-` 包含 `Double-HUDData`、`Double-IPData` 和 `CaDouble-`。
- “诊断”页可记录未导航、开始导航、返回 Scar、结束导航等阶段及肉眼是否看到时间。阶段标记带手机时间。
- “一键诊断”合并运行、崩溃、被杀、原厂 HUD 日志、桥接诊断/状态/信号摘要/桥接日志及本轮已保存过程。先抓易被覆盖的 HUD 系统缓冲。
- 网络采集、完整文件保存及分享文件拼接在后台队列进行；页面仅显示最多500行/64 KiB。分享和复制只读本地已有内容，不触发网络查找或等待新诊断结束。
- 切后台、断连、超时、HTTP错误、权限错误和无匹配均保留明确记录。每份完成的诊断/分享文件有独立名称，后续采样不改它。
- 重开App可以恢复已有文件并直接分享；不会自动联网。Scar日志重启或滚动覆盖时保全旧快照，避免成功读取过的前段被新的短日志替换掉。

配套车机最低本次核对版本为 Scar 0.13.78/223。使用其既有只读接口，不要求为了手机端采集改动车机控制接口。

| 内容 | 地址 |
|---|---|
| 完整运行日志 | `http://车机IP:8889/log` |
| 运行、crash.log、kill.log | `http://车机IP:8889/diag` |
| 原厂HUD系统日志 | `http://车机IP:8765/logdump?pkg=Double-&n=6000` |
| 桥接信息 | `http://车机IP:8765/diag`、`/state`、`/logcat`、`/log` |

安装新版后，手机与车机保持同网，车机开启Scar。点“连接车机”，保持手机App前台，在“诊断”页按实际现象记录各阶段，复现后点“一键诊断”，完成后点“分享”导出给微信。暂时断网也能分享之前已保存的材料。“文件 → 我的iPhone → Scar日志 → 诊断”保留采集文件；旧轮次不会自动删除。

系统日志旧接口仅从最近6000行中筛选，原文使用brief格式，没有车机事件时间；报告的手机时间是抓取时间。每个快照可能重叠，不能据此累加事件次数。没有匹配不能证明原厂未回包；权限、日志级别和缓冲覆盖均会影响结果。iOS后台会暂停采集，重新打开无法补回已覆盖的内容。该诊断提高取证完整性，不保证一次就定位所有固件或物理显示问题。

一轮诊断设置60秒网络截止预算，每项请求20秒请求超时、30秒资源超时；磁盘拼接和系统调度可能令最终完成晚于预算。部分端点失败也会导出其余已收到段落。磁盘空间不足会明确报错。完整文本复制仍受iOS剪贴板与目标App容量限制，大日志优先用文件分享。

验证与构建：

- Windows本机可检查Swift语法、YAML/Info.plist结构和差异，不能执行iOS编译。
- 已编写Foundation主机行为测试，包含迟到回调、地址切换、单飞、重复快照保留、分享无网络依赖、部分失败、总时限、后台缺口、重启恢复、完整字节保全与文件失败。
- CI在macOS先运行测试，再通过XcodeGen生成工程、xcodebuild编译、打包unsigned IPA；测试文件也会触发CI。语法检查不等于测试执行通过。
- 本地版本 `MARKETING_VERSION=1.0.8`、`CURRENT_PROJECT_VERSION=9`；CI最终构建号使用实际run_number。
- [GitHub仓库](https://github.com/FanXia5280/1sajoz8)；[CI](https://github.com/FanXia5280/1sajoz8/actions/workflows/ios-ipa.yml)。最后已确认发行是1.0.7/build-8，新包完成构建、核验及云回读后才能写“已发布”。

以下旧记录按当时日期阅读，保留其原文；Android当前状态见 [Scar AI交接](<D:/IPA备份/scar/AI交接文档.md>)。本轮备份和源码检查在 [本轮证据](<D:/IPA备份/_work/scarlog_hud_20261209/root/>)，诊断核心说明在 [核心交付说明](<D:/IPA备份/_work/scarlog_hud_20261209/core/delivery.md>)。


</details>

<details>
<summary>2026-12-06及更早原文（历史）</summary>


<!-- SCAR-HANDOFF-NEXT-PC-SENTRY-20261206 -->
> **最新后续工作（2026-12-06；换电脑接续）**：0.13.76/221正式发布已完成，当前等待用户实车测试反馈。用户准备提取相册 `com.autopai.album`、DVR本地服务 `com.adayo.app.dvrlocalservice`、行车记录仪 `com.adayo.app.dvr`，可顺便补提同版本车辆中心 `com.wt.vehiclecenter` 与双屏互动 `com.tinnove.systemservice`；拿到材料后继续研究哨兵视频显示，此前“哨兵暂缓”是旧阶段记录。当前Scar仍未接入专用哨兵状态查询，也未实现录像列表/橙红筛选/播放；锁车亮屏不触发计划不等于能识别哨兵已开启。尚未收到本轮实车结果或新APK。
> [换电脑入口](<D:/IPA备份/换电脑继续工作.md>)；[提取清单与状态边界](<D:/IPA备份/_work/pc_handoff_20261206/哨兵视频后续研究.md>)；[本次最新46份便携记忆](<D:/IPA备份/_work/pc_handoff_20261206/memory_current/MEMORY.md>)；[本次文档迁移审计](<D:/IPA备份/_work/pc_handoff_20261206/final-audit.json>)。本次仅更新交接，无新功能/打包/发布；此前发布审计按当时快照保留，最新文档摘要以本次审计为准。
<!-- /SCAR-HANDOFF-NEXT-PC-SENTRY-20261206 -->

<!-- SCAR-HANDOFF-CURRENT-RELEASE-20261206-MINUTE-HUD -->
> **2026-12-06 当前正式版 Scar 0.13.76/221 已构建并推送云更新。** 云清单、远端APK及客户端同头HTTP整包回读一致；入口：设置 → 关于 → 检查更新。
> [正式APK](<D:/IPA备份/Scar-0.13.76.apk>)：9,413,603字节；MD5 `0A1DB07967842C4CE262BF0D627B32F3`；SHA-256 `FF0D616F5E7E4D40413594ED2138A813ABC7329F3CA51288DCAFA630FC965DAA`；云提交 `bfe095f03f817009ef8ca4ad366f24032cffc42b`。
> **AVAS一分钟窗口**：首次条件就绪查询起60秒，窗口内正常getter完成后2秒再查，明确1才写0并回读，失败2/4/10/30秒退避；断连/休眠不续期，满60秒停止查询/定时器/迟到关闭；同session重验证不重启，新session或显式关开重启。OEM事件只提示重读。
> **HUD持续文字**：健康目标短暂枚举缺失保留、绘制去重与零尺寸保护、自有离屏完整帧提交、后台单飞电源检查及epoch取消；正常交互按用户开关持续显示，真实休眠撤层；自有Bitmap不涉及抓屏/录屏/镜像/虚拟屏。
> **继承与边界**：计划/日志沿用0.13.75，本次生产逻辑未改；高德APK与歌词未改；本次未实车验证，代码模拟测试不等于物理声音/HUD或车辆时序验收。新规则及回归见[本轮说明](<D:/IPA备份/_work/avas_minute_hud_20261206/docs/当前修复摘要.md>)。
> **发布证据**：[正式核验](<D:/IPA备份/_work/avas_minute_hud_release_20261206/formal-verification.json>)、[云回读](<D:/IPA备份/_work/avas_minute_hud_release_20261206/cloud-verification.json>)、[旧包归档](<D:/IPA备份/_work/avas_minute_hud_release_20261206/apk-archive.json>)、[源码集成验证](<D:/IPA备份/_work/avas_minute_hud_20261206/integration-verification.json>)；[文档审计](<D:/IPA备份/_work/avas_minute_hud_20261206/docs/同步自检报告.md>)。下方0.13.75及更早记录均按历史阅读。
<!-- /SCAR-HANDOFF-CURRENT-RELEASE-20261206-MINUTE-HUD -->

> **2026-12-06 AVAS持续监测发布历史（Scar 0.13.75/220）**：下块逐字保留当时正文；其中“当前/本轮/持续监测/HUD未改”只描述0.13.75发布时点，本轮60秒窗口与HUD优化以上方0.13.76为准。0.13.75安装包现归档于[旧版正式APK](<D:/IPA备份/_obsolete/apk_20261206_avas_minute_hud/Scar-0.13.75.apk>)。
<!-- SCAR-HANDOFF-RELEASE-HISTORY-20261206-01375 -->
> **2026-12-06 当前正式版 Scar 0.13.75/220 已构建并推送云更新。** 云清单、远端APK及客户端同头HTTP整包回读一致；入口：设置 → 关于 → 检查更新。
> [正式APK](<D:/IPA备份/Scar-0.13.75.apk>)：9,409,507字节；MD5 `BEB31F6C2A56702CC82A3D2BE363B221`；SHA-256 `A239F27236A43B74F7AF84D218451402A8F5277807E8E3E67DAFE4AE7A20C446`；云提交 `150d1cac6e253fe5f4533a1c818046b9744ce345`。
> **AVAS规则**：`0x96e`正常查询完成后2秒再查；仅成功且明确1才写 `0x96d=0` 并回读，确认关闭后继续监测；失败2/4/10/30秒退避。`ClusterInteractionChangeEvent`只提示重新get。真实休眠、门锁未知、锁车、断连、关闭选项或新会话使旧请求失效。
> **继承与边界**：HUD/计划/日志继承0.13.74，本次生产逻辑未改；本次未实车验证，代码模拟测试不等于原车声音、Parcelable、HUD或真实网络验收。新规则及回归见[本轮说明](<D:/IPA备份/_work/avas_monitor_20261206/docs-session24/当前修复摘要.md>)。
> **发布证据**：[正式核验](<D:/IPA备份/_work/avas_monitor_release_20261206/formal-verification.json>)、[云回读](<D:/IPA备份/_work/avas_monitor_release_20261206/cloud-verification.json>)、[旧包归档](<D:/IPA备份/_work/avas_monitor_release_20261206/apk-archive.json>)、[源码集成验证](<D:/IPA备份/_work/avas_monitor_20261206/integration-verification.json>)；[文档审计](<D:/IPA备份/_work/avas_monitor_20261206/docs-session24/同步自检报告.md>)。下方0.13.74及更早记录均按历史阅读。
<!-- /SCAR-HANDOFF-RELEASE-HISTORY-20261206-01375 -->

> **2026-12-06 较早发布历史（Scar 0.13.74/219）**：下块逐字保留当时发布正文；其中“当前/本轮/AVAS正常”只描述当时，后续迟开或重开反馈及本次修复以上方0.13.75为准。0.13.74安装包现归档于[旧版正式APK](<D:/IPA备份/_obsolete/apk_20261206_avas_monitor/Scar-0.13.74.apk>)。
<!-- SCAR-HANDOFF-RELEASE-HISTORY-20261206-01374 -->
> **2026-12-06 当前正式版 Scar 0.13.74/219 已构建并推送云更新。** 云清单、远端APK和客户端同头HTTP完整APK回读一致；入口：设置 → 关于 → 检查更新。
> [正式APK](<D:/IPA备份/Scar-0.13.74.apk>)：9,405,411字节；MD5 `CCFFCFB3CB5C5171CDCAC85885F42FB4`；SHA-256 `B09153927B6997233ABE6954E3D3D87B6415BBEFAB77F098CE5DDC92EF09E934`；云提交 `bb874299ad9db7d52a1075e834b1eae7726a2222`。
> **本轮事实与边界**：0.13.73于12月5日正式发布，但用户12月6日反馈HUD/日志等严重回归，昨日主机检查不能作为实车验收。用户反馈AVAS正常；哨兵视频明确暂缓；真卡内地图研究已交付、实现暂缓，仍使用外部悬浮。
> **当前交接**：导航/HUD、计划触发和所选包强停、日志TCP及壁纸/更新弹窗修复以[本轮说明](<D:/IPA备份/_work/vehicle_regressions_20261206/docs/当前修复摘要.md>)为准。HUD物理显示、真实日志客户端及车辆时序仍需实车确认；自研语音助手未恢复，IPA未改动。
> **发布证据**：[正式核验](<D:/IPA备份/_work/vehicle_release_20261206/formal-verification.json>)、[云回读](<D:/IPA备份/_work/vehicle_release_20261206/cloud-verification.json>)、[旧包归档](<D:/IPA备份/_work/vehicle_release_20261206/apk-archive.json>)；[文档审计](<D:/IPA备份/_work/vehicle_regressions_20261206/docs/同步自检报告.md>)。下方源码阶段、旧发布和旧专题按日期作为历史阅读。
<!-- /SCAR-HANDOFF-RELEASE-HISTORY-20261206-01374 -->

<!-- SCAR-HANDOFF-RELEASE-HISTORY-20261205 -->
> **2026-12-05正式发布历史补记：Scar 0.13.73/218确已构建并推云。** 9,384,931字节，MD5 `A542DEA594E770727AC6A4872860FB5F`，SHA-256 `028E1685DFE213D8CE459686BD718FB6E2918897868F1725BD8CC19321E6BBB8`；云提交`b569fd3d5a4169f41a72ffc82d014806f3062de7`，详见[正式核验](<D:/IPA备份/_work/vehicle_release_20261205/formal-verification.json>)和[云回读](<D:/IPA备份/_work/vehicle_release_20261205/cloud-verification.json>)。
> 用户2026-12-06反馈该版HUD/日志等回归；上述构建与电脑端测试事实不代表车上验收。AVAS有用户正常反馈；昨日53份正式发布文档同步在写live前中止，故本轮补齐历史发布事实。
<!-- /SCAR-HANDOFF-RELEASE-HISTORY-20261205 -->

> **2026-12-05正式发布前源码阶段（历史）**：以下“当前/未出包”只描述当时，不覆盖顶部当前状态。
<!-- SCAR-HANDOFF-SOURCE-HISTORY-20261205 -->
> **2026-12-05 当前为本地源码修复阶段，未制作或发布新包。** 正式版本仍为 **Scar 0.13.72 / versionCode 217**。本轮处理导航返回与退出、HUD 恢复/删项/文字颜色、车辆会话/计划/低速提示音及日志边界，并调研哨兵视频；最终生产 Java 整合编译、HUD/导航/车辆/日志主机回归与冻结摘要核对均通过；物理车辆行为仍待实车。
> **正式包事实**：[Scar-0.13.72.apk](<D:/IPA备份/Scar-0.13.72.apk>) 为 9,372,643 字节，MD5 `A177363CDC72DCD49417DA3B3D7AE8DC`，SHA-256 `0C5AD7EEA2338D6402A4686BAEFAA732E32BAD06C5FCCBC904FC24A96EEBF910`；`android.uid.system`、minSdk/targetSdk 30，云提交 `3a1e8a08027f30f4cd6c48d9009fe5865ba4bbde`。这些属于 12 月 4 日已发布产物，不能用来证明本日源码已入包。
> **导航与诊断边界**：本轮改为 Scar 消费有效返回凭据后才在后台清理原车导航，并移除会触发 HOME 的“关闭地图App” IPC；Android 接受 10038/10010 发送请求不等于高德开始/结束真实引导。用户退出语音日志未出现 `voice_semantic` / `target_end`，语义来源尚未绑定车机语音包 UID，不能据此宣布语音退出实车问题已解决。
> **哨兵调研**：截图能证明系统存在录像与约 45 秒缩略图，不能证明橙/红风险映射。现有提取包缺少图库、本地 DVR 服务及 DVR 应用；尚无经验证的列表接口、稳定可读媒体句柄、权限或风险字段，Scar 内播放未实现。日志改动与主机回归不能代替车辆行为取证。
> **本轮限制**：不出测试包/正式包、不升版本、不推云/GitHub/IPA、不安装或操作模拟器/车机。地图仍使用 `plus.showmap` 外部悬浮，卡内嵌入仅研究；已删除的 Scar 自研语音助手不恢复。
> **当前入口**：[AI 交接](<D:/IPA备份/scar/AI交接文档.md>) 顶部/§1.6、[README 第二百五十五批与 §10](<D:/IPA备份/scar/README.md>)、[本轮文档与证据](<D:/IPA备份/_work/vehicle_feedback_20261205/docs>)；下方各日期的发布块及专题旧结论按历史阅读。
> **HUD/车辆/日志源码**：HUD 只保留时间与 ETA、独立文字颜色，恢复按阶段最多三次/6秒、交接总限12秒且可取消；计划与 AVAS 以实时真实门锁会话放行，哨兵亮屏不建会话。日志在旧20,000条之外增加1,048,576字符总量、2,304字符单条及有界导出。主机通过不等于车辆验收。
> **本轮完成证据**：[最终验证](<D:/IPA备份/_work/vehicle_feedback_20261205/final-verification.json>)、[交付说明](<D:/IPA备份/_work/vehicle_feedback_20261205/交付说明.md>)和[53份同步自检](<D:/IPA备份/_work/vehicle_feedback_20261205/docs/同步自检报告.md>)；191文件备份、7份输入及正式APK/清单原样已核验。
<!-- /SCAR-HANDOFF-SOURCE-HISTORY-20261205 -->

> **2026-12-04 正式发布时点记录**：本块逐字保留当时发布内容；其中“本轮/当前/下一步”不覆盖上方 2026-12-05 源码阶段，STOP/关闭地图App 时序只描述旧正式包。
<!-- SCAR-HANDOFF-RELEASE-HISTORY-20261204 -->
> **2026-12-04 正式发布：Scar 0.13.72 / versionCode 217 已推送云更新，Git 与客户端 HTTP 回读通过。** 本轮只发布 Scar APK 和更新清单；未推源码/文档到 GitHub、未触发 IPA、未安装 APK、未连接模拟器或车机。
> **D 桌面式原车 IPC 联动**：原车引导成立并两次读到同一终点后，向 `com.wt.mahjong` 发 `AUTONAVI_STANDARD_BROADCAST_RECV` 的 `KEY_TYPE=10038` 坐标广播；随后复核路线并请求原车后台停止（`{"value":true}`），仅在原车响应码 0 且会话仍有效时请求“关闭地图App”。从导航提交起约 2 秒后请求返回 Scar，并按当前地图卡片位置恢复悬浮地图布局。
> **语义日志路径与边界**：语义坐标路径同样提交 10038 并返回 Scar，但不停止原车；结束导航只对 Scar 创建的活跃接力会话提交 `10010`。此 D 式流程不等待高德真实引导 ACK，“已提交”只表示 Android 接受了发送请求，不能证明高德已接管或开始播报。语义来源仍按 `_SpeechClientSDK_` 标记和非 Scar PID 过滤，尚未绑定车机语音包 UID；需由实车日志验证来源。
> **正式包** [Scar-0.13.72.apk](<D:/IPA备份/Scar-0.13.72.apk>)：9,372,643 字节，MD5 `A177363CDC72DCD49417DA3B3D7AE8DC`，SHA-256 `0C5AD7EEA2338D6402A4686BAEFAA732E32BAD06C5FCCBC904FC24A96EEBF910`；`android.uid.system`、minSdk/targetSdk 30，platform 签名与上一版一致。云端提交 `3a1e8a08027f30f4cd6c48d9009fe5865ba4bbde`。
> **自检通过**：正式构建、zipalign、v1/v2/v3 验签、APK/DEX/native 内容核对；会话状态 37 项、Binder 联动 26 项、高德广播契约 21 项、语义解析/监听 10,176 项及本地旧回归通过。主机验证不等于车上行为验证。
> 上一正式包 [Scar-0.13.71.apk](<D:/IPA备份/_obsolete/apk_20261204_voice_link/Scar-0.13.71.apk>) 已按摘要归档，根目录保留 [最新正式包](<D:/IPA备份/Scar-0.13.72.apk>)。音乐/车辆/计划功能继承此前正式版本；地图仍是 `plus.showmap` 外部悬浮，卡内嵌入只完成研究、未实现。
> **等待用户实车测试和日志**：重点核对 10038 是否被高德接收、原车停止/关闭时序、2 秒返回与地图卡片恢复，以及语义日志来源；Scar 未做车辆操作。
> 权威记录：[发布证据](<D:/IPA备份/_work/voice_link_release_20261204>)、[AI 交接](<D:/IPA备份/scar/AI交接文档.md>)、[README 当前快照及第二百五十四批](<D:/IPA备份/scar/README.md>)。
<!-- /SCAR-HANDOFF-RELEASE-HISTORY-20261204 -->

> **2026-12-03正式发布时点的历史锚点**：以下“本轮/当前/已完成”均指当时，不覆盖上方2026-12-04正式发布状态。
<!-- SCAR-HANDOFF-HISTORY-20261203 -->
> **2026-12-03 正式发布：Scar 0.13.70 / versionCode 215 已推送云更新**。正式包 `D:\IPA备份\Scar-0.13.70.apk`，platform签名（SHA-256 `c8a2e9bccf597c2fb6dc66bee293fc13f2fc47ec77bc6b2b0d52c11f51192ab8`）、system shared UID、minSdk/targetSdk30；9,294,819字节，MD5 `2236A2744FC74049D6B2952CD6C2E290`，SHA-256 `7740B41DC648CC044F79D787077BBAA80B991C39E866BF7DFCD8039954073B4D`；云仓提交 `0bbe9fc07f84c06f880869b437af8cd86156ccbf`。
> 用户已明确认可0.13.69双胶囊的新视觉并授权正式推云（原话“这次做的好看”）；0.13.70保持该版音乐功能源码不变，仅递增正式版本并按系统身份重新构建。AI本轮未操作模拟器/车机，也不把视觉认可写成实际音乐App拉起/真实媒体控制或条件强停已完成实车验证。
> 本版正式包含：加宽且留白均衡的双胶囊、同色大三角、已安装音乐App选择/拉前台/手动回SCAR、真实会话来源保护，以及计划任务后台条件强停。AVAS现有已验证结论为ps通道0=关1=开；未改其实现。
> 自检：正式全量aapt2/javac/D8/zipalign/apksigner、API30/systemUID/版本及与上一正式版同平台证书检查通过；包内音乐菜单/会话策略和条件强停类、车控SDK/native库完整，功能源码与已认可0.13.69摘要相同。此前同源码回归3720项布局/39项音源/7项唤醒/26项进程断言通过；javac-Xlint仅4条既有废弃API警告。上传后独立Git远端分支清单和APK blob回读，以及客户端同头HTTP清单/实际APK下载核验均通过，版本/大小/MD5/SHA-256与本地一致。
> 根目录现在只留最新正式 `Scar-0.13.70.apk`；旧0.13.64正式与0.13.65/0.13.68/0.13.69测试包已逐一核对摘要归档到 `D:\IPA备份\_obsolete\apk_20261203_music_release\`，没有删除旧包。原完整备份 `D:\IPA备份\scar_backup_20261203_pre_force_stop` 保留。
> 车机获取入口：设置→关于→检查更新。当前权威为 `D:\IPA备份\scar\AI交接文档.md` 顶部/§1.6及README第二百五十批/§10；发布自检、云端回读、归档和文档清单位于 `_work/music_release_20261203/`。本轮仅发Scar正式APK，未推GitHub源码/文档、未触发IPA、未改高德或CarDash注入模块；本文专项证据和历史正文保留。
> 本次发布任务已完成，等待用户后续使用反馈或新修复指令；音乐菜单链路和条件强停的实车行为不得凭静态/构建结果宣称已验证。原§1.6中的巡航广播、背景内存/掉帧等独立未决项保持原状态。
> 协作要求继续有效：仅用户明确要求自动测试时才操作模拟器或车机；源码/文档不自动推GitHub，iOS无改动不发IPA。本文旧日期的“唯一权威/下一步”按历史判读，不覆盖本块；专项技术证据按对应日期保留。
<!-- /SCAR-HANDOFF-HISTORY-20261203 -->

# ScarLog —— Scar 车机桌面一键抓日志 IPA

> 🔴🔴 **2026-11-12 换 AI 全量状态同步（本文件其余旧结论均为历史存档，以本块 + `scar/AI交接文档.md` 为准）**：Scar `0.13.26 / versionCode 171` 已推云；**HUD 歌词已同步、不用管**（通道 = `sendMediaSource(JSON)`，0.13.22 真车已显示）。Scar 已删干净 D 桌面 native 歌词 SDK（libnc.so + 4 java + HudController 5 处调用），保留通用 `TombstoneProbe`。**高德主线 = modder 成品「纯情完美飞屏包+转向卡」共存版 `com.scar.amap`**，产物 `d:\IPA备份\amap_flyscreen_coexist_hud.apk`（AOSP 平台签名 `c8a2e9bc`，**v11**）：**退回 v8 画底色**（撤销 v9 fitWindow 黄框裁剪，模拟器恢复小窗）+ **修 V8 飞屏挂主屏**（真车三屏同名「HDMI 屏幕」→ `prepare` 置空 displayName 强制走 `deviceId-1000==displayId`，deviceId = selectDisplay 选中屏 displayId+1000）。**🎯 用户 2026-11-12 换 AI：下一轮主要改「高德地图」**（Scar 0.13.26 歌词已通、不用动、别误伤）。**v11（2026-11-12 第二百零四批）已修「飞屏后 0.5s 闪退」= Java NPE**：SecondaryGuideOverlay.univSmallWindowChanged 对恒 null 的 layer 调 setVisibility（由 modder PresentationUIView.onSizeChanged 飞屏窗口 resize 触发，停转向卡的连带缺陷）→ 改成只记状态。**模拟器已验**：3s 自动飞屏到副屏黄框（deviceId=1003=displayId 3+1000、displayName='null'）、60s+ 不崩、crash buffer 空。**待真车验 3 件**：① 真车飞屏是否到 HUD 黄框、主屏无小窗、长时间导航不崩；② 罗盘「圈」是否还在（要不要去圈先问用户）；③ 车标观感。**权威文档 = `scar/AI交接文档.md`（2026-11-12 全量重写、唯一权威）「一、当前状态」+「二、下一轮主线：高德地图」（含待验证清单 / 测试步骤 / 打包命令 / 已知坑）+ `scar/README.md` §7 第二百零三批 + §10 顶部 11-12 快照 + `MEMORY.md` 下一步待办。**


配套 [Scar 新桌面](https://github.com/FanXia5280) 的日志抓取 + 云更新 iPhone App。
**本仓库只放 iOS 代码，Android 代码不在此仓库。**

## 功能
- 输入车机 IP → 拉 `http://车机IP:8889/log` 日志（车机端 `ScarLogServer` 常驻端点）
- 一键复制 / 分享日志 txt（微信等）
- 云更新（同 CarDash）：检查 → 弹窗 → 下载 IPA 到 `文件 → 我的 iPhone → Scar日志 → 下载` → 分享页导入 **LCsgn 自签名安装**

## 构建（GitHub Actions）
- 推 `main` 分支自动出 unsigned IPA（GitHub Release 的 `ScarLog-unsigned.ipa`）
- 本地构建：`xcodegen generate` → `xcodebuild -project ScarLog.xcodeproj -scheme ScarLog ...`

## 发布新版本（脚本化，⚠️ 别只 push GitHub 就停）

> 🔴 硬性要求（2026-10-26 用户明确）：push 后必须走完「查 tag → 下载 IPA → 推 Gitee 云更新」全流程，不能只 push 就完事。ScarLog 和 CarDash 一样都要推云。

1. **改版本号**：`project.yml` 的 `MARKETING_VERSION`（+ `CURRENT_PROJECT_VERSION`）
2. **push main** 触发 CI 出 unsigned IPA（Release tag = `build-{run_number}`，asset = `ScarLog-unsigned.ipa`）
3. **查最新 tag**（🔴 用 git，不用 Python 直连——本机常不开代理、`github.com` 会超时）：
   ```bash
   cd d:\IPA备份\scar-ios
   git ls-remote --tags origin        # 看最新 build-N
   ```
4. **下载 unsigned IPA**（走 gh-proxy 加速，落到 `_work\ipa<版本>\ScarLog-unsigned.ipa`）：
   ```bash
   cd d:\IPA备份
   python scar-ios\tools\fetch_ipa.py --tag build-N --ver 1.0.x
   ```
   （`--check` 只看 tag；`--wait --baseline build-N` 蹲新包；脚本带前台心跳 + 下载进度）
5. **推 Gitee 云更新**（写 `scar-ios-update.json` + `scar/ScarLog.ipa`，压平历史 + force push + 回读自检）：
   ```bash
   cd d:\IPA备份
   python scar-ios\tools\upload_release.py --ipa "D:\IPA备份\_work\ipa1.0.x\ScarLog-unsigned.ipa" --ios-version 1.0.x --notes "说明"
   ```
   ⚠️ 看到输出 **`[OK] 远端已就绪`** 才算发布完成（回读自检通过）。
6. App 内「检查更新」即可拉取

### 关键信息
- GitHub 仓库：`FanXia5280/1sajoz8`，asset = `ScarLog-unsigned.ipa`，tag = `build-{run_number}`
- 云更新清单：Gitee `cardash` 仓 `scar-ios-update.json`（`{version,url,size,md5,notes}`），IPA 存 `scar/ScarLog.ipa`
- 与 CarDash 同 Gitee 仓（`_work\gitee-cardash`）不同文件，互不干扰
- Gitee 配置在 `_env\gitee.txt`（TOKEN/OWNER/REPO）

</details>
