# frozen_string_literal: true

require "json"

module Wezen
  module Cast
    Event = Data.define(:time, :kind, :data)
    CODES = { output: "o", input: "i", resize: "r", marker: "m" }.freeze
    INCOMPLETE_CHARACTER = /(?:[\xC2-\xDF]|[\xE0-\xEF][\x80-\xBF]?|[\xF0-\xF4][\x80-\xBF]{0,2})\z/n

    module_function

    def encode(width:, height:, events:, title: nil, env: {}, idle_time_limit: nil)
      width = Integer(width); height = Integer(height)
      raise ArgumentError, "invalid terminal dimensions" unless width.positive? && height.positive?
      header = { "version" => 2, "width" => width, "height" => height, "timestamp" => 0, "env" => env.transform_keys(&:to_s).transform_values(&:to_s) }
      header["title"] = title.to_s if title
      header["idle_time_limit"] = positive_seconds(idle_time_limit) if idle_time_limit
      lines = [JSON.generate(header)]
      last_time = 0.0
      pending = { output: "".b, input: "".b }
      Array(events).each do |event|
        event = event.is_a?(Event) ? event : Event.new(*event)
        event = Event.new(Float(event.time), event.kind.to_sym, event.data.to_s)
        raise ArgumentError, "cast events must be chronological" if event.time < last_time
        raise ArgumentError, "event time must be non-negative" if event.time.negative?
        raise ArgumentError, "event time must be finite" unless event.time.finite?
        raise ArgumentError, "unknown cast event: #{event.kind}" unless CODES.key?(event.kind)
        data = event.data
        # Terminal reads can end in the middle of a character; the rest arrives with the next event.
        data, pending[event.kind] = split_incomplete(pending[event.kind] + utf8(data).b) if pending.key?(event.kind)
        lines << JSON.generate([event.time, CODES.fetch(event.kind), utf8(data).scrub])
        last_time = event.time
      end
      pending.each { |kind, bytes| lines << JSON.generate([last_time, CODES.fetch(kind), "\uFFFD"]) unless bytes.empty? }
      lines.join("\n") + "\n"
    end

    def write(path, **options)
      File.write(path, encode(**options), mode: "wb")
      path
    end

    def positive_seconds(value)
      seconds = Float(value)
      raise ArgumentError, "idle_time_limit must be positive" unless seconds.positive? && seconds.finite?

      seconds
    end

    def utf8(data)
      return data.dup.force_encoding(Encoding::UTF_8) if [Encoding::BINARY, Encoding::UTF_8].include?(data.encoding)

      data.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
    end

    def split_incomplete(bytes)
      tail = bytes[INCOMPLETE_CHARACTER] || "".b
      [bytes.byteslice(0, bytes.bytesize - tail.bytesize), tail]
    end
    private_class_method :positive_seconds, :utf8, :split_incomplete
  end
end
