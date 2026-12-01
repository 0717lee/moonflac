# Validation evidence

The current Ogg FLAC output receipt is [2026-12-01-ogg-stream](2026-12-01-ogg-stream/README.md). It records bounded-writer tests, CLI memory samples, the FFmpeg fallback used on this host and the C95 profiling blocker. The November [libFLAC receipt](2026-11-02-ogg-mux/README.md) remains historical evidence for whole-buffer muxing.

Historical decoder, encoder and long-stream evidence is summarized in [docs/ACCEPTANCE.md](../../docs/ACCEPTANCE.md). Large raw artifacts are kept local and are not part of the public checkout; the public repository only includes the current receipt and the acceptance summary.

The external oracle is Xiph libFLAC 1.5.0. MoonFLAC does not use its own decoder as reference PCM.
