# IMG2SVG Toolkit

把百度的 [Unlimited-SVG](https://github.com/baidu/Unlimited-SVG)（图片 → 可编辑矢量图）封装成一个**能直接在浏览器里用、边生成边画**的本地工具：
左边丢一张图，右边实时看着 SVG 一笔一笔被画出来，代码同步往下滚。

不依赖云端 API，模型跑在自己机器上（GGUF + llama.cpp，Apple Silicon 走 Metal）。

![绘制中：上方实时预览，下方同步 SVG 源码](docs/split-02-drawing.png)

## 它解决什么问题

Unlimited-SVG 本身只给了两个 Python 推理脚本（`infer_hf.py` / `infer_vllm.py`），写死了 CUDA，
而且必须等整段 SVG 生成完才能看到结果。这个项目补上三件事：

1. **能在 Mac / 纯 CPU 上跑**：换成 GGUF 量化权重 + 打了补丁的 llama.cpp，Metal 或 CPU 都行；
2. **实时可视化**：模型是流式吐 token 的，前端把"半截 SVG"补全后逐帧重绘，看起来就像人在画；
3. **一个能用的界面**：选图 / 拖入 / ⌘V 粘贴，调温度与最大 token，预览 + 源码双栏，一键下载 SVG。

## 特性

- 图片 → 分层、可编辑的 SVG（`<g>` / `<path>` / 渐变 / clipPath，可在 Illustrator、Figma、Inkscape 里改）
- **流式实时绘制**：视觉编码完成后约 15 秒开始出图，之后 100+ token/s 持续作画
- 预览与源码上下分栏，可拖拽改比例，源码自动滚到底
- 界面主题：右上角「浅色 / 深色 / 自动」（自动＝跟随系统），选择记在 localStorage
- 纯本地推理，不上传图片；支持局域网访问（`HOST=0.0.0.0`）
- Apple Silicon 默认 Metal 全卸载（`-ngl 99`），Intel Mac 自动退到 CPU

## 工作原理

```
浏览器 ──POST /api/generate（图片 + 温度 + max_tokens）
   │
   ├─ FastAPI（app.py）
   │    · EXIF 校正 → 透明压白 → 等比缩放 → 灰底补成 2048×2048
   │    · 转成 data URI，带提示词 " SVG:" 发给 llama-server（stream=true）
   │    · 把每个增量 token 包成 SSE 事件转发回浏览器
   │
   ├─ llama-server（patched llama.cpp，:8081）
   │    · mmproj 视觉塔把 2048² 图压成 1024 个视觉 token
   │    · 3.3B MoE 解码器（每 token 激活约 0.5B）流式输出 SVG
   │
   └─ 前端（static/index.html）
        · 累积文本里 <svg … 到光标处：截到最后一个 ">"，用标签栈补齐未闭合节点
        · 120ms 一帧重绘到画布 → "边画边显示"
        · 同一份文本同步写进下方源码窗格
```

> 为什么必须自定义 llama.cpp：官方模型用的是社区新增的 `unlimitedsvg` 视觉投影器类型，
> 上游 llama.cpp 不认识，会报 `unknown projector type: unlimitedsvg`。
> 仓库里的 `patches/llama.cpp-unlimited-svg.patch` 只是给 ggml 图和 mtmd 加了支持，
> 与后端无关，Metal / CPU 都能吃。

## 目录结构

```
IMG2SVG-Toolkit/
├── app.py                      # FastAPI 后端：预处理 + SSE 转发
├── static/index.html           # 单文件前端（无构建步骤）
├── run.sh                      # 一键起 llama-server + 网页
├── scripts/
│   ├── setup.sh                # 一次性准备：conda 环境 + 模型 + 编译引擎
│   └── download_models.sh      # 只下模型（约 2.9 GB）
├── patches/
│   └── llama.cpp-unlimited-svg.patch
├── macapp/                     # macOS 菜单栏外壳（Swift + WKWebView，无第三方依赖）
│   ├── main.swift              # 单例判定、托盘图标、原生窗口、启停后端
│   ├── Info.plist              # LSUIElement=true（不占 Dock）、CFBundleIconFile
│   ├── AppIcon.icns            # 应用图标（由 icon/AppIcon.svg 渲染而来）
│   ├── icon/AppIcon.svg        # 图标矢量源（改图标只改这个再重渲染）
│   ├── build_app.sh            # 打包成可双击的 IMG2SVG.app
│   └── make_dmg.sh             # 打包成可分发的 DMG（内含「应用程序」快捷方式）
├── samples/                    # 测试图
├── docs/                       # 截图
└── models/                     # 权重目录（2.9 GB，不入库；只提交 README + SHA256SUMS）
```

## 快速开始

前置：macOS（Apple Silicon 或 Intel）或 Linux，已装 [Miniconda](https://docs.conda.io/en/latest/miniconda.html)、
`git`、`cmake`（`brew install cmake` 或 `xcode-select --install` 自带的都行）。

```bash
git clone https://github.com/hintcnuie/IMG2SVG-Toolkit.git
cd IMG2SVG-Toolkit
bash scripts/setup.sh      # 建 conda 环境 → 下模型 → 编译 llama.cpp（首次约 15~40 分钟，取决于网速）
./run.sh                   # 启动，打开 http://127.0.0.1:8000
```

`setup.sh` 是幂等的，中途断了重跑即可（已下好的模型和源码会跳过）。

### 手动分步（想看每一步在干什么）

**1) 独立的 Python 环境**（不污染 base 和其他项目）

```bash
conda create -y -n unlimited-svg python=3.12
conda activate unlimited-svg
pip install fastapi "uvicorn[standard]" httpx pillow python-multipart vtracer
```

> 国内如果 `conda create` 报 `CondaToSNonInteractiveError`，改用 conda-forge 镜像：
> `conda create -y -n unlimited-svg --override-channels -c https://mirrors.tuna.tsinghua.edu.cn/anaconda/cloud/conda-forge python=3.12`

**2) 模型（约 2.9 GB）**

