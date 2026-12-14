# Gemini CLI for FlyBox

This adapter uses [Gemini CLI's official local ACP mode](https://geminicli.com/docs/cli/acp-mode/). It is not Gemini for macOS, and sessions do not appear in that app.

1. Run `/usr/bin/python3 -B worker.py login` in macOS Terminal. Use the official Gemini CLI interface to select **Sign in with Google** if needed. Then `/quit` to return to Terminal. FlyBox does not receive Google credentials.
2. Run `/usr/bin/python3 -B worker.py serve`. In FlyBox, use **设置 → 平台接入**, match Gemini CLI's displayed code, then choose **允许接入**. This is the distinct `local.flybox.gemini-cli` agent.
3. Keep the Terminal window open while working. Control-C stops the connection; you can revoke it in FlyBox. No automatic startup, account login, or permissions changes.
4. Select **Gemini CLI** in an unbound group. This adapter does not advertise project support: it does not pretend ACP's `cwd` parameter is a confirmed project binding. Session ownership and deduplication IDs are local; no prompt or result is saved by the worker. CLI keeps its own usual session history.

Only explicit native Gemini CLI approval settings are followed. The ACP client cancels per-tool approval requests instead of silently approving them. For sensitive work, handle approvals in your own interactive CLI. In its isolated connector workspace, the resumed CLI history is accessible from Terminal with `/resume`. To open the native CLI in that same workspace, use the `login` command again; it does not force re-authentication if you're already signed in.

Adapter installation does not access the Gemini desktop account or clipboard. The test `/usr/bin/python3 -B test_worker.py` uses only a mocked ACP process.

## 模型选择

普通 ACP 会话成功启动后，连接器会显示该原生会话返回的模型列表；不会为拉取清单单独登录或创建会话。尚未收到列表时，可先使用原生默认值。若指定模型，创建／恢复后必须得到准确匹配的原生型号回执，否则不派单。
