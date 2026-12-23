# Compiles only when this repository's GC replaced the stdlib's.
{% raise "GC override is not active: the stdlib gc.cr was loaded" unless GC.has_constant?(:Immix) %}
# `LibGC` may exist as a compatibility module (see `runtime.cr`), but not as
# the stdlib's libgc bindings
{% raise "libgc bindings were loaded" if @top_level.has_constant?(:LibGC) && !LibGC.module? %}
puts "override ok"
