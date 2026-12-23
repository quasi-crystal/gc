# ProfStats counters: explicit-free reset, cumulative OS commits across huge
# slot discard/recommit cycles, zero reclaimed fields, and auxiliary markers.

IMMIX = {{ GC.has_constant?(:Immix) }}

def check(label : String, ok : Bool) : Bool
  puts "#{label}: #{ok ? "ok" : "wrong"}"
  ok
end

if ARGV[0]? == "markers"
  GC.collect
  markers = GC.prof_stats.markers_m1
  puts markers
  Process.exit(markers == 2 ? 0 : 1)
end

all_ok = true
reset_ok = true
reclaimed_ok = true
fresh_ok = true
nondecreasing_ok = true
{% if GC.has_constant?(:Immix) %}
  pointer = GC.malloc(16_384) # LOS free takes the locked, immediately accounted path
  GC.free(pointer)
  before_collect = GC.prof_stats.expl_freed_bytes_since_gc
  GC.collect
  after_collect = GC.prof_stats
  reset_ok = before_collect != 0 && after_collect.expl_freed_bytes_since_gc == 0
  reclaimed_ok = after_collect.bytes_reclaimed_since_gc == 0 &&
                 after_collect.reclaimed_bytes_before_gc == 0

  previous = GC.prof_stats.obtained_from_os_bytes
  {72, 80}.each do |mib|
    huge = GC.malloc_atomic(mib.to_u64 << 20)
    allocated = GC.prof_stats.obtained_from_os_bytes
    fresh_ok &= allocated > previous
    GC.free(huge)
    GC.collect
    discarded = GC.prof_stats.obtained_from_os_bytes
    nondecreasing_ok &= discarded >= allocated && discarded >= previous
    previous = discarded
  end
{% end %}
all_ok &= check("explicit free reset", !IMMIX || reset_ok)
all_ok &= check("reclaimed fields zero", !IMMIX || reclaimed_ok)
all_ok &= check("fresh commits increase obtained", !IMMIX || fresh_ok)
all_ok &= check("obtained nondecreasing", !IMMIX || nondecreasing_ok)

markers_ok = true
{% if GC.has_constant?(:Immix) %}
  executable = Process.executable_path || raise "no executable path"
  process = Process.new(executable, ["markers"],
    env: {"GC_MARKERS" => "3", "GC_PARALLEL_MARK_MIN" => "0", "GC_STRESS" => "0"},
    output: Process::Redirect::Pipe, error: Process::Redirect::Pipe)
  error = process.error.gets_to_end
  output = process.output.gets_to_end
  status = process.wait
  markers_ok = status.success? && output == "2\n" && error.empty?
{% end %}
all_ok &= check("auxiliary markers", !IMMIX || markers_ok)
Process.exit(1) unless all_ok
