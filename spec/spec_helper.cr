require "spec"

# Unit specs run on the regular stdlib (Boehm GC) and load only the
# stdlib-agnostic core, never the `GC` API replacement in `src/gc.cr`.
require "../src/gc/immix"
