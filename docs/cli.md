# Mac 状态 App 与 CLI

当前安装版支持正式服务的正向删除与恢复，Mac 上传独立控制且默认关闭。CLI 不接受密码、API Key、正式服务解锁参数，也不会独立加载照片库、凭据或删除状态文件。

## 启动与状态

先启动状态 App。CLI 通过当前用户专用的本地 Unix socket 控制同一个引擎；不开放网络端口。开发目录下使用：

```bash
./scripts/immibridge status
./scripts/immibridge status --json
./scripts/immibridge --help
```

该脚本使用 Swift 构建并运行命令行程序。也可通过 `swift build -c release` 构建独立的 `immibridge` 可执行文件。App 中可复制带有准确 `--endpoint-file` 路径的状态命令。默认寻找本开发版的 App Support 路径；如果旧构建留下了过期路径，请使用 App 提供的准确路径。

状态查询只读本机状态，不探测 Immich，也不读取 Photos。任务返回“已提交”不表示完成，应继续查看 `status` 和 `logs`。当前 CLI 不自动启动 App。若存在安全暂停，`status` 的 `lastFailure` 会保存最近失败的时间、阶段、安全摘要、错误域／码、底层码和尝试次数；纯文本模式同时输出这些内容，且不包含响应正文、URL 或凭据。

## 服务与独立开关

```bash
./scripts/immibridge service pause
./scripts/immibridge service stop
./scripts/immibridge service start
./scripts/immibridge service restart
./scripts/immibridge matching off
./scripts/immibridge matching on
./scripts/immibridge deletion off
./scripts/immibridge deletion resume --confirm
./scripts/immibridge upload off
```

以上服务指 Mac 本地引擎，和 NAS 上的 Immich 服务无关。暂停、停止均停止后台调度；停止取消正在执行的任务，但保留 App 和状态通道。正在传输的远端请求可能已经到达服务器，必须保留“结果未确认”状态并核验。重启引擎不会清除安全暂停、未确认请求、操作日志或累计限额。关闭整个 App 后，CLI 无法控制；重新启动 App 时删除执行默认重新关闭。

匹配只负责只读关联；删除、Mac 上传各自独立。开启删除或上传必须添加 `--confirm`。Mac 上传默认关闭，正常新增备份继续由官方 Immich 客户端完成。`upload run --confirm` 还要求上传开关开启及所有现有安全检查通过。

安全暂停后，GUI 的“检查并继续删除…”与 `deletion resume --confirm` 使用同一入口：重新核验当前账号、Photos 快照、回收站及累计限额，检查通过后开启正向删除与恢复。检查本身不会修改远端资产，后台后续可以执行安全计划。只读请求遇到超时、断网、DNS、TLS、连接中断或 HTTP 429／5xx 时最多尝试 3 次，间隔 1 秒和 3 秒；DELETE、恢复及可能已生效的写请求不会自动重发。检查最终失败、期间再次停止或修改设置、存在结果不明的删除／恢复请求，均继续停删。大量删除警报必须审核具体清单，不能通过此按钮绕过。关联进度、操作历史和累计限额保留；Mac 上传设置不变。

## 短时间大量删除警报

```bash
./scripts/immibridge settings get
./scripts/immibridge settings set --window-minutes 10 --percent 1
./scripts/immibridge settings set --daily-guard off
./scripts/immibridge settings set --daily-guard on --daily-count 150 --daily-percent 3 --daily-remote 300
```

默认规则：滚动 10 分钟内，累计删除的逻辑照片严格超过健康图库基线的 1%，冻结整份计划，等待人工判断。默认 24 小时保护同时开启：累计超过 100 张、健康基线 2% 或 200 个远端资源时冻结。这些值均为阈值，不是等待删除的时间或检查间隔。

`--daily-guard off` 只关闭 24 小时累计规则；滚动窗口百分比、异常停删和请求核验保护仍生效。固定单批 25 张及短窗口 50 个远端资源限额已移除。关闭后 24 小时数量、百分比和远端资源值保留，重新开启时继续使用。修改设置使旧计划失效，不解除已有暂停。

GUI 和 CLI 修改同一设置。GUI 未编辑的表单跟随 CLI 更新；尚未保存的编辑保留并显示冲突，重新载入当前设置后再保存。

## 只读检查与人工审核

```bash
./scripts/immibridge check
./scripts/immibridge match --full
./scripts/immibridge preview
./scripts/immibridge plan --json
./scripts/immibridge matches --limit 5000 --json
./scripts/immibridge conflicts --limit 5000 --json
./scripts/immibridge history --limit 100
./scripts/immibridge logs --limit 100
```

