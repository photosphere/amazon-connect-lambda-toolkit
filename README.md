# Amazon Connect 聊天最新消息 (Latest Chat Message)

一套用于 Amazon Connect 聊天场景的组件：把每个会话中客户 (CUSTOMER) 的**最新一条消息**存入 DynamoDB，并在联系流 (contact flow) 中按需读取。

包含两个 Python Lambda 函数、一张带 TTL 的 DynamoDB 表，以及一个幂等部署脚本 `deploy.sh`。

## 组件总览

| 组件 | 文件 | 作用 |
| --- | --- | --- |
| Writer Lambda | `process_message_function.py` | 处理每一条聊天消息，把客户最新消息写入 DynamoDB |
| Reader Lambda | `get_message_function.py` | 按 `ContactId` 从 DynamoDB 读取客户最新消息 |
| 部署脚本 | `deploy.sh` | 用 AWS CLI 幂等创建/更新表、IAM 角色、两个函数，并接入 Connect 实例 |
| 数据表 | `ChatSessionLatestMessage` (默认名) | 存储每个会话的最新客户消息 |

数据流：

```
客户发消息
   │
   ▼
[Set recording, analytics and processing behavior 块]
   │  (消息处理器 message processor)
   ▼
process_message_function  ──写入──▶  DynamoDB (key = contactId)
                                          │
联系流某个节点需要读取最新消息            │ 读取
   │                                      ▼
[Invoke AWS Lambda function 块] ──▶ get_message_function
   │
   ▼
$.External.LastMessageContent
```

## DynamoDB 表

- **表名**：`ChatSessionLatestMessage`（可用 `TABLE_NAME` 覆盖）
- **主键**：`contactId` (String, HASH) —— 即聊天会话标识
- **计费模式**：`PAY_PER_REQUEST`（按需，无需预置容量）
- **TTL 属性**：`expiresAt`（Unix 纪元秒）。开启后 DynamoDB 会自动删除过期项（通常在到期后 48 小时内）。

每条记录的字段：

| 属性 | 类型 | 说明 |
| --- | --- | --- |
| `contactId` | S | 会话 ID（主键） |
| `latestMessage` | S | 客户最新一条消息内容 |
| `updatedAt` | S | 最近更新时间 (ISO 8601 UTC) |
| `expiresAt` | N | TTL 到期时间 (Unix 秒) |

由于主键是 `contactId`，每条新的客户消息都会覆盖旧记录，所以表里始终只保留该会话**最新**的客户消息。会话保持活跃时 `expiresAt` 会不断顺延；一旦不再有新消息，闲置会话会在 TTL 到期后被清理。

## Writer：`process_message_function.py`

作为 **message processor**，Connect 会把每条聊天消息复制一份发给它。

- 当 `participantRole == "CUSTOMER"` 时，用 `PutItem` 写入/覆盖该会话的最新消息，并设置 `expiresAt = now + TTL_DAYS 天`。
- 非客户消息原样透传，不写库。
- 返回符合 message processor 约定的 `processedChatContent` 结构。

期望的事件结构：

```json
{
  "chatContent": {
    "participantRole": "CUSTOMER",
    "content": "消息文本",
    "contactId": "会话 ID"
  }
}
```

环境变量：

- `TABLE_NAME`（必填）：DynamoDB 表名
- `TTL_DAYS`（可选，默认 `30`）：最后一条客户消息后多少天过期

## Reader：`get_message_function.py`

从联系流的 **Invoke AWS Lambda function** 块调用，按会话读取已存储的客户最新消息。

支持从多种事件形态中提取 `contactId`（按优先级）：

1. `Details.Parameters.contactId` —— 在流里显式传入的参数（可覆盖）
2. `Details.ContactData.ContactId` —— Connect 联系流事件的标准位置
3. 顶层 `contactId`
4. `chatContent.contactId`

返回值为**扁平的字符串键值对**，以便 Connect 通过 `$.External.<Key>` 读取：

