# oneui_tombstone 原生引擎（C）

这是 [oneui_tombstone](../oneui_tombstone) 墓碑模块的可选**原生引擎**，用 C 实现，
用 `/proc` 扫描 + cgroup v2 freezer 冻结后台/缓存应用，逻辑与模块里的 `engine.sh`
完全等价，但不再每轮 fork 多个子进程，性能和加固程度与 ZapCore 同级。

## 为什么单独放这

`tombstone.c` 需要交叉编译成 arm64 的 Android ELF，而模块本身是纯 shell、可直接刷。
装了原生的 `tombstone` 二进制后，`service.sh` 会优先用它；没有它就回退到 `engine.sh`。

## 编译（任选其一）

### 方式 A：Linux / macOS / WSL / Git Bash

```bash
# 先装好 Android NDK，并设置（指向某个 NDK 版本目录）
export ANDROID_NDK_HOME=~/android-ndk-r27c

sh build.sh
```

### 方式 B：Windows（PowerShell）

1. 装 Windows 版 Android NDK（Android Studio → SDK Manager → SDK Tools → NDK）。
2. 设置环境变量 `ANDROID_NDK_HOME` 指向 NDK 版本目录（例如
   `C:\Users\你\AppData\Local\Android\Sdk\ndk\27.x.xxxx`），或把它加进 PATH。
3. 运行：

```powershell
powershell -ExecutionPolicy Bypass -File build.ps1
```

编译成功后会在本目录生成 `tombstone`，并自动复制到 `../oneui_tombstone/tombstone`。

## 打包刷入

编译后把模块目录打成 zip（**让 `tombstone` 与 `module.prop` 同级**）：

- 命令行（zip）：`cd .. && zip -r oneui_tombstone_v1.1.0.zip oneui_tombstone`
- Windows 也可直接右键 `oneui_tombstone` 文件夹 → 压缩为 zip（注意 zip 根目录直接是
  `module.prop`、`service.sh`，不要多包一层文件夹）。

刷入后到模块 WebUI → 「冻结日志」，看到这行即代表原生引擎生效：

```
[..] 引擎启动（PID=xxx，freezer=/sys/fs/cgroup/freezer/oneui_tombstone，模式=v2）
```

## 说明

- `tombstone.c` 仅依赖 bionic libc，无任何第三方库，交叉编译零依赖。
- 编译参数是 `-O2 -s -Wall`；如遇 NDK 版本差异告警，可去掉 `-Werror`（本脚本未加）。
- 阈值/名单等行为与 `engine.sh` 一致，改动配置即时生效（引擎每轮重读）。