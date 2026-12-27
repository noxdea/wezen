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
  end
end