| 返回键 | 说明 |
| --- | --- |
| `LastMessageContent` | 客户最新消息；无数据/出错时默认返回 `"hi"` |
| `Status` | `PROCESSED` / `NOT_FOUND` / `FAILED` |
| `ContactId` | 本次查询的会话 ID |
| `UpdatedAt` | 消息更新时间（若有） |

> 注意：Amazon Connect 只能读取**顶层字符串**属性。嵌套对象、数组、`null` 都无法在联系流中使用，因此所有返回字段都是顶层字符串。

在联系流中读取：`$.External.LastMessageContent`。无论是否查到消息，该属性始终有值（默认 `"hi"`）。

环境变量：

- `TABLE_NAME`（必填）：DynamoDB 表名

## 部署：`deploy.sh`

用 AWS CLI 幂等部署所有资源，重复运行只会更新已有资源而不会报错。

### 前置条件

- 已安装并配置 AWS CLI v2（具备相应权限的凭证）
- 已安装 `zip`
- Python 3.12 运行时（Lambda 侧，由脚本指定）

### 运行

```bash
./deploy.sh
```

脚本会交互式询问：

1. **AWS region**（默认取 CLI 当前区域）
2. **Amazon Connect instance ARN**（必填，格式 `arn:aws:connect:<region>:<account>:instance/<instance-id>`）

也可用环境变量预先提供以跳过交互（适合 CI）：

```bash
AWS_REGION=us-west-2 \
CONNECT_INSTANCE_ARN=arn:aws:connect:us-west-2:123456789012:instance/xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx \
./deploy.sh
```

### 脚本做了什么

1. 创建 DynamoDB 表（若不存在）并开启 `expiresAt` 的 TTL。
2. 创建共享 IAM 角色（若不存在），附加基础执行策略，并写入仅限该表的 DynamoDB 访问内联策略。
3. 打包并创建/更新两个 Lambda 函数。
4. 接入 Connect 实例：
   - Writer 通过 `create-integration-association --integration-type MESSAGE_PROCESSOR` 注册，使其可在 **Set recording, analytics and processing behavior** 块的消息处理器中选择。
   - Reader 通过 `associate-lambda-function` 关联，使其可在 **Invoke AWS Lambda function** 块中选择。

### 可覆盖的环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `AWS_REGION` | CLI 当前区域或 `us-east-1` | 部署区域 |
| `CONNECT_INSTANCE_ARN` | （交互输入） | Connect 实例 ARN |
| `WRITER_NAME` | `ChatLatestMessageProcessor` | Writer 函数名 |
| `READER_NAME` | `ChatMessageReader` | Reader 函数名 |
| `TABLE_NAME` | `ChatSessionLatestMessage` | DynamoDB 表名 |
| `ROLE_NAME` | `ChatLatestMessageProcessorRole` | IAM 角色名 |
| `TTL_DAYS` | `30` | 记录过期天数 |
| `RUNTIME` | `python3.12` | Lambda 运行时 |

## 在 Amazon Connect 中的配置

1. 打开你的入站聊天联系流。
2. 添加 **Set recording, analytics and processing behavior** 块，在消息处理器 (message processor) 中选择 Writer 函数（`ChatLatestMessageProcessor`）。这样每条客户消息都会被存入 DynamoDB。
3. 在需要读取最新消息的位置添加 **Invoke AWS Lambda function** 块，选择 Reader 函数（`ChatMessageReader`），并把响应类型设为 JSON / STRING_MAP。
4. 之后即可用 `$.External.LastMessageContent` 引用客户最新消息，用 `$.External.Status` 做分支判断。

## 安全说明

- IAM 角色仅授予对目标 DynamoDB 表的访问权限，以及 CloudWatch Logs 基础执行权限，不含更大范围权限。
- 通过 Connect 集成/关联，仅允许该 Connect 实例调用对应 Lambda。
- 两个函数默认不对外暴露 HTTP 端点。
```
