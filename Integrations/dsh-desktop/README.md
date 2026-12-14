# DeepSeek Harness desktop connector

This is an opt-in local plugin for the DeepSeek Harness desktop host. It uses the host's native workspace registry, session controller and session persistence. Merely starting a CLI conversation in a directory does not prove native project membership.

## Connecting

In FlyBox open **设置 → 平台接入 → DeepSeek Harness → 复制桌面接入提示词**. Give that prompt and the [bridge specification](../AGENT_CONNECT.md) to an agent that can inspect your installed desktop version. Have it review this `connector.mjs`, verify the desktop plugin interface, create a persistent random worker UUID and submit a version-1 pairing request declaring project support only after verification. In FlyBox, confirm the matching short code and map it to **DeepSeek Harness**. No account credentials should be requested.

The connector expects its existing authorized worker UUID in a private local `~/.flybox-bridge/desktop/config.json` file, in the form `{"workerId":"<approved UUID>"}`. Use the supported desktop host plugin configuration for your version to load this file's companion `connector.mjs`. Do not change system permissions or the host's other configuration; review and approve any plugin installation yourself. The included module does not install itself.

On an approved grant the connector publishes its heartbeat and handles native project/session and turn operations. It does not automatically start the DSH app, access its account secrets or replay uncertain sends. If the host API differs or the connector cannot verify membership, keep it offline until fixed.

```sh
node --test Integrations/dsh-desktop/connector.test.mjs
```

This is an isolated fixture test, not a real model task.
