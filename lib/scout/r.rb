require 'open3'
require 'tmpdir'

# An optional, process-isolated R bridge. No R installation is needed to load it.
module ScoutR
  LIB_DIR = File.expand_path('../../share/Rlib', __dir__).freeze
  UTIL = File.join(LIB_DIR, 'util.R').freeze

  class ExecutionError < StandardError
    attr_reader :stdout, :stderr, :status

    def initialize(message, stdout: '', stderr: '', status: nil)
      @stdout, @stderr, @status = stdout, stderr, status
      super(message)
    end
  end

  # Explicit escape hatch for trusted R expressions, not ordinary data.
  Expression = Struct.new(:code)

  def self.expr(code)
    Expression.new(String(code))
  end

  def self.executable
    ENV['SCOUT_RSCRIPT'] || 'Rscript'
  end

  # R's quoted string syntax is not Ruby's inspect syntax (notably interpolation).
  def self.quote(value)
    str = value.to_s.encode(Encoding::UTF_8)
    raise ArgumentError, 'R strings cannot contain NUL' if str.include?("\0")
    '"' + str.each_codepoint.map { |c|
      case c
      when 34 then '\\"'
      when 92 then '\\\\'
      when 0..31, 127 then format('\\u%04x', c)
      else c.chr(Encoding::UTF_8)
      end
    }.join + '"'
  end

  def self.ruby2R(value)
    case value
    when Expression then value.code
    when NilClass then 'NULL'
    when TrueClass then 'TRUE'
    when FalseClass then 'FALSE'
    when String, Symbol then quote(value)
    when Integer then value.to_s
    when Float
      if value.nan? then 'NaN'
      elsif value.infinite? then value.positive? ? 'Inf' : '-Inf'
      else value.to_s
      end
    when Array
      'c(' + value.map { |v| v.nil? ? 'NA' : ruby2R(v) }.join(', ') + ')'
    when Hash
      return 'list()' if value.empty?
      names = value.keys.map(&:to_s)
      raise ArgumentError, 'duplicate R list names' unless names.uniq == names
      'setNames(list(' + value.values.map { |v| ruby2R(v) }.join(', ') + '), ' + ruby2R(names) + ')'
    else
      raise ArgumentError, "Unsupported R literal: #{value.class}"
    end
  end

  def self.hash2Rargs(hash)
    # Backtick escaping is not needed: use quoted argument tags (R accepts them).
    hash.map { |k, v| "#{quote(k)} = #{ruby2R(v)}" }.join(', ')
  end

  def self.source_path(source)
    path = source.to_s
    if path.match?(/\A[A-Za-z0-9_-]+\z/) && File.file?(File.join(LIB_DIR, path + '.R'))
      File.join(LIB_DIR, path + '.R')
    else
      File.expand_path(path)
    end
  end

  # Text and filenames are deliberately separate entry points.
  # Monitor, if supplied, receives captured stdout lines after the process exits.
  def self.run(code, sources: [], executable: self.executable, env: {}, monitor: nil, args: [], variables: {}, diagnostics: $stderr)
    code = code.read if code.respond_to?(:read)
    raise ArgumentError, 'R source must be a String or readable IO' unless String === code
    raise ArgumentError, 'monitor must be callable' if monitor && !monitor.respond_to?(:call)
    raise ArgumentError, 'diagnostics must respond to write' if diagnostics && !diagnostics.respond_to?(:write)
    Dir.mktmpdir('scout-r-') do |dir|
      file = File.join(dir, 'script.R')
      prelude = [UTIL, *Array(sources).map { |s| source_path(s) }].map { |s| "source(#{quote(s)}, encoding='UTF-8')" }
      File.write(file, (prelude + [bindings(variables), code]).join("\n") + "\n", encoding: 'UTF-8')
      begin
        stdout, stderr, status = Open3.capture3(env, executable.to_s, '--vanilla', file, *args.map(&:to_s), stdin_data: '')
      rescue Errno::ENOENT, Errno::EACCES => e
        raise ExecutionError.new("Cannot launch Rscript #{executable}: #{e.message}")
      end
      unless status.success?
        detail = status.signaled? ? "signal #{status.termsig}" : "exit #{status.exitstatus}"
        raise ExecutionError.new("Rscript failed (#{detail}): #{stderr.byteslice(-4096, 4096) || stderr}", stdout: stdout, stderr: stderr, status: status)
      end
      diagnostics.write(stderr) if diagnostics && !stderr.empty?
      stdout.each_line { |line| monitor.call(line) } if monitor
      stdout
    end
  end

  def self.run_file(file, **options)
    # Source the original file so R errors and script-relative paths remain inspectable.
    run("source(#{quote(File.expand_path(file.to_s))}, encoding='UTF-8')", **options)
  end

  def self.bindings(variables)
    variables.map do |name, value|
      "assign(#{quote(name)}, #{ruby2R(value)}, envir=.GlobalEnv)"
    end.join("\n")
  end

  # Result is an atomic vector (or NULL), with its type preserved in a private file.
  # stdout remains free for print(), and stderr for diagnostics.
  def self.eval_a(code, variables: {}, **options)
    Dir.mktmpdir('scout-r-result-') do |dir|
      result = File.join(dir, 'result')
      run(<<~RSCRIPT, **options)
        #{bindings(variables)}
        .scout_result <- eval(parse(text=#{quote(code)}), envir=.GlobalEnv)
        scout.write.vector(#{quote(result)}, .scout_result)
      RSCRIPT
      decode_vector(File.readlines(result, chomp: true))
    end
  end

  def self.eval(code, **options)
    eval_a(code, **options).first
  end

  def self.eval_run(code, **options)
    run(code, **options)
  end

  def self.decode_vector(lines)
    type = lines.shift
    raise ArgumentError, "Invalid R vector type: #{type.inspect}" unless %w[NULL logical integer double character].include?(type)
    return [] if type == 'NULL'
    lines.map do |line|
      next nil if line == 'NA'
      case type
      when 'logical'
        case line
        when 'TRUE' then true
        when 'FALSE' then false
        else raise ArgumentError, "Invalid R logical: #{line}"
        end
      when 'integer' then Integer(line, 10)
      when 'double'
        case line
        when 'NaN' then Float::NAN
        when 'Inf' then Float::INFINITY
        when '-Inf' then -Float::INFINITY
        else Float(line)
        end
      when 'character'
        raise ArgumentError, 'Invalid R string encoding' unless line.match?(/\A(?:[0-9a-f]{2})*\z/)
        [line].pack('H*').force_encoding(Encoding::UTF_8)
      end
    end
  end
end

require_relative 'r/plot'
