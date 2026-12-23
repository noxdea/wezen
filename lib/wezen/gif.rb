# frozen_string_literal: true

module Wezen
  module GIF
    MAX_UINT16 = 65_535
    module_function

    def encode(animation, colors: 256, palette: :global, dither: :floyd_steinberg, diff: true)
      raise ArgumentError, "animation must contain at least one frame" if animation.size.zero?
      raise ArgumentError, "palette must be :global, :adaptive, or a Palette" unless palette == :global || palette == :adaptive || palette.respond_to?(:colors)
      limit = Integer(colors)
      raise ArgumentError, "colors must be between 2 and 256" unless limit.between?(2, 256)
      raise ArgumentError, "GIF dimensions must not exceed #{MAX_UINT16}" if [animation.width, animation.height].max > MAX_UINT16
      raise ArgumentError, "palette must contain between 1 and 256 colors" if palette.respond_to?(:colors) && !palette.colors.length.between?(1, 256)

      frames = animation.each.to_a
      source_palette = palette.respond_to?(:colors) ? palette : Quantize.palette(animation, colors: limit, spare: diff && frames.length > 1)
      color_count = source_palette.colors.length
      bits = [Math.log2(color_count).ceil, 1].max
      table_size = 1 << bits
      colors_table = source_palette.colors + Array.new(table_size - color_count, [0, 0, 0])
      unchanged_index = source_palette.transparent_index || (color_count if color_count < table_size)
      output = "GIF89a".b
      output << [animation.width, animation.height, 0x80 | ((bits - 1) << 4) | (bits - 1), 0, 0].pack("vvC3")
      colors_table.each { |color| output << color.pack("C3") }
      output << loop_extension(animation.loop)

      full = [0, 0, animation.width, animation.height]
      delays = delays(frames)
      previous = nil
      frames.each_with_index do |frame, index|
        following = frames[index + 1]
        # GIF can only erase pixels by clearing the area of the frame that drew them.
        erase = following && source_palette.transparent_index && erases?(frame.rgba, following.rgba, animation.width)
        rect = full
        rect = Image.diff_bounds(previous, frame.rgba, animation.width, animation.height) || [0, 0, 1, 1] if previous && !erase
        x, y, width, height = rect
        patch = Quantize.apply_with_size(
          crop(frame.rgba, animation, rect), source_palette, width: width, height: height, dither: dither, origin: [x, y],
          previous: (crop(previous, animation, rect) if previous && unchanged_index), unchanged_index: unchanged_index
        )
        # Some decoders clear to an opaque background unless the frame also declares a transparent index.
        transparent = unchanged_index if unchanged_index && (erase || patch.include?(unchanged_index.chr))
        output << graphic_control(delays[index], transparent, erase ? 2 : 0)
        output << image_descriptor(rect)
        output << sub_blocks(lzw(patch, [bits, 2].max), [bits, 2].max)
        previous = diff && !erase ? frame.rgba : nil
      end
      output << "\x3B".b
    end

    def write(path, animation, **options)
      File.binwrite(path, encode(animation, **options))
      path
    end

    def crop(rgba, animation, rect)
      rect == [0, 0, animation.width, animation.height] ? rgba : Image.crop(rgba, animation.width, animation.height, rect)
    end

    def erases?(current, following, width)
      row_bytes = width * 4
      0.step(current.bytesize - 1, row_bytes).any? do |offset|
        row = current.byteslice(offset, row_bytes)
        next_row = following.byteslice(offset, row_bytes)
        row != next_row && row.unpack("N*").zip(next_row.unpack("N*")).any? { |before, after| before & 255 >= 128 && after & 255 < 128 }
      end
    end

    # Rounds the running total, not each delay, so the animation keeps its duration.
    # Players slow down delays under 2 centiseconds, so rounding never introduces one.
    def delays(frames)
      elapsed = 0
      shown = 0
      frames.map do |frame|
        elapsed += frame.delay_ms
        target = (elapsed / 10.0).round
        delay = [target - shown, [(frame.delay_ms / 10.0).round, 2].min].max
        shown = [shown + delay, target].max
        [delay, MAX_UINT16].min
      end
    end

    # `loop` counts plays, but the GIF extension counts repeats after the first play.
    def loop_extension(loop)
      return "".b if loop == 1

      "!\xFF\x0BNETSCAPE2.0\x03\x01".b + [(loop - 1).clamp(0, MAX_UINT16)].pack("v") + "\0".b
    end

    def graphic_control(delay, transparent_index, disposal)
      "!\xF9\x04".b + [disposal << 2 | (transparent_index ? 1 : 0), delay, transparent_index || 0].pack("CvC") + "\0".b
    end

    def image_descriptor(rect)
      x, y, width, height = rect
      [44, x, y, width, height, 0].pack("CvvvvC")
    end

    def sub_blocks(bytes, minimum_code_size)
      output = minimum_code_size.chr.b
      0.step(bytes.bytesize - 1, 255) do |offset|
        slice = bytes.byteslice(offset, 255)
        output << slice.bytesize << slice
      end
      output << "\0".b
    end

    def lzw(indices, minimum_code_size)
      clear = 1 << minimum_code_size
      ending = clear + 1
      dictionary = {}
      next_code = ending + 1
      code_size = minimum_code_size + 1
      writer = BitWriter.new
      writer.write(clear, code_size)
      prefix = nil
      indices.each_byte do |value|
        if prefix.nil?
          prefix = value
          next
        end
        key = (prefix << 8) | value
        if (code = dictionary[key])
          prefix = code
          next
        end
        writer.write(prefix, code_size)
        if next_code < 4096
          dictionary[key] = next_code
          next_code += 1
          code_size += 1 if next_code > (1 << code_size) && code_size < 12
        else
          writer.write(clear, code_size)
          dictionary.clear
          next_code = ending + 1
          code_size = minimum_code_size + 1
        end
        prefix = value
      end
      writer.write(prefix, code_size)
      # Reading the last prefix can complete a code width in the decoder.
      code_size += 1 if next_code == (1 << code_size) && code_size < 12
      writer.write(ending, code_size)
      writer.finish
    end

    class BitWriter
      def initialize
        @bytes = String.new(encoding: Encoding::BINARY)
        @buffer = 0
        @bits = 0
      end

      def write(value, width)
        @buffer |= value << @bits
        @bits += width
        while @bits >= 8
          @bytes << (@buffer & 255)
          @buffer >>= 8
          @bits -= 8
        end
      end

      def finish
        @bytes << (@buffer & 255) if @bits.positive?
        @bytes
      end
    end

    private_class_method :crop, :erases?, :delays, :loop_extension, :graphic_control, :image_descriptor,
      :sub_blocks, :lzw
  end
end
