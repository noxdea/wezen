# frozen_string_literal: true

RSpec.describe Wezen do
  let(:red) { [255, 0, 0, 255].pack("C4") }
  let(:blue) { [0, 0, 255, 255].pack("C4") }

  it "stores and coalesces deterministic frames" do
    animation = Wezen::Animation.new(width: 1, height: 1)
    animation.add(red, delay_ms: 50).add(red, delay_ms: 50)
    expect(animation.size).to eq(1)
    expect(animation.duration_ms).to eq(100)
  end

  it "writes deterministic APNG and GIF bytes" do
    animation = Wezen::Animation.new(width: 1, height: 1)
    animation.add(red, delay_ms: 100).add(blue, delay_ms: 100)
    expect(Wezen::APNG.encode(animation)).to eq(Wezen::APNG.encode(animation))
    expect(Wezen::GIF.encode(animation, dither: :none)).to eq(Wezen::GIF.encode(animation, dither: :none))
    expect(Wezen::APNG.encode(animation)).to start_with(Wezen::PNG::SIGNATURE)
    expect(Wezen::GIF.encode(animation, dither: :none)).to start_with("GIF89a")
  end

  it "round-trips opaque APNG and GIF frames" do
    animation = Wezen::Animation.new(width: 2, height: 1)
      .add(red + blue, delay_ms: 100)
      .add(blue + red, delay_ms: 100)

    apng_width, apng_height, apng_frames = APNGDecoder.decode(Wezen::APNG.encode(animation))
    expect([apng_width, apng_height, apng_frames]).to eq([2, 1, [red + blue, blue + red]])

    gif_width, gif_height, gif_frames = GIFDecoder.decode(Wezen::GIF.encode(animation, colors: 2, dither: :none))
    expect([gif_width, gif_height, gif_frames]).to eq([2, 1, [red + blue, blue + red]])
  end

  it "keeps GIF code sizes aligned for larger runs" do
    animation = Wezen::Animation.new(width: 4, height: 3).add(red * 12, delay_ms: 100)

    gif_width, gif_height, gif_frames = GIFDecoder.decode(Wezen::GIF.encode(animation, colors: 2, dither: :none))
    expect([gif_width, gif_height, gif_frames]).to eq([4, 3, [red * 12]])
  end

  it "finds changed image bounds" do
    expect(Wezen::Image.diff_bounds(red + red, red + blue, 2, 1)).to eq([1, 0, 1, 1])
    expect(Wezen::Image.diff_bounds(red, red, 1, 1)).to be_nil
  end

  it "writes asciinema v2 events" do
    event = Wezen::Cast::Event.new(0.5, :output, "hello")
    expect(Wezen::Cast.encode(width: 80, height: 24, events: [event])).to include('[0.5,"o","hello"]')
  end

  def solid(color, count) = color.pack("C4") * count
  def animate(width, height, *frames, delay_ms: 100, loop: 0)
    frames.each_with_object(Wezen::Animation.new(width: width, height: height, loop: loop)) { |rgba, result| result.add(rgba, delay_ms: delay_ms) }
  end
  def gif_delays(bytes) = bytes.b.scan(/!\xF9\x04.(..).\0/mn).map { |match| match.first.unpack1("v") }

  describe "palettes" do
    let(:background) { [24, 32, 48, 255] }
    let(:accents) { Array.new(6) { |index| [index * 40, 255 - index * 30, (index * 77) % 256, 255] } }

    it "keeps every color that fits, however rare" do
      rgba = solid(background, 400 * 300)
      accents.each_with_index { |color, index| rgba[(1_000 * (index + 1) + 1) * 4, 4] = color.pack("C4") }

      palette = Wezen::Quantize.palette(animate(400, 300, rgba), colors: 7)

      expect(palette.colors).to match_array([background, *accents].map { |color| color.first(3) })
    end

    it "spends a lossy palette on distinct colors instead of the background" do
      gradient = Array.new(64) { |index| [index * 4, 255 - index * 2, 128, 255].pack("C4") }.join
      palette = Wezen::Quantize.palette(animate(64, 64, solid(background, 64 * 63) + gradient), colors: 16)

      expect(palette.colors.uniq.length).to eq(16)
      expect(palette.colors).to include([24, 32, 48])
    end

    it "bounds the histogram of images with many colors" do
      noise = Random.new(1).bytes(300 * 300 * 4).tap { |bytes| 3.step(bytes.bytesize - 1, 4) { |index| bytes.setbyte(index, 255) } }

      expect(Wezen::Quantize.palette(animate(300, 300, noise), colors: 256).colors.uniq.length).to eq(256)
    end

    it "does not shift brightness when dithering" do
      gray = Wezen::Palette.new([[0, 0, 0], [40, 40, 40], [80, 80, 80]], nil)
      pixels = (0...41).flat_map { |level| Array.new(4) { [40 + level] * 3 + [255] } }.flatten.pack("C*")

      %i[bayer floyd_steinberg].each do |dither|
        indices = Wezen::Quantize.apply(pixels, gray, width: 2, height: 82, dither: dither).bytes
        expect(indices.sum { |index| index * 40 }.fdiv(indices.length)).to be_within(1).of(60)
      end
    end

    it "keeps flat colors between two palette colors when diffusing errors" do
      palette = Wezen::Palette.new([[100, 100, 100], [110, 110, 110]], nil)

      [101, 105, 109].each do |level|
        pixels = [level, level, level, 255].pack("C4") * (128 * 128)
        indices = Wezen::Quantize.apply(pixels, palette, width: 128, height: 128, dither: :floyd_steinberg).bytes
        expect(100 + indices.sum.fdiv(indices.length) * 10).to be_within(0.1).of(level)
      end
    end
  end

  describe "GIF" do
    it "erases pixels that become transparent" do
      clear = "\0\0\0\0".b
      frames = [red + blue, clear + blue, clear + red, blue + red]

      [true, false].each do |diff|
        expect(GIFDecoder.decode(Wezen::GIF.encode(animate(2, 1, *frames), dither: :none, diff: diff)).last).to eq(frames)
      end
    end

    it "leaves unchanged pixels inside a changed rectangle out of the frame" do
      noise = Random.new(2).bytes(64 * 64).bytes.map { |value| [value & 7, 0, 0, 255].pack("C4") }.join
      changed = noise.dup.tap { |rgba| rgba[0, 4] = blue; rgba[-4, 4] = blue }
      animation = animate(64, 64, noise, changed)

      expect(Wezen::GIF.encode(animation, dither: :none).bytesize).to be < Wezen::GIF.encode(animate(64, 64, noise), dither: :none).bytesize + 300
      expect(GIFDecoder.decode(Wezen::GIF.encode(animation, dither: :none)).last).to eq([noise, changed])
    end

    it "round-trips random animations" do
      random = Random.new(3)
      30.times do
        width = random.rand(1..20)
        height = random.rand(1..20)
        colors = Array.new(random.rand(1..40)) { [*Array.new(3) { random.rand(256) }, 255].pack("C4") } << "\0\0\0\0".b
        frames = Array.new(4) { Array.new(width * height) { colors.sample(random: random) }.join }

        %i[global adaptive].each do |palette|
          expect(GIFDecoder.decode(Wezen::GIF.encode(animate(width, height, *frames), palette: palette, dither: :floyd_steinberg)).last).to eq(frames.chunk_while { |a, b| a == b }.map(&:first))
        end
      end
    end

    it "keeps the colors of every frame with adaptive palettes" do
      frames = Array.new(3) { |scene| Array.new(200) { |index| [index, scene * 80, 255 - index, 255].pack("C4") }.join }
      many = Array.new(256) { |index| [index, 1, 2, 255].pack("C4") }.join
      partly = frames.last.dup.tap { |rgba| rgba[0, 400] = frames.first[400, 400] }

      expect(GIFDecoder.decode(Wezen::GIF.encode(animate(20, 10, *frames, partly), palette: :adaptive)).last).to eq([*frames, partly])
      expect(GIFDecoder.decode(Wezen::GIF.encode(animate(16, 16, many), palette: :adaptive)).last).to eq([many])
      expect(GIFDecoder.decode(Wezen::GIF.encode(animate(20, 10, *frames), palette: :adaptive, colors: 2)).last.map { |rgba| rgba.unpack("N*").uniq.length }).to all(eq(2))
    end

    it "keeps the total duration when delays are not whole centiseconds" do
      bytes = Wezen::GIF.encode(animate(1, 1, *Array.new(12) { |index| [index * 20, 0, 0, 255].pack("C4") }, delay_ms: 83))

      expect(gif_delays(bytes).sum).to eq(100)
    end

    it "never rounds a fast frame below two centiseconds" do
      bytes = Wezen::GIF.encode(animate(1, 1, *Array.new(12) { |index| [index * 20, 0, 0, 255].pack("C4") }, delay_ms: 17))

      expect(gif_delays(bytes)).to all(eq(2))
    end

    it "plays as many times as the APNG" do
      repeats = [0, 1, 2, 70_000].map { |plays| Wezen::GIF.encode(animate(1, 1, red, loop: plays))[/NETSCAPE2\.0\x03\x01(..)/mn, 1]&.unpack1("v") }

      expect(repeats).to eq([0, nil, 1, 65_535])
    end

    it "rejects dimensions and palettes the format cannot store" do
      expect { Wezen::GIF.encode(animate(65_536, 1, red * 65_536)) }.to raise_error(ArgumentError, /dimensions/)
      expect { Wezen::GIF.encode(animate(1, 1, red), palette: Wezen::Palette.new([[0, 0, 0]] * 257, nil)) }.to raise_error(ArgumentError, /palette/)
    end
  end

  describe "APNG" do
    it "stores changed rectangles of translucent frames" do
      glass = [10, 20, 30, 100].pack("C4")
      first = red * 400
      second = first.dup.tap { |rgba| rgba[4, 8] = glass + "\0\0\0\0".b }
      bytes = Wezen::APNG.encode(animate(20, 20, first, second))

      expect(APNGDecoder.decode(bytes).last).to eq([first, second])
      expect(bytes.b.scan(/fcTL(.{26})/mn).last.first.unpack("N5")).to eq([1, 2, 1, 1, 0])
    end

    it "stores only the changed pixels of opaque frames" do
      noise = Random.new(1).bytes(64 * 64 * 3).unpack("a3" * 64 * 64).map { |rgb| rgb + "\xFF".b }.join
      changed = noise.dup.tap { |rgba| [0, 64 * 64 - 1].each { |pixel| rgba[pixel * 4, 4] = red } }
      bytes = Wezen::APNG.encode(animate(64, 64, noise, changed))

      expect(APNGDecoder.decode(bytes).last).to eq([noise, changed])
      expect(bytes.bytesize).to be < Wezen::PNG.encode(64, 64, noise).bytesize + 300
    end

    it "round-trips gradients in a fraction of the size" do
      frames = Array.new(3) { |shift| Array.new(256 * 64) { |i| [i % 256, (i / 256 * 3 + shift) % 256, (i / 256 + i) % 256, 255].pack("C4") }.join }
      bytes = Wezen::APNG.encode(animate(256, 64, *frames))

      expect(APNGDecoder.decode(bytes).last).to eq(frames)
      expect(bytes.bytesize).to be < 256 * 64 * 4 / 20
    end

    it "round-trips random animations" do
      random = Random.new(4)
      40.times do
        width, height = random.rand(1..20), random.rand(1..20)
        colors = Array.new(random.rand(1..40)) { [*Array.new(3) { random.rand(256) }, [0, 90, 255, 255, 255].sample(random: random)].pack("C4") }
        frames = Array.new(4) { Array.new(width * height) { colors.sample(random: random) }.join }

        expect(APNGDecoder.decode(Wezen::APNG.encode(animate(width, height, *frames))).last).to eq(frames.chunk_while { |a, b| a == b }.map(&:first))
      end
    end

    it "keeps delays longer than a 16-bit numerator" do
      delays = [70_001, 700_001, 7_000_001].map do |delay|
        numerator, denominator = Wezen::APNG.encode(animate(1, 1, red, delay_ms: delay)).b[/fcTL(.{26})/mn, 1].unpack("N5n2").last(2)
        numerator.fdiv(denominator)
      end

      expect(delays).to eq([700.0 / 10, 700.0, 7000.0])
    end
  end

  describe "transformations" do
    let(:ramp) { animate(1, 1, *Array.new(100) { |index| [index, 0, 0, 255].pack("C4") }, delay_ms: 10) }

    it "keeps the duration when lowering the frame rate" do
      expect([7, 12, 30, 60].map { |fps| ramp.drop_to(fps: fps).duration_ms }).to all(eq(1000))
      expect(ramp.drop_to(fps: 12).size).to eq(12)
      expect(animate(1, 1, red).drop_to(fps: 12).duration_ms).to eq(100)
      expect { ramp.drop_to(fps: Float::INFINITY) }.to raise_error(ArgumentError)
    end

    it "does not tint scaled edges with transparent pixels" do
      expect(Wezen::Image.scale(red + "\0\0\0\0".b, 2, 1, to_width: 1, to_height: 1).bytes).to eq([255, 0, 0, 128])
      expect(Wezen::Image.scale(red + blue, 2, 1, to_width: 4, to_height: 2)).to eq((red * 2 + blue * 2) * 2)
    end

    it "coalesces only within the tolerance" do
      near = [253, 2, 0, 255].pack("C4")
      expect(animate(2, 1, red * 2, red + near).coalesce(tolerance: 2).size).to eq(1)
      expect(animate(2, 1, red * 2, red + near).coalesce(tolerance: 1).size).to eq(2)
    end
  end

  describe "casts" do
    def data(*events, **options) = Wezen::Cast.encode(width: 80, height: 24, events: events, **options).lines.drop(1).map { |line| JSON.parse(line).last }

    it "joins characters split across terminal reads" do
      bytes = "\u65e5\u672c".b
      [Encoding::BINARY, Encoding::UTF_8].each do |encoding|
        chunks = [bytes[0, 4], bytes[4..]].map { |chunk| chunk.dup.force_encoding(encoding) }
        expect(data([0, :output, chunks[0]], [0.5, :input, "x"], [1, :output, chunks[1]])).to eq(["\u65e5", "x", "\u672c"])
      end
    end

    it "replaces bytes that are not text" do
      expect(data([0, :output, "a\xFFb"], [1, :output, "\xE6".b])).to eq(["a\uFFFDb", "", "\uFFFD"])
    end

    it "writes markers and the idle time limit" do
      cast = Wezen::Cast.encode(width: 80, height: 24, events: [[1.5, :marker, "Tests"]], idle_time_limit: 2)
      expect(cast.lines.map { |line| JSON.parse(line) }).to match([a_hash_including("idle_time_limit" => 2.0), [1.5, "m", "Tests"]])
      expect { Wezen::Cast.encode(width: 80, height: 24, events: [], idle_time_limit: 0) }.to raise_error(ArgumentError)
    end

    it "writes the header" do
      header = ->(**options) { JSON.parse(Wezen::Cast.encode(width: 80, height: 24, events: [], **options)) }

      expect(header.call).to eq("version" => 2, "width" => 80, "height" => 24, "timestamp" => 0, "env" => {})
      expect(header.call(title: :Demo, env: {TERM: :xterm})).to include("title" => "Demo", "env" => {"TERM" => "xterm"})
    end

    it "converts text in other encodings" do
      expect(data([0, :output, "\u65e5".encode(Encoding::Shift_JIS)], [0, :resize, "80x24"], [0, "input", "a"])).to eq(["\u65e5", "80x24", "a"])
      expect { data([-1, :output, "a"]) }.to raise_error(ArgumentError)
    end
  end

  def frames_of(animation) = animation.map { |frame| [frame.rgba, frame.delay_ms] }
  def chunks(bytes, kind) = bytes.b.scan(/(....)#{kind}/mn).map { |(size)| size.unpack1("N") }.zip(bytes.b.split(kind).drop(1)).map { |size, rest| rest.byteslice(0, size) }
  # [flags, transparent index, x, y, width, height, table flags] of every image.
  def gif_images(bytes) = bytes.b.scan(/!\xF9\x04(.)..(.)\0,(.{9})/mn).map { |flags, index, rect| [flags.ord, index.ord, *rect.unpack("v4C")] }
  def gray(level) = [level, level, level, 255].pack("C4")
  def noise(count, colors, seed: 5) = Array.new(count) { colors.sample(random: @random ||= Random.new(seed)) }.join

  it "rejects values it cannot store" do
    animation = animate(1, 1, red)
    palette = Wezen::Palette.new([[0, 0, 0]], nil)
    event = [0, :output, "a"]
    refused = {
      "invalid animation dimensions" => [-> { animate(0, 1) }, -> { animate(1, 0) }],
      "loop must be non-negative" => [-> { animate(1, 1, loop: -1) }],
      "invalid RGBA frame" => [-> { animate(1, 1, red * 2) }],
      "delay_ms must be non-negative" => [-> { animate(1, 1, red, delay_ms: -1) }],
      "expected Wezen::Frame" => [-> { animation << red }, -> { animation << Struct.new(:rgba).new(red) }],
      "tolerance must be non-negative" => [-> { animation.coalesce(tolerance: -1) }],
      "fps must be positive" => [-> { animation.drop_to(fps: 0) }],
      "at least one frame" => [-> { Wezen::GIF.encode(animate(1, 1)) }, -> { Wezen::APNG.encode(animate(1, 1)) }],
      "palette must be :global" => [-> { Wezen::GIF.encode(animation, palette: :local) }],
      "palette must contain" => [-> { Wezen::GIF.encode(animation, palette: Wezen::Palette.new([], nil)) }],
      "colors must be between" => [0, 1, 257].flat_map { |colors| [-> { Wezen::GIF.encode(animation, colors: colors) }, -> { Wezen::Quantize.palette(animation, colors: colors) }] },
      "unsupported quantizer" => [-> { Wezen::Quantize.palette(animation, colors: 2, method: :random) }],
      "unknown dither" => [-> { Wezen::Quantize.apply(red, palette, dither: :ordered) }],
      "palette must be a Wezen::Palette" => [-> { Wezen::Quantize.apply(red, [[0, 0, 0]]) }],
      "invalid RGBA pixels" => [
        -> { Wezen::Quantize.apply(red, palette, width: 2, height: 1) }, -> { Wezen::PNG.encode(2, 1, red) },
        -> { Wezen::Image.scale(red, 2, 1, to_width: 1, to_height: 1) }, -> { Wezen::Image.crop(red, 2, 1, [0, 0, 1, 1]) },
        -> { Wezen::Image.diff_bounds(red, red * 2, 2, 1) }, -> { Wezen::Image.diff_bounds(red * 2, red, 2, 1) }
      ],
      "invalid image dimensions" => [-> { Wezen::PNG.encode(0, 1, "") }, -> { Wezen::PNG.encode(1, 0, "") }],
      "invalid dimensions" => [-> { Wezen::Image.crop("", 0, 1, [0, 0, 1, 1]) }, -> { Wezen::Image.crop("", 1, 0, [0, 0, 1, 1]) }],
      "invalid target dimensions" => [-> { Wezen::Image.scale(red, 1, 1, to_width: 0, to_height: 1) }, -> { Wezen::Image.scale(red, 1, 1, to_width: 1, to_height: 0) }],
      "bounds must contain" => [-> { animation.crop([0, 0, 1]) }, -> { animation.crop(nil) }],
      "crop is outside image" => [[-1, 0, 1, 1], [0, -1, 1, 1], [0, 0, 0, 1], [0, 0, 1, 0], [1, 0, 2, 1], [0, 1, 1, 2]].map { |bounds| -> { Wezen::Image.crop(red * 4, 2, 2, bounds) } },
      "invalid source image" => [-> { Wezen::Image.blend(red, 1, red, 2, 1, x: 0, y: 0) }],
      "invalid destination image" => [-> { Wezen::Image.blend("abc", 1, red, 1, 1, x: 0, y: 0) }, -> { Wezen::Image.blend(red, 0, red, 1, 1, x: 0, y: 0) }],
      "opacity must be between" => [1.1, -0.1].map { |opacity| -> { Wezen::Image.blend(red, 1, red, 1, 1, x: 0, y: 0, opacity: opacity) } },
      "invalid terminal dimensions" => [[0, 1], [1, 0]].map { |width, height| -> { Wezen::Cast.encode(width: width, height: height, events: []) } },
      "must be chronological" => [-> { Wezen::Cast.encode(width: 1, height: 1, events: [[1, :output, "a"], event]) }],
      "event time must be finite" => [-> { Wezen::Cast.encode(width: 1, height: 1, events: [[Float::INFINITY, :output, "a"]]) }],
      "unknown cast event: paste" => [-> { Wezen::Cast.encode(width: 1, height: 1, events: [[0, :paste, "a"]]) }]
    }

    refused.each do |message, calls|
      calls.each { |call| expect(&call).to raise_error(ArgumentError, /#{message}/) }
    end
  end

  it "accepts sizes given as text" do
    expect(Wezen::Image.scale(red, "1", "1", to_width: "2", to_height: "1")).to eq(red * 2)
    expect(animate("1", "1", red).coalesce(tolerance: "1").size).to eq(1)
    expect(JSON.parse(Wezen::Cast.encode(width: "80", height: "24", events: []))).to include("width" => 80, "height" => 24)
    expect(Wezen::Quantize.apply_with_size(red, Wezen::Palette.new([[0, 0, 0]], nil), width: "1", height: "1")).to eq("\0")
  end

  it "writes the encoded bytes to a file" do
    animation = animate(1, 1, red, blue)
    event = [0, :output, "a\n"]
    Dir.mktmpdir do |directory|
      path = File.join(directory, "output")
      {
        Wezen::GIF.encode(animation) => -> { Wezen::GIF.write(path, animation) },
        Wezen::APNG.encode(animation) => -> { Wezen::APNG.write(path, animation) },
        Wezen::PNG.encode(1, 1, red) => -> { Wezen::PNG.write(path, 1, 1, red) },
        Wezen::Cast.encode(width: 80, height: 24, events: [event]).b => -> { Wezen::Cast.write(path, width: 80, height: 24, events: [event]) }
      }.each do |bytes, write|
        expect(write.call).to eq(path)
        expect(File.binread(path)).to eq(bytes)
      end
    end
  end

  describe "exact colors" do
    let(:grays) { Wezen::Palette.new([[47, 47, 47], [53, 53, 53]], nil) }

    def palette_of(pixels, **options) = Wezen::Quantize.palette(animate(pixels.length, 1, pixels.map { |pixel| pixel.pack("C4") }.join), **options)

    # The textbook algorithm: the nearest color, and 7, 3, 5, and 1 sixteenths of the error to the neighbors.
    def diffuse(rgba, palette, width)
      pixels = rgba.unpack("C*").each_slice(4).to_a
      errors = Array.new(pixels.length) { [0.0] * 3 }
      pixels.each_with_index.map do |(*color, alpha), position|
        next palette.transparent_index if palette.transparent_index && alpha < 128

        color = color.zip(errors[position]).map { |channel, error| (channel + error / 16).clamp(0, 255) }
        index = nearest(color.map(&:round), palette)
        [[1, 7], [width - 1, 3], [width, 5], [width + 1, 1]].each do |distance, share|
          target = position + distance
          next unless errors[target] && (target % width - position % width).abs <= 1

          errors[target] = errors[target].zip(color, palette.colors[index]).map { |error, wanted, found| error + (wanted - found) * share }
        end
        index
      end
    end

    def nearest(color, palette)
      palette.colors.each_index.reject { |index| index == palette.transparent_index }.min_by { |index| [palette.colors[index].zip(color).sum { |a, b| (a - b)**2 }, index] }
    end

    it "takes the nearest color, and the first of equally near ones" do
      random = Random.new(6)
      20.times do
        palette = Wezen::Palette.new(Array.new(random.rand(2..9)) { Array.new(3) { random.rand(5) * 2 } }, random.rand(2).zero? ? 1 : nil)
        colors = Array.new(60) { Array.new(3) { random.rand(10) } }

        expect(Wezen::Quantize.apply(colors.map { |color| [*color, 128].pack("C4") }.join, palette, dither: :none).bytes).to eq(colors.map { |color| nearest(color, palette) })
      end
    end

    it "diffuses errors to the neighbors" do
      random = Random.new(7)
      opaque = Wezen::Palette.new([[40, 60, 50], [200, 90, 60], [70, 190, 210], [220, 210, 180]], nil)
      clear = Wezen::Palette.new([[0, 0, 0], *opaque.colors], 0)
      reds = Wezen::Palette.new([[60, 0, 0], [190, 0, 0]], nil)
      {
        opaque => -> { [*Array.new(3) { [0, 255, random.rand(256)].sample(random: random) }, 255] },
        clear => -> { [*Array.new(3) { random.rand(256) }, [127, 128, 255, 255].sample(random: random)] },
        reds => -> { [random.rand(256), 0, 0, 255] }
      }.each do |palette, pixel|
        rgba = Array.new(48 * 40) { pixel.call.pack("C4") }.join

        expect(Wezen::Quantize.apply(rgba, palette, width: 48, height: 40).bytes).to eq(diffuse(rgba, palette, 48))
      end
    end

    it "does not carry errors over unchanged pixels" do
      row = Array.new(8) { |index| gray(48 + index % 4) }.join
      quantize = ->(rgba, width, height, before) { Wezen::Quantize.apply_with_size(rgba, grays, width: width, height: height, previous: before, unchanged_index: 2).bytes }
      alone = quantize.call(row, 8, 1, red * 8)

      expect(quantize.call(row * 5, 8, 5, row + red * 8 + row * 2 + red * 8)).to eq([2] * 8 + alone + [2] * 16 + alone)
      expect(quantize.call(gray(50) + red + gray(49), 3, 1, blue + red + blue)).to eq([*quantize.call(gray(50), 1, 1, blue), 2, *quantize.call(gray(49), 1, 1, blue)])
    end

    it "aligns the Bayer pattern with the canvas" do
      expect(Wezen::Quantize.apply(gray(50) * 4, grays, width: 2, height: 2, dither: :bayer).bytes).to eq([0, 1, 1, 0])

      [0, 1].product([0, 1]) do |x, y|
        pattern = Wezen::Quantize.apply_with_size(gray(50), grays, width: 1, height: 1, dither: :bayer, origin: [x, y])
        expect(pattern.bytes).to eq([(x + y) % 2])
      end
    end

    it "keeps black and white when dithering with a Bayer pattern" do
      {gray(0) => [[0, 255, 255], [0, 0, 0]], gray(255) => [[255, 0, 0], [255, 255, 255]]}.each do |pixel, colors|
        expect(Wezen::Quantize.apply(pixel * 2, Wezen::Palette.new(colors, nil), dither: :bayer).bytes).to eq([1, 1])
      end
    end

    it "treats pixels under half opacity as transparent" do
      expect(palette_of([[255, 0, 0, 127], [0, 0, 255, 128]], colors: 2)).to eq(Wezen::Palette.new([[0, 0, 0], [0, 0, 255]], 0))
      expect(palette_of([[255, 0, 0, 128]], colors: 2)).to eq(Wezen::Palette.new([[255, 0, 0]], nil))
      expect(Wezen::Quantize.apply([9, 9, 9, 127, 9, 9, 9, 128].pack("C*"), Wezen::Palette.new([[0, 0, 0], [9, 9, 9]], 0), dither: :none).bytes).to eq([0, 1])
    end

    it "gives up colors for transparent and unchanged pixels only when there are too many" do
      pixels = Array.new(10) { |index| [index * 25, 0, 0, 255] }

      expect(palette_of(pixels, colors: 4).colors.length).to eq(4)
      expect(palette_of([*pixels, [0, 0, 0, 0]], colors: 4).colors.length).to eq(4)
      expect([2, 3, 4].map { |colors| palette_of(pixels, colors: colors, spare: true).colors.length }).to eq([2, 2, 3])
      expect(palette_of(pixels.first(4), colors: 4, spare: true).colors.length).to eq(4)
    end

    it "splits colors at the median of the widest channel" do
      levels = [[0, 30, 5], [10, 0, 5], [200, 20, 5], [210, 10, 5]]
      [1, 5].product([0, 1, 2]) do |count, turn|
        pixels = levels.map { |color| [*color.rotate(turn), 255] } * count
        expect(palette_of(pixels, colors: 2).colors).to match_array([[5, 15, 5], [205, 15, 5]].map { |color| color.rotate(turn) })
        expect(palette_of(pixels, colors: 3).colors.length).to eq(3)
      end

      spread = ->(weights, colors) { palette_of(weights.flat_map { |level, count| [[level, level, level, 255]] * count }, colors: colors).colors.map(&:first) }
      expect(spread.call({0 => 1, 10 => 1, 200 => 100}, 2)).to eq([5, 200])
      expect(spread.call({10 => 50, 12 => 50, 100 => 2, 120 => 2}, 3)).to eq([11, 100, 120])
      expect((0..9).to_a - spread.call((0..9).to_h { |level| [level, 1] }, 9).flat_map { |level| [level - 1, level, level + 1] }).to be_empty
    end
  end

  describe "GIF structure" do
    it "writes the size of the color table, and no background or aspect ratio" do
      sizes = {
        [red, blue] => {}, [red, blue, gray(1)] => {}, [red, blue, gray(1), gray(2)] => {palette: Wezen::Palette.new([[0, 0, 0], [255, 0, 0], [0, 0, 255], [1, 1, 1]], 0)},
        [red, blue, gray(3)] => {palette: :adaptive, colors: 4}
      }.map { |pixels, options| Wezen::GIF.encode(animate(pixels.length, 1, pixels.join), **options).byteslice(6, 7).unpack("v2C3") }

      expect(sizes).to eq([[2, 1, 0x80, 0, 0], [3, 1, 0x91, 0, 0], [4, 1, 0x91, 0, 0], [3, 1, 0x91, 0, 0]])
    end

    it "redraws only the changed rectangle without erasing" do
      clear = "\0\0\0\0".b
      first = [red, clear, red, red, red, red].join
      second = [red, clear, red, red, [0, 0, 254, 128].pack("C4"), red].join

      expect(gif_images(Wezen::GIF.encode(animate(3, 2, first, second)))).to eq([[1, 0, 0, 0, 3, 2, 0], [0, 0, 1, 1, 1, 1, 0]])
      expect(gif_images(Wezen::GIF.encode(animate(3, 2, first, second), diff: false)).last).to eq([1, 0, 0, 0, 3, 2, 0])
      expect(gif_images(Wezen::GIF.encode(animate(1, 1, [1, 1, 1, 127].pack("C4"), clear), palette: Wezen::Palette.new([[0, 0, 0]], 0))).map(&:first)).to eq([1, 1])
    end

    it "starts the pixels with a clear code" do
      expect(Wezen::GIF.encode(animate(1, 1, red)).b[/,.{9}\x02.(.)/mn, 1].ord & 7).to eq(4)
    end

    it "redraws rows that move" do
      [{}, {palette: :adaptive}].each do |options|
        frames = [red + blue, blue + red, gray(9) + blue]
        expect(GIFDecoder.decode(Wezen::GIF.encode(animate(1, 2, *frames), dither: :none, **options)).last).to eq(frames)
      end
    end

    it "erases a single pixel wherever it is" do
      [[255, 0], [128, 127]].product((0...15).to_a) do |(before, after), index|
        first = [10, 20, 30, 255].pack("C4") * 15
        first[index * 4 + 3] = before.chr
        second = first.dup.tap { |rgba| rgba[index * 4, 4] = [10, 20, 30, after].pack("C4") }
        shown = [10, 20, 30, 255].pack("C4") * 15

        expect(GIFDecoder.decode(Wezen::GIF.encode(animate(3, 5, first, second), dither: :none)).last).to eq([shown, shown.dup.tap { |rgba| rgba[index * 4, 4] = "\0" * 4 }])
      end
    end

    it "shares the colors of a global palette and keeps every color of a single frame" do
      pixels = Array.new(10) { |index| [index * 25, 0, 0, 255].pack("C4") }
      used = ->(frames, **options) { GIFDecoder.decode(Wezen::GIF.encode(animate(10, 1, *frames), dither: :none, **options)).last.flat_map { |rgba| rgba.unpack("N*") }.uniq.length }

      expect(used.call([pixels.join], colors: 4)).to eq(4)
      expect(used.call([pixels.join, pixels.reverse.join], colors: 4)).to eq(3)
      expect(used.call([pixels.join, pixels.reverse.join], colors: 4, diff: false)).to eq(4)
      expect(used.call([pixels.join, (blue + red) * 5], colors: 2)).to eq(2)
    end

    it "spends an adaptive palette on the pixels that change" do
      first = Array.new(400) { |index| [index % 4, 0, 200, 255].pack("C4") }
      {4 => 3, 256 => 255}.each do |colors, count|
        second = Array.new(400) { |index| index < count ? [index % 256, 90, 10, 255].pack("C4") : first[index] }

        expect(GIFDecoder.decode(Wezen::GIF.encode(animate(20, 20, first.join, second.join), palette: :adaptive, colors: colors, dither: :none)).last).to eq([first.join, second.join])
      end

      base = Array.new(900) { |index| [index % 4, 0, 200, 255].pack("C4") }
      many = base.each_with_index.map { |pixel, index| (index % 3).zero? ? pixel : [index % 256, 0, 10, 255].pack("C4") }
      shown = GIFDecoder.decode(Wezen::GIF.encode(animate(30, 30, base.join, many.join), palette: :adaptive, dither: :none)).last.last
      expect(shown.unpack("a4" * 900).each_slice(3).map(&:first)).to eq(base.each_slice(3).map(&:first))
    end

    it "round-trips every length of compressed pixels" do
      few = [red, blue, gray(1), gray(2)]
      many = Array.new(256) { |index| [index, 9, 9, 255].pack("C4") }
      [*(1..80).map { |width| [width, 1, few] }, *[*254..264, *766..780, *1790..1835].map { |width| [width, 1, many] }, [200, 200, few], [100, 100, many]].each do |width, height, colors|
        rgba = noise(width * height, colors)
        expect(GIFDecoder.decode(Wezen::GIF.encode(animate(width, height, rgba))).last).to eq([rgba])
      end

      # The dictionary fills up in the middle of a run, where every new entry is used at once.
      run = noise(3_800, many) + many.first * 20_000
      expect(GIFDecoder.decode(Wezen::GIF.encode(animate(23_800, 1, run), dither: :none)).last).to eq([run])
      expect(Wezen::GIF.encode(animate(200, 200, noise(40_000, few))).bytesize).to be < 15_000
    end

    it "accepts the largest and smallest palettes and the widest image" do
      [1, 256].each do |count|
        palette = Wezen::Palette.new(Array.new(count) { |index| [255 - index, 0, 0] }, nil)
        expect(GIFDecoder.decode(Wezen::GIF.encode(animate(1, 1, red), palette: palette, colors: 256)).last).to eq([red])
      end
      expect(Wezen::GIF.encode(animate(65_535, 1, red * 65_535)).byteslice(6, 2).unpack1("v")).to eq(65_535)
    end

    it "rounds delays to the running total" do
      delays = ->(*times) { gif_delays(Wezen::GIF.encode(times.each_with_index.inject(Wezen::Animation.new(width: 1, height: 1)) { |result, (time, index)| result.add(gray(index), delay_ms: time) })) }

      expect(delays.call(4, 4, 4, 4, 4, 4)).to eq([0, 1, 0, 1, 0, 0])
      expect(delays.call(25, 25, 25, 25)).to eq([3, 2, 3, 2])
      expect(delays.call(17, 17, 17, 17, 100)).to eq([2, 2, 2, 2, 9])
    end
  end

  describe "APNG structure" do
    it "writes the header, plays, and a sequence of frames" do
      first = red * 6
      second = first.dup.tap { |rgba| rgba[4, 4] = blue }
      bytes = Wezen::APNG.encode(animate(3, 2, first, second, first, loop: 3))

      expect(chunks(bytes, "IHDR").map { |data| data.unpack("NNC5") }).to eq([[3, 2, 8, 6, 0, 0, 0]])
      expect(chunks(bytes, "acTL").map { |data| data.unpack("NN") }).to eq([[3, 3]])
      expect(chunks(bytes, "fcTL").map { |data| data.unpack("N5n2C2") }).to match([[0, 3, 2, 0, 0, 1, 10, 0, 0], [1, 1, 1, 1, 0, 1, 10, 0, 0], [3, 1, 1, 1, 0, 1, 10, 0, 0]])
      expect(chunks(bytes, "fdAT").map { |data| data.unpack1("N") }).to eq([2, 4])
      expect(chunks(Wezen::APNG.encode(animate(3, 2, first, second), diff: false), "fcTL").last.unpack("N5")).to eq([1, 3, 2, 0, 0])
    end

    it "blends narrow changes over the previous frame" do
      random = Random.new(8)
      base = Array.new(48) { [*Array.new(3) { random.rand(256) }, 255].pack("C4") }
      (1..3).to_a.product((1..6).to_a) do |width, height|
        changed = base.dup
        [0, width - 1].product([0, height - 1]) { |x, y| changed[(y + 1) * 6 + x + 2] = red }
        bytes = Wezen::APNG.encode(animate(6, 8, base.join, changed.join))

        expect(APNGDecoder.decode(bytes).last).to eq([base.join, changed.join])
        expect(chunks(bytes, "fcTL").last.unpack("N5n2C2").last).to be_between(0, 1)
      end
    end

    it "stores delays as exactly as 16 bits allow" do
      delays = {
        0 => [0, 1000], 1 => [1, 1000], 100 => [1, 10], 1500 => [3, 2], 65_001 => [65_001, 1000], 65_537 => [6554, 100], 655_349 => [65_535, 100],
        655_351 => [6554, 10], 6_553_499 => [65_535, 10], 6_553_511 => [6554, 1], 65_535_000 => [65_535, 1], 1_000_000_000 => [65_535, 1]
      }

      expect(delays.keys.to_h { |delay| [delay, chunks(Wezen::APNG.encode(animate(1, 1, red, delay_ms: delay)), "fcTL").first.unpack("N5n2").last(2)] }).to eq(delays)
    end

    it "writes a PNG" do
      rgba = Array.new(200) { |index| [index, 255 - index, index * 7 % 256, index * 3 % 256].pack("C4") }.join
      bytes = Wezen::PNG.encode(20, 10, rgba)

      expect(chunks(bytes, "IHDR").first.unpack("NNC5")).to eq([20, 10, 8, 6, 0, 0, 0])
      expect(APNGDecoder.decode(bytes)).to eq([20, 10, [rgba]])
    end
  end

  describe "images" do
    let(:back) { [20, 60, 240, 255].pack("C4") }
    let(:front) { [200, 100, 40, 128].pack("C4") }

    it "averages the pixels of each area, weighted by alpha" do
      areas = [
        [[11, 21, 31, 255], [31, 41, 51, 255], [51, 61, 71, 255], [71, 81, 91, 255]], [[200, 100, 40, 255], [9, 9, 9, 0], [9, 9, 9, 0], [100, 50, 20, 255]],
        [[9, 9, 9, 0]] * 4, [[1, 2, 3, 100], [1, 2, 3, 200], [1, 2, 3, 100], [1, 2, 3, 200]]
      ]
      rows = areas.each_slice(2).flat_map { |left, right| [left.first(2) + right.first(2), left.last(2) + right.last(2)] }

      expect(Wezen::Image.scale(rows.flatten.pack("C*"), 4, 4, to_width: 2, to_height: 2).unpack("C*").each_slice(4).to_a)
        .to eq([[41, 51, 61, 255], [150, 75, 30, 128], [0, 0, 0, 0], [1, 2, 3, 150]])
    end

    it "blends a source over a destination" do
      clear = "\0\0\0\0".b
      over = [110, 80, 140, 255].pack("C4")
      cases = {
        [back, front, {}] => over,
        [back, [200, 100, 40, 255].pack("C4"), {opacity: 0.5}] => over,
        [[20, 60, 240, 100].pack("C4"), front, {}] => [150, 89, 96, 178].pack("C4"),
        [clear, front, {}] => front,
        [back, front, {opacity: 0}] => back,
        [[1, 2, 3, 0].pack("C4"), [4, 5, 6, 0].pack("C4"), {}] => clear
      }

      cases.each { |(destination, source, options), expected| expect(Wezen::Image.blend(destination.dup, 1, source, 1, 1, x: 0, y: 0, **options)).to eq(expected) }
    end

    it "blends at any position and clips at the edges" do
      sources = Array.new(6) { |index| [index + 1, index + 11, index + 21, 255].pack("C4") }
      (-3..4).to_a.product((-4..3).to_a) do |x, y|
        canvas = Array.new(12) { |index| gray(100 + index) }
        expected = canvas.dup
        3.times { |row| 2.times { |column| expected[(y + row) * 4 + x + column] = sources[row * 2 + column] if (0..3).cover?(x + column) && (0..2).cover?(y + row) } }

        expect(Wezen::Image.blend(canvas.join, "4", sources.join, "2", "3", x: x, y: y)).to eq(expected.join)
      end
    end

    it "changes an unfrozen destination in place" do
      canvas = back.dup
      expect(Wezen::Image.blend(canvas, 1, red, 1, 1, x: 0, y: 0)).to eq(red)
      clear = "\0".b * 4
      expect(Wezen::Image.blend(clear + red, 2, clear, 1, 1, x: 0, y: 0)).to eq(clear + red)
      expect(canvas).to eq(red)
      expect(Wezen::Image.blend(back.freeze, 1, red, 1, 1, x: 0, y: 0)).to eq(red)
      expect(back).to eq([20, 60, 240, 255].pack("C4"))
    end

    it "finds every changed rectangle" do
      base = Array.new(20) { |index| gray(index) }
      5.times.to_a.combination(2).to_a.push([2, 2]).product(4.times.to_a.combination(2).to_a.push([2, 2])) do |(left, right), (top, bottom)|
        changed = base.dup
        changed[top * 5 + right] = red
        changed[bottom * 5 + left] = red
        expect(Wezen::Image.diff_bounds(base.join, changed.join, 5, 4)).to eq([left, top, right - left + 1, bottom - top + 1])
      end
    end
  end

  describe "animations" do
    let(:near) { [254, 1, 0, 255].pack("C4") }

    it "merges only frames that follow each other" do
      expect(frames_of(animate(1, 1, blue, red, red, blue))).to eq([[blue, 100], [red, 200], [blue, 100]])
      expect(frames_of(animate(1, 1, blue, red, near, red, blue).coalesce(tolerance: 1))).to eq([[blue, 100], [red, 300], [blue, 100]])
      expect(animate(1, 1, red, near).coalesce.size).to eq(2)
    end

    it "compares every byte of large frames with the tolerance" do
      base = "\x64".b * 6400
      [0, 4095, 4096, 6399].each do |index|
        sizes = [101, 102].map { |level| animate(40, 40, base, base.dup.tap { |rgba| rgba.setbyte(index, level) }).coalesce(tolerance: 1).size }
        expect(sizes).to eq([1, 2])
      end
    end

    it "scales and crops every frame" do
      animation = animate(2, 1, red + blue, blue + red, loop: 4)
      scaled = animation.scale(to_width: 4, to_height: 2)
      cropped = animation.crop([1, 0, 1, 1].each)

      expect([scaled.width, scaled.height, scaled.loop, *frames_of(scaled)]).to eq([4, 2, 4, [(red * 2 + blue * 2) * 2, 100], [(blue * 2 + red * 2) * 2, 100]])
      expect([cropped.width, cropped.height, cropped.loop, *frames_of(cropped)]).to eq([1, 1, 4, [blue, 100], [red, 100]])
    end

    it "shows the frame of each sample when lowering the frame rate" do
      ramp = animate(1, 1, *Array.new(100) { |index| gray(index) }, delay_ms: 10).drop_to(fps: 12)

      expect(ramp.map(&:delay_ms)).to eq([83, 84, 83] * 4)
      expect(ramp.map { |frame| frame.rgba.getbyte(0) }).to eq([0, 8, 16, 25, 33, 41, 50, 58, 66, 75, 83, 91])
      expect(frames_of(Wezen::Animation.new(width: 1, height: 1).add(red, delay_ms: 917).add(blue, delay_ms: 83).drop_to(fps: 12))).to eq([[red, 1000]])
      expect(frames_of(animate(1, 1, red, blue, delay_ms: 0).drop_to(fps: 12))).to eq([[red, 0]])
      expect(animate(1, 1).drop_to(fps: 12).size).to eq(0)
    end
  end
end