```bash
bash scripts/download_models.sh
# 默认走 hf-mirror.com；海外可 export HF_ENDPOINT=https://huggingface.co
```

下载的是社区 GGUF 量化版（`Xylolabs/Unlimited-SVG-GGUF`）：

| 文件 | 大小 | 作用 |
|---|---|---|
| `Unlimited-SVG-Q5_K_M.gguf` | 2.1 GB | 主模型（MoE 解码器） |
| `mmproj-Unlimited-SVG-BF16.gguf` | 827 MB | 视觉投影器（mmproj） |

权重放在 `models/`，是**落在本地的真实文件**（不是软链），校验清单在 `models/SHA256SUMS`：

```bash
cd models && shasum -a 256 -c SHA256SUMS
```

这两个文件不会进 git：GitHub 单文件上限 100 MB，主权重 2.2 GB、mmproj 867 MB 都超限；Releases 单文件上限 2 GB 也装不下主权重，Git LFS 免费额度只有 1 GB。所以仓库里只提交 `models/README.md` 和 `models/SHA256SUMS`，权重靠脚本下载。

**3) 编译带补丁的推理引擎**

```bash
# 取 llama.cpp 源码，必须是指定 commit（补丁基于它生成）
curl -L -o llama.tar.gz https://codeload.github.com/ggml-org/llama.cpp/tar.gz/ce94c097bc2e6d8023728ce9f85de8247264d8b7
mkdir -p llama-src && tar xzf llama.tar.gz -C llama-src && mv llama-src/llama.cpp-* llama.cpp

cd llama.cpp
git apply -p1 ../patches/llama.cpp-unlimited-svg.patch     # 无 git 时：patch -p1 < ../patches/…

# Apple Silicon（Metal）
cmake -B build -DCMAKE_BUILD_TYPE=Release -DGGML_METAL=ON -DGGML_NATIVE=ON \
      -DCMAKE_OSX_ARCHITECTURES=arm64 -DLLAMA_CURL=OFF
cmake --build build --target llama-server llama-mtmd-cli -j 10
```

