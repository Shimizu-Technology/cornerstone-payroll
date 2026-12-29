# frozen_string_literal: true

require "zlib"

# Small hand-written PDFs that hung pdf-reader 2.15.1 or used up its memory
# (issue #1538). Each is a few hundred kilobytes at most and is built when a
# spec asks for it, so no hostile file sits in the repo.
module CraftedPdf
  module_function

  # A one-page PDF whose objects are written in order, with a classic xref
  # table. objects are the bodies of objects 1..n; 1 is the catalog and 2 the
  # page tree. xref_count replaces the subsection's object count.
  def classic_pdf(objects, xref_count: nil)
    body = +"%PDF-1.7\n".b
    offsets = objects.each_with_index.map do |object, index|
      body.bytesize.tap { body << "#{index + 1} 0 obj\n".b << object.b << "\nendobj\n".b }
    end
    xref = body.bytesize
    body << "xref\n0 #{xref_count || offsets.size + 1}\n0000000000 65535 f \n"
    offsets.each { |offset| body << format("%010d 00000 n \n", offset) }
    body << "trailer\n<< /Size #{offsets.size + 1} /Root 1 0 R >>\nstartxref\n#{xref}\n%%EOF\n"
    body
  end

  def page_objects(content_stream)
    [ "<< /Type /Catalog /Pages 2 0 R >>",
      "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
      "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R " \
        "/Resources << /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >> >> >>",
      content_stream ]
  end

  # CVE-2026-155158: an xref subsection that claims two billion entries.
  def huge_xref_count
    classic_pdf(page_objects("<< /Length 34 >>\nstream\nBT /F1 12 Tf 72 720 Td (Hi) Tj ET\nendstream"),
      xref_count: 2_000_000_000)
  end

  # CVE-2026-155159: a page whose content stream is about 200 KB deflated
  # and inflates past pdf-reader's 200 MB limit.
  def decompression_bomb(inflated_mb: 210)
    deflate = Zlib::Deflate.new(Zlib::BEST_COMPRESSION)
    chunk = ("\0" * (1024 * 1024)).b
    data = +"".b
    inflated_mb.times { data << deflate.deflate(chunk) }
    data << deflate.finish
    classic_pdf(page_objects("<< /Length #{data.bytesize} /Filter /FlateDecode >>\nstream\n".b + data + "\nendstream".b))
  end

  # CVE-2026-155650: the catalog lives in an object stream whose /N says it
  # holds two billion objects. 2.15.1 read that many offset pairs, forever.
  def endless_object_stream
    objstm_data = "1 0 ".b
    first = objstm_data.bytesize
    objstm_data << "<< /Type /Catalog /Pages 2 0 R >>"
    body = +"%PDF-1.7\n".b
    offsets = {}
    offsets[2] = body.bytesize
    body << "2 0 obj\n<< /Type /Pages /Kids [] /Count 0 >>\nendobj\n"
    offsets[3] = body.bytesize
    body << "3 0 obj\n<< /Type /ObjStm /N 2000000000 /First #{first} /Length #{objstm_data.bytesize} >>\nstream\n"
    body << objstm_data << "\nendstream\nendobj\n"
    offsets[4] = body.bytesize
    # type 0 free, type 1 offset, type 2 in object stream 3 at index 0
    rows = [ [ 0, 0, 65_535 ], [ 2, 3, 0 ], [ 1, offsets[2], 0 ], [ 1, offsets[3], 0 ], [ 1, offsets[4], 0 ] ]
    xref_data = rows.map { |type, field, gen| [ type, field, gen ].pack("CNn") }.join
    body << "4 0 obj\n<< /Type /XRef /Size 5 /W [1 4 2] /Root 1 0 R /Length #{xref_data.bytesize} >>\nstream\n"
    body << xref_data << "\nendstream\nendobj\n"
    body << "startxref\n#{offsets[4]}\n%%EOF\n"
    body
  end

  def all
    @all ||= { "huge xref count" => huge_xref_count, "decompression bomb" => decompression_bomb,
      "endless object stream" => endless_object_stream }
  end
end
