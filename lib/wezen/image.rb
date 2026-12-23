# frozen_string_literal: true

module Wezen
  module Image
    module_function

    def scale(rgba, width, height, to_width:, to_height:)
      width = Integer(width); height = Integer(height)
      to_width = Integer(to_width); to_height = Integer(to_height)
      validate!(rgba, width, height)
      raise ArgumentError, "invalid target dimensions" unless to_width.positive? && to_height.positive?

      columns = source_ranges(width, to_width)
      bins = {}
      source_ranges(height, to_height).map do |rows|
        bins.delete_if { |y, _sums| y < rows.begin }
        totals = rows.map { |y| bins[y] ||= bin_row(rgba, width, y, columns) }
        totals = totals.length == 1 ? totals.first : totals.transpose.map(&:sum)
        columns.each_with_index.flat_map do |range, x|
          red, green, blue, alpha = totals[x * 4, 4]
          next [0, 0, 0, 0] if alpha.zero?

          [round_divide(red, alpha), round_divide(green, alpha), round_divide(blue, alpha), round_divide(alpha, range.size * rows.size)]
        end.pack("C*")
      end.join
    end

    def source_ranges(size, to_size) = Array.new(to_size) { |index| (index * size / to_size)...-(-(index + 1) * size / to_size) }
    def round_divide(value, divisor) = (2 * value + divisor) / (2 * divisor)

    # Colors are weighted by alpha so transparent pixels do not tint their neighbors.
    def bin_row(rgba, width, y, columns)
      pixels = rgba.unpack("N#{width}", offset: y * width * 4)
      columns.flat_map do |range|
        red = green = blue = alpha_sum = 0
        range.each do |x|
          pixel = pixels[x]
          alpha = pixel & 255
          red += (pixel >> 24) * alpha
          green += ((pixel >> 16) & 255) * alpha
          blue += ((pixel >> 8) & 255) * alpha
          alpha_sum += alpha
        end
        [red, green, blue, alpha_sum]
      end
    end

    def crop(rgba, width, height, bounds)
      x, y, crop_width, crop_height = self.bounds(bounds)
      validate!(rgba, width, height)
      raise ArgumentError, "crop is outside image" unless x >= 0 && y >= 0 && crop_width.positive? && crop_height.positive? && x + crop_width <= width && y + crop_height <= height

      output = String.new(capacity: crop_width * crop_height * 4, encoding: Encoding::BINARY)
      crop_height.times { |row| output << rgba.byteslice(((y + row) * width + x) * 4, crop_width * 4) }
      output
    end

    def blend(dst, dst_width, src, src_width, src_height, x:, y:, opacity: 1.0)
      dst_width = Integer(dst_width); src_width = Integer(src_width); src_height = Integer(src_height)
      destination = String(dst).b.dup
      raise ArgumentError, "invalid source image" unless src.bytesize == src_width * src_height * 4
      raise ArgumentError, "invalid destination image" unless destination.bytesize % 4 == 0 && dst_width.positive?
      dst_height = destination.bytesize / 4 / dst_width
      alpha = Float(opacity)
      raise ArgumentError, "opacity must be between 0 and 1" unless alpha.between?(0.0, 1.0)

      src_height.times do |sy|
        dy = Integer(y) + sy
        next unless dy.between?(0, dst_height - 1)
        src_width.times do |sx|
          dx = Integer(x) + sx
          next unless dx.between?(0, dst_width - 1)
          si = (sy * src_width + sx) * 4; di = (dy * dst_width + dx) * 4
          sr, sg, sb, sa = src.byteslice(si, 4).bytes
          sa = (sa * alpha).round
          dr, dg, db, da = destination.byteslice(di, 4).bytes
          source_alpha = sa / 255.0; destination_alpha = da / 255.0
          out_alpha = source_alpha + destination_alpha * (1.0 - source_alpha)
          if out_alpha.zero?
            destination[di, 4] = "\0\0\0\0".b
          else
            destination[di, 4] = [
              ((sr * source_alpha + dr * destination_alpha * (1.0 - source_alpha)) / out_alpha).round,
              ((sg * source_alpha + dg * destination_alpha * (1.0 - source_alpha)) / out_alpha).round,
              ((sb * source_alpha + db * destination_alpha * (1.0 - source_alpha)) / out_alpha).round,
              (out_alpha * 255).round
            ].pack("C4")
          end
        end
      end
      dst.replace(destination) if dst.respond_to?(:replace) && !dst.frozen?
      destination
    end

    def diff_bounds(previous, current, width, height)
      validate!(previous, width, height); validate!(current, width, height)
      row_bytes = width * 4
      min_x = width; max_x = -1; min_y = nil; max_y = nil
      height.times do |y|
        before = previous.byteslice(y * row_bytes, row_bytes)
        after = current.byteslice(y * row_bytes, row_bytes)
        next if before == after

        min_y ||= y; max_y = y
        # Only pixels outside the bounds found so far can widen them.
        min_x = (0...min_x).bsearch { |x| before.byteslice(0, (x + 1) * 4) != after.byteslice(0, (x + 1) * 4) } || min_x
        max_x = (max_x + 1..width).bsearch { |x| before.byteslice(x * 4..) == after.byteslice(x * 4..) } - 1
      end
      min_y && [min_x, min_y, max_x - min_x + 1, max_y - min_y + 1]
    end

    def bounds(value)
      values = value.respond_to?(:to_a) ? value.to_a : value
      raise ArgumentError, "bounds must contain x, y, width, height" unless values && values.length == 4
      values.map { |item| Integer(item) }
    end

    def validate!(rgba, width, height)
      raise ArgumentError, "invalid dimensions" unless Integer(width).positive? && Integer(height).positive?
      raise ArgumentError, "invalid RGBA pixels" unless rgba.bytesize == width * height * 4
    end
    private_class_method :source_ranges, :round_divide, :bin_row, :validate!
  end
end
