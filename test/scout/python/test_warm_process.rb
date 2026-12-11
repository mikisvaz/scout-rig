require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
require 'scout/python'

# WarmProcess is the killable alternative to the in-process PyCall bridge: one
# long-lived interpreter in a child process, driven over a pipe. These tests
# pin the properties that motivate it - a real deadline, recovery after a
# kill, python exceptions that do not cost the interpreter, frames, use from
# any Ruby thread, and fork safety.
class TestWarmProcess < Test::Unit::TestCase
  def setup
    omit("python not available: #{ScoutRig::Testing::Availability.python_modules_reason}") unless ScoutRig::Testing::Availability.python?
    @processes = []
  end

  def teardown
    @processes.each do |process|
      begin
        process.kill!
      rescue StandardError
        nil
      end
    end
  end

  def warm(timeout: 30)
    process = ScoutPython::WarmProcess.new(timeout: timeout)
    @processes << process
    process
  end

  def omit_without_pandas
    reason = ScoutRig::Testing::Availability.python_modules_reason('pandas')
    omit("pandas not importable: #{reason}") unless ScoutRig::Testing::Availability.python_modules?('pandas')
  end

  def test_child_ignores_an_inherited_pythonhome
    # A workflow may call ScoutPython.run and then a warm call in the same
    # process. PyCall exports PYTHONHOME for the *embedded* interpreter; if the
    # child inherited it, a differently-built interpreter loads the wrong
    # stdlib and dies on its first import.
    bogus = File.join(Dir.tmpdir, "scout_warm_bogus_home_#{Process.pid}_#{rand(1_000_000)}")
    previous = ENV['PYTHONHOME']
    begin
      ENV['PYTHONHOME'] = bogus
      process = warm
      assert_match(/\A\d+\.\d+/, process.ping['python'].to_s)
    ensure
      previous.nil? ? ENV.delete('PYTHONHOME') : ENV['PYTHONHOME'] = previous
    end
  end

  def test_ping_reports_the_child_interpreter
    process = warm
    info = process.ping
    assert_equal process.pid, info['pid']
    assert_match(/\A\d+\.\d+/, info['python'])
    assert_equal 1, info['protocol']
  end

  def test_call_scalar_and_kwargs
    process = warm
    assert_equal 3, process.call('builtins.len', [1, 2, 3])
    assert_equal '{"a": 1, "b": [1, 2]}',
                 process.call('json.dumps', { 'a' => 1, 'b' => [1, 2] }, sort_keys: true)
  end

  def test_returned_none_becomes_nil
    process = warm
    assert_nil process.call('builtins.print', 'hello')
  end

  # A python print must not corrupt the protocol channel.
  def test_python_stdout_does_not_corrupt_frames
    process = warm
    assert_equal 42, process.script("import sys\nprint('noise on stdout')\nresult = 42")
    assert_equal 43, process.call('builtins.sum', [40, 3])
  end

  def test_nan_and_infinity_survive_the_frame
    process = warm
    assert_equal true, process.call('math.isnan', Float::NAN)
    assert_equal true, process.call('math.isinf', Float::INFINITY)
  end

  def test_script_binds_variables_from_hash_and_keywords
    process = warm
    assert_equal 6, process.script('result = value * 3', value: 2)
    assert_equal 3, process.script('result = a + b', { a: 1 }, b: 2)
  end

  def test_unknown_callable_raises_remote_error
    process = warm
    assert_raise(ScoutPython::WarmProcess::RemoteError) do
      process.call('no_such_module_anywhere.f')
    end
  end

  # A python exception is ordinary control flow: the interpreter stays up.
  def test_remote_error_does_not_cost_the_interpreter
    process = warm
    pid = process.ping['pid']

    error = assert_raise(ScoutPython::WarmProcess::RemoteError) do
      process.call('json.loads', 'not json')
    end
    assert_equal 'JSONDecodeError', error.error_class
    assert_match(/Expecting value/, error.message)
    assert_equal error.message, error.to_s
    assert_match(/Traceback/, error.traceback.to_s)

    assert_equal pid, process.pid
    assert_equal 6, process.call('builtins.sum', [1, 2, 3])
  end

  # The whole point: a python call that never returns is turned into an
  # exception here, and the next call gets a fresh interpreter.
  def test_timeout_kills_the_interpreter_and_recovers
    process = warm(timeout: 0.4)
    first_pid = process.ping['pid']

    error = assert_raise(ScoutPython::WarmProcess::Timeout) do
      process.call('time.sleep', 30)
    end
    assert_equal 0.4, error.timeout_value
    assert_nil process.pid

    assert_equal 6, process.call('builtins.sum', [1, 2, 3])
    assert_not_equal first_pid, process.pid
  end

  def test_per_call_timeout_override
    process = warm(timeout: 60)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_raise(ScoutPython::WarmProcess::Timeout) do
      process.call('time.sleep', 10, _timeout: 0.3)
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_operator elapsed, :<, 10
  end

  # A blocked interpreter that dies is reported, not waited on.
  def test_interpreter_death_is_reported_as_died
    process = warm
    process.ping
    assert_raise(ScoutPython::WarmProcess::Died) do
      process.script("import os\nos._exit(3)")
    end
    assert_equal 6, process.call('builtins.sum', [1, 2, 3])
  end

  def test_restart_starts_a_new_interpreter
    process = warm
    first_pid = process.ping['pid']
    process.restart!
    assert_not_equal first_pid, process.ping['pid']
  end

  # Any Ruby thread may call: python lives in its own process, so there is no
  # thread binding to respect (unlike PyCall, which segfaults off-thread).
  def test_calls_from_many_ruby_threads
    process = warm
    results = 8.times.map do |i|
      Thread.new { process.call('builtins.sum', (1..(i + 1)).to_a) }
    end.map(&:value)
    assert_equal (1..8).map { |i| (1..i).sum }, results
  end

  # A forked child inherits the pipe, but the interpreter belongs to the
  # parent: the child must start its own and must not disturb the parent's.
  def test_forked_child_uses_its_own_interpreter
    omit('fork not supported') unless Process.respond_to?(:fork)
    process = warm
    parent_pid = process.ping['pid']

    reader, writer = IO.pipe
    child = fork do
      reader.close
      begin
        child_process = ScoutPython::WarmProcess.new(timeout: 10)
        writer.puts child_process.ping['pid'].to_s
        writer.puts child_process.call('builtins.sum', [1, 2, 3]).to_s
        writer.close
      ensure
        exit!(0)
      end
    end
    writer.close
    child_report = reader.read.lines.map(&:strip)
    reader.close
    Process.waitpid(child)

    assert_equal '6', child_report[1]
    assert_not_equal parent_pid, child_report[0].to_i
    assert_equal parent_pid, process.pid
    assert_equal 9, process.call('builtins.sum', [4, 5])
  end

  def test_dataframe_arrives_as_tsv_and_tsv_arrives_as_dataframe
    omit_without_pandas
    process = warm

    tsv = process.script(<<~PY)
      import pandas as pd
      result = pd.DataFrame({'Open': [1.5, 2.5], 'Close': [1.75, 2.75]},
                            index=pd.Index(['2026-11-02', '2026-11-03'], name='Date'))
    PY

    assert_equal 'Date', tsv.key_field
    assert_equal %w[Open Close], tsv.fields
    assert_equal ['2026-11-02', '2026-11-03'], tsv.keys
    assert_equal [2.5, 2.75], tsv['2026-11-03']
    assert_kind_of Float, tsv['2026-11-03'][0]

    echo = process.script(<<~PY, frame: tsv)
      result = [str(frame.index.name), list(frame.columns), float(frame.loc['2026-11-03', 'Close'])]
    PY
    assert_equal ['Date', %w[Open Close], 2.75], echo
  end

  def test_numpy_array_arrives_as_a_list
    omit_without_pandas
    process = warm
    result = process.script(<<~PY)
      import numpy as np
      result = np.arange(4, dtype='int64')
    PY
    assert_equal [0, 1, 2, 3], result
  end

  def test_module_level_convenience_api
    previous = ScoutPython.instance_variable_get(:@warm_process)
    begin
      ScoutPython.warm_process = nil
      assert_equal 42, ScoutPython.warm_script('result = 6 * 7')
      assert_equal 3.0, ScoutPython.warm_call('math.sqrt', 9)
      assert ScoutPython.warm_alive?
    ensure
      ScoutPython.warm_shutdown!
      ScoutPython.warm_process = previous
    end
    assert !ScoutPython.warm_alive?
  end

  def test_stats_report_requests
    process = warm
    process.ping
    process.call('builtins.len', [1])
    stats = process.stats
    assert_equal 2, stats[:requests]
    assert_kind_of Integer, stats[:pid]
  end

  # ``pkg.mod_fn``: the terminal component is both an importable submodule
  # (pkg/mod_fn.py) and a function re-exported from pkg/__init__.py. Python
  # resolves dotted names shortest-first, so the attribute must win. A
  # longest-first walk hands back the module and the call dies with
  # "TypeError: 'module' object is not callable".
  def test_call_prefers_reexported_attribute_over_shadowing_submodule
    require 'fileutils'
    Dir.mktmpdir('scout_warm_resolve') do |dir|
      package = File.join(dir, 'pkg')
      FileUtils.mkdir_p(package)
      File.write(File.join(package, 'mod_fn.py'), <<~PY)
        def mod_fn():
            return 'mod_fn'


        def builtin_value():
            return 4
      PY
      File.write(File.join(package, '__init__.py'), "from .mod_fn import mod_fn\n")

      process = ScoutPython::WarmProcess.new(python_path: dir, timeout: 30)
      @processes << process

      # The re-exported function wins over the submodule of the same name.
      assert_equal 'mod_fn', process.call('pkg.mod_fn')
      # A name that only exists below the submodule still resolves: the
      # attribute walk fails and the walk falls back to importing the module.
      assert_equal 4, process.call('pkg.mod_fn.builtin_value')
    end
  end
end
