# Drogen Allocator Interface and Pool/Slab Allocators Specification v0.1

| Field | Value |
| --- | --- |
| Status | **Partially implemented (#171, stage 1); the rest of this document is planned** |
| Version | 0.1 |
| License | `AGPL-3.0-or-later` |
| Provenance | Cleanroom, original work. No third-party source, table, or runtime code. |
| Issue | #171 (Add allocator interface (alloc, realloc, free) plus pool and slab allocators) |
| Implementation state | Stage 1 is implemented: the allocator descriptor, the four entry points, the fixed-size pool, the slab allocator, and the general-purpose allocator exist as runtime helpers in `include/drogen_rt.h` and as the surface module `stdlib/alloc.drg`, pinned by `tests/stdlib-alloc-tests.lisp` and the two conformance harnesses `tests/conformance/run_stdlib_alloc_wasm.mjs` and `tests/conformance/run_stdlib_alloc_c99.c`. The compiler surface forms, their lowering, the backend emitters, the constant alignment diagnostic, the slab fallback to the general-purpose allocator, and the fixture set of section 7 are still planned. |
| Depends on | [SPEC.md](SPEC.md), [ABI.md](ABI.md), [CORE_IR.md](CORE_IR.md), [CAPABILITIES.md](CAPABILITIES.md), [OWNERSHIP.md](OWNERSHIP.md), [DIAGNOSTICS.md](DIAGNOSTICS.md), [CLEANROOM.md](CLEANROOM.md) |

> **Status: stage 1 of #171 is implemented; the rest of this document is still a target.**
>
> `stdlib/alloc.drg` and the runtime helpers of `include/drogen_rt.h` now provide the
> descriptor, the four entry points, and the pool, slab, and general-purpose allocators of
> sections 2 and 3, so a program can reach them through the module and the C99 helpers the
> table of section 2.2 names. Every form, record layout, and trap message named below that
> is not covered by those two files is still a target an implementation MUST satisfy: the
> compiler still rejects `(alloc ...)`, `(realloc ...)`, `(free ...)`, and
> `(alloc-usable ...)` as surface forms with `DRG-E4001`, the two backends do not emit a
> call of them, the checker does not reject a constant bad alignment with `DRG-E4002`, the
> slab allocator does not yet delegate a request past its ceiling to the general-purpose
> allocator, and the fixtures of section 7 do not exist. The bump arena of
> `include/drogen_rt.h` keeps every invariant it has today and is reachable as strategy 0.

## Status at a glance

| Section | Status | Implementation on `main` |
| --- | --- | --- |
| 1. Motivation and the bump arena | Planned (#171) | Bump arena, issue #66 and #107, unchanged; reachable as strategy 0 |
| 2. Allocator interface | Stage 1 (#171) | Runtime helpers and `stdlib/alloc.drg`; no compiler surface form yet |
| 3. Pool, slab, and general-purpose allocators | Stage 1 (#171) | Pool, slab, and general-purpose allocator in the runtime and the module; slab fallback still planned |
| 4. Capability and safety rules | Planned (#171) | None |
| 5. Diagnostic and trap contracts | Planned (#171) | None |
| 6. Determinism and layout invariants | Planned (#171) | Partial: the bump arena invariants of [ABI.md](ABI.md) section 3.3 hold today |
| 7. Verification and conformance plan | Planned (#171) | Plan only; no fixtures yet |

The key words MUST, MUST NOT, SHOULD, and MAY are normative and carry the meaning given in
[CORE_IR.md](CORE_IR.md). The rule of [ABI.md](ABI.md) section 0.3 applies: no sentence of
this document MAY be read as a claim that a feature exists.

## 1. Motivation and the Bump Arena (Planned, #171)

### 1.1 What exists today

The implemented allocator on `main` is the deterministic bump arena of issue #66 and issue
#107. It lives entirely inside linear memory, it never touches the host heap, and it reports
exhaustion through a deterministic trap. Its whole state is one file scope pointer:

| Element | Location today | Behaviour today |
| --- | --- | --- |
| `drg_heap_base`, `DRG_HEAP_BASE` | `include/drogen_rt.h` | `8`, raised by a module's start-up helper above its static data region so an allocation can never overwrite a literal |
| `drg_heap_ptr` | `include/drogen_rt.h` | the shared bump pointer of `alloc-bytes`, `arena-mark`, and `arena-reset` |
| `drg_arena_alloc_bytes(size)` | `include/drogen_rt.h` | aligns up to 8, grows the memory through `drg_mem_grow` for exactly the pages it needs, and traps with `alloc-bytes: out of memory` |
| `drg_arena_mark()`, `drg_arena_reset(mark)` | `include/drogen_rt.h` | take and restore a suffix of the region; a mark outside `[drg_heap_base, drg_heap_ptr]` traps with `arena-reset: mark out of range` |
| `drg_arena`, `DRG_ARENA_ALIGNMENT` | `include/drogen_rt.h` | a caller owned buffer descriptor with the fields `buf`, `cap`, and `off`, and one fixed alignment of `8u` |
| `drg_arena_alloc(arena, size)` | `include/drogen_rt.h` | bump allocation inside a caller owned buffer, trapping with `arena: out of memory` when the request does not fit and with `arena: null arena` for a null descriptor |

The region map that fixes where the heap starts is [ABI.md](ABI.md) section 3.3, and the
runtime helper table that lists these functions is [ABI.md](ABI.md) section 6.2. Both stay
exactly as written when this specification lands.

### 1.2 What the bump arena cannot do

The bump arena has three properties that are deliberate and that stay unchanged. Each one is
also a limit that the programs of a library such as a tree, a hash table, or a JSON document
reach quickly:

1. **No individual release.** `arena-reset` returns a whole suffix of the region. It cannot
   release one block in the middle of the region, so a program that allocates nodes and frees
   them in an order other than exact reverse order leaks until the whole suffix is dropped.
2. **No reuse of a freed block.** A block that was released is reachable again only after
   every allocation made after it has also been released. A long-running loop that allocates
   and releases one block per iteration grows the heap on every iteration.
3. **One fixed alignment of eight bytes and no size classes.** A request of 24 bytes and a
   request of 25 bytes both consume their exact rounded size, so a program that allocates
   many small objects of one uniform size pays the padding and the header cost of the
   general rule instead of the cost of a stride.

None of these limits make the bump arena wrong. They make it insufficient as the only
allocator of a language whose standard library has to build variable size data structures.

### 1.3 Goals

The allocator interface of section 2 and the three allocators of section 3 add a small,
deterministic, individually releasing allocation facility over the same linear memory. The
goals are:

1. **One interface, three policies.** A program talks to one descriptor type and four entry
   points. The policy behind it is a deterministic choice at construction time, never a
   host heuristic and never a compile time guess.
2. **Deterministic failure.** Every allocation either returns a usable address or traps. No
   entry point returns a null pointer, no entry point silently drops a request, and no
   failure depends on the host's memory pressure or on fragmentation of the host heap.
3. **Deterministic address order.** The same allocation and release trace produces the same
   addresses, byte for byte, on the WebAssembly and C99 backends. Nothing consults a host
   pointer value, a host timestamp, a hash iteration order, or `malloc`.
4. **Additive.** A program that uses no allocator other than the existing bump arena
   compiles to exactly the bytes it compiles to before this specification lands (section 6.4).

### 1.4 Non-goals

This document does not specify a garbage collector, a reference count, or a finalizer. It
does not specify a host heap bridge: no entry point calls `malloc`, `free`, or `realloc` of
the host C library, even on the C99 backend, where those functions exist. It does not specify
concurrent or shared allocators; the concurrency specification owns that, and this design
assumes a single running task per allocator instance. It does not specify shrinking a region
back to the host, because linear memory never shrinks on either backend.

## 2. The Allocator Interface (Planned, #171)

### 2.1 The allocator descriptor

An allocator is a record in linear memory, sixteen bytes long, addressed by the `i32` byte
offset of its first field. The layout follows the aggregate rules of [ABI.md](ABI.md) section
4.1, every field is a four byte `i32` word, and the record is eight byte aligned:

| Offset | Field | Meaning |
| --- | --- | --- |
| `0` | `strategy` | the policy tag: `0` bump arena, `1` fixed-size pool, `2` slab, `3` general-purpose |
| `4` | `base` | the byte offset of the first byte the allocator may hand out |
| `8` | `size` | the byte length of the region the allocator manages, starting at `base` |
| `12` | `state` | the byte offset of the per-strategy state record of section 3, or `0` when the strategy needs none |

A descriptor is created by one of the four constructors of section 3.5. A descriptor is a
plain record written by `mem-store-i32`; there is no hidden registration, no global list of
allocators, and no destructor. A program that copies the four words somewhere else and
passes the copy to the entry points gets the same behaviour only for a strategy whose state
is fully inside the pointed-to state record; the runtimes of section 3 are written so that
this is true for every strategy, and no entry point keeps mutable state in a module global.

The interface is a record plus four entry points rather than a table of function values.
Drogen v0.1 has no function value that a module may store in linear memory and call, and
this specification does not add one. Instead, the entry points dispatch on `strategy` with an
exhaustive `match`, which the checker already proves total through `DRG-E3005`, and a
strategy tag outside `0..3` traps with `alloc: unknown strategy`. A future specification that
adds callable values MAY replace the tag dispatch with a table; the observable behaviour
MUST NOT change.

### 2.2 The four entry points

The Drogen surface API is the planned module `stdlib/alloc.drg`, the same layer as
`stdlib/bitset.drg`, `stdlib/heap.drg`, and `stdlib/hash.drg`. It declares:

```
(def-fn alloc ((a i32) (size i32) (align i32)) -> i32 ! (alloc))
(def-fn realloc ((a i32) (p i32) (size i32) (align i32)) -> i32 ! (alloc))
(def-fn free ((a i32) (p i32)) -> unit ! (alloc))
(def-fn alloc-usable ((a i32) (p i32)) -> i32 ! (alloc))
```

`a` is the byte offset of a descriptor, `p` is a byte offset returned by a previous `alloc`
or `realloc` of the same allocator, `size` is the requested byte count, and `align` is the
requested alignment. `a`, `p`, and the return value are `i32` addresses, the v0.1 pointer
carrier of [ABI.md](ABI.md) section 3, so they cross a function boundary as an ordinary
scalar. The planned typed spelling of issue #169 is `(alloc (* a) (size i32) (align i32)) ->
(mut-ptr T)`, which changes no byte of the emitted code (section 4.5).

The C99 runtime declares the same four operations in `include/drogen_rt.h`, following the
naming and the `static inline` conventions of [ABI.md](ABI.md) section 6.2:

| Core IR | C99 helper |
| --- | --- |
| `alloc` | `DRG_MAYBE_UNUSED static inline int32_t drg_alloc_alloc(drg_allocator *a, int32_t size, int32_t align)` |
| `realloc` | `DRG_MAYBE_UNUSED static inline int32_t drg_alloc_realloc(drg_allocator *a, int32_t p, int32_t size, int32_t align)` |
| `free` | `DRG_MAYBE_UNUSED static inline void drg_alloc_free(drg_allocator *a, int32_t p)` |
| `alloc-usable` | `DRG_MAYBE_UNUSED static inline int32_t drg_alloc_usable(drg_allocator *a, int32_t p)` |

`typedef struct drg_allocator { int32_t strategy; int32_t base; int32_t size; int32_t state; } drg_allocator;`
is the C99 spelling of the record of section 2.1. On the WebAssembly backend the same words
are read and written with the existing `mem-load-i32` and `mem-store-i32` primitives, so no
new opcode and no new instruction of Core IR is required.

### 2.3 Semantics of each entry point

`(alloc a size align)` returns the byte offset of a contiguous range of at least `size`
bytes, aligned up to `align` bytes, and owned by the caller until the caller passes it to
`free` or `realloc`. The returned address is inside `[base, base + size)` of the descriptor
and is never the null sentinel `0` of [ABI.md](ABI.md) section 3.2.

`(realloc a p size align)` returns a range of at least `size` bytes, aligned up to `align`
bytes, that preserves the first `min(usable(p), size)` bytes of `p` and then releases `p`.
The returned address MAY differ from `p`, and a program MUST use the returned address. When
the new size fits in the block of `p` and the new alignment is already satisfied by `p`, the
implementation SHOULD return `p` itself, and section 6.3 fixes the rule that makes that
choice deterministic rather than a heuristic.

`(free a p)` releases the range `p`, which the caller obtained from this same allocator and
has not released yet. `(free a 0)` is a no-op: the null sentinel frees nothing and traps
nothing, so a program that initializes its pointers to `0` and frees a list of them is well
defined.

`(alloc-usable a p)` reports the byte length of the block that holds `p`, which is at least
the `size` the block was requested with and MAY be larger, because a pool block has the
stride size and a slab block has its class size. `p` MUST be a live address of this
allocator; anything else traps.

### 2.4 Alignment rules

The alignment argument is a power of two between `1` and `8`, which is
`MAX_ALIGN = 8`, the largest alignment the layout algorithm of [ABI.md](ABI.md) sections 3.3
and 4 produces, and the alignment of `DRG_ARENA_ALIGNMENT`. The rules are:

- A power of two `align` in `1..8` requests that the returned address is a multiple of
  `align`. The implementation MAY return a strictly more aligned address: a pool block of
  stride 32 satisfies a request for `align` 1, 2, 4, and 8 alike.
- `align` equal to `0` has the meaning of `align` equal to `1`, the alignment of a byte, and
  is accepted rather than trapped. This matches the "zero means the natural minimum" reading
  of every other byte count in Core IR.
- `align` that is not a power of two, or `align` greater than `8`, is a deterministic trap
  with `alloc: bad alignment`. When the offending `align` is a compile time constant, the
  checker MUST reject the program before code generation with `DRG-E4002`
  (`linear-memory-error`) instead, naming the argument and the span.
- The returned address MUST be aligned before any byte of the range is exposed to the
  program, so a caller may rely on the alignment immediately, without a second check.
- Padding that the alignment rule adds is part of the allocated block. It is a byte range the
  program owns and MAY write. Padding bytes that a struct or array leaves inside its own
  layout are still zero-filled by the aggregate rules of [ABI.md](ABI.md) section 8, ABI-6;
  this specification does not weaken that rule.

### 2.5 Zero size

`(alloc a 0 align)` MUST succeed and MUST return a distinct, aligned address that is not the
address of any other live allocation of the same allocator. The bump arena already has this
rule: `drg_arena_alloc` raises a size of `0` to `1` before it bumps
(`include/drogen_rt.h`). Every allocator of section 3 applies the same rule, so a zero byte
request consumes one byte, or one pool block, and returns an address that can be freed
exactly once like any other.

`(realloc a p 0 align)` releases `p` and returns `0`. The program MUST NOT use `p` after that
call, and it MUST NOT free `p` again.

### 2.6 Deterministic failure

Every entry point either returns a usable address or traps. No entry point returns a null
pointer, a negative sentinel, or a partially initialized block. The rule follows the bump
arena of [ABI.md](ABI.md) section 3.3, where an allocation that does not fit traps with
`arena: out of memory`. The reasons are:

- Drogen v0.1 has no error channel on an `i32` carrier, and every `(opt (ptr T))` of
  [ABI.md](ABI.md) section 5.1 would have to be revised to carry one.
- A silent null return is the failure mode that produces a crash at a later, unrelated
  address. A trap names itself at the failure point on both backends.
- A trap is countable and greppable: section 5 fixes one message per failure kind, so a
  negative fixture can assert the exact text.

An OOM trap is deliberately not recoverable inside the same task. A program that wants to
handle exhaustion checks its own byte budget against `size` of the descriptor before it asks
for more, which is a check it can write in plain `i32` arithmetic.

### 2.7 Who owns the region

An allocator manages a region the caller already owns. The region is either a caller owned
buffer, as `drg_arena` is today, or a suffix obtained from the bump arena with a mark. The
allocator never grows the region: it never calls `mem-grow`, `drg_mem_grow`, or
`drg_arena_alloc_bytes`. A program that wants a growable region takes a mark, constructs an
allocator over the suffix, and builds a second, larger allocator over a larger suffix when it
needs one. This keeps the page count of a program a function of its explicit growth calls and
of nothing else, which is the property [ABI.md](ABI.md) section 1 requires.

## 3. The Three Allocators (Planned, #171)

Each allocator is a strategy of the interface of section 2. All three work on the same flat
linear memory as the memory primitives of [ABI.md](ABI.md) section 3, all three are written
with `mem-load-i32` and `mem-store-i32` only, and all three keep their whole mutable state
inside the region they were constructed over. None of them allocates from the bump arena
after construction.

### 3.1 Fixed-size pool

The pool hands out blocks of one fixed stride. It is the allocator for a program that knows
its object size and allocates many of them, such as the node of a list, the entry of a hash
table, or the frame of a work queue.

**Construction.** `(pool-new base block-size capacity)` takes a region at `base` long enough
for a header of 32 bytes plus `capacity` blocks of the stride
`align-up(max(block-size, 8), 8)`. The minimum of eight bytes is the size of one block
header, and it guarantees that a block can hold its own free-list link and its own ownership
word. The constructor writes the state record at offset `0` of the region, which is 32 bytes
long and holds eight `i32` words:

| State offset | Field | Meaning |
| --- | --- | --- |
| `0` | `block_size` | the block size the caller requested |
| `4` | `stride` | the aligned stride, `align-up(max(block_size, 8), 8)` |
| `8` | `capacity` | the number of blocks in the region |
| `12` | `free_head` | the byte offset of the first free block, or `0` when the pool is exhausted |
| `16` | `live` | the number of blocks currently handed out |
| `20` | `region_end` | the first byte past the block array, used to validate a `free` |
| `24` | `reserved` | zero, written explicitly so the record has no undefined word |
| `28` | `reserved` | zero |

The block array starts at `base + 32`. Block `i` lives at `base + 32 + i * stride`.

**Block header.** Each block starts with two `i32` words that the allocator writes and the
caller MUST NOT touch:

| Block offset | Field | Meaning |
| --- | --- | --- |
| `0` | `next` | the byte offset of the next free block while the block is free, or `0` |
| `4` | `live` | `1` while the block is handed out, `0` while the block is free |

The payload of a live block starts at `base + 32 + i * stride + 8`, so a pool allocation
costs eight bytes of header and returns `stride - 8` usable bytes.

**Freelist.** The freelist is intrusive: the `next` word of the first eight bytes of a free
block is the link. The constructor threads the whole array once, in increasing index order,
so that `free_head` is block `0` and every block links to the block of the next higher
index. That rule is normative, because it makes the order in which a fresh pool hands out
its blocks a simple function of the construction and the allocation count: the first `alloc`
returns block `0` whose `next` is block `1`, the second returns block `1`, and so on, while
the head of the chain is always the block that was freed most recently.

| Operation | Cost | Rule |
| --- | --- | --- |
| `alloc` | O(1) | take `free_head`; read `next`; write `live` 1; set `free_head` to `next`; `live` plus one; return the payload offset |
| `free` | O(1) | read `live`; reject when it is `0`; write `next` = `free_head`; write `live` `0`; `free_head` = the block offset; `live` minus one |
| `realloc` | O(1) or a copy | section 3.4 |

**Exhaustion.** When `free_head` is `0`, `alloc` traps with `pool: out of memory`. The trap
is a property of the construction and the trace, not of the host, so a program that makes
`capacity + 1` allocations of one pool traps on the same call on both backends.

**Validation.** A `free` of an address that is not inside the block array, that is not
`base + 32 + i * stride + 8` for some index `i`, or whose block holds `live` equal to `0`,
traps with `pool: invalid free` or, for the repeated case, `alloc: double free` (section 5.1).
Because the `live` word is a property of the block, the detection is O(1) and needs no walk
of the freelist.

### 3.2 Slab / segregated freelist

The slab allocator serves any size up to a documented ceiling by rounding the request up to a
size class. It is the allocator for a program whose object sizes vary over a small set, such
as the variants of an AST node or the fields of a record.

**Size classes.** The classes are the eight powers of two `16`, `32`, `64`, `128`, `256`,
`512`, `1024`, and `2048`, and the ceiling is `2048`. The class of a request of `size` bytes
is the smallest class that is at least `size + 8`, because every slab object carries an eight
byte header. A request whose rounded width passes `2048` is served by a fallback: the slab
allocator delegates to the general-purpose allocator of section 3.3 over the same region and
marks the returned block so that `free` routes it back. The class table is fixed by this
document; it is not configurable at run time, so no program can produce a layout that
depends on a configuration.

**Layout.** A slab is one contiguous run of the region that holds objects of one class. Its
first 32 bytes are a slab header:

| Slab header offset | Field | Meaning |
| --- | --- | --- |
| `0` | `class_index` | the index `0..7` of the class this slab serves |
| `4` | `slab_size` | the byte length of the slab, header included |
| `8` | `free_head` | the byte offset of the first free object of this slab, or `0` |
| `12` | `live` | the number of objects of this slab currently handed out |
| `16` | `prev_slab` | the byte offset of the previous slab of the same class, or `0` |
| `20` | `next_slab` | the byte offset of the next slab of the same class, or `0` |
| `24` | `object_count` | the number of objects the slab holds |
| `28` | `reserved` | zero, written explicitly so the header has no undefined word |

Objects follow the header at `slab + 32 + j * class_size` and each starts with the same two
word object header as a pool block: `next` while free and `live`, `1` while handed out and
`0` while free. The payload is the eight bytes after it, so the usable size of a class is
`class_size - 8`.

**Freelist.** Each class has one intrusive freelist, threaded through the free objects of its
slabs and headed by a per-class head word. A `free` pushes its object at the head of its own
class, so a slab allocator reuses the most recently released object of a class first, the
same LIFO order the pool uses; a `alloc` of a class pops the head of that class.

Two 32 byte records hold the whole mutable state. The first is the slab state record at
offset `0` of the region, and the second is the per-class head table at offset `32`:

| State offset | Field | Meaning |
| --- | --- | --- |
| `0` | `region_base` | the first byte after the two state records |
| `4` | `region_end` | the first byte past the region |
| `8` | `carve` | the next byte the allocator may carve a slab at |
| `12` | `slab_count` | the number of slabs carved so far |
| `16` | `general` | the byte offset of the general-purpose descriptor of section 3.3, `0` until first use |
| `20` | `fallback_count` | the number of blocks served by the general-purpose fallback |
| `24` | `reserved` | zero |
| `28` | `reserved` | zero |
| `32 + 4 * c` | `class_head[c]` | the byte offset of the first slab of class `c` in the slab chain of that class, or `0` |
| `32 + 4 * c + 4` | `class_free[c]` | the byte offset of the first free object of class `c`, or `0` |

The per-class head table therefore covers the eight classes `0..7` with a slab-chain word and
a free-object word each, and the two words of one class sit next to each other so that a
fixture can compare the table word for word.

**Splitting and coalescing rules.** The slab allocator does not split a slab and does not
merge two slabs. Its rules are the fixed ones the issue names as one of the two allowed
choices:

- Objects inside a slab are never split or coalesced. An object belongs to exactly one class
  for its whole life.
- A slab is carved whole from the region at `carve` when a class has neither a free object
  nor a slab with room. Its size is the smallest multiple of the class size that holds at
  least eight objects plus the 32 byte header, and it is carved only when the whole slab
  fits before `region_end`. A carve that does not fit traps with `slab: out of memory`.
- A slab whose `live` count reaches `0` is reclaimed only when it is the most recent slab of
  its class and its end equals `carve`; the allocator then moves `carve` back to the start of
  that slab and unlinks it from the class chain. A slab that is not at the carve point stays
  in service with a full freelist, so its objects are reusable but its bytes are not returned
  to the region until the whole slab becomes the carve point again. This is deterministic,
  and it is why a slab allocator cannot fragment the region into pieces it can never hand out
  again.
- A slab is never freed while any object of it is live.

**Reclamation order.** Because reclamation is only ever the whole-slab rule above, the order
in which a program frees objects affects the addresses it later receives, and that order is
fully determined by the free trace. No host allocator, no garbage collection, and no timing
takes part.

### 3.3 General-purpose deterministic allocator

The general-purpose allocator serves any size in the region. It is the fallback of the slab
allocator and the direct choice for a program whose block sizes are not known in advance.

**Boundary tags.** Every block has a four byte header and a four byte footer, both holding
the block size with the low bit set while the block is handed out and clear while it is free:

| Part | Size | Contents |
| --- | --- | --- |
| header | 4 | `size` with the low bit set while live, `size` alone while free |
| payload | `size - 8` | the bytes the caller asked for |
| footer | 4 | a copy of the header word |

The size in the header is the whole block, header and footer included, and it is always a
multiple of eight, so the low three bits of the word are free for flags. The low bit is the
live flag. The payload starts eight bytes after the block start and is eight byte aligned
when the region is, which satisfies every `align` of `1..8` at once.

**Segregated free lists.** Free blocks live on one of nine address-ordered free lists,
indexed by a size bin: bin `0` for blocks up to 32 bytes, bin `1` for blocks up to 64, and so
on through bin `8` for blocks above the largest fixed bin. Each bin head is a word of the
state record. The links are intrusive: the first two `i32` words of a free block hold the
previous and the next address of its bin, which is why the smallest block is eight bytes and
why a bin never holds a block whose payload is shorter than its two links.

**Placement rule.** An allocation of `n` bytes with alignment `a` rounds the request up to
`align-up(max(n + 8, 16), 8)`, then searches the bin that holds the rounded size and the bins
above it in increasing order, and inside a bin takes the first block whose start address is
no lower than the search position. The search position is the start of the block that served
the previous request of the same rounded size, which is the classical next-fit cursor and a
word of the state record, so it is part of the deterministic state and is reset when the
allocator is constructed. A search that reaches the end of every bin runs the sweep once
more from the start of the lowest bin that holds a block big enough, so an allocation never
fails while a fitting block exists.

**Splitting.** A block whose size exceeds the rounded request by at least the smallest block,
which is 16 bytes of header, footer, and links, is split into an allocated head of the
requested size and a free tail whose size is the remainder. The tail is inserted into its bin
in address order.

**Coalescing.** A block is coalesced at `free` time, immediately and eagerly, with the free
block before it, with the free block after it, or with both, using the footer of the block
before and the header of the block after. The result is inserted into its bin in address
order. Eager coalescing is normative: lazy coalescing would make the block layout depend on a
later allocation, which the layout invariants of section 6 MUST NOT allow.

**Boundary guards.** The first and the last sixteen bytes of the region are never handed out:
the allocator writes a block header and footer pattern at each end of the region, marked
live, so the coalescing step of the first and the last block never reads outside
`[base, base + size)`. This keeps every read inside the region, which is the out of bounds
rule of [ABI.md](ABI.md) section 3.4.

**State record.** The general-purpose state record is 64 bytes at offset `0` of its region
and holds `region_base` at `0`, `region_end` at `4`, `cursor` at `8`, `bin_count` at `12`,
the nine bin heads at `16` through `48`, and `free_bytes` at `52`, with the remaining words
reserved and explicitly zero.

### 3.4 `realloc` for each strategy

The three strategies share one `realloc` contract and differ only in the copy rule:

| Strategy | In place? | Rule |
| --- | --- | --- |
| Pool | no | when the new size fits in `stride - 8`, return `p` unchanged; otherwise trap with `pool: out of memory`, because a pool has one size by construction |
| Slab | sometimes | when the new size maps to the same class, return `p`; otherwise allocate in the new class, copy `min(old_usable, new_size)` bytes, free the old object |
| General-purpose | sometimes | when the block holds the new size with no splittable remainder, return `p`; when it holds the new size with a splittable remainder, return the same `p` after splitting the remainder free; otherwise allocate, copy `min(old_usable, new_size)` bytes, and free the old block |

The copy is a byte loop that writes the destination through `mem-store-i32` for the whole
words and through the byte path of [ABI.md](ABI.md) section 2 for a partial word, in the same
way the emitters already handle a partial word. No `memcpy` of the host and no unaligned host
access is used, so the copy is bit-exact on both backends. When the copy cannot be performed
because there is no room for the new block, the trap of section 5.1 is raised before any
byte of `p` is released, so a failed `realloc` leaves the old block live and unchanged.

### 3.5 Constructors

| Constructor | Strategy tag | State record | Region |
| --- | --- | --- | --- |
| `(arena-allocator a)` | `0` | none, `state` is `0` | the arena fields already in the descriptor |
| `(pool-new base block-size capacity)` | `1` | 32 bytes at `base` | `32 + capacity * stride` bytes at `base` |
| `(slab-new base size)` | `2` | 64 bytes at `base` | `size - 64` bytes after the two state records |
| `(general-new base size)` | `3` | 64 bytes at `base` | `size - 64` bytes after the state record |

The bump strategy of tag `0` is the existing arena of section 1.1: its `alloc` is
`drg_arena_alloc` and its `realloc` and `free` are the restricted forms of section 3.4, so a
program can hold an arena and a general-purpose allocator behind the same interface. The
arena strategy MUST trap with `arena: cannot free` on a `free` of a block that is not the most
recent one, because the bump arena of [ABI.md](ABI.md) section 3.3 releases only suffixes.

## 4. Capability and Safety Rules (Planned, #171)

### 4.1 The `alloc` capability

Every entry point of section 2 writes the linear memory, so every one of them requires the
`alloc` effect tag of [CAPABILITIES.md](CAPABILITIES.md) section 1, the same tag that
`alloc-bytes`, `arena-mark`, `arena-reset`, and the memory primitives already require. The
rules are the existing lattice rules and this document adds no tag:

- A `def-fn` that calls `alloc`, `realloc`, `free`, `alloc-usable`, or a constructor of
  section 3.5 MUST declare `alloc`; a function that does not is rejected with `DRG-E3004`
  (`undeclared-effect`), exactly as a function that calls `alloc-bytes` without `alloc` is
  rejected today by `test-checker-undeclared-alloc-effect` in `tests/checker-tests.lisp` and
  by the fixture `tests/conformance/fixtures/neg-pure-io.expected`.
- No entry point requires `io`, `fs`, `env`, `ffi`, or `panic`. A trap is not an effect tag:
  the trapping opcodes of [CAPABILITIES.md](CAPABILITIES.md) section 1 carry `panic`, and this
  specification MUST NOT require `panic` for a documented allocator trap, because then every
  allocation would carry two tags for one operation. If the implementation of #171 finds that
  a trap must be modelled as an effect, it MUST be recorded in
  [CAPABILITIES.md](CAPABILITIES.md) before use.
- A call that only reads the linear memory, such as `alloc-usable`, still declares `alloc`
  while its helper reads memory. A future read-only entry point MAY be exempted, and MUST be
  listed in [CAPABILITIES.md](CAPABILITIES.md) before it is exempted.

### 4.2 Interaction with `unsafe` ([CAPABILITIES.md](CAPABILITIES.md) section 8, #181)

Using the interface of section 2 is a checked operation and needs no `unsafe` tag:

- An `alloc`, a `realloc`, a `free`, and an `alloc-usable` call, and every constructor of
  section 3.5, is a call into a checked function. It is not one of the four operation kinds
  of [CAPABILITIES.md](CAPABILITIES.md) section 8.2, so no `(unsafe ...)` block is needed and
  none is added by this specification.
- A raw cast of the returned address, a bit punned read of a payload, an unchecked index into
  the region, or an inline intrinsic that reaches the target memory directly still needs
  `unsafe`, exactly as section 8.2 fixes, and a block that holds such an operation does not
  remove the `alloc` requirement of section 4.1.
- An `unsafe` block never widens what the runtime tolerates. A double free, an invalid free, a
  misaligned request, and an exhaustion are still deterministic traps inside a block, by the
  rule of [CAPABILITIES.md](CAPABILITIES.md) section 8.3 that a block never disables a runtime
  check.
- The auditability hook of [CAPABILITIES.md](CAPABILITIES.md) section 8.5 MUST NOT list an
  allocator entry point as an unsafe operation, because it is not one.

### 4.3 Interaction with ownership and borrowing ([OWNERSHIP.md](OWNERSHIP.md), #180)

The ownership rules of [OWNERSHIP.md](OWNERSHIP.md) apply to an allocation without a change
to that document:

- An allocation is a resource with exactly one owner. In the ownership surface the result of
  `alloc` is an owned value, so `(let [(p (own (buf i32)) (alloc a size align))] ...)` binds
  the single owner, moving `p` to a new binding kills the source binding, and a use of the
  source after the move is `DRG-E3003`, the code #180 names for every ownership conflict.
- The owner is disposed at the scope exit of its binding through the normative scope-exit
  disposal of [OWNERSHIP.md](OWNERSHIP.md) section 3.1, which for an allocation is the
  deferred release of section 4.4 below. The disposal requires `alloc`; a scope that disposes
  an allocation inside a function that does not declare `alloc` is `DRG-E3004`.
- A borrow of an allocated value is subject to the XOR rule and the escape rule of
  [OWNERSHIP.md](OWNERSHIP.md) sections 3.2 and 3.3. No borrow of an allocation MAY outlive
  the `free` of its owner, and a `free` while a borrow is live is rejected the same way a move
  while borrowed is rejected. The escape rule already forbids storing a borrow in a heap or
  arena allocation that outlives the owner, which is the case this rule names.
- A move of the owning binding transfers the obligation to free. It does not free anything,
  and it does not duplicate the owner.

Until #180 lands, no form of this section is accepted: the ownership constructors are
`DRG-E4001`, and the allocator entry points are `DRG-E4001` as well while
`stdlib/alloc.drg` does not exist.

### 4.4 Interaction with `(defer expr)` ([OWNERSHIP.md](OWNERSHIP.md) section 4.4, #179)

The idiomatic release is a deferred free, registered in the same scope that obtained the
allocation:

```
(let [(p i32 (alloc a size align))]
  (defer (free a p))
  (use-buffer p))
```

The rules are the ones [OWNERSHIP.md](OWNERSHIP.md) section 4.4 already fixes for a deferred
expression: the operand runs at the scope exit, not at registration; it runs in the
last-in-first-out order of its scope, so two deferred frees run in reverse registration
order; and a deferred expression runs after an inner scope exits and before the enclosing
scope's own disposal. A deferred `free` therefore runs before the exit of the region the
allocator was constructed over. The escape rule of section 4.3 still applies: a deferred
expression MUST NOT free a block whose owner is owned by an enclosing scope.

### 4.5 Interaction with typed pointers ([ABI.md](ABI.md) section 5.1, #169)

Once typed pointers land, the surface spelling of the entry points is typed and the emitted
bytes are unchanged:

- `alloc` returns `(mut-ptr T)` for the element type the caller names, and the returned
  carrier is the same `i32` byte offset that section 2 returns today.
- The alignment rule of section 2.4 is the alignment invariant of
  [ABI.md](ABI.md) section 5.1: a returned `(mut-ptr T)` holds an address aligned to
  `align-of(T)`, and a dereference at an address that does not satisfy it traps before any
  byte of the access is performed.
- A `(ptr T)` or `(mut-ptr T)` obtained from the allocator is non-null, so it never carries
  the sentinel `0` and never addresses the guard bytes of [ABI.md](ABI.md) section 3.2. A
  caller that wants a nullable pointer uses `(opt (ptr T))`, which uses the existing `opt`
  layout of [ABI.md](ABI.md) section 4.4 with no special case.
- A cast from a pointer of the allocator to an integer address, or the reverse, is a raw
  pointer cast and needs `unsafe`, by [CAPABILITIES.md](CAPABILITIES.md) section 8.2.

## 5. Diagnostic and Trap Contracts (Planned, #171)

### 5.1 The trap table

Every failure of section 2 and section 3 is a deterministic trap with one fixed message. The
set of messages is closed: an implementation MUST NOT add a trap message that is not in this
table, and MUST NOT change the text of one that is.

| Condition | Message | Raised by |
| --- | --- | --- |
| A request does not fit the region | `alloc: out of memory` | every strategy |
| A pool has no free block | `pool: out of memory` | pool |
| A slab does not fit before `region_end` | `slab: out of memory` | slab |
| A `free` repeats a released block | `alloc: double free` | every strategy that tracks ownership |
| A `free` of an address that is not a block of this allocator | `alloc: invalid free` | every strategy |
| A pool block address that is outside the block array | `pool: invalid free` | pool |
| An alignment that is not a power of two in `1..8` | `alloc: bad alignment` | every strategy |
| A `strategy` tag outside `0..3` | `alloc: unknown strategy` | the dispatcher |
| A `free` of a block of a bump arena that is not the most recent one | `arena: cannot free` | strategy `0` |
| A descriptor or state record outside the linear memory | `alloc: bad region` | every strategy |
| An `alloc-usable` of an address that is not a live block | `alloc: invalid usable` | every strategy |

The wording follows the existing runtime messages of `include/drogen_rt.h`: a short label,
a colon, and a lower case phrase, written through the `drogen trap: <message>` line that
`drg_trap` already emits on standard error before it calls `abort()`.

### 5.2 How a trap is reached on each backend

| Backend | Mechanism | Host observation |
| --- | --- | --- |
| WebAssembly | the `unreachable` instruction, or the trap path the emitter already uses for a documented trap | a `RuntimeError` trap, exactly like the trap of a division by zero or of an out of bounds access |
| C99 | `drg_trap("<message>")` in `include/drogen_rt.h` | one `drogen trap: <message>` line on standard error, then `abort()` |

The two mechanisms are the ones [ABI.md](ABI.md) section 6.6 already fixes for trap semantics.
This specification adds no new mechanism, and it requires that one input produces the same
trap on both backends. The trap MUST occur before any byte is written or read, so a failing
operation never leaves a partially updated freelist or a partially written header behind.
That ordering is what makes the messages of section 5.1 trustworthy: a program that traps on
`alloc: double free` has not corrupted the heap, so a fixture may assert the message and then
continue in a fresh instance.

### 5.3 Compile time diagnostics

Only two conditions of this document are static, and both use codes that already exist:

| Condition | Code | Stage |
| --- | --- | --- |
| A call to an entry point in a function that does not declare `alloc` | `DRG-E3004` `undeclared-effect` | `checker` |
| A constant `align` argument that is not a power of two in `1..8` | `DRG-E4002` `linear-memory-error` | the checker or the constant folding pass |
| Any form of this document before #171 lands | `DRG-E4001` `unsupported-ir-node` | `lower`, `backend-wasm`, or `backend-native` |

No new diagnostic code is introduced. [DIAGNOSTICS.md](DIAGNOSTICS.md) section 4.4 records
that `DRG-E4002` is reserved and that a linear memory overflow traps at run time instead of
raising the code; the constant alignment case above is the first static condition that gives
the code a user, and the table of [DIAGNOSTICS.md](DIAGNOSTICS.md) section 5 MUST be updated
in the same change that makes it live.

### 5.4 Determinism of a trap across backends

A trap that a program attempts MUST be reached on the same call on both backends. The reasons
are normative, not incidental:

- Every check of section 5.1 compares `i32` words the program itself wrote, and no check reads
  a host value, a host alignment, or a host address.
- The order of the checks inside one entry point is fixed by this document: validate the
  descriptor, validate the alignment, validate the request size, then perform the operation.
  A program that would fail two checks therefore fails the same one on both backends.
- The engine of the trap (section 5.2) differs, but the decision to trap does not.

## 6. Determinism and Memory Layout Invariants (Planned, #171)

### 6.1 No host heap

An implementation of any allocator of this document MUST NOT call `malloc`, `calloc`,
`realloc`, or `free` of the host C library, and MUST NOT reach the host through an import of
the WebAssembly module. The only host facility that the runtime of `include/drogen_rt.h` uses
for linear memory is the paging of `drg_mem_grow`, which is a documented, counted operation on
the module's own memory rather than a source of allocator state. The rule matches the existing
bump arena, which [ABI.md](ABI.md) section 3.3 describes as never touching the host heap.

### 6.2 Bit-exact parity between Wasm and C99

For any allocation and release trace, the WebAssembly build and the C99 build of the same
program MUST produce the same addresses in the same order, the same `alloc-usable` values, the
same bytes in every header and footer, and the same trap decision at the same call. The
invariants that make this true are:

| Invariant | Statement |
| --- | --- |
| A-1 | The addresses depend only on the sequence of operations and on the construction arguments, never on the host, the target, or the time. |
| A-2 | Every free list is ordered by a rule this document fixes: LIFO for the pool and for each slab class chain, address order for each general-purpose bin. |
| A-3 | Every header, footer, and state word is written explicitly by the allocator. No word is left to the zero fill of a fresh page, and no read depends on a word the previous owner wrote. |
| A-4 | Every allocator state word lies inside the region the allocator was constructed over, so the state of an allocator is one contiguous byte range that a fixture can compare byte for byte. |
| A-5 | The block layout only moves forward, except for the whole-slab reclamation of section 3.2, and the ceiling of the memory is fixed by the existing `DRG_MEM_MAX_PAGES` of `include/drogen_rt.h`. |

### 6.3 Layout invariants of one block

- A returned address is aligned to the requested `align`, and the payload of a block is the
  byte range from the returned address to the end of the block the allocator reserved.
- Two live allocations of one allocator never overlap, and neither ever contains the header
  or the footer of the other.
- A freed block is not returned to a caller again until it has been freed, and the block that
  is handed back for a repeated request of one size in a pool is the block most recently
  freed, by the LIFO rule of section 3.1.
- The bytes of a block the caller never wrote read back as whatever the allocator wrote,
  which is a zeroed header and a zeroed payload for a fresh region. A program MUST NOT rely on
  a freshly allocated block being zero, and this specification does not promise it: the
  program writes what it reads, exactly as `stdlib/heap.drg` documents for the arena today.

### 6.4 Zero-byte-change invariance for a safe program

A program that reaches for no entry point of section 2 MUST compile to the exact bytes it
compiled to before #171 lands, on both backends. Its Core IR, its diagnostics, its query
records, and its emitted artifacts are unchanged. The guarantee is the one
[CAPABILITIES.md](CAPABILITIES.md) section 8.7 makes for the `unsafe` extension: the change is
additive, the existing bump arena of `include/drogen_rt.h` keeps its primitives and their trap
messages, and no emitted unit gains a helper it does not call, because every helper of
section 2.2 carries `DRG_MAYBE_UNUSED` and is `static inline`.

## 7. Verification and Conformance Plan (Planned, #171)

### 7.1 Gate

The implementation that #171 lands is accepted only when every item below holds. No Lisp
build and no test is run for this document, because the change is documentation only; the
plan is the acceptance gate of the implementation.

1. **Use after free.** A fixture writes a pattern into a block, frees it, allocates the same
   size again from the same allocator, and asserts the returned address and the documented
   content. The fixture MUST NOT read the stale block between the free and the reuse, because
   reading it is a program error rather than a supported behaviour; the suite asserts the
   reuse rule instead.
2. **Zero double-free leaks.** A fixture allocates `n` blocks from a fresh pool, frees all of
   them, and asserts that the freelist chain visits exactly `n` distinct blocks and ends at
   `0`, and that a further `n` allocations all succeed and return the same addresses in the
   same order. The slab and general-purpose fixtures assert the same property over their own
   state record, comparing the record word for word with an expected record.
3. **OOM traps.** A fixture exhausts a pool, a slab region, and a general-purpose region and
   asserts that the failing call traps with the exact message of section 5.1 on both backends.
4. **Double free and invalid free traps.** A fixture frees one block twice and asserts
   `alloc: double free`; a fixture frees an address outside the region and asserts
   `alloc: invalid free`; a fixture frees a block of one allocator through a descriptor of a
   different allocator and asserts `alloc: invalid free`.
5. **Alignment checks.** A fixture requests each `align` of `1`, `2`, `4`, and `8`, asserts
   that the returned address is a multiple of it, and asserts that `align` `0` behaves as
   `1`, that a run time `align` of `3` traps with `alloc: bad alignment`, and that a constant
   `align` of `3` is `DRG-E4002` before code generation.
6. **Wasm and C99 parity.** Every fixture of items 1 to 5 runs on both backends, and the
   allocation trace, the returned addresses, the `alloc-usable` values, and any trap decision
   are compared byte for byte. A backend that accepts a program the other traps is a failure.
7. **Capability gate.** A fixture that allocates inside a function that declares no `alloc` is
   rejected with `DRG-E3004`.
8. **Realloc contract.** A fixture asks for a smaller size, a larger size in the same class,
   and a larger size in a new class, and asserts that the preserved prefix is the previous
   payload and that the released block is reusable.
9. **Zero-byte-change check.** Every example of `examples/` is built with
   `drogen build --target wasm` and `--target c` before and after the implementation lands, and
   the two artifacts of each example are compared byte for byte.

### 7.2 Fixtures and layout

The planned fixtures live under `tests/conformance/fixtures/` with the existing naming
convention (`pos-` for an accepted program, `neg-` for a rejected one, and a `.expected` file
next to a negative fixture holding the diagnostic code), and the unit level cases live in a new
`tests/allocator-tests.lisp` beside the existing `tests/checker-tests.lisp`. On `main` today
every fixture that calls an entry point of section 2 is expected to fail with `DRG-E4001`
rather than with one of the allocator messages, because the module and the forms do not exist
yet. The runner MUST distinguish the planned unsupported case from an implemented failure.

### 7.3 Provenance and license

This document is original work of the Drogen project under the `AGPL-3.0-or-later` license of
the front matter above. No third party source, table, wording, or runtime code was consulted
while writing it. Every rule of it is derived from the documents this repository already
holds: the region map and the runtime helper table of [ABI.md](ABI.md) sections 3.3 and 6.2,
the bump arena of `include/drogen_rt.h`, the effect lattice of
[CAPABILITIES.md](CAPABILITIES.md) section 1 with its planned `unsafe` extension of section 8,
the ownership and defer rules of [OWNERSHIP.md](OWNERSHIP.md) sections 3 and 4, the typed
pointer invariants of [ABI.md](ABI.md) section 5.1, and the diagnostic tables of
[DIAGNOSTICS.md](DIAGNOSTICS.md). The vocabulary used here, an allocator descriptor, a
freelist, a size class, and a boundary tag, is generic systems engineering vocabulary that
many allocators share, and the rules this document fixes are written for the Drogen memory
model rather than adapted from any other implementation.
