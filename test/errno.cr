# Stopping a thread doesn't change its `errno`: it may be about to look at the
# error of a system call.

{% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
  puts "errno kept: true"
{% else %}
  finished = Atomic(Bool).new(false)
  changed = 0
  observer = Fiber::ExecutionContext::Isolated.new("observer") do
    until finished.get
      Errno.value = Errno::EAGAIN
      100.times { Intrinsics.pause }
      changed += 1 unless Errno.value == Errno::EAGAIN
    end
  end
  300.times { GC.collect }
  finished.set(true)
  observer.wait
  STDERR.puts "changed #{changed} times" if changed > 0
  puts "errno kept: #{changed == 0}"
{% end %}
