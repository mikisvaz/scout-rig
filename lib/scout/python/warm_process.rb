# frozen_string_literal: true

require 'json'
require 'tmpdir'

module ScoutPython
  # A long-lived Python interpreter living in a child process, driven over a
  # pipe with small request/response frames.
  #
  # This *complements* the two existing entry points rather than replacing them:
  #
  #   ScoutPython.run    - in-process PyCall bridge. Fastest, full access to
  #                        Python objects from Ruby blocks, but python runs
  #                        while holding the Ruby GVL, so a python call that
  #                        never returns freezes every thread in the process,
  #                        and pycall offers no way out (Thread#kill on a call
  #                        in progress segfaults the interpreter; python is
  #                        bound to the thread that initialised it, so a call
  #                        from another thread segfaults as well).
  #   ScoutPython.script - one `python -c` child per call. Isolated and
  #                        killable, but pays interpreter start + imports
  #                        (~0.5-1 s) on every call.
  #
  # WarmProcess keeps one interpreter - and therefore one import cache, one
  # connection pool and one loaded module set - alive for the lifetime of this
  # process, while keeping python in a *separate* process, which is what makes
  # a real timeout possible: on deadline the child is killed and the next call
  # starts a fresh one. Measured cost of the pipe round-trip is ~0.1 ms for a
  # small frame, three to four orders of magnitude below a per-call start.
  #
  #   process = ScoutPython.warm
  #   process.call('scout_finance.historical', ['NVDA'], '2026-11-01', '2026-11-10')
  #   process.script("result = value * 3", value: 2)
  #
  # Value protocol: JSON for scalars/lists/dicts, plus a `__frame__` object for
  # tabular data. A pandas DataFrame (or Series) returned by python arrives as
  # a Scout TSV; a Scout TSV passed as an argument arrives as a DataFrame.
  # Python exceptions are raised as WarmProcess::RemoteError and do *not* kill
  # the interpreter; only timeouts and protocol deaths do.
  class WarmProcess
    DEFAULT_TIMEOUT = 120
    MAX_FRAME_BYTES = 512 * 1024 * 1024
    STDERR_TAIL_BYTES = 8192
    SHUTDOWN_GRACE = 5.0

    class Error < ScoutPythonException; end

    # The child did not answer within the deadline. It has been killed; the
    # next call starts a new interpreter.
    class Timeout < Error
      attr_reader :function, :timeout_value
      def initialize(message = nil, function: nil, timeout_value: nil)
        @function = function
        @timeout_value = timeout_value
        super(message)
      end
    end

    # The child died or the pipe broke while a request was in flight.
    class Died < Error; end

    # The frame did not parse, or the peer broke the protocol.
    class ProtocolError < Error; end

    # A python exception raised by the called code. The interpreter is still
    # healthy and can serve the next request.
    class RemoteError < Error
      attr_reader :error_class, :traceback, :function, :remote_message
      def initialize(message = nil, error_class: nil, traceback: nil, function: nil)
        # The python text is kept separately on purpose: Exception#message
        # delegates to #to_s, so reading it back through `message` recurses.
        @remote_message = message.to_s
        @error_class = error_class
        @traceback = traceback
        @function = function
        super(@remote_message)
      end

      def to_s
        base = "#{error_class}: #{@remote_message}"
        base = "#{base} (in #{function})" if function
        traceback && !traceback.empty? ? "#{base}\n#{traceback}" : base
      end
    end

    attr_accessor :timeout
    attr_reader :executable, :python_path, :stderr_path

    # executable  - interpreter command (default: ENV['SCOUT_PYTHON'] or 'python')
    # python_path - PYTHONPATH for the child (default: ScoutPython.paths)
    # timeout     - default per-call deadline in seconds
    # env         - extra environment for the child
    # stderr      - :capture (default), :inherit, or a file path. Captured stderr
    #               is reported in Died errors and is never mixed with frames.
    def initialize(executable: nil, python_path: nil, timeout: DEFAULT_TIMEOUT, env: {}, stderr: :capture)
      @executable = executable
      @python_path = python_path
      @timeout = timeout
      @env = env
      @stderr_mode = stderr
      @stderr_path = nil

      @state_mutex = Mutex.new   # start/kill/close: short critical sections
      @request_mutex = Mutex.new # one in-flight request per interpreter
      @seq = 0
      @requests = 0
      @restarts = 0
      @pid = nil
      @owner_pid = nil
      @child_in = nil
      @child_out = nil
    end

    # PID of the live interpreter, or nil. Returns nil in a forked child that
    # inherited the handle from its parent: that interpreter belongs to the
    # parent and must not be touched from here.
    def pid
      current? ? @pid : nil
    end

    def current?
      !@pid.nil? && @owner_pid == Process.pid
    end

    def alive?
      return false unless current?
      Process.kill(0, @pid)
      true
    rescue Errno::ESRCH, Errno::EPERM
      false
    end

    def stats
      {
        pid: pid,
        requests: @requests,
        restarts: @restarts,
        executable: resolved_executable,
        python_path: resolved_python_path,
        timeout: @timeout
      }
    end

    # Start the interpreter if it is not running. Cheap when already up.
    def start
      @state_mutex.synchronize do
        return self if alive?
        close_io!
        spawn_worker
      end
      self
    end

    def ensure_started
      start unless alive?
      self
    end

    # Restart the interpreter. Used after a wedge, or to pick up code changes:
    # a warm interpreter keeps the modules it already imported.
    def restart!
      @state_mutex.synchronize do
        terminate_child
        close_io!
        @restarts += 1
        spawn_worker
      end
      self
    end

    # Kill the interpreter. The next call starts a new one.
    def kill!
      @state_mutex.synchronize do
        terminate_child
        close_io!
        @restarts += 1
        nil
      end
    end

    # Ask the interpreter to exit and wait briefly for it, then kill.
    # The child exits with os._exit, deliberately skipping interpreter
    # teardown: native finalizers are exactly what can hang at exit.
    def shutdown!
      @state_mutex.synchronize do
        if alive?
          begin
            write_frame(@child_in, JSON.generate('id' => next_id, 'op' => 'shutdown'), monotonic + SHUTDOWN_GRACE)
            wait_for_exit(@pid, SHUTDOWN_GRACE)
          rescue Error, SystemCallError
            nil
          end
        end
        terminate_child
        close_io!
        nil
      end
    end

    # Call a python callable by name: 'module.function', 'module.Class.method'.
    #
    #   process.call('scout_finance.historical', ['NVDA'], '2026-11-01', '2026-11-10')
    #   process.call('json.dumps', { 'a' => 1 })
    #
    # Reserved keywords (underscore-prefixed so they cannot collide with real
    # python parameters):
    #   _timeout: seconds for this call (default: #timeout)
    #   _restart: restart the interpreter first
    def call(function, *args, _timeout: nil, _restart: false, **kwargs)
      deadline_timeout = _timeout || @timeout
      @request_mutex.synchronize do
        restart! if _restart
        @requests += 1
        payload = JSON.generate(
          {
            'id' => next_id,
            'op' => 'call',
            'function' => function.to_s,
            'args' => args.map { |arg| encode_value(arg) },
            'kwargs' => encode_kwargs(kwargs)
          },
          allow_nan: true
        )
        unwrap(request(payload, deadline_timeout, function.to_s), function.to_s)
      end
    end

    # Execute python source and return the value of the variable `result`,
    # mirroring ScoutPython.script semantics (variables are pre-bound, and
    # `scout` is imported when available).
    #
    # Variables may be given as a hash or as keywords; only underscore-prefixed
    # keywords are reserved (keys these are never data):
    #   _timeout: seconds for this call (default: #timeout)
    #   _restart: restart the interpreter first
    #
    #   process.script("result = value * 3", value: 2)
    def script(text, variables = {}, **options)
      timeout_value = options.delete(:_timeout) || @timeout
      restart_first = options.delete(:_restart)
      variables = variables.merge(options) unless options.empty?
      @request_mutex.synchronize do
        restart! if restart_first
        @requests += 1
        payload = JSON.generate(
          {
            'id' => next_id,
            'op' => 'script',
            'text' => text.to_s,
            'variables' => encode_kwargs(variables)
          },
          allow_nan: true
        )
        unwrap(request(payload, timeout_value, 'script'), 'script')
      end
    end

    # Round-trip health check. Returns {'pid' => ..., 'python' => ...}.
    def ping(_timeout: nil)
      @request_mutex.synchronize do
        @requests += 1
        payload = JSON.generate('id' => next_id, 'op' => 'ping')
        unwrap(request(payload, _timeout || @timeout, 'ping'), 'ping')
      end
    end

    def to_s
      "#<ScoutPython::WarmProcess pid=#{pid.inspect} executable=#{resolved_executable} requests=#{@requests}>"
    end
    alias inspect to_s

    private

    def resolved_executable
      @executable || ENV['SCOUT_PYTHON'] || 'python'
    end

    def resolved_python_path
      return @python_path unless @python_path.nil?
      ScoutPython.paths.compact.map(&:to_s).uniq.join(':')
    rescue StandardError
      ''
    end

    def next_id
      @seq += 1
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def spawn_worker
      @stderr_path = setup_stderr

      child_in_r, child_in_w = IO.pipe
      child_out_r, child_out_w = IO.pipe

      begin
        @pid = Process.spawn(
          build_env,
          resolved_executable, '-u', '-c', WORKER_SOURCE,
          { in: child_in_r, out: child_out_w, err: (@stderr_path || :err), pgroup: true, close_others: true }
        )
      rescue SystemCallError => e
        child_in_r.close rescue nil
        child_in_w.close rescue nil
        child_out_r.close rescue nil
        child_out_w.close rescue nil
        raise Died.new("could not start python interpreter #{resolved_executable.inspect}: #{e.message}")
      ensure
        child_in_r.close rescue nil
        child_out_w.close rescue nil
      end

      @owner_pid = Process.pid
      @child_in = child_in_w
      @child_out = child_out_r
      @child_in.sync = true
      Log.debug { "[scout python] warm process started: pid #{@pid} (#{resolved_executable})" } if defined?(Log)
      self
    end

    def build_env
      # The values are merged onto the inherited environment, so anything this
      # process picked up that describes *another* interpreter has to be
      # cleared explicitly: after any in-process PyCall use, ENV carries the
      # embedded interpreter's PYTHONHOME/PYTHONPATH, and handing those to a
      # differently-built child makes it load the wrong stdlib (seen as
      # "No module named '_struct'"). Only what this process was configured
      # with is passed on; @env can put anything back.
      env = {
        'PYTHONUNBUFFERED' => '1',
        'PYTHONHOME' => nil,
        'PYTHONSTARTUP' => nil,
        'PYTHONPATH' => nil
      }
      path = resolved_python_path
      env['PYTHONPATH'] = path unless path.nil? || path.empty?
      @env.each { |k, v| env[k.to_s] = v.to_s }
      env
    end

    def setup_stderr
      return nil if @stderr_mode == :inherit || @stderr_mode.nil?
      return @stderr_mode.to_s if String === @stderr_mode
      File.join(Dir.tmpdir, "scout_python_warm_#{Process.pid}_#{rand(1_000_000)}.log")
    end

    def terminate_child
      pid = @pid
      return unless pid && @owner_pid == Process.pid
      begin
        Process.kill('-KILL', pid)
      rescue Errno::ESRCH, Errno::EPERM
        begin
          Process.kill('KILL', pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end
      end
      wait_for_exit(pid, 5.0)
      @pid = nil
      @owner_pid = nil
    rescue StandardError
      @pid = nil
      @owner_pid = nil
    end

    def wait_for_exit(pid, seconds)
      deadline = monotonic + seconds
      loop do
        reaped = Process.waitpid2(pid, Process::WNOHANG)
        return true if reaped
        return false if monotonic > deadline
        sleep 0.01
      end
    rescue Errno::ECHILD
      true
    end

    def close_io!
      [@child_in, @child_out].each do |io|
        begin
          io.close if io && !io.closed?
        rescue IOError, SystemCallError
          nil
        end
      end
      @child_in = nil
      @child_out = nil
    end

    def request(payload, timeout, context)
      ensure_started
      deadline = monotonic + (timeout || DEFAULT_TIMEOUT)
      begin
        write_frame(@child_in, payload, deadline)
        read_frame(@child_out, deadline)
      rescue Timeout
        tail = stderr_tail
        kill!
        message = "python warm process did not answer #{context} within #{timeout || DEFAULT_TIMEOUT}s; " \
                  'interpreter killed, the next call starts a new one'
        message = "#{message}\n#{tail}" unless tail.empty?
        raise Timeout.new(message, function: context, timeout_value: timeout || DEFAULT_TIMEOUT)
      rescue Died, EOFError, SystemCallError => e
        tail = stderr_tail
        kill!
        message = "python warm process died while running #{context}: #{e.class}: #{e.message}"
        message = "#{message}\n#{tail}" unless tail.empty?
        raise Died.new(message)
      end
    end

    def write_frame(io, payload, deadline)
      raise ProtocolError, 'warm process not started' if io.nil? || io.closed?
      bytes = payload.b
      if bytes.bytesize > MAX_FRAME_BYTES
        raise ProtocolError, "request frame too large: #{bytes.bytesize} bytes"
      end
      buffer = [bytes.bytesize].pack('V') + bytes
      until buffer.empty?
        written = begin
          io.write_nonblock(buffer, exception: false)
        rescue Errno::EPIPE, Errno::ECONNRESET => e
          raise Died.new("cannot write to python interpreter: #{e.message}")
        end
        if written == :wait_writable
          wait_io(:write, io, deadline)
          next
        end
        buffer = buffer.byteslice(written..-1)
      end
    end

    def read_frame(io, deadline)
      raise ProtocolError, 'warm process not started' if io.nil? || io.closed?
      header = read_bytes(io, 4, deadline)
      size = header.unpack1('V')
      raise ProtocolError, "response frame too large: #{size} bytes" if size > MAX_FRAME_BYTES
      body = size.zero? ? '' : read_bytes(io, size, deadline)
      JSON.parse(body.force_encoding('UTF-8'), allow_nan: true)
    end

    def read_bytes(io, count, deadline)
      buffer = +''
      while buffer.bytesize < count
        chunk = begin
          io.read_nonblock(count - buffer.bytesize, exception: false)
        rescue Errno::ECONNRESET, EOFError
          nil
        end
        case chunk
        when :wait_readable
          wait_io(:read, io, deadline)
        when nil
          raise EOFError, 'python interpreter closed the pipe'
        else
          buffer << chunk
        end
      end
      buffer
    end

    def wait_io(mode, io, deadline)
      remaining = deadline - monotonic
      raise Timeout.new('deadline exceeded') if remaining <= 0
      ready = case mode
              when :read then IO.select([io], nil, nil, remaining)
              else IO.select(nil, [io], nil, remaining)
              end
      raise Timeout.new('deadline exceeded') unless ready
    end

    def unwrap(frame, context)
      unless Hash === frame
        raise ProtocolError, "unexpected response for #{context}: #{frame.inspect[0, 200]}"
      end
      unless frame['ok']
        raise RemoteError.new(
          frame['error'].to_s,
          error_class: frame['error_class'],
          traceback: frame['traceback'],
          function: context
        )
      end
      case frame['kind']
      when 'none' then nil
      when 'json' then decode_value(frame['value'])
      when 'frame' then frame_to_tsv(frame['value'])
      else
        raise ProtocolError, "unknown result kind #{frame['kind'].inspect} for #{context}"
      end
    end

    # --- value encoding (ruby -> python) ---

    def encode_kwargs(hash)
      hash.each_with_object({}) { |(k, v), acc| acc[k.to_s] = encode_value(v) }
    end

    def encode_value(value)
      case value
      when nil, true, false, Integer, Float then value
      when String then value
      when Symbol then value.to_s
      when Numeric then value.to_f
      when Array then value.map { |v| encode_value(v) }
      when Hash
        if defined?(TSV) && TSV === value
          { '__frame__' => frame_hash(value) }
        else
          encode_kwargs(value)
        end
      else
        if defined?(TSV) && TSV === value
          { '__frame__' => frame_hash(value) }
        elsif value.respond_to?(:iso8601)
          value.iso8601
        elsif value.respond_to?(:to_hash)
          encode_kwargs(value.to_hash)
        else
          raise ArgumentError, "cannot send #{value.class} to python: #{value.inspect[0, 120]}"
        end
      end
    end

    def frame_hash(tsv)
      fields = (tsv.fields || []).map(&:to_s)
      keys = tsv.keys.map { |k| k.to_s }
      values = keys.map do |key|
        row = tsv[key]
        row = [row] unless Array === row
        fields.each_index.map { |i| encode_value(row[i]) }
      end
      {
        'key_field' => (tsv.key_field || 'key').to_s,
        'fields' => fields,
        'keys' => keys,
        'values' => values
      }
    end

    # --- value decoding (python -> ruby) ---

    def decode_value(value)
      case value
      when Array then value.map { |v| decode_value(v) }
      when Hash
        if value.key?('__frame__')
          frame_to_tsv(value['__frame__'])
        else
          value.each_with_object({}) { |(k, v), acc| acc[k] = decode_value(v) }
        end
      else
        value
      end
    end

    def frame_to_tsv(frame)
      frame ||= {}
      fields = (frame['fields'] || []).map(&:to_s)
      keys = frame['keys'] || []
      values = frame['values'] || []
      tsv = TSV.setup({}, :type => :list)
      tsv.key_field = (frame['key_field'] || 'key').to_s
      tsv.fields = fields
      keys.each_with_index do |key, index|
        row = values[index] || []
        tsv[key.to_s] = fields.each_index.map { |i| decode_value(row[i]) }
      end
      tsv
    end

    def stderr_tail
      path = @stderr_path
      return '' unless path && File.exist?(path)
      size = File.size(path)
      return '' if size.zero?
      offset = [size - STDERR_TAIL_BYTES, 0].max
      text = File.open(path, 'rb') do |file|
        file.seek(offset)
        file.read
      end
      text = text.to_s.force_encoding('UTF-8').scrub('?')
      "--- python stderr (tail) ---\n#{text}"
    rescue StandardError
      ''
    end

    # Python side of the bridge. Executed with `python -u -c`.
    #
    # Contract:
    #   * frames on stdin/stdout: 4-byte little-endian length + UTF-8 JSON
    #   * user code stdout is redirected to stderr, so prints/logs never
    #     corrupt the protocol
    #   * one request at a time; the interpreter is single threaded
    #   * exit via os._exit on shutdown or EOF: interpreter teardown is
    #     deliberately skipped because native finalizers can block forever
    WORKER_SOURCE = <<~'PY'
      import sys, os, json, struct, traceback

      PROTOCOL_VERSION = 1


      def _read_exact(stream, count):
          chunks = []
          remaining = count
          while remaining > 0:
              chunk = stream.read(remaining)
              if not chunk:
                  return None
              chunks.append(chunk)
              remaining -= len(chunk)
          return b"".join(chunks)


      def _kind(obj):
          return type(obj).__module__ or ""


      def _plain(value):
          if value is None or isinstance(value, (bool, str)):
              return value
          if isinstance(value, int):
              return value
          if isinstance(value, float):
              return value
          if isinstance(value, dict):
              return dict((str(key), _plain(val)) for key, val in value.items())
          if isinstance(value, (list, tuple, set)):
              return [_plain(item) for item in value]
          try:
              if bool(value != value):      # pandas.NaT and similar sentinels
                  return None
          except Exception:
              pass
          module = _kind(value)
          if module.startswith("numpy"):
              item = getattr(value, "item", None)
              if callable(item):
                  try:
                      return _plain(item())
                  except Exception:
                      pass
          isoformat = getattr(value, "isoformat", None)
          if callable(isoformat):
              try:
                  return isoformat()
              except Exception:
                  pass
          to_dict = getattr(value, "to_dict", None)
          if callable(to_dict):
              try:
                  return _plain(to_dict())
              except Exception:
                  pass
          return str(value)


      def _frame(df):
          index_name = df.index.name
          return {
              "key_field": "key" if index_name is None else str(index_name),
              "fields": [str(column) for column in df.columns],
              "keys": [str(_plain(index)) for index in list(df.index)],
              "values": [[_plain(value) for value in row]
                         for row in df.itertuples(index=False, name=None)],
          }


      def _encode(result):
          if result is None:
              return {"ok": True, "kind": "none", "value": None}
          module = _kind(result)
          if module.startswith("pandas"):
              import pandas as pd
              if isinstance(result, pd.DataFrame):
                  return {"ok": True, "kind": "frame", "value": _frame(result)}
              if isinstance(result, pd.Series):
                  return {"ok": True, "kind": "frame", "value": _frame(result.to_frame())}
          if module.startswith("numpy"):
              import numpy as np
              if isinstance(result, np.ndarray):
                  return {"ok": True, "kind": "json", "value": _plain(result.tolist())}
              if isinstance(result, np.generic):
                  return {"ok": True, "kind": "json", "value": _plain(result.item())}
          return {"ok": True, "kind": "json", "value": _plain(result)}


      def _decode(value):
          if isinstance(value, dict):
              if "__frame__" in value:
                  import pandas as pd
                  frame = value["__frame__"] or {}
                  index = pd.Index(frame.get("keys") or [], name=frame.get("key_field"))
                  return pd.DataFrame(frame.get("values") or [], index=index,
                                      columns=frame.get("fields") or [])
              return dict((key, _decode(val)) for key, val in value.items())
          if isinstance(value, list):
              return [_decode(item) for item in value]
          return value


      def _resolve(name):
          import importlib
          parts = name.split(".")
          last_error = None
          # Walk prefixes shortest-first, the order Python itself resolves
          # ``a.b.c``: import the package, then follow attributes. A
          # longest-first walk returns the wrong object when the terminal
          # component is both an importable submodule and a re-exported
          # attribute (e.g. ``scout_finance.historical``): the submodule
          # import succeeds before any attribute is checked.
          for index in range(1, len(parts) + 1):
              module_name = ".".join(parts[:index])
              try:
                  target = importlib.import_module(module_name)
              except Exception as error:
                  last_error = error
                  continue
              try:
                  for attribute in parts[index:]:
                      target = getattr(target, attribute)
              except AttributeError as error:
                  last_error = error
                  continue
              return target
          raise ImportError("cannot resolve %r: %s" % (name, last_error))


      def _handle(request):
          operation = request.get("op")
          if operation == "ping":
              return {"ok": True, "kind": "json",
                      "value": {"pid": os.getpid(),
                                "python": sys.version.split()[0],
                                "protocol": PROTOCOL_VERSION}}
          if operation == "call":
              function = _resolve(request["function"])
              args = [_decode(arg) for arg in (request.get("args") or [])]
              kwargs = dict((key, _decode(val))
                            for key, val in (request.get("kwargs") or {}).items())
              return _encode(function(*args, **kwargs))
          if operation == "script":
              namespace = {"__name__": "__scout_warm_script__"}
              try:
                  import scout
                  namespace["scout"] = scout
              except Exception:
                  pass
              for name, value in (request.get("variables") or {}).items():
                  namespace[name] = _decode(value)
              exec(compile(request["text"], "<scout_warm_script>", "exec"), namespace)
              return _encode(namespace.get("result"))
          raise ValueError("unknown operation %r" % (operation,))


      def main():
          sys.stdout.flush()
          protocol_out = os.fdopen(os.dup(1), "wb", buffering=0)
          requests_in = os.fdopen(0, "rb", buffering=0)
          os.dup2(2, 1)              # user code stdout goes to stderr from here
          sys.stdout = sys.stderr

          while True:
              header = _read_exact(requests_in, 4)
              if header is None:
                  os._exit(0)        # parent disappeared: do not linger
              size = struct.unpack("<I", header)[0]
              payload = _read_exact(requests_in, size)
              if payload is None:
                  os._exit(0)

              request = json.loads(payload.decode("utf-8"))
              if request.get("op") == "shutdown":
                  os._exit(0)        # skip interpreter teardown on purpose

              try:
                  response = _handle(request)
              except BaseException as error:
                  response = {"ok": False, "kind": "error",
                              "error_class": type(error).__name__,
                              "error": str(error),
                              "traceback": traceback.format_exc()}
              response["id"] = request.get("id")

              body = json.dumps(response, allow_nan=True, default=str).encode("utf-8")
              protocol_out.write(struct.pack("<I", len(body)))
              protocol_out.write(body)


      if __name__ == "__main__":
          main()
    PY
  end

  class << self
    attr_writer :warm_process
  end

  # The process-wide warm interpreter, started on first use.
  def self.warm_process
    @warm_process ||= begin
      process = WarmProcess.new
      at_exit do
        begin
          process.shutdown!
        rescue StandardError
          nil
        end
      end
      process
    end
  end

  def self.warm
    warm_process
  end

  def self.warm_call(function, *args, **kwargs)
    warm_process.call(function, *args, **kwargs)
  end

  def self.warm_script(text, variables = {}, **options)
    warm_process.script(text, variables, **options)
  end

  def self.warm_alive?
    @warm_process ? @warm_process.alive? : false
  end

  def self.warm_shutdown!
    @warm_process&.shutdown!
    nil
  end

  def self.warm_restart!
    warm_process.restart!
  end
end