编译完确认架构：`file build/bin/llama-server` 应显示 `Mach-O 64-bit executable arm64`（Apple Silicon）。

**4) 启动**

```bash
cd ..
./run.sh                    # 只监听本机
HOST=0.0.0.0 ./run.sh       # 手机/平板同局域网可访问，会打印本机 IP
```

`run.sh` 会先起 `llama-server`（:8081，等 `/health` 就绪）再起网页（:8000），Ctrl+C 一起退出。
日志：`logs/llama-server.log`、`logs/web.log`。

可用环境变量：

| 变量 | 默认 | 说明 |
|---|---|---|
| `NGL` | `99` | Metal 卸载层数；`0` = 纯 CPU |
| `THREADS` | arm64 `6` / 其他 `8` | 推理线程数 |
| `CTX` | `32768` | 上下文长度 |
| `HOST` | `127.0.0.1` | 监听地址 |
| `PY` / `LLAMA_DIR` | 自动探测 | 自定义 Python 或引擎路径 |
| `MM_EXTRA` | 空 | 视觉塔异常时用 `--no-mmproj-offload` 把投影器留在 CPU |

## 两个工作区（左侧控制栏）

界面左边是一条窄栏，两件事都能干，`⌘B` 或顶部左上角的按钮可折叠/展开（折叠后右侧全宽，状态会记住）：

