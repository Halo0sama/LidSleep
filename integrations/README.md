# LidSleep Harness Bridge

把任务生命周期转换成 macOS 防空闲睡眠请求。LidSleep v0.4.3 可直接识别名称以 `LidSleep Agent: ` 开头的请求，智能和仅任务模式均支持。请让 LidSleep 保持运行并启用合盖即眠。是否合盖睡眠、忽略哪些应用、任务结束后的延迟都由 LidSleep 决定。

## DeepSeek Harness

在本目录执行以下命令，参数只写已经初始化的 profile 名称。

```sh
/usr/bin/python3 install-deepseek.py desktop headless
```

脚本将插件复制到用户的 `~/Library/Application Support/LidSleep/plugins/dsh-lidsleep/` 下，备份并更新对应 profile 的 `cordis.patch.yml`。支持 DSH_HOME。无需 pnpm，不改动安装包。适用于 DSH 默认的块式 YAML 配置。安装前若已通过 bundle 装过此插件，请勿重复接入。已有标准 nightowl 行会被停用以免重复保活，保留原配置。桌面可热加载，命令行下次启动生效。

适配器监听 agent 创建、状态变化、销毁。每个宿主进程按实时注册表统计 running 状态，包括后台 Agent。任一 Agent 在运行就持有一条请求，最后一个回到 idle 或销毁后释放。忙时每 10 秒复核一次。若 Harness 在等用户输入时仍报告 running，也会继续保活。桌面与 CLI 分别持有，LidSleep 按名称合并显示，忽略规则同时影响两者。

```sh
pmset -g assertions | grep 'LidSleep Agent:'
cat "$HOME/Library/Application Support/LidSleep/last-deepseek-desktop.json"
```

第二条输出仅为上次观测的进程号、时间、运行数量，退出后可能过期。插件不发送网络请求，不写入提示词或聊天内容。停止接入可执行以下命令，保留备份及插件文件。

```sh
/usr/bin/python3 install-deepseek.py --remove desktop headless
```

## 其他 Harness

每个宿主选择下列一种接法。名称以字母或数字开头，最长 64 字符。同名共享 LidSleep 规则，建议使用稳定且唯一的产品名。环境要求为 macOS 和可用的 /usr/bin/python3，Node 适配器使用 ESM。

### Node.js 插件

```js
import { createActivity } from './bridge.mjs'
const activity = createActivity('My Harness')
// 将这三处调用绑定到宿主的对应事件
activity.set('unique-task-id', true)   // 任务开始
activity.set('unique-task-id', false)  // 成功、失败或取消
activity.dispose()                     // 插件卸载
```

多个并行任务必须使用不同 ID。相同 ID 重复上报不增加计数。任务 ID 只在内存中使用。宿主异常退出会关闭管道，下游进程自动释放请求。

### 任意支持子进程的语言

启动 `/usr/bin/python3 -I /绝对路径/agent-activity.py stream "My Harness"`，将标准输入连接到宿主独占的管道。任务期间保持写端打开，不用发送内容。结束时关闭管道并等待进程退出。不要将写端传给其他子进程。

### 命令式 Hook

将开始、结束命令注册到宿主，每次从标准输入传入一条 JSON。以下示例须在同一长驻宿主下执行。

```sh
echo '{"session_id":"s1","turn_id":"t1"}' | /usr/bin/python3 -I agent-activity.py hook "My Harness" start
echo '{"session_id":"s1","turn_id":"t1"}' | /usr/bin/python3 -I agent-activity.py hook "My Harness" stop
echo '{"session_id":"s1"}' | /usr/bin/python3 -I agent-activity.py hook "My Harness" end
```

start 创建或更新会话。stop 在轮次匹配时释放，end 强制结束该会话。并行任务使用不同 session_id。Hook 按宿主进程存活情况清理，适合直接派生命令的长驻宿主。若中间启动器先退出，优先用管道方式。状态目录为用户的 LidSleep/harness-activity，文件名使用会话摘要，内容包含进程标识及轮次标识。宿主如不支持上述接口，需要编写生命周期适配器。

## 验证

在源码项目根目录运行 `node --test Tests/bridge.test.mjs` 和 `/usr/bin/python3 -B -m unittest discover -s Tests`。DeepSeek 测试使用真实 dsh headless、独立临时 HOME 和回环地址模型响应，检查系统断言的创建和释放。有已构建的 LidSleep.app 时还会检查只读探针。测试不触发系统睡眠。
