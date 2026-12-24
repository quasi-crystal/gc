# `pthread_key_t` and its functions, which the stdlib only declares for some systems.
{% unless flag?(:netbsd) || flag?(:openbsd) %}
  lib LibGCImmix
    {% if flag?(:darwin) %}
      alias PthreadKey = LibC::ULong
    {% else %}
      alias PthreadKey = LibC::UInt
    {% end %}

    fun pthread_key_create(key : PthreadKey*, destructor : Void* ->) : LibC::Int
    fun pthread_setspecific(key : PthreadKey, value : Void*) : LibC::Int
    fun pthread_getspecific(key : PthreadKey) : Void*
  end
{% end %}

module GC::Immix
  {% if flag?(:netbsd) || flag?(:openbsd) %}
    alias PthreadKey = LibC::PthreadKeyT
    alias LibPthreadKey = LibC
  {% else %}
    alias PthreadKey = LibGCImmix::PthreadKey
    alias LibPthreadKey = LibGCImmix
  {% end %}
end
