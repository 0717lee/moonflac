///|
/// Incremental native FLAC to Ogg FLAC muxing. One native packet is retained
/// while the preceding audio frame is emitted, so the final frame can carry EOS.
priv enum OggWriterPhase {
  Signature
  Metadata
  Audio
}

///|
/// One owned Ogg page, a request for more native bytes, or stable completion.
pub(all) enum OggStreamEvent {
  OggPage(Bytes)
  OggNeedInput
  OggDone
}

///|
/// Bounded push/pull native FLAC to Ogg FLAC writer. Output pages are owned.
struct OggStreamWriter {
  serial : UInt32
  vendor : String
  limit : Int32
  mut phase : OggWriterPhase
  mut packet : Array[Byte]
  blocks : Array[Bytes]
  mut metadata_bytes : Int32
  mut info : StreamInfo?
  mut held : Bytes?
  mut held_granule : UInt64
  pages : Array[Bytes]
  mut page_at : Int32
  mut output_bytes : Int32
  mut sequence : UInt32
  mut offset : Int64
  mut retry_at : Int32
  mut samples : Int64
  mut frames : Int64
  mut strategy : Bool?
  mut first_block : Int32
  mut previous_block : Int32
  mut short_block : Bool
  mut properties_changed : Bool
  digest : Md5
  mut ended : Bool
  mut completed : Bool
  mut failed : FlacError?
  mut peak_native : Int32
  mut peak_output : Int32
}

///|
/// max_buffer_bytes bounds native metadata in aggregate and each audio packet.
pub fn OggStreamWriter::new(
  serial~ : UInt32 = OGG_FLAC_SERIAL,
  vendor~ : String = "MoonFLAC",
  max_buffer_bytes~ : Int32 = 33554432,
) -> OggStreamWriter raise FlacError {
  if max_buffer_bytes < 42 {
    raise Limit("Ogg writer buffer limit is below native STREAMINFO size")
  }
  {
    serial,
    vendor,
    limit: max_buffer_bytes,
    phase: Signature,
    packet: [],
    blocks: [],
    metadata_bytes: 0,
    info: None,
    held: None,
    held_granule: 0UL,
    pages: [],
    page_at: 0,
    output_bytes: 0,
    sequence: 0U,
    offset: 0L,
    retry_at: 1,
    samples: 0L,
    frames: 0L,
    strategy: None,
    first_block: 0,
    previous_block: 0,
    short_block: false,
    properties_changed: false,
    digest: Md5::new(),
    ended: false,
    completed: false,
    failed: None,
    peak_native: 0,
    peak_output: 0,
  }
}

///|
pub fn OggStreamWriter::buffered_bytes(self : OggStreamWriter) -> Int32 {
  let mut total = self.packet.length()
  for block in self.blocks {
    total += block.length()
  }
  if self.held is Some(bytes) {
    total += bytes.length()
  }
  total
}

///|
pub fn OggStreamWriter::output_buffered_bytes(self : OggStreamWriter) -> Int32 {
  self.output_bytes
}

///|
pub fn OggStreamWriter::peak_buffered_bytes(self : OggStreamWriter) -> Int32 {
  self.peak_native
}

///|
pub fn OggStreamWriter::peak_output_buffered_bytes(
  self : OggStreamWriter,
) -> Int32 {
  self.peak_output
}

///|
fn OggStreamWriter::record_peak(self : OggStreamWriter) -> Unit {
  let native = self.buffered_bytes()
  if native > self.peak_native {
    self.peak_native = native
  }
  if self.output_bytes > self.peak_output {
    self.peak_output = self.output_bytes
  }
}

///|
fn OggStreamWriter::has_pages(self : OggStreamWriter) -> Bool {
  self.page_at < self.pages.length()
}

///|
fn OggStreamWriter::queue_pages(
  self : OggStreamWriter,
  additions : Array[Bytes],
) -> Unit {
  for page in additions {
    self.pages.push(page)
    self.output_bytes += page.length()
  }
  self.record_peak()
}

