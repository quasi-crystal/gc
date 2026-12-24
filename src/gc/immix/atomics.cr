module GC::Immix
  # Wrappers over the atomic primitives operating on a raw address
  # (`pointerof(@@var)`, side-table memory).
  #
  # Class variables must not have non-literal initializers: they initialize
  # lazily via `__crystal_once`, which may allocate and re-enter the
  # allocator (deadlock). Use a literal or `@@var = uninitialized T`.
  #
  # These helpers are also the single place to adapt for a standard library
  # without `Atomic::Ops`.
  module Atomics
    @[AlwaysInline]
    def self.add(ptr : T*, value : T) : T forall T
      ::Atomic::Ops.atomicrmw(:add, ptr, value, :monotonic, false)
    end

    @[AlwaysInline]
    def self.sub(ptr : T*, value : T) : T forall T
      ::Atomic::Ops.atomicrmw(:sub, ptr, value, :monotonic, false)
    end

    # Atomic subtraction with release ordering. Returns the previous value.
    @[AlwaysInline]
    def self.sub_release(ptr : T*, value : T) : T forall T
      ::Atomic::Ops.atomicrmw(:sub, ptr, value, :release, false)
    end

    # Atomic OR without ordering constraints. Returns the previous value.
    @[AlwaysInline]
    def self.or(ptr : T*, value : T) : T forall T
      ::Atomic::Ops.atomicrmw(:or, ptr, value, :monotonic, false)
    end

    # Returns the previous value.
    @[AlwaysInline]
    def self.exchange(ptr : T*, value : T) : T forall T
      ::Atomic::Ops.atomicrmw(:xchg, ptr, value, :sequentially_consistent, false)
    end

    # Load without ordering constraints (but free of tearing).
    @[AlwaysInline]
    def self.load_relaxed(ptr : T*) : T forall T
      ::Atomic::Ops.load(ptr, :monotonic, true)
    end

    @[AlwaysInline]
    def self.store_relaxed(ptr : T*, value : T) : Nil forall T
      ::Atomic::Ops.store(ptr, value, :monotonic, true)
    end

    @[AlwaysInline]
    def self.store_release(ptr : T*, value : T) : Nil forall T
      ::Atomic::Ops.store(ptr, value, :release, true)
    end

    @[AlwaysInline]
    def self.load(ptr : T*) : T forall T
      ::Atomic::Ops.load(ptr, :sequentially_consistent, true)
    end

    @[AlwaysInline]
    def self.store(ptr : T*, value : T) : Nil forall T
      ::Atomic::Ops.store(ptr, value, :sequentially_consistent, true)
    end

    @[AlwaysInline]
    def self.cas(ptr : T*, expected : T, value : T) : Bool forall T
      ::Atomic::Ops.cmpxchg(ptr, expected, value, :sequentially_consistent, :sequentially_consistent)[1]
    end

    @[AlwaysInline]
    def self.fence : Nil
      ::Atomic::Ops.fence(:sequentially_consistent, false)
    end

    # Compiler-only barrier: orders memory accesses against signal handlers
    # running on the same thread.
    @[AlwaysInline]
    def self.signal_fence : Nil
      ::Atomic::Ops.fence(:sequentially_consistent, true)
    end
  end
end
