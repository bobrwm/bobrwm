# LEARNING.md

一条可独立执行的 BobrWM 学习路线。每一步都能单独运行并看到结果，顺序按"从纯核心往外扩"：先无依赖的算法与状态机，再构建产物与 UI 渲染，最后是代码级的端到端追踪与动手练习。

> 本路线只依赖 Zig 工具链和本仓库，不需要运行窗口管理器，也不使用任何命令行客户端。全部命令都在仓库根目录执行：`cd "$(git rev-parse --show-toplevel)"`。

## 约定

- 学习优先 **Debug** 构建；发布是 `-Doptimize=ReleaseFast`。
- 行号会随版本漂移，文中给出的近似行号仅作定位提示；用 `grep -n` 精确查找。
- 首次 `zig build test` 慢（要编约 30 个测试模块），之后走缓存很快。

## 阶段 A：纯核心（零依赖）

这些模块只 import `std` 和本项目模块，`zig test` 可直接运行。

### A1. 最小数据结构——事件环

```bash
zig test src/spsc_queue.zig
```

预期：`All 2 tests passed.`
读 `src/spsc_queue.zig`：单生产者单消费者队列，是主线程事件环与效果队列的基础。

### A2. 布局是纯函数

```bash
zig test src/tiling.zig
```

预期：`All 12 tests passed.`（含 `space.zig` 的测试）
读 `src/tiling.zig` 的 `computeLayout`：`layout(space, frame, windows, config) -> frames`。

### A3. 几何收敛（项目最难的部分之一）

```bash
zig test src/geometry.zig
```

预期：`All 19 tests passed.`
读 `observe` / `settle`：区分"BobrWM 自己写入"与"用户或外部改动"的归属，处理窗口异步 clamp/延迟通知。

### A4. 统一 reducer

```bash
zig test src/state.zig
```

预期：`All 138 tests passed.`
读 `src/state.zig` 的 `reduce`：所有事件在这里被归约为 `{ model, effects }`。

### A5. 按行为过滤单个主题

```bash
zig test src/state.zig --test-filter "workspace move"   # 预期 All 9 tests passed.
zig test src/state.zig --test-filter "focus"            # 预期 All 20 tests passed.
```

### A6. 全量健康基线

```bash
zig build test --summary all; echo "exit=$?"
```

预期：`exit=0`，`94/94 steps succeeded`。
冷构建会统计全部测试（约 785 个）；增量构建只统计本次实际重跑的测试。

> 阅读顺序建议：`ARCHITECTURE.md` 的 "Core equation / Invariants" → `src/state/model.zig` 的 `Event`/`Effect`/`Model` → 然后回看上面的测试。

---

## 阶段 B：构建与产物

### B1. 构建并检查签名

```bash
zig build
ls -la zig-out/Bobrwm.app/Contents/MacOS/
codesign -dv --verbose=2 zig-out/Bobrwm.app 2>&1 | head -4
```

预期：生成 `Bobrwm` 应用可执行文件，`codesign` 输出签名信息（未签名时可能只有 ad-hoc 信息）。

### B2. ReleaseFast 体积对比

```bash
zig build -Doptimize=ReleaseFast
ls -la zig-out/Bobrwm.app/Contents/MacOS/
```

对比 B1 的产物大小，体会 Debug 与发布构建的差异。

### B3. 渲染真实的菜单栏/设置界面（不需要运行核心）

```bash
zig build ui-preview
open zig-out/ui-preview
```

预期：生成 `menu-*.png / status-*.png` 与设置面板 PNG。
注意：它会**短暂闪现**一个真实 `NSMenu`（见 `AGENTS.md` 的 Preview 说明）。这是迭代菜单 UI 的推荐方式，不需要屏幕录制权限。

---

## 阶段 C：端到端追踪一条动作（以 `focus_right` 为例）

用 `grep -n` 定位（行号会漂移），按顺序读，串起"键位 → 事件 → reducer → 效果 → OS"：

