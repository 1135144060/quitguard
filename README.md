# QuitGuard — macOS ⌘Q 防误触

> 零权限拦截 ⌘Q。默认**完全屏蔽**，也可切成「连按两次才退出」。
> A tiny menu-bar app that guards ⌘Q — no Accessibility / Input Monitoring permission required.

手一滑按到 ⌘Q，正在编辑的东西就没了。QuitGuard 把 ⌘Q 截下来：按一下只会弹一句提示，程序纹丝不动。

```text
⌘Q  →  完全屏蔽（默认，按了没反应）
⌘Q  →  连按两次才退出（1.2 秒内）
```

## 为什么不需要任何权限

用的是 Carbon 的 `RegisterEventHotKey` 全局热键：系统把 ⌘Q 这个组合**直接路由给 QuitGuard**，前台 App 根本收不到这个按键 —— 所以既不需要「辅助功能」，也不需要「输入监控」。

常见的实现是 `CGEventTap`，那条路在 macOS 26 上行不通：系统只对有开发者签名/公证的 App 弹授权窗，ad-hoc 自签的 App 请求会被静默丢弃，连「已拒绝」都不记录。（实测结论见 `legacy/ax_tap.swift` 里的注释与发行说明。）

## 安装

### 方式一：下载现成包（推荐）

到 [Releases](https://github.com/1135144060/quitguard/releases/latest) 下载 `QuitGuard.app.zip`（Apple Silicon + Intel 通用），解压后拖进 `/Applications`，双击运行。

首次运行若提示「无法验证开发者」，在 **系统设置 → 隐私与安全性** 里点「仍要打开」。

### 方式二：从源码构建

需要 Xcode Command Line Tools（`xcode-select --install`）。

```bash
git clone https://github.com/1135144060/quitguard.git
cd quitguard
./install.sh
```

`install.sh` 会编译（`UNIVERSAL=1` 出双架构）、ad-hoc 签名、安装到 `~/Applications` 并启动。

## 使用

菜单栏出现 `⌘Q🛡` 图标。点开可以快速切换「⌘Q 处理方式」，也可以打开 **设置窗口**（`⌘,` 或双击 `QuitGuard.app`）。

| 模式 | 行为 |
|---|---|
| **完全屏蔽**（默认） | ⌘Q 无效，顶部提示「⌘Q 已被屏蔽」 |
| 连按两次才退出 | 按一下只提示，1.2 秒内再按一次才退出 |
| 关闭防护 | 释放热键，⌘Q 恢复原生 |

**设置窗口**里可以调：

- 处理方式（三选一）
- 按键时显示提示（关掉后完全静默）
- **隐藏菜单栏图标**：不想占着菜单栏就关掉它。隐藏后双击 `QuitGuard.app` 即可重新打开设置窗口
- 开机自启（`SMAppService`，不需要密码）

提示 1.1 秒后自动消失。所有设置立刻生效并记住。

**注意**：屏蔽模式下想退出某个 App，用它的菜单「文件 → 退出」，或先把模式切成「关闭防护」。

## 卸载

```bash
./uninstall.sh
```

若开过开机自启，再去 **系统设置 → 通用 → 登录项** 里移除 `QuitGuard` 残留项。

## 局限

- 需要在跑；它没运行时 ⌘Q 是原生行为（安全默认）。
- Carbon 热键只发「按下」、不发「松开」，所以做不了「长按 400ms」，只能做「连按确认」。
- 全局抢占意味着**所有** App（含访达）的 ⌘Q 都被接管。
- 少数 App 自定义的 ⌘Q 语义（例如某些编辑器的「关闭窗口而不退出」）会被统一成系统退出。

## 开发

```
hold.swift            主程序：Carbon 热键 + 菜单栏 + 登录项
build.sh              编译打包签名
install.sh            构建并安装
uninstall.sh          卸载
legacy/ax_tap.swift   CGEventTap 旧实现（macOS 26 下拿不到授权，已弃用，留作参考）
```

日志：`/tmp/quitguard.log`

## License

MIT
