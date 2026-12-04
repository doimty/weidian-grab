# WeidianGrab 0.10.1

微店买家版 7.9.62 / iOS15+ / RootHide。悬浮面板用于选择购物车目标、设定时间和最高实付金额；执行路径直接调用 App 原生网络 Service，不模拟点击，不调用订单页的提交按钮方法。

## 使用

1. 打开购物车刷新数据。任务卡自动带入已勾选的商品，并实时跟随你在微店里的勾选、取消、数量与规格变化；点商品卡也可手动指定某个条目。
2. 主界面只有商品、开抢时间、最高实付金额（含运费）和一个“准备抢购”按钮。时间与金额直接在主卡点开修改。
3. 核对确认框后才设置任务。确认框列出并发路数、重试设置（默认“开 · 到点后 60 秒内”）、时钟模式和后台保活方式。
4. 右上角“···”：并发（单路/双路/四路）、详情页直提、**失败自动重试**开关（默认开，持久化）、**重试时长** 10 / 30 / 60（默认）/ 120 秒、去广告。
5. 设置后可以切到别的 App 或锁屏，任务继续执行（见“后台说明”）。悬浮卡显示倒计时、当前第几次提交、最近一次错误和剩余重试时间。

## 去广告（0.9.19 起）

默认开启，可在“···”里随时关闭，开关会持久化。

实现是**显示层屏蔽**：不删数据、不改账号、不拦截微店自己的业务请求。

- 开屏：`WDBSplashManager` 的展示与物料拉取入口直接返回“不展示”，同时不再预下载开屏素材。
- 首页付费卡片位：卡片注册时拒绝 `*CpcCard` / `*GoldenADCard` / `*SplashAdCard` 这类付费卡；未注册的类型渲染时得到空卡片并被跳过，不占位。

依据来自解密样本的方法签名：`+showSplashIfNeeded` 返回 BOOL，`-registerCard:withCardType:` 参数为 Class 与 long long。所有 hook 都做 ABI 校验；类或选择器缺失时跳过并计入 `installFailures`，不会因版本差异崩溃。

范围限制：WindMill / 穿山甲 / 广点通等 SDK 仍在进程内，本版只挡微店自己的展示与注册入口；IM 会话营销位和服务端运营位内容尚未覆盖。

## 对时

这是**读取微店已有的时钟校准缓存**，不是新增联网校时接口、NTP 测量或网络 RTT 补偿。任务卡及“···”中可查看来源与状态。

- 原生 `currentServerTime` = 手机 Unix 毫秒 + `timeOffsetMS`。对时换算为 `本地执行时刻 = 所选服务端时刻 - 偏差`，不是人为提前一秒。
- 只有原生 `serverTimeMS` 样本存在、最近十分钟更新、读取稳定且偏差合理才使用它。零偏差也必须有有效样本。
- 仅有历史缓存、样本过期、方法 ABI 不匹配或时钟变动时，明确显示“本地时间”，不伪称已同步；确认框列出本次采用的模式。
- 点击确认时重新核验展示过的偏差；若改变则需要重新确认，不悄悄换时刻。任务冻结本地到期时间，后续刷新只影响新任务。
- 设定时刻前再次核对有效样本：偏差变化超过 500 ms 时按新样本改定本地执行时刻；样本不可用时沿用设定时的偏差。**都不取消任务。**
- 计时基准改为包含睡眠时间的单调时钟（`CLOCK_MONOTONIC`），锁屏/休眠不再被误判为“系统时间变化”。只有手机墙钟真的跳变（>1 秒）时才让旧样本失效、改按手机本地时间继续执行，并在事件与任务说明里写明原因；`SignificantTimeChange` 通知（午夜、时区变化也会触发）只在确有跳变时才回退。
- 原生源码在 `status.code == 40` 的响应校正分支调用 `updateServerTime:`，正常请求未必产生新样本。读取缓存不会强制触发该分支。

这种复用可减少已知本地时差带来的错位，但没有测出网络单程延迟、服务端时钟绝对误差或开售业务节点偏差；不保证毫秒精度、抢购结果或库存。不会在设定时刻之前提前创建订单。

## 并发与重试

**重试（默认开）**：到点后，在所选窗口（默认 60 秒）内持续提交，直到成功、遇到明确的终止原因或窗口结束。

