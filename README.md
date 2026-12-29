# sms-forwarder

Linux 上的 Zig 短信转发服务。通过 ModemManager 的系统 D-Bus 信号接收短信，向指定的完整 URL 发送 JSON POST。支持 CLI、HTTP 和 D-Bus 发短信以及号码黑名单。

## 编译和安装

已使用 Zig 0.17.0-dev.1422+e863bf3be 验证。交叉编译 Fedora ARM64 版本：

```sh
zig test main.zig -lc
mkdir -p dist
zig build-exe main.zig -target aarch64-linux-gnu -lc -O ReleaseSmall -femit-bin=dist/sms-forwarder
```

在 Linux 本机编译可以省略 `-target aarch64-linux-gnu`。将生成的 `dist/sms-forwarder` 复制到设备，在文件所在目录运行：

```sh
sudo dnf install -y ModemManager systemd-libs curl
sudo systemctl enable --now ModemManager
chmod +x sms-forwarder
sudo ./sms-forwarder
```

先选 **3** 配置推送，再选 **1** 安装或更新。选项 1 写入 `/usr/local/bin/sms-forwarder` 和 `/etc/systemd/system/sms-forwarder.service`，启用并重启服务。已有自定义 unit 请先备份。之后用 `sudo sms-forwarder` 管理。旧的 `sms` 脚本不会自动替换。如果旧脚本另外启动了转发服务，请停用旧服务以免重复推送。

## 推送配置

选项 3 依次输入完整 URL、可选 Bearer Token（仅令牌值）、JSON 模板。可直接粘贴多行 JSON，最后一个括号闭合后按回车提交。字符串内的实际换行会自动转为 `\n`，配置文件仍按单行保存。回车沿用当前值，输入 `-` 清空令牌。将 YOUR_INSTANCE 和 YOUR_TARGET 换成自己的实例名和目标 ID：

```json
{"instance":"YOUR_INSTANCE","type":"direct","target":"YOUR_TARGET","text":"[msg]"}
```

`[msg]` 是短信原文，`[number]` 是发件人。占位符置于 JSON 字符串内，可重复使用，会自动转义。旧模板的 `{text}`、`{number}` 和 `{msg}` 仍可用，其中 `{msg}` 包含发件人和正文。服务只按原 URL 提交，20 秒超时，HTTP 2xx 视为成功。

配置文件为 `/etc/sms_forwarder.conf`，每行一个键值，不要用 shell 执行。修改后重启服务。预览只渲染 JSON，不发请求。

```sh
sudo sms-forwarder preview 10010 '测试短信'
sudo sms-forwarder send 10010 'hello'
sudo sms-forwarder block 10010
sudo sms-forwarder unblock 10010
sudo journalctl -fu sms-forwarder
```

黑名单存放在 `/etc/sms_forwarder_blacklist.conf`，只比较数字。完全一致或较短号码至少四位且是较长号码的后缀时跳过推送。

## 本地 HTTP API

选项 4 配置 `API_BIND`、`API_PORT`、`API_PREFIX` 和 `API_TOKEN`。默认监听 127.0.0.1:8900。API_TOKEN 留空时沿用推送 TOKEN，两者都为空时禁用 HTTP API。建议为本地 API 单独配置令牌。将 API_BASE 设为本地服务的完整基础地址（含前缀）。以下两个接口都需要认证，若前缀为 /sms/，路径改为 /sms/api/...。状态接口的 webhook 字段为是否已配置的布尔值。

```sh
curl "$API_BASE/api/status" -H "Authorization: Bearer $API_TOKEN"
curl "$API_BASE/api/send_sms" -H "Authorization: Bearer $API_TOKEN" \
  -H 'Content-Type: application/json' -d '{"number":"10010","text":"hello"}'
```
