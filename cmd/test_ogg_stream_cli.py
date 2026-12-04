"""Executable bounded Ogg CLI contracts with an independent decoder.

python cmd/test_ogg_stream_cli.py --cli PATH [--flac PATH] [--ffmpeg PATH] [--memory]
libFLAC is preferred when supplied or available on PATH. Otherwise FFmpeg decodes
the Ogg output and the receipt explicitly identifies that fallback.
"""
import argparse
import json
import os
from pathlib import Path
import random
import shutil
import struct
import subprocess
import tempfile
import time


def pcm_bytes(bits, channels, frames):
    width = bits // 8
    low, high = -(1 << (bits - 1)), (1 << (bits - 1)) - 1
    out = bytearray()
    for i in range(frames):
        for channel in range(channels):
            value = ((i * 7919 + channel * 101) % (1 << bits)) + low
            out += value.to_bytes(width, "little", signed=True)
    return bytes(out)


def noisy_pcm_bytes(bits, channels, frames):
    return random.Random(0x4D464C43).randbytes(bits // 8 * channels * frames)


def ogg_packets(path):
    data = path.read_bytes()
    packets = []
    packet = bytearray()
    offset = 0
    while offset < len(data):
        assert data[offset:offset + 4] == b"OggS"
        segments = data[offset + 26]
        lacing = data[offset + 27:offset + 27 + segments]
        cursor = offset + 27 + segments
        for size in lacing:
            packet.extend(data[cursor:cursor + size])
            cursor += size
            if size < 255:
                packets.append(bytes(packet))
                packet.clear()
        assert cursor <= len(data)
        offset = cursor
    assert not packet
    assert packets and packets[0][:5] == b"\x7fFLAC"
    return packets


def ogg_metadata_payloads(path):
    packets = ogg_packets(path)
    header_count = int.from_bytes(packets[0][7:9], "big")
    metadata = []
    for item in packets[1:]:
        assert len(item) >= 4
        length = int.from_bytes(item[1:4], "big")
        assert len(item) == length + 4
        metadata.append((item[0] & 127, item[4:]))
        if item[0] & 0x80:
            break
    assert len(metadata) == header_count
    return metadata


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--cli", required=True, type=Path)
    parser.add_argument("--flac", type=Path)
    parser.add_argument("--ffmpeg", default="ffmpeg")
    parser.add_argument("--memory", action="store_true")
    args = parser.parse_args()
    cli = str(args.cli.resolve())
    flac = str(args.flac.resolve()) if args.flac else shutil.which("flac")
    ffmpeg = str(args.ffmpeg)
    checks = []
    measurements = []

    def run(*command, code=0, capture=True):
        result = subprocess.run(command, capture_output=capture)
        assert result.returncode == code, (command, result.returncode, result.stderr)
        return result.stdout if capture else b""

    def verify_ogg(path, raw, bits, channels):
        if flac:
            decoded = path.with_suffix(".raw")
            run(flac, "-t", str(path))
            run(flac, "-d", "-f", "--silent", "--force-raw-format",
                "--endian=little", "--sign=signed", "-o", str(decoded), str(path))
            assert decoded.read_bytes() == raw
            return "libFLAC"
        run(ffmpeg, "-v", "error", "-i", str(path), "-f", "null", "-")
        decoded = run(ffmpeg, "-v", "error", "-i", str(path), "-map", "0:a:0",
                      "-f", f"s{bits}le", "-acodec", f"pcm_s{bits}le", "-")
        assert decoded == raw, (len(decoded), len(raw))
        return "ffmpeg"

    def measured_ogg(source, output):
        try:
            import psutil
        except ImportError as exc:
            raise RuntimeError("--memory requires psutil") from exc
        process = subprocess.Popen([cli, "ogg", str(source), str(output)],
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        peak = 0
        monitored = psutil.Process(process.pid)
        while process.poll() is None:
            try:
                info = monitored.memory_info()
                peak = max(peak, getattr(info, "peak_wset", info.rss))
            except psutil.NoSuchProcess:
                pass
            time.sleep(0.005)
        out, err = process.communicate()
        assert process.returncode == 0, err.decode(errors="replace")
        return peak

    with tempfile.TemporaryDirectory(prefix="moonflac-ogg-stream-") as directory:
        work = Path(directory)
        for bits, channels, frames, block in (
            (16, 2, 5000, 1024),
            (24, 6, 3000, 512),
            (32, 8, 8192, 8192),
        ):
            raw = noisy_pcm_bytes(bits, channels, frames) if bits == 32 else pcm_bytes(bits, channels, frames)
            source = work / f"source-{bits}-{channels}.raw"
            native = work / f"source-{bits}-{channels}.flac"
            ogg = work / f"output-{bits}-{channels}.oga"
            source.write_bytes(raw)
            run(cli, "encode", str(source), str(native), "--raw", "--sample-rate", "48000",
                "--channels", str(channels), "--bits", str(bits), "--block-size", str(block),
                "--effort", "0")
            run(cli, "ogg", str(native), str(ogg))
            oracle = verify_ogg(ogg, raw, bits, channels)
            if bits == 32:
                packets = ogg_packets(ogg)
                header_count = int.from_bytes(packets[0][7:9], "big")
                audio = packets[1 + header_count:]
                assert len(audio) == 1 and len(audio[0]) > 65025
            checks.append(f"{bits}-bit/{channels}-channel incremental CLI mux and exact {oracle} PCM")

        raw = pcm_bytes(16, 2, 256)
        source = work / "metadata.raw"
        native = work / "metadata.flac"
        source.write_bytes(raw)
        run(cli, "encode", str(source), str(native), "--raw", "--sample-rate", "48000",
            "--channels", "2", "--bits", "16", "--block-size", "256", "--effort", "0")
        plain = native.read_bytes()
        assert plain[:4] == b"fLaC" and plain[4] & 0x80
        padding = bytes(70000)
        block_header = bytes([0x81]) + len(padding).to_bytes(3, "big")
        native.write_bytes(plain[:4] + bytes([plain[4] & 0x7f]) + plain[5:42]
                           + block_header + padding + plain[42:])
        ogg = work / "metadata.oga"
        run(cli, "ogg", str(native), str(ogg))
        metadata = ogg_metadata_payloads(ogg)
        assert [payload for kind, payload in metadata if kind == 1] == [padding]
        verify_ogg(ogg, raw, 16, 2)
        checks.append("70,000-byte metadata payload independently matches after multi-page Ogg mux")

        custom = work / "custom.oga"
        vendor_native = work / "vendor.flac"
        vendor_native.write_bytes(plain)
        run(cli, "ogg", str(vendor_native), str(custom), "--serial", "0x12345678",
            "--vendor", "MoonTest")
        assert custom.read_bytes()[14:18] == struct.pack("<I", 0x12345678)
        info = json.loads(run(cli, "info", str(custom), "--json"))
        assert info["metadata"]["comments"]["vendor"] == "MoonTest", info
        verify_ogg(custom, raw, 16, 2)
        checks.append("serial and synthesized vendor options survive incremental path")

        before = native.read_bytes()
        run(cli, "ogg", str(native), str(native), code=2)
        assert native.read_bytes() == before
        hard_link = work / "hard-link.flac"
        os.link(native, hard_link)
        run(cli, "ogg", str(native), str(hard_link), code=2)
        assert native.read_bytes() == before
        assert hard_link.read_bytes() == before

        broken = work / "truncated.flac"
        broken.write_bytes(before[:-1])
        run(cli, "ogg", str(broken), str(work / "truncated.oga"), code=3)
        run(cli, "ogg", str(native), str(work / "limited.oga"), "--max-buffer", "4", code=3)
        checks.append("same-path/hard-link protection, truncation and buffer-limit exit codes")

        bad_md5 = bytearray(plain)
        bad_md5[26] ^= 1
        md5_broken = work / "md5-mismatch.flac"
        md5_broken.write_bytes(bad_md5)
        preserved = work / "preserved.oga"
        sentinel = b"existing destination must survive failed muxing\n"
        preserved.write_bytes(sentinel)
        run(cli, "ogg", str(broken), str(preserved), code=3)
        assert preserved.read_bytes() == sentinel
        run(cli, "ogg", str(md5_broken), str(preserved), code=3)
        assert preserved.read_bytes() == sentinel
        run(cli, "ogg", str(vendor_native), str(preserved))
        assert preserved.read_bytes() != sentinel
        verify_ogg(preserved, raw, 16, 2)
        assert not list(work.glob("*.moonflac-*"))
        checks.append("late MD5/truncation failures preserve existing output; success replaces it and cleans staging files")

        long_dir = work / ("d" * 100)
        long_dir.mkdir()
        name_length = 249 - len(str(long_dir)) - 1
        long_native = long_dir / ("n" * name_length)
        long_target = long_dir / ("o" * name_length)
        assert len(str(long_native)) == 249
        assert len(str(long_target)) == 249
        long_native.write_bytes(plain)
        long_before = long_native.read_bytes()
        run(cli, "ogg", str(long_native), str(long_native), code=2)
        assert long_native.read_bytes() == long_before
        long_target.write_bytes(sentinel)
        run(cli, "ogg", str(broken), str(long_target), code=3)
        assert long_target.read_bytes() == sentinel
        assert not list(long_dir.glob("*.moonflac-*"))
        run(cli, "ogg", str(vendor_native), str(long_target))
        long_oracle = work / "long-target.oga"
        long_oracle.write_bytes(long_target.read_bytes())
        verify_ogg(long_oracle, raw, 16, 2)
        assert not list(long_dir.glob("*.moonflac-*"))
        checks.append("249-character Windows destination supports atomic replace, failure cleanup and same-path protection")

        if args.memory:
            for seconds in (5, 60):
                raw = pcm_bytes(16, 2, 48000 * seconds)
                source = work / f"memory-{seconds}.raw"
                native = work / f"memory-{seconds}.flac"
                source.write_bytes(raw)
                run(cli, "encode", str(source), str(native), "--raw", "--sample-rate", "48000",
                    "--channels", "2", "--bits", "16", "--block-size", "4096", "--effort", "0")
                output = work / f"memory-{seconds}.oga"
                peak = measured_ogg(native, output)
                measurements.append({"seconds": seconds, "native_bytes": native.stat().st_size,
                                     "peak_process_bytes": peak})
            short_peak = measurements[0]["peak_process_bytes"]
            long_peak = measurements[1]["peak_process_bytes"]
            assert long_peak <= short_peak + 8 * 1024 * 1024, measurements
            checks.append("CLI peak working set growth from 5 s to 60 s stays within 8 MiB")

    version = "" if flac else run(ffmpeg, "-version").splitlines()[0].decode(errors="replace")
    print(json.dumps({"passed": checks, "oracle": "libFLAC" if flac else version,
                      "libflac_verified": bool(flac), "memory": measurements}, indent=2))


if __name__ == "__main__":
    main()
