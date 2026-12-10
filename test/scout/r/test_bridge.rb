require 'test/unit'
require 'stringio'
require 'scout/r'

# Intentionally runnable without Scout or R. Exercise the real child process
# boundary using a stand-in executable, not a mock of Open3.
class TestScoutRBridge < Test::Unit::TestCase
  def fake_r(body)
    Dir.mktmpdir('fake R ') do |dir|
      path = File.join(dir, 'R script')
      File.write(path, "#!/usr/bin/env ruby\n#{body}\n")
      File.chmod(0700, path)
      yield path
    end
  end

  def test_literal_conversion
    assert_equal '"a\\"b\\\\c\\u000a"', ScoutR.ruby2R("a\"b\\c\n")
    assert_equal '":NA"', ScoutR.ruby2R(':NA')
    assert_equal '"mean"', ScoutR.ruby2R(:mean)
    assert_equal 'NA_real_', ScoutR.ruby2R(ScoutR.expr('NA_real_'))
    assert_equal 'c(1, NA, TRUE)', ScoutR.ruby2R([1, nil, true])
    assert_equal 'list()', ScoutR.ruby2R({})
    assert_equal 'setNames(list(1, NULL), c("x", "y"))', ScoutR.ruby2R(x: 1, y: nil)
    assert_equal 'Inf', ScoutR.ruby2R(Float::INFINITY)
    assert_equal '-Inf', ScoutR.ruby2R(-Float::INFINITY)
    assert_equal 'NaN', ScoutR.ruby2R(Float::NAN)
    assert_raise(ArgumentError) { ScoutR.ruby2R("\0") }
    assert_raise(ArgumentError) { ScoutR.ruby2R(Object.new) }
  end

  def test_run_argv_source_and_cleanup
    fake_r(<<~'RUBY_CODE') do |exe|
      abort 'bad argv' unless ARGV[0] == '--vanilla' && ARGV[2] == 'a; b'
      abort 'bad env' unless ENV['TEST_RIG_R'] == 'ok'
      source = File.read(ARGV[1])
      abort 'bad prelude' unless source.include?('source(') && source.include?('util.R')
      abort 'bad variables' unless source.include?('assign("x", 2')
      abort 'bad body' unless source.include?('cat(x)')
      puts ARGV[1]
      puts 'result'
    RUBY_CODE
      seen = []
      out = ScoutR.run('cat(x)', executable: exe, env: {'TEST_RIG_R' => 'ok'}, args: ['a; b'], variables: {x: 2}, monitor: ->(line) { seen << line })
      assert_equal out.lines, seen
      assert_equal 'result', out.lines.last.chomp
      assert_false File.exist?(out.lines.first.chomp)
    end
  end

  def test_successful_stderr_is_not_discarded
    fake_r("puts 'value'; warn 'warning from R'") do |exe|
      diagnostics = StringIO.new
      assert_equal "value\n", ScoutR.run('1', executable: exe, diagnostics: diagnostics)
      assert_equal "warning from R\n", diagnostics.string
    end
  end

  def test_nonzero_exit_keeps_diagnostics
    fake_r("puts 'partial'; warn 'bad R'; exit 7") do |exe|
      error = assert_raise(ScoutR::ExecutionError) { ScoutR.run('stop("bad")', executable: exe) }
      assert_equal 7, error.status.exitstatus
      assert_equal "partial\n", error.stdout
      assert_match(/bad R/, error.stderr)
      assert_match(/exit 7/, error.message)
    end
  end

  def test_missing_runtime
    Dir.mktmpdir do |dir|
      error = assert_raise(ScoutR::ExecutionError) { ScoutR.run('1', executable: File.join(dir, 'missing')) }
      assert_match(/Cannot launch Rscript/, error.message)
      assert_nil error.status
    end
  end

  def test_private_result_decoder
    assert_equal [true, false, nil], ScoutR.decode_vector(%w[logical TRUE FALSE NA])
    assert_equal [1, -3, nil], ScoutR.decode_vector(%w[integer 1 -3 NA])
    assert_equal ["", "NA", "a\nb", nil], ScoutR.decode_vector(['character', '', '4e41', '610a62', 'NA'])
    assert_equal [], ScoutR.decode_vector(['NULL'])
    decoded = ScoutR.decode_vector(%w[double Inf -Inf NaN NA 0.125])
    assert_equal Float::INFINITY, decoded[0]
    assert_equal(-Float::INFINITY, decoded[1])
    assert decoded[2].nan?
    assert_nil decoded[3]
    assert_equal 0.125, decoded[4]
  end
end
