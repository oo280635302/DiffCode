---
name: difkit-standalone-runtime-verify
description: 在只有 CommandLineTools、没有 XCTest 的 macOS 环境下修改 DiffCode 的 DifKit 后，编写并运行独立 Swift 验证脚本做运行时断言，再增量打包安装应用。
allowed-tools:
  - Bash
  - Read
  - Write
  - Edit
  - Grep
  - Glob
---

# DifKit 独立运行时验证与增量打包

本机只有 CommandLineTools、没有 `XCTest.framework` 时，`swift test` 编不过。按项目约定，单元测试照样要写进 `Tests/DifTests`，但这只能保证代码能编译。新逻辑要靠一个链接了已编译 DifKit 的独立 Swift 脚本真正跑一遍断言，才算验证过。本技能覆盖的流程是：编译、写脚本、链接运行、回归、打包安装、汇报。

## 0. 确认环境

```bash
xcode-select -p                      # 输出 /Library/Developer/CommandLineTools 时适用本技能
ls /Library/Developer/CommandLineTools/SDKs/   # 找 MacOSX26*.sdk（例如 MacOSX26.5.sdk）
```

- 不要用 `MacOSX27*.sdk`。它的 SwiftUI `@State` 宏依赖 `SwiftUIMacros`，CLT 里没有这个插件。
- 必须加 `--build-system native`。默认的 swiftbuild 后端会去调用 `metal` 编译 SwiftTerm 的着色器，而 CLT 里没有 `metal`。

## 1. 编译 DifKit（debug）

```bash
SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk \
  swift build --build-system native 2>&1 | tee /tmp/difbuild.log
grep -E "error:|warning:" /tmp/difbuild.log | sort -u
```

- 要求 **0 错误、0 警告**，因为 DifKit 开着 StrictConcurrency。如果有警告，用 `git diff --name-only` 判断它所在的文件这次有没有改过。原本就有的警告可以留着，但汇报时要写明"已有、未触碰"。
- 全量编译比较慢，可以放到后台跑，期间去同步更新 `Tests/DifTests` 里受影响的用例。

### 编译卡住时的排查

如果很久没有 `swiftc` / `swift-frontend` 进程，说明 swift-build 多半卡在依赖解析或二进制产物下载上：

```bash
ps aux | grep -E "swift-(build|frontend)|swiftc" | grep -v grep
lsof -p <swift-build PID> | grep -iE "lock|artifacts"
```

- 常见原因是在等 Sparkle 等二进制 artifact 的下载锁。处理步骤：
  1. 结束卡住的进程。
  2. 用 `curl` 把 zip 下载到一个**新建的空目录**。
  3. 用 `shasum -a 256` 算出校验和，与 `Package.swift` / `Package.resolved` 里声明的 checksum 比对。
  4. 一致后才放进 SwiftPM 的 artifact 缓存目录，然后重新编译。
- 校验和不一致时不要放进缓存，要停下来报告给用户。

## 2. 补单元测试

- 把新增逻辑的 XCTest 用例写进 `Tests/DifTests`，旧断言受新行为影响的要同步更新。
- 这些测试本机跑不了。汇报时要如实写"`swift test` 未运行"。

## 3. 编写独立验证脚本

脚本放在仓库外的独立目录里，比如 `/tmp/difverify/`，按改动主题分文件，例如 `verify_theme.swift`、`verify_markers.swift`。之后每一轮改动都要把它们重跑一遍做回归。

模板如下：

```swift
import Foundation
import AppKit
@testable import DifKit

var passed = 0, failed = 0
func check(_ cond: Bool, _ msg: String) {
    if cond { passed += 1 } else { failed += 1; print("FAIL:", msg) }
}

// —— 先把 async 结果取出来，再断言 ——
let value = await someAsyncAPI()
check(value == expected, "描述这条断言")

print("passed=\(passed) failed=\(failed)")
exit(failed == 0 ? 0 : 1)
```

写脚本时的要点：

