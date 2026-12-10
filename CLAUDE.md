# 说明

- 始终用中文回复用户，包括解释、总结和提问。
- 代码、命令、提交信息可以保持英文。
- 直接在 `main` 上提交并推送，不要创建或推送其他分支。
- 动手前先读 `README.md`：`rule/` 与 `vps/node-setup.sh` 被客户端和节点按 URL 引用，不改名、不挪；
  `rule/AI_NonCN.list`、`Google_DeepMind.list`、`Pornhub.list` 由 Actions 每天生成，手改会被覆盖，要改就改转换脚本。
- `mihomo.yaml`、`shadowrocket.conf` 推送后由 Sub-Store 自动拉取（见 README「客户端配置」），不用手动同步；`mihomo.yaml` 的订阅占位符、`shadowrocket.conf` 的 `[MITM]` 这两行不得改动，否则 Sub-Store 拒绝输出。
