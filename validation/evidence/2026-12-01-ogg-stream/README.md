# Ogg streaming and C95 profiling — 2026-12-01

## Baseline and toolchain

- Product baseline: C95, moonflac commit `682bc9f` on `main`.
- Host: Windows 10.0.26200 x64, PowerShell 5.1.
- MoonBit: `moon 0.1.20261126 (ccd306a 2026-11-26)`.
- Independent decoder: FFmpeg 9.0.1. `flac` and `metaflac` are absent from
  PATH and no `flac.exe` was found under `validation/cache`.

## Ogg streaming result

`OggStreamWriter` accepts native FLAC byte prefixes and emits owned Ogg pages.
It retains native metadata, one partial audio packet and one audio-frame
lookahead for EOS. The CLI reads 64 KiB chunks and writes each page immediately.
The writer validates metadata structure, frame CRCs, blocking/numbering rules,
STREAMINFO sample totals and available MD5 before emitting EOS. The CLI writes
pages to a sibling temporary file and atomically replaces the destination only
after `OggDone`; late failures remove the temporary file and preserve an existing
destination.

The existing page splitter was corrected for full 65,025-byte continuation
chunks and for zero-granule metadata continuation pages. Whole-buffer
`ogg_from_flac` uses the same corrected primitives. Exact 65,025/65,026-byte
pagination and exact 42-byte metadata-budget exhaustion have regressions.

### Commands and observed results

```text
moon check --target native --deny-warn
moon check --target js --deny-warn
moon check --target wasm-gc --deny-warn
moon test --target native
moon test --target js
moon test --target wasm-gc
moon build --target native cmd/moonflac
python cmd/test_ogg_stream_cli.py --cli _build/native/debug/build/cmd/moonflac/moonflac.exe --ffmpeg ffmpeg --memory
```

- All three checks completed with no warnings.
- All three test runs reported **206/206 passed, 0 failed**.
- The CLI contract passed 16/24/32-bit 2/6/8-channel PCM comparisons,
  a frame larger than one Ogg page, an independently parsed 70,000-byte
  metadata payload, serial/vendor options, same-file protection, truncation,
  exact buffer-limit exits, hard-link protection, late MD5/truncation preservation
  of an existing destination, successful atomic replacement, a 249-character
  Windows destination with failure cleanup and same-path protection, and an
  8 MiB peak-growth bound.
- FFmpeg decoded every tested Ogg file and matched the original PCM bytes.
  libFLAC `-t` and libFLAC PCM comparison were **not run** because the oracle
  is unavailable.

### Process memory

The CLI contract samples Windows peak working set every 5 ms while only the
`ogg` child process runs. Source encoding and oracle decoding are outside the
sample.

| Input duration | Native FLAC bytes | Peak process bytes |
|---|---:|---:|
| 5 s | 960,750 | 8,085,504 |
| 60 s | 11,529,066 | 8,196,096 |

The 12x input-size increase did not produce a corresponding retained-memory
increase. Library tests separately bound retained native and page queues for
1,000-frame and 20,000-frame streams.

## C95 profiling

**Status: run locally on Windows with the existing MoonBit instrumentation
runner, adapted under `_build` for the current C95 function set.** The formal
runner still references two removed planning functions; the temporary copy
filtered absent functions and skipped one incompatible Double-predictor counter.
Product sources were not instrumented. Timing and event builds produced identical
FLAC bytes for every case. Raw results stay in the local, unpackaged
`c95-profile.json`; the summary below is the published evidence.

| Case | Largest exclusive shares of `cli_execute_encode` |
|---|---|
| `noise-16-2` | residual partition planning 33.29%; LPC models 12.65%; LPC shortlist 12.17% |
| `ar-24-2` | residual partition planning 36.98%; LPC shortlist 18.16%; LPC models 8.54% |
| `maximum-block-32-8` | CLI/orchestration 20.39%; LPC models 19.93%; MD5 13.88%; CRC 13.79% |

These are coarse exclusive attribution measurements, not controlled throughput
or a speedup claim. They support keeping residual planning and LPC model/ranking
work as the primary structural targets; CRC/MD5 matter on the maximum-block case
but do not explain the ordinary-case gap.

The instrumented boundaries are:

| Region | Source boundary | Inclusive work |
|---|---|---|
| LPC model generation | `encoder_lpc.mbt:71` `encoder_lpc_models` | Welch window, autocorrelation, Levinson–Durbin, coefficient quantization, optional variance estimates |
| LPC ordering | `encoder_search.mbt:231` `encoder_lpc_rice_ranking`; `encoder_search.mbt:305` `encoder_lpc_variance_ranking`; `encoder_search.mbt:341` `encoder_lpc_shortlist` | Probe scoring and insertion ordering |
| Residual partition planning | `encoder_budget_plan.mbt:309` `encoder_budget_residual_plan`; `encoder_budget_plan.mbt:146` `encoder_single_partition_plan` | Folded statistics, lower bounds, partition-order search and Rice/Rice2/escape costing |
| Coarse frame boundary | `encoder_frame.mbt` `encode_frame_validated` | All subframe/stereo candidate work plus final frame serialization |

Exclusive shares require attribution at these call boundaries; subtracting
independent wall-clock runs would not establish them.

## Limitations

- libFLAC verification remains outstanding; FFmpeg is the only independent
  decoder exercised here.
- `moon fmt --check` could not run because the MoonBit formatter subprogram is
  missing (`program not found`). Compiler checks passed. `git diff --check` could
  not be rerun in this checkout because no Git metadata is present.
- C95 profiling used a temporary `_build` runner adaptation; the committed profiler script was not changed. Percentages are local attribution, not a controlled speed benchmark.
