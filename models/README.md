# models/ —— 本地权重目录

这个目录放着 Unlimited-SVG 的两个 GGUF 权重（约 2.9 GB），**不进 git 仓库**：GitHub 对单个文件有 100 MB 的硬限制，2.2 GB 的主权重和 867 MB 的视觉投影器都远超上限，推不上去（GitHub Releases 单文件上限 2 GB，也装不下主权重；Git LFS 免费额度只有 1 GB）。

所以仓库里只保留这份说明和 `SHA256SUMS`，权重由 `scripts/download_models.sh` 从 Hugging Face 拉取。

## 需要的文件

| 文件 | 大小（字节） | 作用 |
| --- | --- | --- |
| `Unlimited-SVG-Q5_K_M.gguf` | 2,219,057,440 | 主权重，Q5_K_M 量化（3.34B 总参，推理时约 0.5B 激活） |
| `mmproj-Unlimited-SVG-BF16.gguf` | 867,582,080 | 视觉投影器，把输入图片编码成模型能读的 token |

## 获取方式

```bash
bash scripts/download_models.sh          # 默认走 hf-mirror.com 镜像
```

脚本会下载到本目录，并可直接对照 `SHA256SUMS` 校验：

```bash
cd models && shasum -a 256 -c SHA256SUMS
```

## 校验值

```
b2dbddb377e0da59512e471fa47851b0da8a4e684be088a2079146b2527831d8  mmproj-Unlimited-SVG-BF16.gguf
9f0fac8babd1f08ef6fec50e78f5d7d3d1dbc40f2f38f2de2a354eab5d20cfd9  Unlimited-SVG-Q5_K_M.gguf
```

## 说明

- 目录里曾经有的 `llama.cpp-unlimited-svg.patch` 是早期打补丁留下的副本，与 `patches/llama.cpp-unlimited-svg.patch` 逐字节相同，保留与否不影响运行；`scripts/setup.sh` 只用 `patches/` 里那份。
- 本目录早期是一个软链（指向 `../Unlimited-SVG/web/models`），现在已改为真实文件的独立副本，`run.sh` 与 `scripts/setup.sh` 的默认路径 `$ROOT/models` 不变。