```bash
grep -n 'pub const Action'                    src/config.zig
grep -n 'fn bind'                             src/config_apply.zig
grep -n 'fn handleHotkeyKeyDown'              src/main.zig
grep -n 'fn dispatchForHotkeyBinding'         src/main.zig
grep -n 'fn reduceFocusDirection'             src/state/reducer/command.zig
grep -n 'fn focusWindow'                      src/main.zig
```

调用链：

1. **配置/绑定**：`src/config.zig` 的 `Action` 枚举 + `src/config_apply.zig` 的 `bind`（或配置里的 `keymap.set`）。
2. **快捷键入口**：`src/main.zig` 的 `handleHotkeyKeyDown` → `dispatchForHotkeyBinding`。
3. **归约（纯逻辑）**：`src/state/reducer/command.zig` 的 `reduceFocusDirection`：选目标窗口、更新焦点记忆、产出 `focus_window` 效果。
4. **效果执行（碰 OS）**：`src/main.zig` 的 `executeStateEffect` 里 `.focus_window` 分支 → `focusWindow`（发 AX 调用）。
5. **验证**：

   ```bash
   zig test src/state.zig --test-filter "focus"   # 预期 All 20 tests passed.
   ```

再对照 `ARCHITECTURE.md` 的 `reduce(model, event) -> { next_model, effects }`，自己画出这条链路。

---

## 阶段 D：动手小练习

### D1. 给纯模块补一个单元测试

挑一个纯模块（如 `src/tiling.zig`），给现有函数补一个边界测试，然后：

```bash
zig fmt src/tiling.zig
zig test src/tiling.zig
zig build test
```

预期：新测试通过，且全量测试仍然 `exit=0`。

### D2. 实现一个小纯函数并自测

例如给 `src/tiling.zig` 的 `mirror` 加一个"镜像两次应回到原状"的对称性测试，或给 `src/geometry.zig` 的某个判据补一个反例测试：

```bash
zig fmt src/tiling.zig src/geometry.zig
zig test src/tiling.zig
zig test src/geometry.zig
```

预期：两个模块的测试全部通过。

---

## 代码导览（按此顺序读最省力）

| 模块 | 作用 |
|---|---|
| `src/spsc_queue.zig` | 事件环 / 效果队列 |
| `src/event.zig` | 平台事件的线格式（tagged bytes） |
| `src/state/model.zig` | `Model` / `Event` / `Effect` 定义 |
| `src/state.zig` | `reduce` 总调度 + 大量测试 |
| `src/state/reducer/*` | 各域归约：workspace / window / discovery / command / pointer / layout |
| `src/tiling.zig`、`src/geometry.zig` | 纯布局与几何收敛 |
| `src/main.zig` | 主线程事件循环、效果执行、平台编排（大而全；先看事件循环与 `executeStateEffect`） |
| `src/ax*.zig`、`src/skylight.zig`、`src/window_server.zig`、`src/app_queue.zig` | macOS 适配层（AX / SkyLight / CG / 每 App 队列） |
| `src/config*.zig`、`src/lua_sandbox.zig`、`src/helpgen.zig` | 配置、Lua 沙箱、文档生成 |
| `macos/src/*.swift`、`src/statusbar.zig` | Swift 外壳与 C ABI 边界 |

---

## 常见问题

- **首次 `zig build test` 很慢**：要编约 30 个测试模块；之后走缓存很快。缓存损坏时可 `rm -rf .zig-cache` 重来。
- **行号对不上**：用 `grep -n '<符号名>' src/...` 重新定位，别依赖本文的近似行号。
- **想真正把窗口管理器跑起来（可选，不是本路线必需）**：从 Finder/Spotlight 启动 `Bobrwm.app`，并在系统设置 → 隐私与安全性 → 辅助功能里授权；没有该权限时窗口管理与快捷键都不生效（日志会写 `accessibility not trusted`）。

## 进度清单

- [ ] A1 事件环测试
- [ ] A2 布局测试
- [ ] A3 几何测试
- [ ] A4 reducer 测试
- [ ] A5 过滤测试
- [ ] A6 全量测试
- [ ] B1 构建/签名
- [ ] B2 ReleaseFast
- [ ] B3 UI 预览
- [ ] C 追踪 focus_right
- [ ] D1 补单元测试
- [ ] D2 实现纯函数并自测
