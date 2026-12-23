# Reject GC_SPACE_SIZE above the LOS page-index bound before aligning or
# reserving it. The child receives the variable in its initial environment.

IMMIX = {{ GC.has_constant?(:Immix) }}

if ARGV[0]? == "child"
  # The parent supplied GC_SPACE_SIZE in this process's initial environment,
  # before the runtime's first allocation and lazy GC initialization.
  GC.malloc(64)
  Process.exit(0)
end

def check(label : String, ok : Bool) : Bool
  puts "#{label}: #{ok ? "ok" : "wrong"}"
  ok
end

ok = true
{% if GC.has_constant?(:Immix) %}
  executable = Process.executable_path || raise "no executable path"
  process = Process.new(executable, ["child"],
    env: {"GC_SPACE_SIZE" => "17592186044416", "GC_STRESS" => "0"},
    output: Process::Redirect::Pipe, error: Process::Redirect::Pipe)
  error = process.error.gets_to_end
  output = process.output.gets_to_end
  status = process.wait
  ok = !status.success? && error.includes?("GC fatal: GC_SPACE_SIZE too large") && output.empty?
{% end %}
all_ok = check("space size bound", !IMMIX || ok)
Process.exit(1) unless all_ok
