# ZigAnything recorder for Ruby sources.
# usage: ruby record.rb <run|bench|cover> <source> <method> <cases.jsonl> <out> [iterations]
# The protocol and the ZA_* variables are described in docs/ARCHITECTURE.md.
require "json"
require "stringio"

Encoding.default_external = Encoding::UTF_8

module ZaRecorder
  EFFECTS = ENV["ZA_EFFECTS"] == "1"
  NUM = { "NaN" => Float::NAN, "Infinity" => Float::INFINITY, "-Infinity" => -Float::INFINITY }.freeze

  module_function

  def fail!(msg)
    STDERR.puts("zig-anything recorder: #{msg}")
    STDERR.flush
    exit!(86)
  end

  def decode(v)
    case v
    when Array then v.map { |x| decode(x) }
    when Hash then v.size == 1 && v.key?("$num") ? NUM.fetch(v["$num"]) : v.transform_values { |x| decode(x) }
    else v
    end
  end

  def encode(v, depth = 0)
    return { "$opaque" => "depth" } if depth > 200
    case v
    when nil, true, false, Integer then v
    when Float
      return { "$num" => "NaN" } if v.nan?
      return { "$num" => v.positive? ? "Infinity" : "-Infinity" } if v.infinite?
      v
    when String
      s = v.encoding == Encoding::UTF_8 ? v : v.dup.force_encoding(Encoding::UTF_8)
      s.valid_encoding? ? s : { "$bytes" => v.bytes }
    when Symbol then encode(v.to_s, depth)
    when Array then v.map { |x| encode(x, depth + 1) }
    when Hash then v.each_with_object({}) { |(k, x), h| h[k.to_s] = encode(x, depth + 1) }
    when Struct then encode(v.to_h, depth + 1)
    when Range, Enumerator then v.size.is_a?(Integer) ? v.map { |x| encode(x, depth + 1) } : { "$opaque" => v.class.name }
    when Proc, Method, IO, Module then { "$opaque" => v.class.name }
    else
      return encode(v.to_a, depth + 1) if v.is_a?(Enumerable)
      return encode(v.to_h, depth + 1) if defined?(Data) && v.is_a?(Data)
      return v.to_f if v.is_a?(Numeric) && v.respond_to?(:to_f)
      names = v.instance_variables
      return { "$opaque" => v.class.name } if names.empty?
      names.each_with_object({}) { |n, h| h[n.to_s.delete_prefix("@")] = encode(v.instance_variable_get(n), depth + 1) }
    end
  end

  # The method called `name` that the source file defines: at the top level,
  # or on a module or class (`def self.name`).
  def resolve(src, name)
    here = ->(m) { m.source_location && File.expand_path(m.source_location[0]) == src }
    if Object.private_method_defined?(name) || Object.method_defined?(name)
      m = TOPLEVEL_BINDING.receiver.method(name)
      return m if here.(m)
    end
    ObjectSpace.each_object(Module) do |mod|
      next if mod.singleton_class? || mod.equal?(Object)
      next unless mod.singleton_methods(false).include?(name.to_sym)
      m = mod.method(name)
      return m if here.(m)
    end
    fail!("'#{name}' is not a method defined in #{src}")
  end

  def call_once(f, args, raw)
    buf = StringIO.new
    $stdout = buf
    begin
      rec = { "ok" => encode(f.call(*args)) }
    rescue NoMemoryError, Interrupt
      raise
    rescue Exception => e # rubocop:disable Lint/RescueException -- exceptions are recorded behavior
      rec = { "err" => e.class.name.to_s.split("::").last || "Error", "msg" => e.message.to_s.scrub[0, 200] }
    ensure
      $stdout = STDERR
    end
    if EFFECTS
      after = encode(args)
      rec["mut"] = after if after != raw
      rec["out"] = encode(buf.string) unless buf.string.empty?
    end
    rec
  end

  # Line coverage from Ruby's own Coverage library, under one directory.
  class Tracer
    def initialize(root)
      require "coverage"
      @root = "#{File.expand_path(root)}/"
      @hit = Hash.new { |h, k| h[k] = {} }
      Coverage.start(lines: true, methods: true)
      @before = {}
    end

    def snapshot
      Coverage.peek_result.select { |f, _| File.expand_path(f).start_with?(@root) && !f.include?("/.za/") }
    end

    def start
      @before = snapshot.transform_values { |c| c[:lines].dup }
    end

    def bucket(n)
      return n if n < 4
      [[8, 4], [16, 5], [32, 6], [128, 7]].each { |limit, b| return b if n < limit }
      8
    end

    # Features of the case that just ran: (file, line, hit-count bucket).
    def take
      feats = []
      snapshot.each do |file, c|
        old = @before[file] || []
        c[:lines].each_with_index do |n, i|
          d = (n || 0) - (old[i] || 0)
          next if d <= 0
          @hit[file][i + 1] = true
          h = 2_166_136_261
          "#{File.basename(file)}:#{i}:#{bucket(d)}".each_byte { |b| h = ((h ^ b) * 16_777_619) & 0xFFFFFFFF }
          feats << h
        end
      end
      feats
    end

    # For each file, the lines of the methods the cases reached and the ones
    # that ran. A `def` line runs when the file loads, so it does not count.
    def lines
      files = {}
      snapshot.each do |file, c|
        can = []
        c[:methods].each do |(_, _, from, _, to, _), calls|
          next unless calls.positive?
          ((from == to ? from : from + 1)..to).each { |l| can << l unless c[:lines][l - 1].nil? }
        end
        next if can.empty?
        can = can.uniq.sort
        files[File.expand_path(file)] = { "lines" => can, "hit" => can.select { |l| @hit[file][l] } }
      end
      { "files" => files }
    end
  end

  def main(argv)
    fail!("usage: record.rb <run|bench|cover> <source> <method> <cases> <out> [iterations]") if argv.size < 5
    mode, src, name, cases_path, out_path, iters = argv
    src = File.expand_path(src)
    raws = File.readlines(cases_path, encoding: "UTF-8").reject { |l| l.strip.empty? }.map { |l| JSON.parse(l)["args"] }
    tracer = mode == "cover" ? Tracer.new(ENV["ZA_COVER_ROOT"] || File.dirname(src)) : nil
    $stdout = STDERR # user code may print
    $LOAD_PATH.unshift(File.dirname(src))
    begin
      load(src)
    rescue Exception => e # rubocop:disable Lint/RescueException
      fail!("cannot load #{src}: #{e.class}: #{e.message}")
    end
    f = resolve(src, name)

    case mode
    when "run", "cover"
      first = ENV["ZA_START"].to_i
      File.write(File.join(File.dirname(out_path), "runtime.txt"), "ruby #{RUBY_VERSION}\n") if mode == "run"
      File.open(out_path, first.positive? ? "ab" : "wb") do |out|
        raws.each_with_index do |raw, i|
          next if i < first
          args = decode(raw)
          tracer&.start
          rec = call_once(f, args, raw)
          rec["cov"] = tracer.take if tracer
          out.write(JSON.generate(rec), "\n")
          out.flush # a crash must not lose finished cases
        end
      end
      lines_path = ENV["ZA_COVER_LINES"]
      File.write(lines_path, JSON.generate(tracer.lines)) if tracer && lines_path
    when "bench"
      cases = raws.map { |r| decode(r) }
      sink = 0
      pass = lambda do
        cases.each do |args|
          sink += 1 unless f.call(*args).nil?
        rescue StandardError
          sink -= 1
        end
      end
      pass.call # untimed warm-up
      n = (iters || 1).to_i
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
      n.times { pass.call }
      ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond) - t0
      File.write(out_path, JSON.generate({ "cases" => cases.size, "iterations" => n, "ns" => ns, "sink" => sink }))
    else
      fail!("unknown mode '#{mode}'")
    end
  end
end

ZaRecorder.main(ARGV.dup.tap { ARGV.clear })
