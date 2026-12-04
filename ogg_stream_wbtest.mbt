///|
fn oggstream_collect(
  native : Bytes,
  cut : Int32,
) -> (Bytes, Int32, Int32) raise {
  let writer = OggStreamWriter::new()
  let out : Array[Byte] = []
  let mut cursor = 0
  let mut finished = false
  while true {
    match writer.next() {
      OggPage(page) =>
        for byte in page {
          out.push(byte)
        }
      OggNeedInput => {
        if finished {
          fail("Ogg writer requested input after finish")
        }
        if cursor == native.length() {
          writer.finish()
          finished = true
        } else {
          let end = if native.length() - cursor < cut {
            native.length()
          } else {
            cursor + cut
          }
          let accepted = writer.push(native[cursor:end].to_owned())
          assert_true(accepted > 0)
          cursor += accepted
        }
      }
      OggDone => {
        writer.finish()
        return (
          Bytes::from_array(out),
          writer.peak_buffered_bytes(),
          writer.peak_output_buffered_bytes(),
        )
      }
    }
  } nobreak {
    fail("Ogg writer did not complete")
  }
}

///|
test "Ogg stream writer continues a large audio frame across pages" {
  let samples = ogg_large_frame_test_samples(8192, 8)
  let config = EncoderConfig::new(
    { sample_rate: 48000, channels: 8, bits_per_sample: 32, },
    block_size=8192,
    effort=0,
  )
  let native = encode_pcm(samples, config)
  let index = build_index(native)
  assert_eq(index.frames.length(), 1)
  assert_true(index.frames[0].bytes > OGG_MAX_PAGE_DATA)
  let (ogg, _, _) = oggstream_collect(native, 997)
  assert_eq(ogg, ogg_from_flac(native))
  let audio = decode(ogg)
  assert_eq(audio.frames.length(), 1)
  assert_eq(audio.frames[0].block_size, 8192)
  assert_eq(audio.frames[0].channels[7][8191], samples[8191 * 8 + 7])
  assert_eq(audio.integrity, Md5Verified)
}

///|
test "Ogg stream writer preserves metadata packets larger than a page" {
  let padding = Bytes::make(70000, 0)
  let config = EncoderConfig::new(
    { sample_rate: 48000, channels: 2, bits_per_sample: 16, },
    block_size=256,
    effort=0,
    metadata=[{ kind: 1, data: padding, }],
  )
  let native = encode_pcm(Array::makei(512, i => i * 37 % 1000 - 500), config)
  let (ogg, _, _) = oggstream_collect(native, 4096)
  let audio = decode(ogg)
  assert_eq(audio.frames.length(), 1)
  assert_eq(audio.metadata.blocks.length(), 2)
  assert_eq(audio.metadata.blocks[1].data, padding)
  assert_eq(audio.integrity, Md5Verified)
}

///|
fn oggstream_drive_failure(
  writer : OggStreamWriter,
  native : Bytes,
) -> Unit raise {
  let mut cursor = 0
  let mut finished = false
  while true {
    match writer.next() {
      OggPage(_) => ()
      OggNeedInput => {
        if finished {
          fail("finished Ogg writer requested input")
        }
        if cursor == native.length() {
          writer.finish()
          finished = true
        } else {
          let end = if native.length() - cursor < 13 {
            native.length()
          } else {
            cursor + 13
          }
          cursor += writer.push(native[cursor:end].to_owned())
        }
      }
      OggDone => fail("truncated Ogg input completed")
    }
  }
}

///|
test "Ogg stream writer retained memory is bounded as duration grows" {
  let config = EncoderConfig::new(
    { sample_rate: 48000, channels: 2, bits_per_sample: 16, },
    block_size=256,
    effort=0,
  )
  let short_samples : Array[Int32] = Array::makei(1000 * 2, i => {
    i * 37 % 2001 - 1000
  })
  let long_samples : Array[Int32] = Array::makei(20000 * 2, i => {
    i * 37 % 2001 - 1000
  })
  let short_native = encode_pcm(short_samples, config)
  let long_native = encode_pcm(long_samples, config)
  let (_, short_peak, short_output_peak) = oggstream_collect(short_native, 4096)
  let (_, long_peak, long_output_peak) = oggstream_collect(long_native, 4096)
  assert_true(short_peak < 16384)
  assert_true(long_peak < 16384)
  assert_true(short_output_peak < 16384)
  assert_true(long_output_peak < 16384)
  assert_true(long_native.length() > long_peak * 4)
}

