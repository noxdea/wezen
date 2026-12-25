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
        rect, pixels, changes = rectangle(animation, previous, frame.rgba, diff && index.positive?)
        compressed, blended = PNG.compress(pixels, rect[2], rect[3], compression, changes: changes)
        delay_num, delay_den = delay(frame.delay_ms)
        output << PNG.chunk("fcTL", [sequence, rect[2], rect[3], rect[0], rect[1], delay_num, delay_den, 0, blended ? 1 : 0].pack("N5n2C2"))
        sequence += 1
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

    # Returns the changed area and its pixels, then if possible only the changed pixels to blend over the previous frame.
    def rectangle(animation, previous, current, use_diff)
      return [[0, 0, animation.width, animation.height], current] unless use_diff && previous

      bounds = Image.diff_bounds(previous, current, animation.width, animation.height)
      return [[0, 0, 1, 1], current.byteslice(0, 4)] unless bounds

      patch = Image.crop(current, animation.width, animation.height, bounds)
      [bounds, patch, changes(Image.crop(previous, animation.width, animation.height, bounds), patch, bounds[2] * 4)]
    end

    # Leaves unchanged pixels transparent. Returns nil if a changed pixel is not opaque, which cannot be blended exactly.
    def changes(before, after, stride)
      unchanged_row = "\0".b * stride
      0.step(after.bytesize - 1, stride).map do |offset|
        row, old = after.byteslice(offset, stride), before.byteslice(offset, stride)
        next unchanged_row if row == old

        pixels = row.unpack("N*").zip(old.unpack("N*")).map do |pixel, previous|
          next 0 if pixel == previous
          return nil unless pixel & 255 == 255

          pixel
        end
        pixels.pack("N*")
      end.join
    end

    # The numerator is a 16-bit field, so long delays trade precision for range.
    def delay(milliseconds)
      return [0, 1000] if milliseconds.zero?

      common = milliseconds.gcd(1000)
      return [milliseconds / common, 1000 / common] if milliseconds / common <= MAX_UINT16

      denominator = [100, 10].find { |candidate| milliseconds * candidate / 1000 < MAX_UINT16 } || 1
      [(milliseconds * denominator / 1000.0).round.clamp(0, MAX_UINT16), denominator]
    end
    private_class_method :rectangle, :changes, :delay
  end
end