///|
fn OggStreamWriter::next_page(self : OggStreamWriter) -> Bytes {
  let page = self.pages[self.page_at]
  self.page_at += 1
  self.output_bytes -= page.length()
  if self.page_at == self.pages.length() {
    self.pages.clear()
    self.page_at = 0
    self.output_bytes = 0
  }
  page
}

///|
/// Accepts a copied prefix. Drain next before retrying an unaccepted suffix.
pub fn OggStreamWriter::push(
  self : OggStreamWriter,
  data : Bytes,
) -> Int32 raise FlacError {
  if self.failed is Some(error) {
    raise error
  }
  if self.ended {
    raise Invalid(self.offset, "native FLAC supplied after Ogg writer finish")
  }
  let outcome = Ok(self.push_input(data)) catch { error => Err(error) }
  match outcome {
    Ok(count) => count
    Err(error) => {
      self.failed = Some(error)
      raise error
    }
  }
}

///|
fn OggStreamWriter::push_input(
  self : OggStreamWriter,
  data : Bytes,
) -> Int32 raise FlacError {
  if self.failed is Some(error) {
    raise error
  }
  if self.ended {
    raise Invalid(self.offset, "native FLAC supplied after Ogg writer finish")
  }
  if self.has_pages() {
    return 0
  }
  let used = match self.phase {
    Signature | Metadata => self.metadata_bytes + self.packet.length()
    Audio => self.packet.length()
  }
  let room = self.limit - used
  if room <= 0 {
    return 0
  }
  let capacity = if room < 65536 { room } else { 65536 }
  let count = if data.length() < capacity { data.length() } else { capacity }
  for i = 0; i < count; i = i + 1 {
    self.packet.push(data[i])
  }
  self.record_peak()
  count
}

///|
/// Declares native EOF. Repeated successful finish calls are harmless.
pub fn OggStreamWriter::finish(self : OggStreamWriter) -> Unit raise FlacError {
  if self.failed is Some(error) {
    raise error
  }
  if !self.ended {
    self.ended = true
  }
}

///|
/// Pull one page at a time. Errors are terminal; OggDone remains stable.
pub fn OggStreamWriter::next(self : OggStreamWriter) -> OggStreamEvent raise FlacError {
  if self.failed is Some(error) {
    raise error
  }
  let outcome = Ok(self.read_event()) catch { error => Err(error) }
  match outcome {
    Ok(event) => event
    Err(error) => {
      self.failed = Some(error)
      raise error
    }
  }
}

///|
fn OggStreamWriter::truncated(self : OggStreamWriter) -> Unit raise FlacError {
  raise Invalid(
    self.offset + self.packet.length().to_int64(),
    "truncated native FLAC stream",
  )
}

