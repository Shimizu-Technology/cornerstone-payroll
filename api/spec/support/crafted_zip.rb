# frozen_string_literal: true

require "zip"

# Builds zip archives header by header, so specs can hand readers archives
# whose local headers, central records and data disagree.
module CraftedZip
  # An archive's parts as [name, content] pairs, in archive order.
  def parts_of(bytes)
    parts = []
    Zip::InputStream.open(StringIO.new(bytes)) { |input| while (entry = input.get_next_entry) do parts << [ entry.name, input.read.b ] end }
    parts
  end

  # 2026-11-15 00:00:00 as a DOS date and time.
  def dos_stamp
    [ 0, ((2026 - 1980) << 9) | (11 << 5) | 15 ]
  end

  # Writes a zip by hand so a test can set every header field. Each part is
  # { name:, content: } plus, optionally: method (8 DEFLATE, 0 STORED);
  # data, the raw bytes written for it; local: and central: field overrides
  # (flags, method, crc, csize, size); descriptor (:signed, :unsigned, or raw
  # bytes) as streaming writers such as LibreOffice add one, with bit 3 set
  # and zero sizes in the local header; after, bytes written after it; and
  # offset_of, another part whose local header its central record points at.
  def craft_zip(parts, zip64: false)
    time, date = dos_stamp
    out = +"".b
    central = +"".b
    offsets = {}
    parts.each do |part|
      name = part.fetch(:name).b
      content = part.fetch(:content).b
      method = part.fetch(:method, 8)
      data = part[:data] || (method == 8 ? Zlib::Deflate.deflate(content, Zlib::DEFAULT_COMPRESSION).byteslice(2..-5) : content)
      real = { flags: 0, method: method, crc: Zlib.crc32(content), csize: data.bytesize, size: content.bytesize }
      descriptor = part[:descriptor]
      local = real.merge(descriptor ? { flags: 0x08, crc: 0, csize: 0, size: 0 } : {}).merge(part.fetch(:local, {}))
      record = real.merge(descriptor ? { flags: 0x08 } : {}).merge(part.fetch(:central, {}))
      offset = out.bytesize
      offsets[part[:name]] ||= offset
      version = zip64 ? 45 : 20
      local_extra = zip64 ? [ 1, 16, local[:size], local[:csize] ].pack("vvQ<Q<") : "".b
      local_sizes = zip64 ? [ 0xFFFFFFFF, 0xFFFFFFFF ] : local.values_at(:csize, :size)
      out << [ 0x04034b50, version, local[:flags], local[:method], time, date, local[:crc], *local_sizes, name.bytesize, local_extra.bytesize ].pack("VvvvvvVVVvv")
      out << name << local_extra << data
      # A ZIP64 descriptor's two sizes are 8 bytes each; the CRC stays 4.
      sizes = zip64 ? "Q<Q<" : "VV"
      out << case descriptor
      when :signed then [ 0x08074b50, real[:crc], real[:csize], real[:size] ].pack("VV#{sizes}")
      when :unsigned then [ real[:crc], real[:csize], real[:size] ].pack("V#{sizes}")
      else descriptor.to_s.b
      end
      out << part.fetch(:after, "".b).b
      header_offset = part[:offset_of] ? offsets.fetch(part[:offset_of]) : offset
      central_extra = zip64 ? [ 1, 24, record[:size], record[:csize], header_offset ].pack("vvQ<Q<Q<") : "".b
      central_fields = zip64 ? [ 0xFFFFFFFF, 0xFFFFFFFF ] : record.values_at(:csize, :size)
      central << [ 0x02014b50, version, version, record[:flags], record[:method], time, date, record[:crc], *central_fields,
        name.bytesize, central_extra.bytesize, 0, 0, 0, 0, zip64 ? 0xFFFFFFFF : header_offset ].pack("VvvvvvvVVVvvvvvVV")
      central << name << central_extra
    end
    central_offset = out.bytesize
    out << central
    if zip64
      end_offset = out.bytesize
      out << [ 0x06064b50, 44, 45, 45, 0, 0, parts.size, parts.size, central.bytesize, central_offset ].pack("VQ<vvVVQ<Q<Q<Q<")
      out << [ 0x07064b50, 0, end_offset, 1 ].pack("VVQ<V")
      out << [ 0x06054b50, 0, 0, 0xFFFF, 0xFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0 ].pack("VvvvvVVv")
    else
      out << [ 0x06054b50, 0, 0, parts.size, parts.size, central.bytesize, central_offset, 0 ].pack("VvvvvVVv")
    end
  end

  # Rewrites one part's content and the archive around it, header by header.
  def with_crafted_part(bytes, name, &change)
    craft_zip(parts_of(bytes).map { |part_name, content| { name: part_name, content: part_name == name ? change.call(content) : content } })
  end

  def with_crafted_parts(bytes, extra)
    craft_zip(parts_of(bytes).map { |name, content| { name: name, content: content } } + extra)
  end
end

RSpec.configure { |config| config.include CraftedZip }