- 每一波约间隔 0.3 秒（加 0–60 ms 随机抖动）。单任务最多 200 次 CreateOrder 调用（安全上限，含所有路数）。
- 每次失败都读取原生 `WDNErrorDO`（`code` / `msg` / `message` / `errorMsg`，类型逐个校验；`originError` 读 NSError 的 domain/code/描述），写入事件和任务说明，例如“第 7 次：当前人数过多（2001）”。
- **停止**：接口成功；消息包含 售罄 / 库存不足 / 已抢光 / 已下架 / 不存在 / 限购 / 超过购买 / 已购买 / 已达上限 / 收货地址 / 实名 / 风控 / 验证 / 协议；窗口结束；达到 200 次上限；用户取消。
- **继续重试**：其他所有情况——人多、繁忙、稍后再试、系统异常、网络/传输错误（`originError`）、超时。
- 一波 8 秒没有返回时不再等待，直接发下一波；旧请求的回调保持注册，任何时刻迟到的成功都会立即停止全部重试并报告成功（并提示可能有额外订单）。
- 连续 5 次失败后，或消息提示“刷新/变化/重新确认”时，先重新 ConfirmOrder 刷新确认模型再继续。
- 关闭重试时只提交一次（到点后 5 秒宽限内）。

**仍然必停的安全门**：确认金额超过最高实付、商品/SKU/数量与选择不一致、没有唯一可用的支付按钮、需要同意协议 / 滑块验证 / 补充收货地址。

**并发**：默认单路。双路/四路会在每一波为同一购物车模板发出 2/4 个独立 CreateOrder 请求，各自持有独立的请求与确认模型副本。

**重复订单风险（重要）**：结果未知（超时、在途）的请求可能已经在服务端生成订单。重试、并发和迟到成功都可能产生**额外的未付款订单**；插件不支付、不打开支付链接，但请到微店订单列表核对并取消多余订单。服务端是否去重**尚未验证**。

回执字段：`concurrentLanes`、`successCallbacks`、`completedRequests`、`pendingRequests`、`attempt`、`createCalls`、`lastError`、`retryWindowEndsAt`。首个成功即报 `apiSucceeded`（`pendingRequests` 为仍在途的请求数）；窗口结束时仍有在途请求为 `unknown`，迟到结果会补记一次。

最多提前十二小时设置，原始商品 ID、地址等参数只在当前进程内存。App 重启不自动恢复交易任务。数据/时间改变后需重新确认。

## 自动流程

```text
已设置（开始后台保活）
  → 设定时刻前五秒 ConfirmOrder（晚设置或晚唤醒则立即开始）
      · 确认出错/超时：每约 0.5 秒重试，直到设定时刻
      · cannot_submit（未开放）：等到设定时刻再确认
  → 校验：商品/SKU/数量匹配、金额不超上限、唯一可用支付按钮、无协议/验证/地址要求
  → 设定时刻直接 CreateOrder
      · 还没有有效确认或仍 cannot_submit：每约 0.3 秒重新确认，一开放立即创建
  → 失败可重试：约 0.3 秒后下一波；5 次连续失败或提示刷新时先重新确认
  → 成功 / 终止消息 / 安全门 / 窗口结束 / 200 次上限 → 停止，停止后台保活
```

手机在设定时刻处于休眠、醒来时仍在重试窗口内，会立即确认并提交；超过窗口则不再提交。时间以确认框明确显示的原生缓存校正或手机时间为准，不宣称绝对服务器同步或硬实时。

协议判断与微店控制器一致：只看原生 `getRealAgreementInfos` 筛选后的协议；该结果非空且 `isAgreementChecked` 为 false 时停止。原始 `agreement_info_list` 非空不再单独触发阻止。插件不代设同意状态；如微店确实要求确认，会提示“此订单有交易协议待确认，请在微店确认页查看”。

## 后台说明

0.10.0 起，切后台、锁屏、休眠**都不会取消任务**，执行不依赖微店在前台：

- 任务设置后到结束前，插件申请 `beginBackgroundTask`（到期时立即续期）；若微店 Info.plist 的 `UIBackgroundModes` 含 `audio`，同时以 `Playback + MixWithOthers` 循环播放一段静音音频（不打断其他 App 的声音）。任务结束即全部停止。
- 悬浮卡如实显示：“后台保活：音频”表示锁屏也能持续运行；“后台保活受限，约30秒”表示微店未声明后台音频或音频会话启动失败，iOS 一般只给约 30 秒后台时间，之后进程可能被挂起——回到微店时若仍在重试窗口内会立刻继续/补发。
- 详情页直提需要页面本身：微店不在前台时**暂停**（不取消），回到前台后若仍在 30 秒宽限内继续。
- App 被系统杀掉或重启后不恢复交易任务（模型只在内存中）。