///|
fn OggStreamWriter::read_event(
  self : OggStreamWriter,
) -> OggStreamEvent raise FlacError {
  while true {
    if self.has_pages() {
      return OggPage(self.next_page())
    }
    if self.completed {
      return OggDone
    }
    match self.phase {
      Signature => {
        if self.packet.length() < 4 {
          if self.ended {
            self.truncated()
          }
          return OggNeedInput
        }
        if Bytes::from_array(self.packet[:4].to_owned()) != b"fLaC" {
          raise Invalid(0L, "Ogg muxing requires a native FLAC stream")
        }
        self.packet = self.packet[4:].to_owned()
        self.metadata_bytes = 4
        self.offset += 4L
        self.phase = Metadata
        self.record_peak()
      }
      Metadata => {
        if self.packet.length() < 4 {
          if self.ended {
            self.truncated()
          }
          if self.metadata_bytes + self.packet.length() >= self.limit {
            raise Limit("native FLAC metadata exceeds Ogg writer buffer limit")
          }
          return OggNeedInput
        }
        let flags = self.packet[0].to_int()
        let kind = flags & 127
        let length = self.packet[1].to_int() * 65536 +
          self.packet[2].to_int() * 256 +
          self.packet[3].to_int()
        if kind == 127 || (self.blocks.is_empty() && (kind != 0 || length != 34)) {
          raise Invalid(self.offset, "Ogg FLAC requires STREAMINFO first")
        }
        if self.metadata_bytes.to_int64() + 4L + length.to_int64() >
          self.limit.to_int64() {
          raise Limit("native FLAC metadata exceeds Ogg writer buffer limit")
        }
        let block_bytes = 4 + length
        if self.packet.length() < block_bytes {
          if self.ended {
            self.truncated()
          }
          return OggNeedInput
        }
        let block = Bytes::from_array(self.packet[:block_bytes].to_owned())
        self.blocks.push(block)
        self.packet = self.packet[block_bytes:].to_owned()
        self.metadata_bytes += block_bytes
        self.offset += block_bytes.to_int64()
        self.record_peak()
        if (flags & 128) != 0 {
          self.start_metadata_pages()
          self.phase = Audio
        }
      }
      Audio => {
        if self.packet.is_empty() {
          if self.ended {
            self.finish_audio()
            continue
          }
          return OggNeedInput
        }
        if !self.ended && self.packet.length() < self.retry_at {
          return OggNeedInput
        }
        let bytes = Bytes::from_array(self.packet)
        let parsed = parse_frame(bytes, 0, self.info.unwrap(), self.offset) catch {
          NeedMore => {
            if self.ended {
              self.truncated()
            }
            if self.packet.length() >= self.limit {
              raise Limit("native FLAC frame exceeds Ogg writer buffer limit")
            }
            let size = self.packet.length()
            self.retry_at = if size > self.limit / 2 {
              self.limit
            } else {
              size * 2
            }
            return OggNeedInput
          }
          error => raise error
        }
        let (frame, next) = parsed
        if next != frame.byte_length {
          raise Invalid(self.offset, "native FLAC frame boundary mismatch")
        }
        self.accept_frame(frame)
        let frame_packet = bytes[:frame.byte_length].to_owned()
        self.packet = self.packet[frame.byte_length:].to_owned()
        self.offset += frame.byte_length.to_int64()
        self.retry_at = 1
        let granule = self.samples.reinterpret_as_uint64()
        if self.held is Some(previous) {
          let previous_granule = self.held_granule
          let (pages, sequence) = ogg_packet_pages(
            previous,
            self.serial,
            self.sequence,
            previous_granule,
            false,
          )
          self.queue_pages(pages)
          self.sequence = sequence
        }
        self.held = Some(frame_packet)
        self.held_granule = granule
        self.record_peak()
      }
    }
  } nobreak {
    raise Invalid(self.offset, "Ogg writer did not complete")
  }
}

///|
fn OggStreamWriter::start_metadata_pages(self : OggStreamWriter) -> Unit raise FlacError {
  let native : Array[Byte] = [102, 76, 97, 67]
  for block in self.blocks {
    for byte in block {
      native.push(byte)
    }
  }
  let (metadata, consumed) = parse_metadata(
    Bytes::from_array(native),
    max_metadata_bytes=self.limit,
  )
  if consumed != self.metadata_bytes {
    raise Invalid(self.offset, "native FLAC metadata boundary mismatch")
  }
  let packets : Array[Bytes] = []
  for i = 1; i < self.blocks.length(); i = i + 1 {
    packets.push(self.blocks[i])
  }
  if packets.is_empty() {
    packets.push(ogg_vorbis_comment(self.vendor))
  }
  if packets.length() > 65535 {
    raise Limit("Ogg FLAC header packet count exceeds 16 bits")
  }
  let pages : Array[Bytes] = [
    ogg_make_page(
      ogg_first_packet(self.blocks[0], packets.length()),
      2,
      0UL,
      self.serial,
      self.sequence,
    ),
  ]
  let mut sequence = self.sequence + 1U
  for i = 0; i < packets.length(); i = i + 1 {
    let last = i == packets.length() - 1
    let block = ogg_metadata_block(packets[i], last)
    let (metadata_pages, next) = ogg_packet_pages(
      block,
      self.serial,
      sequence,
      0UL,
      false,
    )
    for page in metadata_pages {
      pages.push(page)
    }
    sequence = next
  }
  self.info = Some(metadata.info)
  self.sequence = sequence
  self.blocks.clear()
  self.queue_pages(pages)
}

