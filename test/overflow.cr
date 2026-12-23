# Unrepresentable sizes must raise OOM instead of wrapping to zero-extent
# allocations. An unexpected child return is followed by the same request to
# check for aliasing. Boehm may print warnings before its final OOM line.

IMMIX = {{ GC.has_constant?(:Immix) }}

def unexpected_return(mode : String, pointer : Void*, size : UInt64) : NoReturn
  following = GC.malloc(size)
  Crystal::System.print_error "unexpected #{mode} return: null=#{pointer.null?} extent=#{LibGC.size(pointer)} alias=#{pointer == following}\n"
  Process.exit(9)
end

if mode = ARGV[0]?
  case mode
  when "malloc"
    unexpected_return(mode, GC.malloc(UInt64::MAX), UInt64::MAX)
  when "realloc"
    pointer = GC.malloc(64)
    unexpected_return(mode, GC.realloc(pointer, UInt64::MAX), UInt64::MAX)
  when "huge"
    unexpected_return(mode, GC.malloc(UInt64::MAX - 15), UInt64::MAX - 15)
  else
    Process.exit(8)
  end
end

def check(label : String, ok : Bool) : Bool
  puts "#{label}: #{ok ? "ok" : "wrong"}"
  ok
end

executable = Process.executable_path || raise "no executable path"
all_ok = true
{
  "malloc"  => UInt64::MAX,
  "realloc" => UInt64::MAX,
  "huge"    => UInt64::MAX - 15,
}.each do |mode, size|
  process = Process.new(executable, [mode], output: Process::Redirect::Pipe, error: Process::Redirect::Pipe)
  error = process.error.gets_to_end
  output = process.output.gets_to_end
  status = process.wait
  expected = "Out of memory: failed to allocate #{size} bytes\n"
  all_ok &= check("#{mode} oom", status.exit_code? == 1 && error.ends_with?(expected) && output.empty?)
end
Process.exit(1) unless all_ok
