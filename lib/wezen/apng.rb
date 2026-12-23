# frozen_string_literal: true

module Wezen
  module APNG
    MAX_UINT16 = 65_535
    module_function

    def encode(animation, compression: 9, diff: true)
      raise ArgumentError, "animation must contain at least one frame" if animation.size.zero?
      frames = animation.each.to_a
      sequence = 0
      output = PNG::SIGNATURE.dup
      output << PNG.chunk("IHDR", [animation.width, animation.height, 8, 6, 0, 0, 0].pack("NNC5"))
      output << PNG.chunk("acTL", [frames.length, animation.loop].pack("N2"))
      previous = nil
      frames.each_with_index do |frame, index|
        rect, pixels, blend = rectangle(animation, previous, frame.rgba, diff && index.positive?)
        delay_num, delay_den = delay(frame.delay_ms)
        output << PNG.chunk("fcTL", [sequence, rect[2], rect[3], rect[0], rect[1], delay_num, delay_den, 0, blend].pack("N5n2C2"))
        sequence += 1
        scanlines = scanlines(pixels, rect[2], rect[3])
        compressed = Zlib::Deflate.deflate(scanlines, Integer(compression))
        if index.zero?
          output << PNG.chunk("IDAT", compressed)
        else
          output << PNG.chunk("fdAT", [sequence].pack("N") + compressed)
          sequence += 1
        end
        previous = frame.rgba
      end
      output << PNG.chunk("IEND", "".b)
    end

    def write(path, animation, **options)
      File.binwrite(path, encode(animation, **options))
      path
    end

    def rectangle(animation, previous, current, use_diff)
      return [[0, 0, animation.width, animation.height], current, 0] unless use_diff && previous

      bounds = Image.diff_bounds(previous, current, animation.width, animation.height)
      return [[0, 0, 1, 1], "\0\0\0\0".b, 1] unless bounds

      patch = Image.crop(current, animation.width, animation.height, bounds)
      # Blending over the canvas is only exact for opaque pixels; anything else replaces the rectangle.
      opaque = patch.unpack("N*").all? { |pixel| pixel & 255 == 255 }
      [bounds, patch, opaque ? 1 : 0]
    end

    def scanlines(rgba, width, height)
      raw = String.new(encoding: Encoding::BINARY)
      height.times { |row| raw << "\0" << rgba.byteslice(row * width * 4, width * 4) }
      raw
    end

    # The numerator is a 16-bit field, so long delays trade precision for range.
    def delay(milliseconds)
      return [0, 1000] if milliseconds.zero?

      common = milliseconds.gcd(1000)
      return [milliseconds / common, 1000 / common] if milliseconds / common <= MAX_UINT16

      denominator = [100, 10].find { |candidate| milliseconds * candidate / 1000 < MAX_UINT16 } || 1
      [(milliseconds * denominator / 1000.0).round.clamp(0, MAX_UINT16), denominator]
    end
    private_class_method :rectangle, :scanlines, :delay
  end
end