///|
fn OggStreamWriter::accept_frame(
  self : OggStreamWriter,
  frame : Frame,
) -> Unit raise FlacError {
  let info = self.info.unwrap()
  if frame.block_size > info.max_block_size {
    raise Invalid(frame.byte_offset, "block exceeds STREAMINFO maximum")
  }
  let different_properties = frame.channels.length() != info.channels ||
    frame.bits_per_sample != info.bits_per_sample ||
    frame.sample_rate != info.sample_rate
  if self.frames == 0L && different_properties {
    raise Invalid(
      frame.byte_offset,
      "initial frame properties disagree with STREAMINFO",
    )
  }
  if self.frames > 0L && different_properties {
    self.properties_changed = true
  }
  if !self.properties_changed &&
    (
      (
        info.max_frame_size != 0 &&
        frame.byte_length > info.max_frame_size
      ) ||
      (
        info.min_frame_size != 0 &&
        frame.byte_length < info.min_frame_size
      )
    ) {
    raise Invalid(frame.byte_offset, "frame size outside STREAMINFO range")
  }
  if self.frames > 0L && self.previous_block < info.min_block_size {
    raise Invalid(frame.byte_offset, "short block before final frame")
  }
  match self.strategy {
    Some(strategy) => {
      if strategy != frame.variable_block {
        raise Invalid(frame.byte_offset, "blocking strategy changed")
      }
    }
    None => {
      self.strategy = Some(frame.variable_block)
      self.first_block = frame.block_size
    }
  }
  if frame.variable_block {
    if frame.number != self.samples {
      raise Invalid(frame.byte_offset, "noncontiguous sample number")
    }
  } else {
    if frame.number != self.frames {
      raise Invalid(frame.byte_offset, "noncontiguous frame number")
    }
    if self.short_block || frame.block_size > self.first_block {
      raise Invalid(frame.byte_offset, "invalid fixed-block sequence")
    }
    if frame.block_size < self.first_block {
      self.short_block = true
    }
  }
  let end = self.samples + frame.block_size.to_int64()
  if info.total_samples != 0L && end > info.total_samples {
    raise Invalid(frame.byte_offset, "decoded samples exceed STREAMINFO")
  }
  md5_update_frame(self.digest, frame)
  self.samples = end
  self.frames += 1L
  self.previous_block = frame.block_size
}

///|
fn OggStreamWriter::finish_audio(self : OggStreamWriter) -> Unit raise FlacError {
  if self.frames == 0L || self.held is None {
    raise Invalid(self.offset, "native FLAC contains no audio frames")
  }
  let info = self.info.unwrap()
  if info.total_samples != 0L && info.total_samples != self.samples {
    raise Invalid(self.offset, "sample count does not match STREAMINFO")
  }
  let mut available = false
  for byte in info.md5 {
    if byte != 0 {
      available = true
    }
  }
  if available && self.digest.digest() != info.md5 {
    raise Invalid(self.offset, "STREAMINFO MD5 mismatch")
  }
  let packet = self.held.unwrap()
  let (pages, sequence) = ogg_packet_pages(
    packet,
    self.serial,
    self.sequence,
    self.held_granule,
    true,
  )
  self.held = None
  self.sequence = sequence
  self.completed = true
  self.queue_pages(pages)
}
