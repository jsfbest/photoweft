# Syncthing 参考与本工具调度

参考官方源码：https://github.com/syncthing/syncthing/blob/main/lib/model/folder.go
事件接口：https://docs.syncthing.net/rest/events-get.html
状态接口：https://docs.syncthing.net/rest/db-status-get.html

本轮源码审查基线为 `main` 提交 `604b5e166b54a78d5d33e0d8c6aa118880a5614e`（2026-12-06）。重点查看了 `lib/model/folder.go`、`folder_summary.go`、`progressemitter.go`、`lib/events/events.go`、`lib/watchaggregator/aggregator.go`、`lib/scanner` 和 macOS FSEvents 后端。

本轮查阅后的应用方向：

- 变化触发工作、重复通知合并为待办，避免同一批工作叠加。
- 状态转换由任务结果驱动，错误恢复先核验，不能只改界面文字。
- UI 读取内存状态快照，不为了显示进度持续扫描数据库。官方 db/status 文档明确提醒其 CPU／内存开销。
- 空闲等待事件，失败及未匹配项目退避；保留低频完整核对作为补偿。

本工具使用 PhotoKit 变化通知，不能照搬普通文件目录的监视方式，更不能直接扫描 Photos 私有数据库。只读关联暂停可以在严格条件下核验后恢复；删除保护、批量警报和未确认请求不复制 Syncthing 的通用错误自动复位行为。

当前统一性能规则：关联总进度低于90%为自动高性能，达到90%进入自动低功耗。持续高性能开关保存在原状态文件中，新字段可选，旧缓存不重建。配置变化会保留到下一批，不会被正在结束的旧批次覆盖。高性能批次最多32个项目／64个查询、读取2路／查询4路；低功耗最多10个项目／25个查询、读取和查询各1路。没有待办不会空转。

高性能处理中每秒刷新内存快照，低功耗处理中约10秒，批次完成和权限／连接事件即时刷新；空闲不持续轮询数据库。系统低电量和电源读取限制仍适用。

CLI：`immibridge performance auto`、`immibridge performance high`；`status --json` 返回当前模式和强制高性能开关。

## 源码对照

已经采用：

- Syncthing 对重复调度信号采用 1-buffer 合并。本工具通过 `ForwardChangeDebouncer` 合并 PhotoKit 连续变化，等待 3 秒稳定，并在连续变化 30 秒后强制进入处理。
- Syncthing 在扫描完成后才按实际变化调度后续工作。本工具先提交本批校验值，再查询服务器；照片库快照在读取前后不一致时丢弃未提交批次并保留已保存进度。
- Syncthing 的目录遍历并发有上限，并依据平台和 CPU 调整。本工具按 iCloud／PhotoKit 成本固定高功耗最多 2 路原片读取、4 路只读查询，低功耗各 1 路。
- Syncthing 只在有活动工作期间限制进度事件频率。本工具处理中按高低功耗每秒或约每 10 秒刷新，空闲时等待 PhotoKit、权限、连接和批次完成事件，不持续扫描数据库。
- Syncthing 的失败等待从批次完成时刻安排。本工具的未命中重试和 `lastCompletedAt` 也改为使用批次实际完成时间，避免慢批次缩短等待。
- Syncthing 汇总状态时会限制计算频率。本工具 GUI 和 CLI 只读取内存快照，不因查看状态另行探测 Immich 或 Photos。

后续值得评估：

- 把当前 `busy + activity` 字符串逐步收敛成明确状态机，减少界面措辞与实际任务阶段不一致的可能。
- 为 PhotoKit 变化观察增加可观测的重新注册／健康检查，类似 Syncthing watcher 的失败状态，但保留现有 30 分钟审计作为补偿。
- 只有在独立测试证明安全时，才考虑为周期审计加入抖动和自适应计算预算；单机部署目前没有必须迁移的收益。

不照搬：

- Syncthing 的普通同步错误会自动恢复重试；本工具的任何关联异常或删除不确定性都保留安全暂停，并需要重新核验。
- Syncthing 在 watcher 队列溢出时退化为全量扫描；本工具不会把“全量快照缺少某个 ID”直接当作删除证据，仍要求 PhotoKit 删除事件、稳定快照、健康基线和人工审核。
- Syncthing 会根据 CPU 数使用更多哈希并发；本工具受 iCloud 下载、功耗和 PhotoKit 资源读取约束，保持较小的固定上限。