- **用顶层代码，不要加 `-parse-as-library`**。单文件的顶层脚本本身就是入口，加了这个参数会编不过。
- **不要在 `check(...)` 里直接写 `await`**。如果参数是 autoclosure 就不允许这样写，要先赋给变量再断言。
- **按测试夹具的方式搭对象**。先到 `Tests/DifTests` 里找对应的 fixture，照抄它的初始化顺序。比如有的对象必须先设置好 `settings` 再调用 `attach`，漏掉会在运行时崩溃。崩溃时去崩溃点看看缺了哪个前置条件。
- **属性是只读的就换个方式模拟**。例如没法直接改 `lines`，就新建一个文档对象来模拟"插入行"。这样还能顺带验证跨文档的缓存复用。
- 调用 API 前先用 Grep 确认方法名和签名，不要凭记忆写（比如文件索引接口叫什么）。
- 文件系统相关的验证用 `FileManager` 在临时目录里建真实的夹具。涉及只读原则时，断言执行前后目录内容完全一致，并且没有生成 `.git` 或 `index.lock`。
- 依赖外部语言服务器（如 `gopls`）的功能，先用 `which gopls` 确认本机有没有。有的话就建一个临时 Go 模块做端到端验证，可以顺便记一下耗时。
- 绘制类功能做一次离屏渲染存成 PNG，用 Read 工具打开亲眼看位置、颜色和方向。要注意坐标系是否翻转，别多翻一次。

## 4. 链接 DifKit 并运行

```bash
SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
BUILD=.build/arm64-apple-macosx/debug
OUT=/tmp/difverify

# 去掉 App 入口的 main.swift.o，避免和脚本的 main 冲突
grep -v 'DifAppStore.build/main.swift.o' \
  "$BUILD/DifAppStore.product/Objects.LinkFileList" > "$OUT/objs.txt"

swiftc -sdk "$SDK" -target arm64-apple-macosx14.0 \
  -I "$BUILD/Modules" \
  -Xlinker -filelist -Xlinker "$OUT/objs.txt" \
  "$OUT/verify_xxx.swift" -o "$OUT/verify_xxx"

"$OUT/verify_xxx"
```

- 链接时报缺少系统框架符号的，补上对应的 `-framework`，比如 AppKit、WebKit、Carbon。也可以用 `swift build -v` 看真实的链接命令，照抄里面的框架和 `-F` 参数。
- 要求输出 `failed=0`。有失败时先判断是实现的问题还是脚本写错了，再修。
- **回归**：把之前各轮的验证脚本全部重新编译（DifKit 变了，必须重链）并运行，确认都还通过。

## 5. 增量打包安装

```bash
Scripts/build-app.sh --dev --install
```

- 脚本内部已经处理了 26 SDK 和 native 构建系统，可以直接执行。
- 脚本最后如果因为给 `dif` 命令建软链接时 `/usr/local/bin` 没有写权限而报错退出，属于非致命问题。确认 `/Applications` 里的应用已经更新就行，可以对比修改时间，并用 `codesign -dv` 检查签名。汇报时要写明这一点。
- 如果当前会话就是 DiffCode 内置 Agent 启动的，**不要自己退出或重启应用**，否则会话会跟着被关掉。要提示用户自己按 ⌘Q 再重新打开。
- 如果改过用户偏好（`defaults write`），要提醒用户重启前别在设置里动这些项，否则会被覆盖。

## 6. 汇报

按 AGENTS.md 的要求，回复里只用自然语言描述效果，不贴代码，也不列代码文件。至少写清楚这几项：

- 用户能看到的效果，以及触发方式。
- 编译结果：错误和警告的数量，已有警告标明"未触碰"。
- 运行时断言：通过几项，覆盖了哪些场景，回归是否通过。
- `swift test` 没有运行，单元测试已补充或更新。
- 打包安装的结果，以及需要用户自己重启。
- 目前的限制、本机环境被改动的地方（字体、偏好、缓存）、改动还没有提交。

## 常见坑速查

| 现象 | 处理 |
|---|---|
| `metal` 找不到 / SwiftUIMacros 缺失 | 用 MacOSX26 SDK，并加 `--build-system native` |
| 编译几十分钟没有编译器进程 | 检查 artifact 下载锁；手动下载、校验后放进缓存 |
| 脚本加了 `-parse-as-library` 编不过 | 去掉这个参数，用顶层代码 |
| autoclosure 里不能写 `await` | 先取值，再断言 |
| 链接时符号重复（`_main`） | LinkFileList 里去掉 `DifAppStore.build/main.swift.o` |
| 运行时崩溃 | 对照测试 fixture 补齐初始化顺序，例如先设 settings 再 attach |
| 打包脚本最后软链接失败 | 非致命，确认应用已更新后在汇报里说明 |