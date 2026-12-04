# MoonFLAC · 2026 MoonBit 黑客松

> 状态（2026-12-04）：0.3.4 已按验收指南准备。审核通过后无需再提交表格；保持开发并把内容上传到 GitHub 即可。公开仓库、CI、Release、PR/Issue 和 Mooncakes 均已就绪。

## 项目

MoonFLAC 是纯 MoonBit 的 FLAC 无损编解码库，支持 native、JavaScript 和 WebAssembly GC，覆盖解码、编码、Ogg FLAC 输出、流式处理、精确裁剪、CLI 和浏览器 Playground。核心不依赖 libFLAC、FFmpeg、FFI 或浏览器音频解码器。

- 仓库：<https://github.com/0717lee/moonflac>
- Mooncakes：<https://mooncakes.io/docs/0717lee/moonflac>
- 作者：谦友Lee（`0717lee`）
- 许可证：Apache-2.0
- 方向：音频编解码基础库 / 工具库
- 本期新增：Ogg FLAC 输出、`OggStreamWriter`、CLI `ogg`、跨页帧处理与原子输出替换

## 本期新增

`ogg_from_flac(native)` 验证原生 FLAC 帧索引后生成单逻辑流 Ogg，保留 STREAMINFO 和元数据；`encode_ogg_pcm` 提供整段 PCM 到 Ogg 的便捷路径；CLI 新增：

```sh
moonflac ogg input.flac output.oga [--serial HEX] [--vendor NAME]
```

实现覆盖 Ogg 页 CRC、sequence、continuation、granule、EOS 和跨页大帧。`OggStreamWriter` 与 CLI 按 64 KiB 前缀增量处理；CLI 写入同目录临时文件，完整验证后原子替换目标，晚期失败保留旧输出。

## 验证

- native / JavaScript / wasm-gc：各 **209/209** 项目测试。
- CI：三后端 check/test/build、CLI 合同测试、libFLAC PCM 对照、浏览器构建。
- Ogg 流式 CLI 经 FFmpeg 9.0.1 和 libFLAC 1.5.0 独立解码；16/24/32-bit、2/6/8 声道 PCM 逐字节一致，包含真实跨页音频 packet。
- 两个 2,097,138 字节音频 packet 和 16,777,215 字节元数据 payload 均通过 libFLAC 1.5.0，PCM 逐字节一致。
- 全新本地 clone（包含当前改动）：三目标、示例和 CLI 合同测试均通过。

证据：[验收摘要](docs/ACCEPTANCE.md) · [Ogg 收据](validation/evidence/2026-12-01-ogg-stream/README.md) · [CI](https://github.com/0717lee/moonflac/actions/workflows/ci.yml)

## 评审路径

```sh
moon test --target native
moon run examples/stream --target native
moon run examples/encode --target native
moon run examples/ogg --target native
```

```sh
moon run cmd/moonflac --target native -- encode input.wav output.flac
moon run cmd/moonflac --target native -- ogg output.flac output.oga
moon run cmd/moonflac --target native -- info output.oga
ffmpeg -v error -i output.oga -f null -
```

浏览器：`node playground/build.mjs && node playground/serve.mjs`，打开 `http://127.0.0.1:8080`。

## 边界

- 性能目标“超过 libFLAC”未完成。
- MP4/Matroska、系统播放器、AudioWorklet 不在范围内。
- 发布版本为 `0.3.4`，GitHub Release 提供源码归档。

## 验收状态

- [x] MoonBit 主要实现，CI 使用最新 `moonc 1.0.0-rc1+3c0520448`
- [x] 公开仓库与清晰提交记录
- [x] README、安装方式、可运行示例
- [x] CI 覆盖检查、构建、测试
- [x] 209/209 测试与 FFmpeg、libFLAC 独立验证
- [x] Mooncakes `0717lee/moonflac@0.3.4`
- [x] Apache-2.0，第三方来源已记录

审核通过后无需再提交表格；后续只需保持开发并同步 GitHub。项目摘要见 [SUBMISSION.md](SUBMISSION.md)。
