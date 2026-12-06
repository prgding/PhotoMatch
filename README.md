# PhotoMatch

一款原生 macOS 本地以图搜图工具。输入头像、截图或裁剪后的图片，在系统照片图库或本地文件夹查找原图。

**当前版本为 1.2.0**。支持 macOS 13 及以上，本次在 Apple Silicon 上构建、测试。

## 功能

- 选择、拖入或从剪贴板粘贴图片；截图中可手动框选头像。
- PhotoKit 读取系统照片图库；也能递归搜索本地文件夹。
- 多尺度区域匹配：根据颜色布局和局部结构对齐裁剪图、缩放图及 JPEG 压缩图。
- 两阶段匹配，实时显示相似指数前 20 名和匹配位置；可暂停、继续、停止，保留已有候选。
- 原图预览、文件日期、尺寸、导出未修改的原始照片。图库结果可在照片 App 中定位，本地文件可在 Finder 中定位。

## 低负载保护

默认构建使用 C++ 在 CPU 上匹配照片，并按以下规则控制负载。

| 项目 | 策略 |
| --- | --- |
| 同时读取/匹配照片 | 1 张，utility 优先级 |
| 初筛 | 256px，优先缓存缩略图，最短启动间隔 120ms，处理后至少休息 60ms |
| 精细比对 | 最多 48 张候选，640px，最短启动间隔 320ms，处理后至少休息 150ms |
| 系统繁忙/内存警告/温度偏高 | 自动进一步限速 |
| 系统负载达到逻辑核心数的两倍、温度压力严重 | 自动暂停；恢复后继续 |
| 内存压力严重、应用内存达到 768 MiB、温度压力危急 | 自动停止，保留已发现候选 |
| 搜索期间打开详情 | 只显示当前缩略图，停止/完成后可手动加载清晰预览或导出 |
| 退出 | 取消活动搜索；关闭最后一个窗口也退出 |

通过 `./build.sh --fast` 可选择 1.0.0 的快速扫描方式，初筛最多并行处理 4 张，精筛最多并行处理 3 张，最多保留 64 张精筛候选。快速版的 Vision 比对仅微调部分高相似候选的排序。上表的自动限速和资源压力保护适用于默认构建。

以上保护是保守的启发式规则，不是对系统服务开销的硬性资源隔离；真实图库/I/O/iCloud 状态会影响性能。极小裁剪、大幅旋转或严重变形仍可能无法命中。分数用于排序，并非原图命中概率。

## 使用

打开 PhotoMatch，导入参考图片（截图建议先框选）。选择照片 App 或文件夹，点击开始。首次访问照片 App 时需在 macOS 中授权读取图库。默认不从 iCloud 下载缺失图像，仅当需要时开启下载选项。

点击候选图片查看匹配区域和导出原图。点「在照片 App 中定位」可以打开匹配的照片。首次定位时，macOS 可能要求允许 PhotoMatch 控制照片 App。

不需要账号或额外的运行时依赖。程序只读取照片，不修改、上传图库，也不保存图片索引到磁盘。关闭窗口或按 Command+Q 退出。

## 运行日志

应用左侧及菜单栏提供 **打开运行日志**，目录：

```
~/Library/Logs/PhotoMatch/
```

日志按应用会话创建，记录时间、开始/结束阶段、累计数量、跳过数量、读取/匹配耗时、系统负载、应用内存占用、应用 CPU 占用、温度压力、内存压力、自动限速/暂停/停止及用户操作。日志不包含照片名称、照片路径、标识符、图像数据、原始 EXIF 或个人账户信息；每个日志文件限 512 KiB。系统强制关机时最后少量日志可能未写入。

## 构建与安装

需要 Xcode（本次构建使用 27.2）、Python 3，以及钥匙串中团队 `89TZ36T2GT` 的有效 Apple Development 签名身份。

```bash
./build.sh
```

默认编译、签名、校验并安装到 **`/Applications/PhotoMatch.app`**。签名规则固定应用标识、证书类型和开发团队，可以在同团队证书续期后沿用。如果已运行旧版，请先退出。若本机安装的是原名为「寻图」的应用，安装器会验证签名身份并将其替换为 PhotoMatch。

测试构建到其他可写路径：

```bash
./build.sh "$PWD/Build/test/PhotoMatch.app"
./build.sh --fast "$PWD/Build/test-fast/PhotoMatch.app"
```

安装已经构建并签名的 app：

```bash
./scripts/install-app.sh /path/to/PhotoMatch.app
```

这里的 Apple Development 签名供团队本机开发使用。分发给团队外用户时需采用适用的 Developer ID 签名与公证流程。

## 测试

测试不需要访问系统照片图库。安装/构建后：

```bash
# 检查自动限速、暂停、取消等规则
/Applications/PhotoMatch.app/Contents/MacOS/PhotoMatch --guard-self-test

# 完整合成图像回归（额外需要 Python 3、Pillow、NumPy）
./Tests/run_tests.sh /Applications/PhotoMatch.app
```

默认版和快速版都运行同一套回归测试，覆盖 15 项保护与控制检查及 5 类图像变换（每轮 59 张合成候选）。

## 工程结构

- `Sources/LocalMatcher.cpp`：原生多尺度区域匹配。
- `Sources/Imaging.swift`：ImageIO、PhotoKit、图像读取及取消。
- `Sources/SearchEngine.swift`：扫描、精细匹配与结果排序。
- `Sources/PhotosLocator.swift`：按 PhotoKit 标识在照片 App 中定位选中的结果。
- `Sources/Diagnostics.swift`：日志、资源监控、限速与保护。
- `Sources/SearchModel.swift` / `Sources/Views.swift`：搜索状态、SwiftUI 界面及导出。
- `Tests/`：仅生成合成数据的回归测试。
- `build.sh`、`scripts/signing.py`、`scripts/install-app.sh`：构建、签名、验证、安装。
