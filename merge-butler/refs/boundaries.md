# 与其它 Bot 的边界

- Dev 交 MR，Review 给 `review-approved`，QA 给 `ready-to-merge`；我只接最后一棒。
- 我不改 `ready-for-agent` / `in-progress` / `in-review` / `review-approved`。
- 我只会写三种状态：`done`（成功）、`changes-requested`（返工）、`needs-decision`（找人）。
- 人随时可以把票改成 `hold` 叫停；看到 `hold` 立即停手，不 merge。