`matches` 列出全部关联与管理状态。可靠关联在当前账号与照片库检查通过后自动纳入管理，实际删除由删除总开关、源删除证据及安全检查控制；无需逐批手工接管。旧数据库保留原有校验值与映射，在下次正常检查时自动纳入，明确保留的资源不重新接管。单次显示上限 5000，更多项目可在 GUI 查看或导出。旧版 `adopt` 命令为兼容保留，正常同步不需要使用。

以下为命令格式，ID、摘要、审核凭证必须来自当前真实预览，不能使用示例占位值直接执行：

```text
immibridge adopt --review-token TOKEN --confirm
immibridge keep --review-token TOKEN --confirm
immibridge apply --plan UUID --fingerprint HASH --confirm
immibridge cancel-plan --confirm
immibridge reconcile
immibridge enroll --confirm
immibridge rebaseline --confirm
```

首次基线、重建、接管和保留冲突均需要明确确认；重建要求关闭删除。执行绑定当前计划 ID、摘要、期限和账号／图库范围，执行器会再次检查。任何检查异常停止后续删除。结果不明的请求保持待核验，不能通过停止、重启或开关循环绕过。`reconcile` 只读核验；观察到资产仍存在不能证明之前的超时请求永远不会完成。

`open-web` 打开当前已配置且通过环境限制的 Immich 网页；不控制 NAS 服务。

## 返回码与权限边界

| 返回码 | 含义 |
|---|---|
| 0 | 请求成功；长任务可能只是已提交 |
| 2 | 命令或参数错误 |
| 3 | App 未运行或连接路径已过期 |
| 4 | 本地通信失败 |
| 5 | App 拒绝操作 |

本地目录为当前用户专用，socket 和端点文件权限 600，连接验证同一用户及会话标识。CLI 无独立状态写入器。相同请求 ID 的最近 100 个变更请求不会重复执行，但它不是跨进程重启的永久去重协议。命令行输出不包含凭据；映射、文件名和日志仍属于私人数据。

## 验证与未完成验收

`./tests/safety/run.sh` 运行单元测试、拦截网络的上传链路、真实控制模型和本地 socket／CLI 测试。它不访问正式 Immich 或正式 Photos。原生 GUI 的隔离预览另行人工操作核验。

正式接入前仍需在专用测试账号与测试图库中完成签名 App 权限、PhotoKit/iCloud、真实 Live Photo、通知交付、休眠唤醒及功耗验收，并用可丢弃的 Immich 资产完成真实回收站／恢复测试。当前不得据此宣称正式环境安全验收完成。

## 未关联原因核验与资源分类

`immibridge diagnose` 提交只读服务端核验；任务结束后用 `immibridge diagnostics --limit 1000 --json` 获取结果。GUI 提供同一核验入口。原文件名（含不同扩展名）只用于查找候选；不会自动生成关联或删除许可。结果区分相同内容的正常资产、回收站资产、外部图库、同名但内容不同，以及当前账号中没有查到候选。核验包含回收站，且过滤其他账号与仅名称部分相似的结果；候选过多时拒绝宣称完整结论。

日常重试只包含没有静态主资源／普通视频关联的源照片，以及缺少必需 Live Photo 视频的资源。其他媒体版本只检查一次，源照片变化后的新内容会重新检查；编辑调整数据不作为媒体查询。旧缓存与所有已有映射保留，GUI／CLI 均按同一分类展示照片数量与其他资源详情。

## 多安装身份与大图库核验

新安装默认 bundle ID 为 `org.photoweft.app`，可在构建时用 `BUNDLE_ID` 指定。`immibridge status --bundle-id org.example.PhotoSync` 选择该实例；`--bundle-id` 和 `--endpoint-file` 互斥。默认发现保留旧安装兼容路径，会跳过进程／socket 已不存在的陈旧入口；发现多个有效实例时拒绝猜测目标，要求显式选择。CLI 不读取任何安装的 Keychain 或照片状态文件。

`diagnose --limit N`（默认 1000，最多 5000）限定本次源照片范围；`diagnostics --limit N` 限定返回条数，`totalItems` 表示源范围总数。结果显示已检查数量、总范围和生成时间，部分范围或尚未运行不能声称完整核验。候选检索按服务端 `nextPage` 分页并校验递增；达到单次候选检索上限时明确报错，不把首批结果当作完整结论。
## 历史资源无法访问时的处理

`immibridge missing --json --limit 5000` 只列出此前已确认移入回收站、现无法访问的历史资源；清单完整时提供 `reviewToken`。Immich 可能无法区分资产已清理和读取权限变化，必须先核实账号、权限及具体资源。

确认这些历史资源无需再自动处理后，使用 `immibridge archive-missing --review-token TOKEN --confirm`。GUI“删除与恢复”中有同一操作。程序再次核验后归档本地记录，保留全部映射和操作历史，不写远端、不解除停删，也不自动开启删除。清单或状态变化、网络／鉴权错误、结果不明的请求都会阻止归档。之后需独立执行已检查的删除恢复流程；不要为消除警报而随意归档。
