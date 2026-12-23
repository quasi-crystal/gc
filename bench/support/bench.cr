# Shared helpers for benchmarks. The checksum goes to stdout (compared
# between GCs by bench/run.sh); GC statistics go to stderr as a single `gc:`
# line parsed by bench/run.sh.
module Bench
  def self.arg(default : Int32) : Int32
    ARGV.first?.try(&.to_i) || default
  end

  def self.report(checksum) : Nil
    puts checksum
    stats = GC.prof_stats
    STDERR.puts "gc: collections=#{stats.gc_no} heap=#{stats.heap_size} total=#{GC.stats.total_bytes}"
  end
end
