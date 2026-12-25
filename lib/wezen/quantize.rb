# frozen_string_literal: true

module Wezen
  module Quantize
    module_function

    MAX_HISTOGRAM_COLORS = 32_768
    MAX_CACHED_COLORS = 65_536
    BAYER = [[-6, 2], [6, -2]].freeze

    # `spare` gives up one color of a lossy palette so an encoder has an index left for unchanged pixels.
    def palette(animation, colors:, method: :median_cut, spare: false)
      raise ArgumentError, "unsupported quantizer: #{method}" unless %i[median_cut octree].include?(method)
      limit = Integer(colors)
      raise ArgumentError, "colors must be between 2 and 256" unless limit.between?(2, 256)

      entries, transparent = histogram(animation)
      opaque_limit = transparent ? limit - 1 : limit
      opaque_limit -= 1 if spare && !transparent && limit > 2 && entries.length > limit
      colors_out = median_cut(entries, opaque_limit)
      transparent ? Palette.new([[0, 0, 0], *colors_out], 0) : Palette.new(colors_out, nil)
    end

    def apply(rgba, palette, width: nil, height: nil, dither: :floyd_steinberg)
      raise ArgumentError, "unknown dither: #{dither}" unless %i[none bayer floyd_steinberg].include?(dither)
      raise ArgumentError, "palette must be a Wezen::Palette" unless palette.respond_to?(:colors)
      width ||= rgba.bytesize / 4
      height ||= 1
      apply_with_size(rgba, palette, width: width, height: height, dither: dither)
    end

    # Pixels equal to `previous` map to `unchanged_index`. `origin` aligns the Bayer matrix with the canvas.
    def apply_with_size(rgba, palette, width:, height:, dither: :floyd_steinberg, origin: [0, 0], previous: nil, unchanged_index: nil)
      width = Integer(width)
      height = Integer(height)
      raise ArgumentError, "invalid RGBA pixels" unless rgba.bytesize == width * height * 4

      row_bytes = width * 4
      quantize_row = dither == :floyd_steinberg ? error_diffusion(palette, width, unchanged_index) : threshold(palette, dither, origin, unchanged_index)
      output = String.new(capacity: width * height, encoding: Encoding::BINARY)
      unchanged_row = [unchanged_index].pack("C") * width if previous
      skipped = false
      height.times do |y|
        if previous && previous.byteslice(y * row_bytes, row_bytes) == rgba.byteslice(y * row_bytes, row_bytes)
          # An empty row drops the errors of the row above.
          quantize_row.call([], y) unless skipped
          skipped = true
          next output << unchanged_row
        end
        skipped = false
        row = rgba.unpack("N#{width}", offset: y * row_bytes)
        if previous
          before = previous.unpack("N#{width}", offset: y * row_bytes)
          row.each_with_index { |pixel, x| row[x] = nil if pixel == before[x] }
        end
        output << quantize_row.call(row, y).pack("C*")
      end
      output
    end

    # Rows repeated from the previous frame are not weighed again because encoders do not redraw them.
    def histogram(animation)
      row_bytes = animation.width * 4
      counts = {}
      previous = nil
      animation.each do |frame|
        animation.height.times do |y|
          row = frame.rgba.byteslice(y * row_bytes, row_bytes)
          row.unpack("N*").tally(counts) unless previous && row == previous.byteslice(y * row_bytes, row_bytes)
        end
        previous = frame.rgba
      end

      opaque = Hash.new(0)
      counts.each { |pixel, count| opaque[pixel >> 8] += count if pixel & 255 >= 128 }
      transparent = counts.each_key.any? { |pixel| pixel & 255 < 128 }
      opaque[0] = 1 if opaque.empty?
      [opaque.length > MAX_HISTOGRAM_COLORS ? merge_similar(opaque) : opaque.map { |rgb, count| [*channels(rgb), count] }.sort, transparent]
    end

    def merge_similar(weights)
      weights.group_by { |rgb, _count| rgb & 0xF8F8F8 }.map do |_bucket, similar|
        box = measure(similar.map { |rgb, count| [*channels(rgb), count] })
        [*mean(box), box[:weight]]
      end.sort
    end

    def median_cut(entries, limit)
      return entries.map { |entry| entry.first(3) } if entries.length <= limit

      boxes = [measure(entries)]
      while boxes.length < limit
        index = boxes.each_index.max_by { |item| [boxes[item][:error], -item] }
        break if boxes[index][:entries].length == 1

        boxes[index, 1] = split(boxes[index])
      end
      boxes.map { |box| mean(box) }.uniq.sort
    end

    # `error` is the squared error on the widest axis: it grows with both the pixel count and the color spread.
    def measure(entries)
      weight = red_sum = green_sum = blue_sum = red_squares = green_squares = blue_squares = 0
      entries.each do |red, green, blue, count|
        weight += count
        red_sum += red * count
        green_sum += green * count
        blue_sum += blue * count
        red_squares += red * red * count
        green_squares += green * green * count
        blue_squares += blue * blue * count
      end
      sums = [red_sum, green_sum, blue_sum]
      errors = [red_squares, green_squares, blue_squares].zip(sums).map { |squares, sum| squares * weight - sum * sum }
      axis = 3.times.max_by { |item| [errors[item], -item] }
      { entries: entries, weight: weight, sums: sums, axis: axis, error: errors[axis] / weight }
    end

    def split(box)
      axis = box[:axis]
      ordered = box[:entries].sort_by { |entry| [entry[axis], entry] }
      seen = 0
      cut = ordered.index { |entry| (seen += entry[3]) * 2 >= box[:weight] } + 1
      cut = cut.clamp(1, ordered.length - 1)
      [measure(ordered[0, cut]), measure(ordered[cut..])]
    end

    def mean(box) = box[:sums].map { |sum| (2 * sum + box[:weight]) / (2 * box[:weight]) }
    def channels(rgb) = [rgb >> 16, (rgb >> 8) & 255, rgb & 255]

    def threshold(palette, dither, origin, unchanged_index)
      nearest = nearest_colors(palette)
      transparent_index = palette.transparent_index
      caches = Hash.new do |hash, adjustment|
        hash[adjustment] = Hash.new do |cache, pixel|
          cache.clear if cache.length >= MAX_CACHED_COLORS
          cache[pixel] = if pixel.nil?
            unchanged_index
          elsif transparent_index && pixel & 255 < 128
            transparent_index
          else
            red, green, blue = channels(pixel >> 8).map { |channel| (channel + adjustment).clamp(0, 255) }
            nearest[(red << 16) | (green << 8) | blue]
          end
        end
      end
      return ->(row, _y) { cache = caches[0]; row.map { |pixel| cache[pixel] } } unless dither == :bayer

      lambda do |row, y|
        left, right = BAYER[(origin[1] + y) % 2].rotate(origin[0]).map { |adjustment| caches[adjustment] }
        row.each_with_index.map { |pixel, x| (x.even? ? left : right)[pixel] }
      end
    end

    # Errors are sums of sixteenths, padded by one pixel on each side. Only the palette lookup
    # rounds a color, because dropping the fraction adds noise that also compresses badly.
    def error_diffusion(palette, width, unchanged_index)
      nearest = nearest_colors(palette)
      colors = palette.colors
      transparent_index = palette.transparent_index
      below = Array.new((width + 2) * 3, 0.0)
      lambda do |row, _y|
        errors = below
        below = Array.new(errors.length, 0.0)
        red_error = green_error = blue_error = 0.0
        offset = 0
        row.map do |pixel|
          offset += 3
          if pixel.nil? || (transparent_index && pixel & 255 < 128)
            red_error = green_error = blue_error = 0.0
            next pixel ? transparent_index : unchanged_index
          end
          red = (pixel >> 24) + (errors[offset] + red_error) / 16
          green = ((pixel >> 16) & 255) + (errors[offset + 1] + green_error) / 16
          blue = ((pixel >> 8) & 255) + (errors[offset + 2] + blue_error) / 16
          red = red < 0 ? 0.0 : 255.0 if red < 0 || red > 255
          green = green < 0 ? 0.0 : 255.0 if green < 0 || green > 255
          blue = blue < 0 ? 0.0 : 255.0 if blue < 0 || blue > 255
          index = nearest[(red.round << 16) | (green.round << 8) | blue.round]
          color = colors[index]
          red -= color[0]
          green -= color[1]
          blue -= color[2]
          red_error = red * 7
          green_error = green * 7
          blue_error = blue * 7
          unless red.zero? && green.zero? && blue.zero?
            below[offset - 3] += red * 3
            below[offset - 2] += green * 3
            below[offset - 1] += blue * 3
            below[offset] += red * 5
            below[offset + 1] += green * 5
            below[offset + 2] += blue * 5
            below[offset + 3] += red
            below[offset + 4] += green
            below[offset + 5] += blue
          end
          index
        end
      end
    end

    # Entries are sorted by red, so the search can stop once red alone is farther than the best match.
    def nearest_colors(palette)
      entries = palette.colors.each_with_index.filter_map { |color, index| [*color, index] unless index == palette.transparent_index }.sort
      Hash.new do |cache, rgb|
        cache.clear if cache.length >= MAX_CACHED_COLORS
        red, green, blue = channels(rgb)
        above = entries.bsearch_index { |entry| entry[0] >= red } || entries.length
        best = [Float::INFINITY, nil]
        [entries[above..].each, entries[0, above].reverse_each].each do |side|
          side.each do |entry_red, entry_green, entry_blue, index|
            distance = (entry_red - red)**2
            break if distance > best[0]

            distance += (entry_green - green)**2 + (entry_blue - blue)**2
            best = [distance, index] if distance < best[0] || (distance == best[0] && index < best[1])
          end
        end
        cache[rgb] = best[1]
      end
    end
    private_class_method :histogram, :merge_similar, :median_cut, :measure, :split, :mean, :channels,
      :threshold, :error_diffusion, :nearest_colors
  end
end
