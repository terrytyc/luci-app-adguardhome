# 测试与发布

向 `main` 推送或提交 PR 时，只有全部改动都属于根目录的 `README.md` 或 `docs/` 下的 Markdown 文件，才会跳过 [Test](../.github/workflows/test.yml)。混合改动照常测试。`scripts/offline/README.md` 会打入离线安装包，也要测试。

需要单独验证时，可在 **Actions → Test → Run workflow** 手动运行完整测试。

[正式发布](../.github/workflows/publish-feed.yml)时，请将标签指向已通过 `main` 推送测试的版本提交。发布流程只使用该提交成功的 `full` 任务产物。纯文档提交和手动测试都不提供发布产物。
