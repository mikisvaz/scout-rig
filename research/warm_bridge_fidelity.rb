# Cross-bridge fidelity probe for ScoutPython::WarmProcess.
#
# The unit suite (test/scout/python/test_warm_process.rb) covers the protocol,
# deadlines and conversions without touching the in-process bridge. This script
# answers the complementary question: does a computation give the same answer
# through the warm bridge as through `ScoutPython.run`?
#
# It does need PyCall (it initialises the embedded interpreter) and pandas, so
# it is a probe rather than a unit test.
#
#   SCOUT_PYTHON=/path/to/bin/python ruby -Ilib research/warm_bridge_fidelity.rb
#
# Expected output: identical rows=true, identical=true, a Timeout on the wedge
# with a changed pid, a RemoteError that leaves the interpreter usable, and a
# clean shutdown.

$LOAD_PATH.unshift(File.expand_path('../lib', __dir__))
require 'scout'
require 'scout/python'

def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

def rows(tsv)
  tsv.keys.sort.map { |k| [k, tsv[k].map { |v| v.is_a?(Float) ? v.round(6) : v }] }
end

puts '== interpreter'
info = ScoutPython.warm_process.ping
puts "pid=#{info['pid']} python=#{info['python']} exe=#{ScoutPython.warm_process.executable}"

puts '== per-call cost'
t = now
n = 200
n.times { ScoutPython.warm_process.ping }
puts "round-trip: #{(((now - t) / n) * 1000).round(4)} ms/call"

puts '== TSV entered and returned identically (in-process bridge vs warm bridge)'
input = TSV.setup({ '2024-01-01' => [1.5, 2.5], '2024-01-02' => [3.5, 4.5], '2024-01-03' => [5.5, 6.5] },
                  type: :list, fields: %w[a b], key_field: 'date')
inproc = ScoutPython.df2tsv(ScoutPython.tsv2df(input))
warm = ScoutPython.warm_script('result = df', df: input)
puts "in-process key_field=#{inproc.key_field.inspect} fields=#{inproc.fields.inspect}"
puts "warm       key_field=#{warm.key_field.inspect} fields=#{warm.fields.inspect}"
puts "identical rows=#{rows(inproc) == rows(warm)} keys=#{inproc.keys.sort == warm.keys.sort}"

puts '== the same computation on the same input agrees across bridges'
input2 = TSV.setup({ 'r1' => ['x', 1.0], 'r2' => ['y', 2.0], 'r3' => ['x', 3.0], 'r4' => ['y', 4.0] },
                   type: :list, fields: %w[g v], key_field: 'row')
expr = "result = df.groupby('g')['v'].agg(['mean', 'sum']).round(6)"
warm2 = ScoutPython.warm_script(expr, df: input2)

df = ScoutPython.tsv2df(input2)
inproc2 = ScoutPython.df2tsv(ScoutPython.run :pandas do
  df.groupby('g')['v'].agg(['mean', 'sum']).round(6)
end)
puts "warm   rows=#{rows(warm2).inspect}"
puts "inproc rows=#{rows(inproc2).inspect}"
puts "identical=#{rows(warm2) == rows(inproc2)}"

puts '== deadline turns a wedge into an exception and the next call gets a fresh interpreter'
pid_before = ScoutPython.warm_process.pid
t = now
begin
  ScoutPython.warm_call('time.sleep', 600, _timeout: 1)
  puts 'NO TIMEOUT -- unexpected'
rescue ScoutPython::WarmProcess::Timeout => e
  puts "#{e.class} after #{(now - t).round(2)}s: #{e.message.lines.first.strip}"
end
puts "pid changed=#{ScoutPython.warm_process.pid != pid_before} usable=#{ScoutPython.warm_call('builtins.sum', [1, 2, 3])}"

puts '== a python exception does not cost the interpreter'
pid_live = ScoutPython.warm_process.pid
begin
  ScoutPython.warm_call('json.loads', 'not json')
rescue ScoutPython::WarmProcess::RemoteError => e
  puts "#{e.error_class}: #{e.remote_message}"
  puts "traceback present=#{!e.traceback.to_s.empty?}"
end
puts "same interpreter=#{ScoutPython.warm_process.pid == pid_live} usable=#{ScoutPython.warm_call('builtins.max', [2, 9, 4])}"

puts '== lifecycle'
puts "stats=#{ScoutPython.warm_process.stats.inspect}"
ScoutPython.warm_shutdown!
puts "alive after shutdown=#{ScoutPython.warm_alive?}"
puts "lazy restart works=#{ScoutPython.warm_call('builtins.len', [1, 2])}"
ScoutPython.warm_shutdown!
puts "final alive=#{ScoutPython.warm_alive?}"
