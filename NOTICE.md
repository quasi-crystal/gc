# Notice

Gangue is licensed under the MIT license, see [LICENSE](LICENSE), except for the parts described here.

## Crystal

Parts of these files come from the standard library of the Crystal programming language, version 1.22.3 (<https://github.com/crystal-lang/crystal>):

| file | comes from |
|---|---|
| `src/gc.cr` | `src/gc.cr` |
| `src/gc/runtime.cr` | `src/gc/boehm.cr` |

> Crystal Programming Language
>
> Copyright 2012-2026 Manas Technology Solutions.
>
> This product includes software developed at Manas Technology Solutions (<https://manas.tech/>).
>
> Apache License v2.0 with Swift exception applies to all works unless specified otherwise.

The license is in [LICENSES/Apache-2.0-WITH-Swift-exception.txt](LICENSES/Apache-2.0-WITH-Swift-exception.txt).

Both files were changed for Gangue:

- `src/gc.cr`: loads Gangue instead of the Boehm GC, adds entry points for uninitialized and zeroed memory, aborts instead of raising for sizes that are too big, leaves out the placeholders of methods that `src/gc/runtime.cr` defines, and shortens the documentation.
- `src/gc/runtime.cr`: keeps the interface and a few short methods. The calls to libgc were replaced by Gangue's collector.