| 工具 | 干什么 | 耗时 | 吃显卡吗 |
| --- | --- | --- | --- |
| **Unlimited SVG** | 大模型逐 token“想”出一张分层可编辑 SVG，右边边生成边画 | 视觉编码 10~15s，之后 ~105 tok/s | 吃，Metal 99 层 |
| **VTracer** | [VTracer](https://github.com/visioncortex/vtracer) 光栅追踪，把位图直接描成路径 | 0.03~2s | 不吃，纯 CPU |

![VTracer 页：左边参数，右边预览与源码](docs/ui-vtracer.png)

![选中源码里的一个 `<path>`，预览里对应的太阳被高亮](docs/ui-vt-select.png)

VTracer 页左侧选图后自动转换，改任何参数会在 260ms 防抖后自动重转：

- **预设**：照片 / 插画 / Logo / 线稿，一键套一组参数
- **路径**：曲线（spline，圆润）｜折线（polygon，几何、更小）
- **聚类**：彩色分层（color-cluster）｜二值（binary，线稿、印章、单色 Logo）
- **图层**：堆叠（stacked）｜镂空（cutout，挖洞更省节点）
- **参数**：斑点过滤、颜色精度、色差阈值、拐角阈值、路径拟合、坐标精度

右侧预览是一个可操作的查看器，不再只能干看：

- **缩放**：滚轮（触控板双指缩放）、工具栏 `−` / `+`，百分比读数点一下回到 100%
- **平移**：按住鼠标左键拖动画面
- **适合窗口**：工具栏「适合」或双击画布，按容器大小重新铺满（拖分栏、收起源码时也会自动重适配）
- **主体色**：整张图只有一种墨色时（线稿、印章、单色 Logo，白底会自动忽略），工具栏出现色板，
  点预设色或取色器改主体色；改色会同步进源码面板，也直接带进下载的 SVG
- **源码 ↔ 图形双向选中**：打开「查看源码」后每行都是一个节点，点某一行，预览里对应的图形立刻被
  描边 + 铺色高亮，虚线框标出范围，超出视野会自动平移过去；反过来说，点画布上的图形，源码会自动
  滚到那一行并高亮。工具栏显示 `#序号 · 标签 · 填充色`，再点一次或按 `Esc` 取消

版本徽标里的版本号、构建时间在每次改动后都会变，看不到新控件时先核对它。

后端接口：

```bash
curl -X POST http://127.0.0.1:8000/api/vtracer \
  -F "image=@samples/sample-logo.png" -F "mode=polygon" -F "clustering=binary" \
  -F "filter_speckle=2" | python -c "import json,sys;print(json.load(sys.stdin)['bytes'],'bytes')"
```

### 版本徽标

页面右下角有一枚浅色小徽标，形如 `v1.1.0 · 20261212.2159 · b8915cb`：版本号 · 页面构建时间 · 提交号。
看不到新功能时先看它——如果构建时间还是旧的，说明只是页面被缓存了，按 `⌘R`（菜单「重新加载页面」）即可。
后端接口 `GET /api/version` 返回同样的信息。

> `/` 已带 `Cache-Control: no-store`，外壳里的 `⌘R` 用 `reloadIgnoringLocalAndRemoteCacheData`，
> 两道保险都是为了修「改了前端但 WKWebView 一直显示旧页面」这个坑。

## 使用方法

1. 打开 http://127.0.0.1:8000 ，右上角出现绿点「推理服务就绪」即可用；
2. 左边**点击选择 / 拖入 / ⌘V 粘贴**一张图（会被等比补成 2048×2048 灰底再送模型）；
3. 调两个参数：
   - **温度**：线稿、图标、图表用 0~0.3（保几何）；照片 0.5~0.8（减少重复描边死循环）
   - **最大 token**：直接决定等多久。图标 2000~4000，照片级 10000+
4. 点「开始生成」：约 15 秒视觉编码后开始出图，右下角实时显示字符数 / 用时 / 速度；
5. 右侧上格看画、下格看源码（中间横线可拖，右上「收起源码」可只看画）；
6. 完成后点「下载 SVG」，拿到的就是完整、可解析的矢量文件。**默认文件名跟着原图走**（`aaa.png` → `aaa.svg`，`我的 图标.v2.png` → `我的 图标.v2.svg`，只去掉最后一段扩展名），没有原图（直接粘贴）时才回落 `unlimited-svg-<时间戳>.svg`。浏览器里直接落到下载目录；桌面外壳里弹系统保存面板（默认 `~/Downloads`），保存后页面底部会提示落盘路径。

快捷键：`⌘V` 粘贴图片；`停止` 中断生成（已产出的部分仍可下载，只要 `</svg>` 已闭合）。

## macOS 菜单栏应用（可选外壳）

不想每次开终端敲 `./run.sh`、也不想留一个浏览器标签，可以把它做成菜单栏小应用：

```bash
# 1. 先确保命令行方式能跑通（后端已就绪可跳过）
./run.sh

# 2. 打包（需要 Xcode Command Line Tools：xcode-select --install）
bash macapp/build_app.sh

# 3. 双击启动
open macapp/IMG2SVG.app

# 4.（可选）打成 DMG 分发 / 安装
bash macapp/make_dmg.sh       # 产物：macapp/dist/IMG2SVG-Toolkit-1.0-20261211-0012-arm64.dmg
```

DMG 打开后把 `IMG2SVG.app` 拖进「应用程序」即可；首次运行提示「无法验证开发者」时右键 → 打开。应用本身只是外壳，真正的推理依赖项目目录里的 llama.cpp 与模型，所以**项目目录要保留在原位**（打包时把路径写进了 `Contents/Resources/home.txt`）。

DMG 文件名带打包时间戳（`版本-年月日-时分-架构`），`CFBundleVersion` 也会被写成 `年月日.时分`，所以每次重打的包都能一眼区分新旧，不会互相覆盖。

打包产物是 `macapp/IMG2SVG.app`（ad-hoc 签名，仅本机可用，不入库）。应用图标定义在 `macapp/icon/AppIcon.svg`，渲染并编译成 `macapp/AppIcon.icns` 后由 `build_app.sh` 拷进 `Contents/Resources`，`Info.plist` 通过 `CFBundleIconFile=AppIcon` 引用。

行为说明：

| 操作 | 结果 |
|---|---|
| 双击 `IMG2SVG.app`（第一次） | 拿不到单例锁 → 冷启动：探 `127.0.0.1:8000`，没在跑就后台执行 `run.sh`（输出写 `logs/tray.log`），就绪后自动弹窗 |
| 再次双击（不管是从 DMG、`/Applications` 还是仓库里） | 已有实例持锁 → 新进程只发一条唤醒通知就退出，已有实例把窗口亮到最前，**不会重复加载模型** |
| 后端已经在跑（比如终端里 `./run.sh` 起的） | 直接复用，菜单项变成「退出（保留已在运行的后端）」，退出时不动它 |
| 左键点菜单栏图标 | 显示 / 隐藏窗口（窗口里就是同一个网页，WKWebView 加载 `http://127.0.0.1:8000/`） |
| 点左侧虚线框「点击选择」 | 弹出系统原生的图片选择面板（WKWebView 里 `<input type=file>` 必须由 `WKUIDelegate.runOpenPanelWith` 接管，否则点了没反应） |
| 点「下载 SVG」 | 弹系统保存面板（默认文件名由原图名推导，如 `aaa.png` → `aaa.svg`；目录 `~/Downloads`），确认后页面底部提示落盘路径（WKWebView 不支持 blob + `a[download]` 的静默下载，页面会改走 `messageHandlers.saveSVG` 桥） |
| 点窗口左上角红点 / `⌘W` | **只隐藏**，进程和后端继续跑，模型仍在显存里 |
| 右键（或 ⌃+左键）图标 → 「退出（卸载模型）」 | 仅当后端是本应用拉起的才清理：先 SIGTERM `run.sh`，再按 `logs/llama.pid`、`logs/web.pid` 兜底，端口和显存都释放 |
| 菜单里「在浏览器中打开」 | 用默认浏览器打开同一个页面（想多开窗口调试时用） |

单例是怎么保证的：进程启动时先对 `~/Library/Application Support/IMG2SVG/instance.lock` 做 `flock(LOCK_EX|LOCK_NB)` 独占；拿不到就说明已经有实例（哪怕是从另一个路径、另一份拷贝启动的），于是用 `DistributedNotificationCenter` 通知老实例弹窗、再 `activate` 把它切到前台，然后自己 `exit(0)`。flock 随进程消亡自动释放，崩溃也不会留下死锁。后端层面还有第二道保险：只要 `/api/health` 返回 200 就不再拉 `run.sh`。

**关于「文稿」文件夹权限**（macOS 的 TCC）：项目在 `~/Documents` 下，属于受保护目录。首次双击应用时系统会问「IMG2SVG 想访问『文稿』文件夹」，点允许即可；因为应用是本地 ad-hoc 签名，**每次重新 `build_app.sh` 签名都会变，可能再问一次**。如果当前那次没弹窗、窗口一直停在「正在启动本地推理服务…」，两个办法任选：

1. 系统设置 → 隐私与安全性 → 完全磁盘访问权限 → 加上 `IMG2SVG.app`（最省事，之后免打扰）；
2. 终端里 `cd ~/Documents/dev/IMG2SVG-Toolkit && ./run.sh` 起后端，再双击应用——它会发现后端已在跑并直接复用，不重复加载模型。

应用启动时会先弹窗口再拉后端（而不是等后端就绪才出窗口），就是为了让这类授权框有前台窗口可依附；超时也会在窗口里直接提示原因。

实现要点：`LSUIElement=true` 所以不占 Dock；图标用 SF Symbol `photo.on.rectangle.angled`；`applicationShouldTerminateAfterLastWindowClosed` 返回 `false`，所以关窗不退出；退出路径统一收敛到 `quitAction()`。项目路径在打包时写入 `Contents/Resources/home.txt`，找不到时回落到 `~/Documents/dev/IMG2SVG-Toolkit`。

排查问题看两个日志：`logs/app.log`（外壳自身：健康检查、窗口、退出）、`logs/tray.log`（后端启动过程）。开发者自检可用 `IMG2SVG_AUTOTEST=1 ./macapp/IMG2SVG.app/Contents/MacOS/IMG2SVG`，会打印窗口显示/关闭与退出清理的过程后自动退出。

## 实测性能

同一份代码、同一套 Q5_K_M 权重：

| 指标 | Apple M4（Metal，`-ngl 99`） | Intel i9-9980HK（纯 CPU） |
|---|---|---|
| 加载模型 + 视觉塔 | 15 s | 4.6 s |
| 视觉编码（首 token 前） | **14~15 s** | ~105 s |
| 解码 | **105~122 tok/s**（230~244 字符/s） | 26 tok/s（65~72 字符/s） |
| 百度 logo（约 4.2k 字符） | **32 s** | 2 分 54 秒 |
| 复杂插画（1.4~1.6 万字符） | **58~70 s** | 218 s（9103 字符） |
| 进程内存 | ~4.8 GB | ~7 GB |

16 GB 统一内存足够（Metal 可用约 10.9 GB）；如果同时跑别的大模型，把 `CTX` 降到 16384 更稳。

## 常见问题

| 现象 | 原因 / 处理 |
|---|---|
| `unknown projector type: unlimitedsvg` | llama.cpp 没打补丁，或 commit 不对；按上面第 3 步重来 |
| `Unknown CMake command "ggml_get_flags"` | 源码不完整（常见于从别的机器拷源码漏了 `ggml/`）；重新下完整 tarball |
| `couldn't bind HTTP server socket 127.0.0.1:8081` | 上次的进程没退干净：`pkill -f llama-server; pkill -f uvicorn`；若 8081 也被占，用 `LLAMA_PORT=xxxx ./run.sh` 换端口 |
| 慢到 15 tok/s 左右 | 在 Apple Silicon 上跑了 x86_64 二进制（Rosetta）；重新原生编译 |
| 首字等了一分钟以上 | 纯 CPU 上视觉编码就是慢；换 Metal 或降分辨率都不可行（位置表固定 2048²） |
| 输出一直重复描边 | 提高温度（0.5~0.8），或降低 `max_tokens` 止损 |
| 双击 `IMG2SVG.app` 提示「已损坏 / 无法验证开发者」 | 本机自行打包未做公证：右键 → 打开；或 `xattr -dr com.apple.quarantine macapp/IMG2SVG.app` |
| 菜单栏找不到图标 | 菜单栏太挤（小屏或刘海机型常见）被系统挤掉；先用 `chrome://` 同款网页确认后端正常，再看 `logs/app.log` |
| 应用里点「选择图片」没反应 | 旧版本没实现 `WKUIDelegate.runOpenPanelWith`；重新 `bash macapp/build_app.sh`（日志里应出现 `runOpenPanel: 打开图片选择面板`） |
| 应用里点「下载 SVG」没反应 | 同上，旧包缺 `messageHandlers.saveSVG` 桥；重新打包后点下载会弹保存面板，`logs/app.log` 出现 `保存 SVG -> <路径>` |

## 许可与致谢

- 本项目代码：MIT（见 `LICENSE`）
- 模型权重：[baidu/Unlimited-SVG](https://huggingface.co/baidu/Unlimited-SVG)，MIT
- GGUF 量化：[Xylolabs/Unlimited-SVG-GGUF](https://huggingface.co/Xylolabs/Unlimited-SVG-GGUF)
- 推理引擎：[ggml-org/llama.cpp](https://github.com/ggml-org/llama.cpp)（本仓库只放补丁，不 vendor 源码）

生成结果可商用（MIT），但请注意模型输出仍可能复刻训练数据中的风格，涉及商标/肖像时自行判断。