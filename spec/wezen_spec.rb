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
  end
end