**创建已发出后：** 取消任务会停止后续重试，但已发出的请求无法撤回；仍有在途请求时结果为 unknown，迟到结果会补记。接口成功不等于支付成功。插件不打开返回的支付链接，但所选服务端支付方式本身可能有效果（例如极速支付），以微店实际订单为准。

**创建已发出后：** 取消本地任务不代表撤单。等待结果期间不覆盖任务；超时为 unknown，不自动重试，迟到结果可补记。接口成功不等于支付成功。插件不打开返回的支付链接，但所选服务端支付方式本身可能有效果（例如极速支付），以微店实际订单为准。

## 原生参数与 ABI 依据

- 购物车观察 `fetchDataSucceed:(BOOL)ok cartListDO:(id)model`，保留 BOOL/object ABI 校验，修复旧版 `objc_retain(0x1)`。
- 每条购物车记录以 cartId/shop/item/SKU 共同索引，避免同商品不同规格覆盖。
- 原生 `itemIdCountSku` 的 token 为 `itemId_count_sku_payType`；VM 初始化把第四段解析为字符串 `price_type`。保留原 `priceType` 和 `payType` 分别采集，映射以反汇编证据为准，不按字段名称猜。
- 使用 `VDTradeConfOrderViewModel initWithRequest:` 的纯本地 token 解析生成 typed requestDO；不调用跳转/领券方法。
- Confirm 回调为 `void (^)(BOOL,id,WDNErrorDO*)`，返回原始字典，转换为 `VDTradeConfirmOrderDO` 后再校验。
- 创建入口 `+[VDTradeConfOrderService createOrderRequestDO:confirmOrderDO:result:]`，原生链路为 Thor POST，默认生产路由 `vbuy/CreateOrder/1.0`，由 App 取当前时间签名。
- 不调用 Controller 的成功回调或支付管理器，不手工重放 Cookie 请求。

确认接口是否接受当前默认收件信息、实际未开售商品返回的业务错误/状态、抢购成功率和最终订单号结构仍需真实业务验证。本轮调试不生成真实订单或付款。

## 测试与构建

`Tests/cart_preheat_mock.m` 连接真正的生产 `WDGCart.m` / `WDGOrderService.m`，仅把 App 类和网络接口换成本地 Foundation fixtures（重试节奏按比例压缩）。覆盖 BOOL Hook、不同 SKU、空选择、token 构造、开售时序、预热确认出错重试、cannot_submit 持续确认至开放、人多重试后成功、售罄等终止消息、传输错误重试、挂起波次后发下一波且迟到成功停止全部、窗口结束、5 次失败后刷新确认、后台状态不再取消、晚唤醒补发、金额/模型拒绝、取消、超时与重复/迟到响应。`Tests/task_gate_test.c` 覆盖“后台不取消、详情页暂停、晚唤醒窗口”。

```sh
clang -fobjc-arc -fblocks -Wall -Wextra -Werror -Wno-unused-parameter \
  -framework Foundation Tests/cart_preheat_mock.m WDGCart.m WDGOrderService.m \
  -o /tmp/cart-preheat-mock
/tmp/cart-preheat-mock
make clean && make package THEOS_PACKAGE_SCHEME=roothide FINALPACKAGE=1
python3 scripts/validate_deb.py packages/com.koudai.weidian.grab_0.10.1_iphoneos-arm64e.deb \
  --version 0.10.1 --expected-sdk 16.4 --output manifest.json
```

固定 roothide/theos `88506b2c22e9e07dd4ed055f23c9e398a117a2c7`、arm64+arm64e、最低 iOS15。SDK归档名16.5，元数据实际16.4。CI先执行模拟/门控测试，再出精确包并核验依赖、filter、脚本与哈希；完整日志随产物保存。

配置/脱敏摘要和任务事件在 App 沙盒 `Library/Application Support/WeidianGrab/`。完整模型、原始接口响应不落盘。诊断导出不含原始 Cookie、地址或支付URL。
