# frozen_string_literal: true

module Wezen
  module PNG
    SIGNATURE = "\x89PNG\r\n\x1a\n".b.freeze
    BLOCK = 512
    HIGH = ("80" * BLOCK).to_i(16)
    private_constant :BLOCK, :HIGH
    module_function

    def encode(width, height, rgba, compression: 9)
      validate(width, height, rgba)
      SIGNATURE + chunk("IHDR", [width, height, 8, 6, 0, 0, 0].pack("NNC5")) +
        chunk("IDAT", compress(rgba, width, height, compression).first) + chunk("IEND", "".b)
    end

    def write(path, width, height, rgba, **options)
      File.binwrite(path, encode(width, height, rgba, **options))
      path
    end

    def chunk(kind, data)
      [data.bytesize].pack("N") + kind + data + [Zlib.crc32(kind + data)].pack("N")
    end

    # Compresses the image, or the changes that give the same picture if they are smaller.
    # Returns true as well if it took the changes.
    # Flat interfaces compress best as they are, gradients and photographs as differences from the row above.
    def compress(rgba, width, height, compression, changes: nil)
      stride = width * 4
      above = "\0".b * stride + rgba.byteslice(0, rgba.bytesize - stride)
      candidates = [scanlines(rgba, 0, stride, height), scanlines(subtract(rgba, above), 2, stride, height)]
      candidates << scanlines(changes, 0, stride, height) if changes
      # Lower levels are faster but often prefer the wrong one.
      best = candidates.min_by { |lines| Zlib::Deflate.deflate(lines, 4).bytesize }
      [Zlib::Deflate.deflate(best, Integer(compression)), best.equal?(candidates[2])]
    end

    def scanlines(bytes, filter, stride, height)
      output = String.new(capacity: (stride + 1) * height, encoding: Encoding::BINARY)
      height.times { |row| output << filter << bytes.byteslice(row * stride, stride) }
      output
    end

    # Subtracts each byte modulo 256. Whole blocks are one Integer each, which is much faster than a loop.
    # The high bits are set aside, so that no byte borrows from the next.
    def subtract(left, right)
      0.step(left.bytesize - 1, BLOCK).map do |offset|
        blocks = [left, right].map { |bytes| bytes.byteslice(offset, BLOCK) }
        size = blocks.first.bytesize
        next "\0".b * size if blocks.first == blocks.last

        a, b = blocks.map { |bytes| bytes.unpack1("H*").to_i(16) }
        high = HIGH >> (BLOCK - size) * 8
        difference = ((a | high) - (b & ~high)) ^ ((a ^ b ^ high) & high)
        [difference.to_s(16).rjust(size * 2, "0")].pack("H*")
      end.join
    end

    def validate(width, height, rgba)
      raise ArgumentError, "invalid image dimensions" unless width.to_i.positive? && height.to_i.positive?
      raise ArgumentError, "invalid RGBA pixels" unless rgba.bytesize == width * height * 4
    end
    private_class_method :scanlines, :subtract, :validate
  end
end