///|
test "Ogg stream writer accepts unknown streaming STREAMINFO fields" {
  let samples : Array[Int32] = Array::makei(999, i => i * 37 % 1000 - 500)
  let config = EncoderConfig::new(
    { sample_rate: 44100, channels: 3, bits_per_sample: 12, },
    block_size=16,
    effort=0,
  )
  let (_, native, _, _) = encstream_collect(samples, config, 7)
  let (ogg, _, _) = oggstream_collect(native, 5)
  let audio = decode(ogg)
  assert_eq(audio.integrity, Md5Unavailable)
  assert_eq(audio.metadata.info.total_samples, 0L)
  let mut cursor = 0
  for frame in audio.frames {
    for i = 0; i < frame.block_size; i = i + 1 {
      for channel = 0; channel < 3; channel = channel + 1 {
        assert_eq(frame.channels[channel][i], samples[cursor])
        cursor += 1
      }
    }
  }
  assert_eq(cursor, samples.length())
}

///|
test "Ogg stream writer reports exact metadata budget exhaustion" {
  let config = EncoderConfig::new(
    { sample_rate: 48000, channels: 2, bits_per_sample: 16, },
    block_size=16,
    effort=0,
  )
  let native = encode_pcm(Array::make(32, 0), config)
  let header = native[:42].to_array()
  header[4] = (header[4].to_int() & 127).to_byte()
  let writer = OggStreamWriter::new(max_buffer_bytes=42)
  assert_eq(writer.push(Bytes::from_array(header)), 42)
  let limited = try {
    ignore(writer.next())
    false
  } catch {
    Limit(_) => true
    _ => false
  }
  assert_true(limited)
  let sticky = try {
    ignore(writer.next())
    false
  } catch {
    Limit(_) => true
    _ => false
  }
  assert_true(sticky)
}

///|
test "Ogg stream writer errors are terminal and limits are explicit" {
  let samples : Array[Int32] = Array::makei(1024, i => i * 37 % 1000 - 500)
  let config = EncoderConfig::new(
    { sample_rate: 48000, channels: 2, bits_per_sample: 16, },
    block_size=256,
    effort=0,
  )
  let native = encode_pcm(samples, config)
  let writer = OggStreamWriter::new()
  let truncated = native[:native.length() - 1].to_owned()
  let rejected = try {
    oggstream_drive_failure(writer, truncated)
    false
  } catch {
    Invalid(_, _) => true
    _ => false
  }
  assert_true(rejected)
  let terminal = try {
    ignore(writer.next())
    false
  } catch {
    Invalid(_, _) => true
    _ => false
  }
  assert_true(terminal)
  let finish_terminal = try {
    writer.finish()
    false
  } catch {
    Invalid(_, _) => true
    _ => false
  }
  assert_true(finish_terminal)
  let push_terminal = try {
    ignore(writer.push(b"x"))
    false
  } catch {
    Invalid(_, _) => true
    _ => false
  }
  assert_true(push_terminal)
  let bad = OggStreamWriter::new()
  ignore(bad.push(b"not a flac stream"))
  let bad_signature = try {
    ignore(bad.next())
    false
  } catch {
    Invalid(_, _) => true
    _ => false
  }
  assert_true(bad_signature)
  let small = try {
    let _ = OggStreamWriter::new(max_buffer_bytes=41)
    false
  } catch {
    Limit(_) => true
    _ => false
  }
  assert_true(small)
}

///|
test "Ogg stream writer backpressure and finish semantics are stable" {
  let samples : Array[Int32] = Array::makei(2048, i => i * 37 % 1000 - 500)
  let config = EncoderConfig::new(
    { sample_rate: 48000, channels: 2, bits_per_sample: 16, },
    block_size=256,
    effort=0,
  )
  let native = encode_pcm(samples, config)
  let writer = OggStreamWriter::new()
  assert_eq(writer.push(native), native.length())
  assert_true(writer.next() is OggPage(_))
  assert_eq(writer.push(b"x"), 0)
  writer.finish()
  writer.finish()
  let rejected = try {
    ignore(writer.push(b"x"))
    false
  } catch {
    Invalid(_, _) => true
    _ => false
  }
  assert_true(rejected)
  let mut done = false
  while !done {
    match writer.next() {
      OggPage(_) => ()
      OggNeedInput => fail("finished Ogg writer requested input")
      OggDone => done = true
    }
  }
  assert_true(writer.next() is OggDone)
  writer.finish()
}

///|
test "Ogg stream writer matches whole mux for arbitrary native chunks" {
  let samples : Array[Int32] = Array::makei(8192 * 2, i => i * 37 % 2001 - 1000)
  let config = EncoderConfig::new(
    { sample_rate: 48000, channels: 2, bits_per_sample: 16, },
    block_size=1024,
    effort=0,
  )
  let native = encode_pcm(samples, config)
  let expected = ogg_from_flac(native)
  for cut in [1, 7, 63, 65536] {
    let (actual, _, _) = oggstream_collect(native, cut)
    assert_eq(actual, expected)
    assert_eq(decode(actual).integrity, Md5Verified)
  }
}
