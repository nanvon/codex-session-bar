# Codex Session Bar

在 macOS 版 **Codex 桌面端**输入框上方显示当前会话的统计条，随对话实时更新，不修改 Codex 原应用文件。

## 显示指标

- **生成速度**：当前或本轮生成速率（`t/s`）
- **首字时间**：请求发出到首个输出的时间
- **上下文占用**：已用上下文及占比（高占用时自动变色提醒）
- **缓存命中率**：累计缓存读取占总输入的百分比
- **累计 token**：当前会话累计 token 数
- **耗时**：本轮耗时与累计耗时
- **会话花费**：按模型单价估算的美元花费

## 环境要求

- macOS 14.0+
- 已安装 Codex 桌面版（`com.openai.codex`）
- Xcode Command Line Tools（用于编译 Swift）

## 安装

```bash
git clone https://github.com/nanvon/codex-session-bar.git
cd codex-session-bar
./scripts/install.sh
```

安装脚本会完成编译、将 `CodexSessionBar.app` 复制到 `~/Applications/`，并注册为登录自启的后台服务（无菜单栏图标）。首次安装如果 Codex 正在运行且未开启调试端口，脚本会提示是否重启一次 Codex 以生效。

## 卸载

```bash
./scripts/uninstall.sh
```

脚本会停止后台服务并移除自启配置与应用本体；自定义价格文件 `~/.config/codex-session-bar/prices.json` 会保留，可按需手动删除。

## 自定义模型价格

首次安装后会自动生成配置文件：

```text
~/.config/codex-session-bar/prices.json
```

可按百万 token 美元单价填写 `input`、`cacheRead`、`output`，保存后立即生效。

## 实现方式

后台助手通过 macOS 辅助与调试端口（`127.0.0.1` CDP）向 Codex 页面注入轻量统计条，并结合本地 rollout 日志计算精确 token 与花费，仅在本地运行，不上传任何数据。

## License

[MIT](LICENSE)
