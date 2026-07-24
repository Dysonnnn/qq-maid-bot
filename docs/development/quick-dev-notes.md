# 快速开发注意事项

面向日常开发的速查笔记，只记录高频、易忘、不在别处集中说明的事项。详细架构、部署、排障以 [../DEVELOPMENT.md](../DEVELOPMENT.md)、各 crate README、`Makefile`、`runtime/config/.env.example` 和源码为准。

## 一、优化 target/ 构建目录体积

`target/` 很容易堆积到数 GB，主要来自 dev profile 的完整 debug 信息、历史依赖缓存和多 crate 产物。从「清理」和「减少生成」两个方向处理。

### 一键优化脚本

仓库已提供 `scripts/optimize-target.sh`，底层用 `cargo-sweep` 清理不再需要的缓存产物：

```bash
# 首次需要先安装 cargo-sweep（或带 --install 自动装）
cargo install cargo-sweep

# 一键优化：清理已卸载依赖产物，并展示前后体积对比
bash scripts/optimize-target.sh
# 等价 Makefile 入口
make optimize

# 其他子命令
bash scripts/optimize-target.sh size            # 仅展示 target/ 各层占用
bash scripts/optimize-target.sh sweep           # 清理 lockfile 中已不再安装的依赖产物
bash scripts/optimize-target.sh sweep-time 30   # 清理 30 天前的产物
bash scripts/optimize-target.sh clean-dev       # 只清 debug 产物，保留 release
bash scripts/optimize-target.sh clean-release   # 只清 release 产物，保留 debug
bash scripts/optimize-target.sh clean           # 全量 cargo clean（下次编译全量重来）
```

### 减少产物体积（治本）

- **日常用 `cargo check` 替代 `cargo build`**：只做类型检查不生成可执行文件，`target/` 体积最小；只在要跑/部署时才 `cargo build --release`。
- **只构建需要的 crate**：例如 `cargo build -p qq-maid-gateway-rs --release`，避免全 workspace 产物堆积。
- **共享 target 目录**：多项目/多分支复用同一份编译结果，设 `export CARGO_TARGET_DIR=/path/to/shared/target`。
- **开启 sccache**：`export RUSTC_WRAPPER=sccache`，缓存编译结果减少重复产物（或 ccache）。
- **限制 debug 信息**：根 `Cargo.toml` 的 `[profile.dev]` 已设 `debug = 0`（关闭调试符号；实测从 4.1G 降到 990M）。需调试时临时改回 `debug = true`。也可改用 `split-debuginfo = "unpacked"` 把符号拆到单独文件便于清理。

### 定期维护

- 把 `cargo sweep --installed` 纳入定时任务，自动清掉不再依赖的缓存。
- 确认 `.gitignore` 已忽略 `target/`，避免误提交。
- 快速定位占用：`du -sh target/*` 看各 profile，`du -sh target/debug/deps/* | sort -rh | head` 看具体 crate。

## 二、其他常用开发动作

- `make test`：workspace 的 fmt 检查、测试与 check（不等同 CI 的 clippy / `--all-features` / release 构建）。
- 只影响单 crate 时优先用 `make test-common` / `test-llm` / `test-core` / `test-gateway` 做局部检查。
- 修改 `scripts/*.sh` 至少跑 `bash -n 脚本` 做语法检查。
- 代码改动提交前按影响范围执行对应格式化、测试与 `cargo check`；涉及启动/配置/依赖/QQ 事件/外部模型调用时再跑本地启动或诊断。
- 不要在默认分支 `master` 直接提交；功能分支完成、提交后创建 PR，不要自行合并。
