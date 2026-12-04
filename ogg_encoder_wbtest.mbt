///|
fn ogg_encoder_test_samples(count : Int32, channels : Int32) -> Array[Int32] {
  let samples : Array[Int32] = []
  let mut value : Int32 = 0
  for _i = 0; _i < count; _i = _i + 1 {
    for _c = 0; _c < channels; _c = _c + 1 {
      value = (value + 37) % 2001 - 1000
      samples.push(value)
    }
  }
  samples
}

///|
test "Ogg mux roundtrip preserves PCM and stream metadata" {
  let samples = ogg_encoder_test_samples(8192, 2)
  let config = EncoderConfig::new(
    { sample_rate: 48000, channels: 2, bits_per_sample: 16, },
    block_size=1024,
    effort=0,
  )
  let native = encode_pcm(samples, config)
  let ogg = ogg_from_flac(native)
  assert_eq(ogg[:4], b"OggS")
  let audio = decode(ogg)
  assert_eq(audio.frames.length(), 8)
  assert_eq(audio.frames[0].block_size, 1024)
  assert_eq(audio.metadata.info.sample_rate, 48000)
  assert_eq(audio.metadata.info.channels, 2)
  assert_eq(audio.metadata.comments.unwrap().vendor, "MoonFLAC")
  let mut at = 0
  for frame in audio.frames {
    for i = 0; i < frame.block_size; i = i + 1 {
      for c = 0; c < 2; c = c + 1 {
        assert_eq(frame.channels[c][i], samples[at])
        at += 1
      }
    }
  }
  assert_eq(at, samples.length())
}

///|
fn ogg_large_frame_test_samples(
  frames : Int32,
  channels : Int32,
) -> Array[Int32] {
  let mut state = 0x4d464c43U
  Array::makei(frames * channels, _i => {
    state = state * 1664525U + 1013904223U
    state.reinterpret_as_int()
  })
}

///|
test "Ogg mux continues a frame across pages" {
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
  let ogg = ogg_from_flac(native)
  let audio = decode(ogg)
  assert_eq(audio.frames.length(), 1)
  assert_eq(audio.frames[0].block_size, 8192)
  assert_eq(audio.frames[0].channels.length(), 8)
  assert_eq(audio.frames[0].channels[7][8191], samples[8191 * 8 + 7])
}

///|
test "Ogg mux honors serial and vendor options" {
  let samples = ogg_encoder_test_samples(1024, 2)
  let config = EncoderConfig::new(
    { sample_rate: 48000, channels: 2, bits_per_sample: 16, },
    block_size=1024,
    effort=0,
  )
  let native = encode_pcm(samples, config)
  let ogg = ogg_from_flac(native, serial=0x12345678U, vendor="MoonTest")
  assert_eq(ogg[14].to_int(), 0x78)
  assert_eq(ogg[15].to_int(), 0x56)
  assert_eq(ogg[16].to_int(), 0x34)
  assert_eq(ogg[17].to_int(), 0x12)
  let audio = decode(ogg)
  assert_eq(audio.metadata.comments.unwrap().vendor, "MoonTest")
}

///|
test "Ogg mux rejects non-FLAC input" {
  let invalid = try {
    let _ = ogg_from_flac(b"not a flac stream")
    false
  } catch {
    Invalid(_, _) => true
    _ => false
  }
  assert_true(invalid)
}

///|
test "Ogg packet pagination handles exact page-sized chunks" {
  let exact = Bytes::make(65025, 0)
  let (pages, next) = ogg_packet_pages(exact, 1U, 0U, 1UL, false)
  assert_eq(pages.length(), 2)
  assert_eq(next, 2U)
  let tail = pages[1].to_array()
  assert_eq(tail[26].to_int(), 2)
  assert_eq(tail[27].to_int(), 255)
  assert_eq(tail[28].to_int(), 0)
  let larger = Bytes::make(65026, 0)
  let (pages, next) = ogg_packet_pages(larger, 1U, 0U, 1UL, false)
  assert_eq(pages.length(), 2)
  assert_eq(next, 2U)
  let first = pages[0].to_array()
  assert_eq(first[26].to_int(), 255)
  for i = 0; i < 255; i = i + 1 {
    assert_eq(first[27 + i].to_int(), 255)
  }
}
