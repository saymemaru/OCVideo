# OCVideo — OpenComputers Video Player

在 Minecraft OpenComputers 屏幕上播放视频的方案。包含一个 C# 视频转换器和 OC Lua 播放器。

## 总览

```
你的 MP4  →  [OCVideoConverter]  →  .ocv 文件  →  [oc_player.lua on OC]  →  OC 屏幕
```

## 文件结构

```
.
├── OCVideoConverter/          # C# 控制台项目 — 将 MP4 转为 .ocv 格式
│   ├── Program.cs
│   ├── OcvFile.cs
│   └── OCVideoConverter.csproj
├── oc_player.lua              # OpenComputers Lua 播放器
└── README.md
```

## 前置要求

### 转换器 (PC 端)

- **.NET 9.0 SDK** — 构建和运行转换器
- **FFmpeg** (已安装并加入 PATH) — 负责视频解码和缩放

### 播放器 (Minecraft OC 端)

- OpenComputers 电脑 (Lua 5.3)
- **显卡 (GPU, Tier 2/3)** — 用于像素级渲染
- **屏幕 (Screen, Tier 2/3)** — 分辨率需至少匹配视频尺寸
- **硬盘 (HDD) / 软盘 (Floppy)** — 存放 .ocv 文件
- **键盘 (Keyboard)** — 用于播放控制

## OCVideoConverter 使用

### 基本命令

```bash
# 转换整个视频
OCVideoConverter input.mp4 output.ocv

# 指定分辨率和帧率 (OC 屏幕常用)
OCVideoConverter video.mp4 out.ocv -w 80 -h 25 -f 15

# 只转换前 10 秒
OCVideoConverter video.mp4 out.ocv --duration 10

# 从第 5 秒开始，只取 30 帧
OCVideoConverter video.mp4 out.ocv --start 5 --max-frames 30
```

### 命令行参数

| 参数 | 缩写 | 说明 | 默认值 |
|------|------|------|--------|
| `<input.mp4>` | — | 输入视频文件 | 必填 |
| `<output.ocv>` | — | 输出视频文件 | 必填 |
| `--width <px>` | `-w` | 输出宽度 | 160 |
| `--height <px>` | `-h` | 输出高度 | 50 |
| `--fps <n>` | `-f` | 目标帧率 | 20 |
| `--start <s>` | — | 开始时间偏移 | 0 |
| `--duration <s>` | — | 处理时长 | 全片 |
| `--max-frames <n>` | — | 最大帧数 | 不限 |

### OC 屏幕分辨率参考

| 屏幕等级 | 像素分辨率 | 适用场景 |
|---------|-----------|---------|
| Tier 1  | 50 × 16   | 极低分辨率，文本为主 |
| Tier 2  | 80 × 25   | 基础画面，可播放短视频 |
| Tier 3  | 160 × 50  | 推荐，良好画质 |
| Tier 3.5 | 160 × 80 | 高清模式，需特定模组支持 |

**建议**: 从 80×25 或 160×50 开始测试，文件大小和播放性能最平衡。

### 文件大小估算

| 分辨率 | FPS | 帧数 | RGB24 大小 | 推荐时长 |
|-------|-----|------|-----------|---------|
| 160×50 | 20 | 200 (10 s) | ~4.8 MB | 适合 HDD |
| 80×25  | 15 | 150 (10 s) | ~0.9 MB | 软盘可放 |
| 80×25  | 10 | 100 (10 s) | ~0.6 MB | 软盘最佳 |
| 160×50 | 10 | 100 (10 s) | ~2.4 MB | 适合 HDD |

> OC 软盘容量约 1024 KB，HDD 视容量而定。注意文件不能超过 OpenOS 单文件读取限制。

## oc_player.lua 使用

### 在 OC 中运行

```bash
# 基本使用
oc_player /path/to/video.ocv

# 如果播放器和视频在不同目录
oc_player /home/videos/sample.ocv
```

### 播放控制

| 按键 | 功能 |
|------|------|
| `Space` | 暂停 / 继续 |
| `Esc` | 停止播放 |
| `R` | 从头开始 |

### 工作流示例

1. **PC 端**: 转换视频
   ```bash
   OCVideoConverter funny_cat.mp4 funny.ocv -w 80 -h 25 -f 15 --duration 5
   ```

2. **传送到 OC**: 将 `funny.ocv` 复制到 OC 电脑的存储设备中
   - 可通过软盘、联网下载、或用 OpenComputers 的 `wget` 命令
   - 或通过 OC 的文件管理 API 上传

3. **OC 端**: 播放
   ```bash
   oc_player funny.ocv
   ```

## OCV 文件格式规范 (`.ocv`)

透明二进制格式，跨平台、跨语言可读写:

```
偏移    大小    类型       说明
──────────────────────────────────────
0        4      char[4]    Magic: "OCV1"
4        2      uint16 LE  Width
6        2      uint16 LE  Height
8        4      uint32 LE  Frame count
12       2      uint16 LE  FPS (frames per second)
14       N      bytes      Pixel data: width × height × 3 bytes per frame,
                           stored sequentially as raw RGB24
```

- 颜色编码: 每像素 3 字节 (R, G, B), 每个分量 0-255
- 色彩值: `(R << 16) | (G << 8) | B` → OC 颜色整数
- 总文件大小 = `14 + frameCount × width × height × 3` 字节

## Lua 播放器渲染原理

- 逐帧渲染, 使用 RLE (游程编码) 优化
- 同色连续像素合并为 `gpu.fill()` 调用, 大幅减少 GPU 命令数
- 帧时序由 `computer.uptime()` 驱动, 避免 OC 性能波动影响播放速度
- 全部文件预读入内存, 避免逐帧 IO 延迟
- 坐标系: OC 屏幕 (1, 1) 为左上角, 对应视频的 (0, 0)
- 暂停后恢复时自动补偿时间偏移, 保持同步

## 构建转换器

```bash
cd OCVideoConverter
dotnet build
```

构建产物: `OCVideoConverter/bin/Debug/net9.0/OCVideoConverter.exe`
