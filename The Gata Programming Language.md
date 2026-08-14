

<p align="center">
  <img src="editors/vscode/assets/gata-full.png" alt="Gata" width="700">
</p>

<h1 align="center">The Gata Programming Language</h1>


# Introduction

Gata is a statically typed systems language whose compiler, `appa`, produces a bootable operating system image instead of an executable.

That sentence is the whole idea. You write a program; the toolchain works out which kernel services it needs, builds a kernel around exactly those, and hands you an ISO. There is no kernel configuration step, no build system to maintain, and no subsystem list to prune.

Gata is one part of **PawStack**, which has three:

- **GatOS** — a modular x86_64 kernel. Its subsystems (memory, input, threading, timers) are independent, so a build can include some and omit others.
- **appa** — the Gata compiler. It transpiles Gata to C, decides which GatOS subsystems your program touches, and drives the C toolchain through to an ISO.
- **Gata** — the language you write.

Gata also compiles to a **hosted** target: an ordinary program linked against libc, for developing on your own machine with a real debugger before booting anything.

## Who this book is for

You should be comfortable in at least one statically typed language like C, C#, Rust, Go, Java, Swift. This book will not explain what a variable, a class, or a generic is.

You do not need to have written an operating system. The kernel-specific ideas are introduced where you meet them.

## What you should know going in

`appa` is a transpiler. Your Gata compiles to plain C, which is wired into the GatOS source and handed to GCC. You can read that C at any point (Chapter 3), and doing so once is worth the ten minutes.

The other thing to know up front is what Gata can and cannot reach — because the answer is structural, and it explains a gap you will hit early.

**GatOS has no networking and no filesystem. So `libgata` has no APIs for either, and no amount of library code could add them.**

That second half is the part worth understanding, because "the standard library is missing a module" and "the capability does not exist" are very different problems, and this is the second one.

### Why a library cannot add what the kernel lacks

Gata is a frontend — no runtime of its own. There is no allocator, no scheduler, no I/O — nothing that talks to hardware. Everything that touches the machine goes through four layers, and each one can only expose what the layer below it provides:

```text
your program
     │  calls
libgata              ordinary Gata, no privileges of its own
     │  calls
the floor            a fixed set of plain C functions: _env_alloc, _env_write, ...
     │  implemented by
the environment      env.g, raw C, one file, chosen per target
     │  calls
GatOS  or  libc      the thing that actually does the work
```

`Console.PrintLine` is a thin Gata wrapper that eventually calls `_env_write`. On a hosted build, the environment implements `_env_write` by calling libc's `printf`. On GatOS, it implements it by calling into the kernel's TTY subsystem. The language never knows which.

Now trace a hypothetical `Socket.Connect` down that same stack. It would need a `libgata` module, which would need a floor function like `_env_socket_connect`, which the environment would have to implement by calling *something*, and on GatOS there is nothing there. No network driver, no protocol stack, no buffers, no interrupt handling for a NIC. The chain has no bottom.

If we were doing this on hosted instead, we *could* introduce `_env_socket_connect` in `env.g` and call `connect` from libc:

```c
[...]
if (connect(sock, (struct sockaddr *)&server, sizeof(server)) < 0)
{
    perror("connect");
    return 1;
}
```

Then we could make a `Networking.g` file in libgata and write up `_env_socket_connect` to it, extending the functionality of the standard library for hosted targets. But GatOS simply doesn't implement sockets or networking at the kernel level, so for GatOS targets, it's structurally impossible to have libgata expose a networking module.

You cannot write around this in Gata, because Gata cannot do anything the floor does not expose. You cannot write around it in the environment either, because the environment is glue: its job is to call the kernel, not to be one. A network stack in Gata would mean writing a network stack *in GatOS*, in C, as a kernel subsystem, at which point the Gata side is a hundred-line wrapper and the work was all underneath.

So the honest framing is: **this is a GatOS scope limitation that surfaces as a Gata one.** The language is not missing a feature; the platform is missing a subsystem, and the language is faithfully reporting that.

### The flip side

The same layering is what makes Chapter 2's headline work. Because every platform capability enters through a named floor function, `appa` can see exactly which ones your program reaches, and build a kernel containing only the matching subsystems. Strict layering is what buys you a 70 KB operating system; the cost is that the layers are real, and you cannot reach past one that is empty.

### What you *can* reach

Two escape hatches, with different reach:

- **On a hosted build**, native interop (Chapter 19) can call anything you are able to link against. libc's sockets and file APIs are ordinary C functions, so a `native { }` block plus an `@extern` declaration reaches them today. If you are prototyping logic that needs a file, do it hosted.
- **On GatOS**, native interop can call anything GatOS implements, which is the same set the floor already covers plus whatever you add to GatOS yourself. It is a kernel with source; adding a subsystem is a real option, just not a Gata-side one.

Everything else described in this book works on both targets.

## How this book is organised

**Part I** gets a program running and explains what you just built.

**Part II** is the language: types, control flow, functions, classes, generics, errors. Nothing in it is OS-specific, and it applies equally to hosted builds.

**Part III** is the systems material: processes and threads, shared state, memory and ownership, raw C, and the environment file that binds a build to a platform.

**Part IV** is lookup: commands, diagnostics, grammar, and a tour of the standard library.

A companion document, `lang.txt`, is the complete feature reference, derived from the compiler source. When you want the exhaustive rule rather than the explanation, that is where to look.

## Contents

**Part I — Getting Started**

1. [Hello, GatOS](#1-hello-gatos)
2. [What You Just Built](#2-what-you-just-built)
3. [Projects and Commands](#3-projects-and-commands)

**Part II — The Language**

4. [Variables and Types](#4-variables-and-types)
5. [Control Flow](#5-control-flow)
6. [Functions](#6-functions)
7. [Classes](#7-classes)
8. [Modules and Visibility](#8-modules-and-visibility)
9. [Enums, Unions, and `match`](#9-enums-unions-and-match)
10. [Generics](#10-generics)
11. [Operators and Conversions](#11-operators-and-conversions)
12. [Text](#12-text)
13. [Handling Failure](#13-handling-failure)
14. [Cleanup with `defer`](#14-cleanup-with-defer)

**Part III — Systems**

15. [Processes and Threads](#15-processes-and-threads)
16. [Sharing State Between Threads](#16-sharing-state-between-threads)
17. [Memory and Ownership](#17-memory-and-ownership)
18. [`unsafe` and Raw Memory](#18-unsafe-and-raw-memory)
19. [Dropping to C](#19-dropping-to-c)
20. [Names Across Realms and Files](#20-names-across-realms-and-files)
21. [The Environment](#21-the-environment)

**Part IV — Reference**

- [A. Command Reference](#a-command-reference)
- [B. Diagnostics](#b-diagnostics)
- [C. Grammar](#c-grammar)
- [D. Keywords and Precedence](#d-keywords-and-precedence)
- [E. The Standard Library](#e-the-standard-library)
- [Appendix: A Program Using Most of the Language](#appendix-a-program-using-most-of-the-language)
- [Appendix: A Real Program, `sieve`](#appendix-a-real-program-sieve)
- [Appendix: The Same Program, Absurdly](#appendix-the-same-program-absurdly)

>[!NOTE]
>The book will be updated with any new features introduced in major releases accordingly.

# Part I — Getting Started

## 1. Hello, GatOS

To get the simplest program possible running on GatOS, we need to first install the compiler, `appa`. Grab the correct binary for your host OS from [here](https://github.com/ApparentlyPlus/Appa/releases/latest) and run:

```
./Appa install
```

It asks whether to add `appa` to your `PATH`, which needs elevated privileges. Answer either way, you can always invoke it by full path. For other setup options, check out:

```
./Appa help
```

This book assumes that `appa` is installed and added to `PATH`, making invocation easy.

Let's make our first project and boot it, in 3 commands:

```
appa new hello
cd hello
appa run
```

QEMU opens and prints two lines, on two different consoles. Press `ALT+TAB` to switch between them.

>[!TIP]
> `ALT+TAB` is the universal shortcut to access different terminals in GatOS. This means you can switch between the kernel terminal and user terminals universally with a single shortcut. Use `CTRL+SHIFT+ESC` to enter the dashboard, which is only available when you have multiple terminals.

Here is what `appa new` wrote to `src/main.g`:

```go
import Misc;
import Console;

realm kernel {
    entry func Main() {
        Misc.PrintBanner();
        Console.PrintLine("Hello from hello!");
    }
}

realm userspace {
    foreground process App {
        thread Main {
            entry func Run() {
                Console.PrintLine("Hello from userspace!");
            }
        }
    }
}
```

Most of that will look familiar. `import` pulls in standard library modules. `func` declares a function. `Console.PrintLine` does what you expect.

Two things won't be familiar, and they are the two ideas the rest of this book builds on.

### `realm kernel` and `realm userspace`

GatOS, like all kernels, runs two kinds of code.

Kernel code runs during boot, with direct hardware access, unscheduled. User code is handed to the scheduler and time-sliced, like a process on any normal OS.

The two are compiled into separate C files and linked differently. Because they are separate translation units, the split has to be visible in the source, so Gata makes it a block. Code inside `realm kernel { }` becomes kernel code. Code inside `realm userspace { }` becomes user code. You cannot accidentally get one where you meant the other.

For single threaded programs, opt for `kernel {}` only. This allows `appa` to strip out the entirety of userspace code, including TTY handling, and massively improve draw times. The resulting kernel will also be maximally efficient, usually idling at less than 4 watts. 

### `entry func`

An entry point is a function the system calls; you never call it yourself.

There are two shapes, and the example has one of each:

- `entry func Main()` directly inside `realm kernel` is where boot starts.
- `entry func Run()` inside a `thread` is where that thread starts.

A GatOS build needs exactly one kernel entry point. It can have as many threads as you like.

### Change something

Delete the userspace realm entirely and leave just this:

```go
import Console;

realm kernel {
    entry func Main() {
        Console.PrintLine("Hello from myos!");
    }
}
```

Run it again. It still boots, faster, and there is only one console now, the kernel's. You removed a process, so nothing spawned one.

That is a smaller change than it looks, and Chapter 2 is about why.

>[!TIP]
> Want to make it *even* faster? `appa` creates projects with `BuildMode` set to `Debug`, which doesn't optimize the resulting kernel. In `hello.gconf`, change `BuildMode` to `Release` and re-run with `appa run`.

## 2. What You Just Built

`appa run` did four things:

1. Transpiled your Gata to C.
2. Decided which GatOS subsystems that C actually needs.
3. Compiled GatOS, with only those subsystems, plus your C, and linked it.
4. Built an ISO and booted it in QEMU.

Step 2 is the one worth understanding, because it is what makes the "your program is the operating system" claim concrete rather than a slogan.

### Capability discovery

After type checking, `appa` walks your program from every entry point and records which platform primitives it can reach. Each primitive maps to a GatOS subsystem:

| Reaching this | Pulls in |
|---|---|
| heap allocation | memory management |
| line input | the keyboard driver and input stack |
| process or thread spawning | the scheduler and threading |
| the monotonic clock | timers and the interrupt machinery |

Anything not reached is not compiled in.

You can watch this happen. Build the two-realm starter project and note the ISO size in `build/`. Now build the kernel-only version from the end of Chapter 1 and look again. It drops noticeably, because with no `process` in the program, nothing reaches the thread-spawn primitive, and the scheduler goes with it.

Taken to the limit, a full GatOS build with every subsystem is around 200 KB; a hello-world image is around 70 KB. Both numbers are small. The point is not the absolute size but that you did not configure anything to get there.

The table above is short, and that is not an abbreviation. It is close to the whole list. Every platform capability enters your program through one of a small, fixed set of named C functions called the floor (Chapter 21), which is precisely what makes this walk possible: `appa` is not guessing at what your program does, it is checking which of a dozen or so specific symbols are reachable.

That cuts both ways, and it is the mechanism behind the limitation in the front matter. A capability with no floor function is not merely unimplemented in the standard library. It is unreachable from Gata entirely, because there is no symbol for the walk to find and nothing beneath it to call. Networking is the case you will notice.

>[!IMPORTANT]
>One more consequence to know now: **if you call into a GatOS subsystem from raw C**, the walk cannot see it, because `appa` does not parse C, so the subsystem gets stripped and you link against nothing. Chapter 19 covers the escape valve for this exact case.

### The two targets

The same language compiles two ways:

- **GatOS** — a bootable kernel image. Runs in QEMU or on real hardware.
- **Hosted**: an ordinary program linked against libc. Runs on your machine, under your debugger.

Set it in the project manifest (`.gconf`) with `<TargetBackend>`. Nearly all your code moves between the two unchanged: the type system, the standard library, classes, generics, error handling.

One thing does not move, and it is better to hit it now than later. **The entry point lives in a different realm on each target.**

```go
// GatOS
realm kernel {
    entry func Main() { }
}
```

```go
// Hosted has no kernel realm at all; this becomes C's main()
realm userspace {
    entry func Main() { }
}
```

A hosted build containing a `realm kernel` block is rejected outright. If you want a program that builds both ways, keep the realm blocks nearly empty and put the real code in top-level functions that both can call.

### Reading the generated C

If you want to see what any of this produces:

```
appa build --pure-transpile --env env.g --entry src/main.g
```

That emits C and stops. `--pure-transpile` skips the project manifest entirely, which is why it wants the two paths spelled out.

Add `--emit-sourcemap` and you also get `sourcemap.json`, mapping the compiler's shortened internal names back to yours. You might want it since the emitted names are compressed.

## 3. Projects and Commands

### Layout

`appa new` gives you:

```
hello/
  hello.gconf       # what to build
  env.g             # the platform binding (Chapter 21)
  src/
    main.g          # entry point
```

### The manifest

Exactly one `.gconf` file per project, in the root:

```xml
<appa>
  <ProjectName>hello</ProjectName>
  <TargetBackend>GatOS</TargetBackend>          <!-- GatOS | Hosted -->
  <BuildMode>Debug</BuildMode>                  <!-- Debug | Release -->
  <OutputType>Framebuffer</OutputType>          <!-- Framebuffer | Serial -->
  <KeyboardSupport>Default</KeyboardSupport>    <!-- Default | External | Hotplug -->
  <CapabilityDiscovery>On</CapabilityDiscovery> <!-- On | Off -->
</appa>
```

Only the first two matter at the start.

`BuildMode` has one effect worth flagging: in `Release`, the `debug` and `panic` statements are rejected at compile time rather than compiled away. A shipping kernel does not carry the diagnostic floor, and you find out at build time instead of at runtime.

`KeyboardSupport` picks PS/2 only, PS/2 plus USB, or those plus hotplug re-detection. `CapabilityDiscovery` turns off the subsystem walk from Chapter 2 and links everything (see Chapter 19 for when you need that).

There is no compiler-flag setting, no entry-file setting, and no environment-file setting. `appa` owns the C toolchain invocation, and finds `src/main.g` and `env.g` on its own.

### Source files

Files use the `.g` extension. There are no headers and no forward declarations.

```go
import String;            // a standard library module
import "src/util.g";      // a file in your project
```

Quoted imports resolve **from the project root**, not from the importing file. A file at `src/net/socket.g` reaching a sibling writes `import "src/net/util.g"`.

Import cycles are fine. Each file is parsed once.

A file can name whatever it declares, plus everything its imports declare, transitively. So `import Console;` also gets you `String` and `Int`, because `Console` imports them. Import what you actually use anyway; the other module's dependency list is not your contract.

### Commands

```
appa new <name>       scaffold a project
appa check            parse, resolve, type check; emit nothing
appa build            full build, through to the ISO
appa run              build, then boot in QEMU
appa clean            remove transpilation/, build/, artifacts/
appa update           refresh the toolchain and appa itself
```

`appa check` is the one to wire into your editor. It runs the whole front end and stops before emitting anything, so it is fast enough to run on save.

Useful flags:

```
--werror              treat warnings as errors
--emit-sourcemap      write sourcemap.json
--pure-transpile      emit C and stop (needs --env and --entry)
```

and for `run`:

```
headless              no QEMU display
timeout=30s           kill QEMU after this long
```

`appa run headless timeout=30s` with `<OutputType>Serial</OutputType>` puts the kernel's console output straight on your terminal and guarantees the run ends. That is the shape for a scripted boot test.

Appendix A has the full list.

# Part II — The Language

Nothing in this part is OS-specific. It applies the same way to a hosted build and a kernel.

Examples are shown bare. To run one, wrap it in the skeleton from Chapter 1:

```go
realm kernel {
    entry func Main() {
        // fragment goes here
    }
}
```

## 4. Variables and Types

One keyword declares a local:

```go
let x = 5;                   // type inferred: int
let int y = 5;               // written explicitly
let int z;                   // declared, no value yet
```

Variables are mutable. There is no `const`, and no `var`/`let` distinction. `let` is all of it.

Inference looks at the initializer and nothing else. It never looks at how you use the variable later. Three things it cannot do:

```go
let a;                       // nothing to infer from
let b = null;                // null fits many types; pick one
let c = DoSomething();       // that function returns void
```

Write the type when inference has nothing to work with:

```go
let Point p = null;
```

### Reading before writing

A `let` with no initializer stores nothing. For a class that means `null`; for a number it means whatever was in that memory. Reading it first is an error:

```go
let int x;
let int y = x + 1;           // error: 'x' is read before it is assigned
```

The check only reports reads that **no** write could have preceded. If any branch assigns, it is satisfied:

```go
let int n;
if (ready) { n = 1; }
Use(n);                      // accepted
```

That is intentionally loose. A stricter check would reject correct programs, and a check people work around is worse than a check that catches only the certain cases.

### Numbers

Every integer type states its width and signedness:

| | |
|---|---|
| signed | `sbyte` `short` `int` `int64` |
| unsigned | `byte` `ushort` `uint` `uint64` |
| address-sized | `usize` `uintptr` |
| floating point | `float` `double` |
| other | `bool` `char` `void` |

`int` is 32 bits. Always, on every target, in every build. Not "at least 32", not "the machine word".

This matters more than it sounds. Gata compiles the same source to a hosted binary and to a kernel image. If `int` were wider in one of them, those would be different programs, and the overflow you never saw in testing would be waiting in the kernel.

The two exceptions exist because they must: `usize` is C's `size_t` and `uintptr` holds a pointer. Use `usize` for sizes and counts.

### Conversions

Widening is implicit. Narrowing needs a cast:

```go
let int   a = 5;
let int64 b = a;             // fine, widening
let int   c = b as int;      // narrowing needs 'as'
```

An integer literal converts into any numeric type it fits:

```go
let byte ok  = 200;
let byte bad = 300;          // error, and it tells you 300 would store as 44
```

Arithmetic resolves at the wider operand's type, and **both sides convert into it before the operation runs**. So the result type is real, not an approximation:

```go
let byte a = 200;
let byte b = 200;
let byte r = a + b;                     // 144
Console.PrintLine($"{a + b}");          // also 144, not 400
```

C promotes everything to `int` behind your back, so the same expression means different things in different positions. Here it does not.

Mixing signed and unsigned is where that stops working. For `+`, `-`, `*`, `&`, `|`, `^`, `<<`, `==`, `!=` it makes no difference: same bits either way. For `/`, `%`, and the comparisons it decides the answer, so Gata rejects it and asks which you meant:

```go
let int  a = -10;
let uint b = 3;

let int  bad        = a / b;               // error: mixed signedness
let int  asSigned   = a / (b as int);      // -3
let uint asUnsigned = (a as uint) / b;     // 1431655762
```

The direction that loses nothing stays quiet, since an unsigned value widening into a larger signed type keeps every value it had, so `int64 / uint` is fine.

Two more casting notes. There are two cast forms, `(int) x` and `x as T`; the parenthesised one works on primitives only, because `(MyType) x` would be ambiguous with a parenthesised expression. And casting a class *out* to a primitive is not allowed; write a named method for that.

### Arrays

The size goes before the element type, and is part of the type:

```go
let [3]int  a = [1, 2, 3];
let [2][4]int grid;          // 2 arrays of 4 ints
```

`[3]int` and `[4]int` are unrelated types. An array is a **value**: assigning one copies it, and it never decays to a pointer the way C's does. If you want reference semantics, use `List[T]`.

One warning to know about: a fixed array of class-typed elements never releases them. Stores into it are counted, so nothing dangles, but nothing frees either. Use `List[T]` when the elements are owned.

### Pointers

Pointers are a real type, and you can declare one anywhere:

```go
let int* p;
```

*Using* one (dereferencing, address-of, arithmetic, indexing, casting) has to be inside an `unsafe` block. Chapter 18 covers that. The split means a class can hold raw pointers and expose a completely safe API, with `unsafe` appearing only in the few method bodies that touch memory. The standard library's containers are built that way.

### Two small tools

```go
let usize n = sizeof(int);
let int   z = default(int);       // 0
let Point p = default(Point);     // null
```

`default(T)` is mostly useful inside generic code, where you need a `T` and have nothing to build one from.

## 5. Control Flow

### Conditions

```go
if (x > 0) {
    Console.PrintLine("positive");
} else if (x < 0) {
    Console.PrintLine("negative");
} else {
    Console.PrintLine("zero");
}
```

**Conditions must be `bool`.** There is no truthiness: no `if (n)`, no `if (ptr)`, no `if (str)`. Write `n != 0`, `ptr != null`, `str != null`.

Braces are optional for a single statement, required otherwise.

### Assignment is a statement

```go
x = 5;
x += 1;  x -= 1;  x *= 2;  x /= 2;  x %= 2;
x &= 1;  x |= 1;  x ^= 1;  x <<= 1; x >>= 1;
```

Assignment is not an expression, so this does not compile:

```go
if (x = 1) { }               // error, and it asks if you meant '=='
```

You lose `a = b = c` and `while ((n = read()) > 0)`. You gain the guarantee that `=` inside a condition is never something the compiler quietly accepted.

Compound assignment always means `x = x OP y`. For a class, that uses the class's own `OP` operator (Chapter 11); there is no separate `+=` to define.

### Loops

```go
while (i < 10) { i += 1; }

for (let int i = 0; i < 10; i++) { }
for (;;) { break; }                       // all three clauses optional
```

The `for` body must be a block. `while (true)` and `for (;;)` are the idiomatic infinite loops and do not warn.

There is also a structural loop:

```go
for x in myArray { }
for v in myList  { }
```

It works on a fixed array, or on **any class with both `Length()` returning an integer and `Get(int)`**. That is the entire protocol: no interface to implement, no iterator object, no trait. A class that has those two methods is iterable. If it has only one of them, the error says which is missing.

Note the missing parentheses: `for (x in xs)` is a syntax error.

### `switch`

```go
switch (code) {
    case 1, 2 { Console.PrintLine("one or two"); }
    case 3    { Console.PrintLine("three"); }
    default   { Console.PrintLine("other"); }
}
```

Works on integers and enums. Each arm is a block, and **there is no fallthrough**, so no `break` is needed to prevent it.

Since `break` has no switch-related job left, it keeps its loop meaning: `break` inside a `case` exits the enclosing loop. That reads the way you want when a switch sits inside a loop.

`default` is optional, and there is no exhaustiveness requirement. For a tagged union you want `match`, which does check exhaustiveness (Chapter 9).

### `break` and `continue`

Valid inside loops. Outside one, an error.

### Prefix increment

There isn't one. `i++` and `i--` exist as statements; `++i` does not parse as an increment.

## 6. Functions

```go
int func add(int a, int b) {
    return a + b;
}

func sayHi() {                    // no return type written means void
    Console.PrintLine("hi");
}

void func sayBye() {              // same thing, spelled out
    Console.PrintLine("bye");
}
```

The return type goes immediately before `func`. That is the only place it can go, and writing it after the parameter list is an error that tells you where it belongs.

There are no default parameter values, no named arguments, and no varargs.

### Returning

A non-`void` function must return on every path:

```go
int func Sign(int n) {
    if (n > 0) { return 1; }
    if (n < 0) { return -1; }
}                                 // error: no return when n == 0
```

A trailing `return;` at the end of a `void` function warns. It does nothing, and leaving it in makes the meaningful early returns harder to spot.

### Overloading

Functions overload on parameter types:

```go
int   func combine(int a, int b)     { return a + b; }
int64 func combine(int64 a, int64 b) { return a + b; }
```

Not on return type, and not on parameter names.

Resolution scores each candidate: an exact match costs 0, a widening costs 1, a narrowing costs 2. Lowest total wins; a tie is an error naming both candidates. Because exact matches cost zero, adding an overload can never steal a call that already matched exactly.

### File-private functions

```go
private int func helper(int x) { return x + 1; }
```

`private` on a free function means file-local. Two files can each have their own `private func helper` with no collision.

You cannot write `public` on a free function: it is an error, not a redundancy. Free functions are already visible to everyone who imports the file. Allowing `public` would make the unmarked ones read as restricted when they are not.

If a private function shadows an imported one of the same name, you get a warning, because every call in that file now means something different from the same call in the file next door. If that was the intent, say so with `@shadows` and the warning goes away. The imported one is still reachable as `filename.Clamp(...)`, which Chapter 20 covers.

### Passing by reference

`ref` lets a function write to your variable directly:

```go
void func Increment(ref int n) { n = n + 1; }

let int x = 1;
Increment(ref x);            // x is now 2
Increment(x);                // error: parameter is 'ref'
```

**`ref` is written at both ends.** Declaration and call site. Mismatched either way is an error.

That symmetry is the point. In C++ a reference parameter is invisible at the call site, so you cannot tell which calls modify your locals without reading every signature. Here you can read the call.

The argument has to be a real storage location, and its type has to match exactly, with no widening. A conversion would need a temporary, and writing back into a temporary would silently do nothing.

`ref` does not require `unsafe`. It is checked, and for class-typed values it hands over the caller's own reference rather than making a new one, so there is no reference-counting cost.

## 7. Classes

A class is heap-allocated, reference-counted state with methods attached.

```go
class Point {
    public int x;
    public int y;

    func _init(int x, int y) { self.x = x; self.y = y; }

    public int func Sum() { return self.x + self.y; }
}

let Point p = new Point(3, 4);
let int s = p.Sum();
```

There is no inheritance, no interfaces, and no virtual dispatch. A class is exactly its own members. When you need one name to cover several shapes, that is a union (Chapter 9); when you need behavior chosen at runtime, that is a function-pointer field (below).

Classes cannot nest.

### Fields

```go
class C {
    int a;              // declared
    int b = 5;          // with an initializer
    c = 7;              // type inferred, literals only
}
```

Inference on a field works only for a literal, optionally negated. A computed initializer needs an explicit type, because the field's type has to be settled before any expression in the program gets resolved.

Fields are private unless marked `public`. Field initializers run before `_init`.

### `self`

`self` is the receiver inside an instance method. It is not a keyword, just a name the compiler binds, so it behaves like a parameter in every respect.

You always write it. There is no implicit `this` in either direction: `self.n` for a field, `self.Helper()` for a sibling method. Five characters, and a bare name in a method body is always a local or a parameter.

Static methods have no `self` and are called on the type:

```go
class Counter {
    int n = 0;
    public void func Increment() { self.n = self.n + 1; }
    public static Counter func Zero() { return new Counter(); }
}
```

Calling a static method through an instance, or an instance method through the type name, each get their own error message rather than a generic one.

### Construction and destruction

`_init` is the constructor and `_deinit` is the destructor. They are the only two methods the compiler ever calls on its own.

```go
class Buffer {
    char* data;

    func _init() { self.data = null; }
    func _deinit() {
        unsafe { if (self.data != null) { free(self.data); } }
    }
}
```

`_init` runs after allocation, and its parameters are the arguments to `new`. Being an ordinary method, it can be overloaded to give a class several constructors.

`_deinit` runs when the last reference goes away, before the object's fields are released, which is what makes it safe to read them there.

Neither can fail. If construction can fail, use a static factory that can (Chapter 13):

```go
public static throws Conn func Open(String addr) {
    let Conn c = new Conn();
    if (!c.Dial(addr)) { throw; }
    return c;
}
```

### Allocation does not fail

`new` assumes it succeeds. It is not `throws`, it does not return an `Optional`, and there is no syntax for handling a failed allocation. A failure faults at the allocation itself.

The alternative was tried: the allocator returned null and the caller had no way to ask, so it dereferenced that null at the first field access anyway. Same crash, further from the cause, and a branch per field on every construction in the program to get there.

Policy lives in your environment's allocator (Chapter 21). Hosted, it is `malloc`, and running out of memory ends the process. In a kernel, wire it to panic.

### Function-pointer fields

Behavior as a value, without a class hierarchy:

```go
class Handler {
    public func(int) -> int cb;
}

// h.cb(3) calls through the field
```

The type is `func(A, B) -> R`. A bare function name that is not being called is a value of its type:

```go
int func AddOne(int x) { return x + 1; }

let func(int) -> int f = AddOne;
let int a = f(5);

let [2]func(int) -> int table = [AddOne, Double];    // a vtable
```

There are no closures. A function pointer points at a free function: no captured locals, no bound receiver. When you need behavior plus state, that is a class with a field, which you already have.

A few things cannot become one, each because the type has no way to say it: an overloaded name (which function?), an `entry func` (only the system calls those), a `throws` function (it does not return `R`), and a function with a `ref` parameter.

## 8. Modules and Visibility

### Modules

A group of functions with no instance state:

```go
module MathUtil {
    public static int func Square(int x) { return x * x; }
    public int func Cube(int x) { return x * x * x; }   // static is implied
}

let int a = MathUtil.Square(4);
```

A module is a class whose members are all static and which holds no state. You cannot construct one, there is no `self`, and **a module cannot declare a field**, which is an error telling you to use a class.

Modules cannot be generic, but their methods can be (Chapter 10). The standard library's `Algorithms` is exactly that: a plain namespace full of independently generic functions.

### Visibility

Class and module members are **private by default**. `public` opts one out:

```go
class Account {
    int balance; // private
    public int func Balance() { return self.balance; }
}

let Account a = new Account();
a.Balance(); // fine
a.balance;   // error: private
```

Constructors are exempt, because `new C(...)` does not go through member lookup, so `_init` has no visibility to apply.

Free functions and top-level types work differently, and it is worth stating plainly since the rules do not carry over: a free function or a top-level type is visible to every file that imports its file. There is no `public` to write and no way to make a *type* file-local.

### No global state

Three rules combine into one:

- there is no global `let`,
- there are no static fields,
- modules cannot have fields.

So the only storage that outlives a function is a **process variable**, which belongs to a process and is visible to its threads. Chapter 16 covers it.

A process is the one place where "one of these, shared by everything inside" means something specific: its threads already share an address space, and the scope already makes the declaration visible to exactly them. A module-level variable would be a global with extra steps.

## 9. Enums, Unions, and `match`

### Enums

```go
enum Dir { North, East, South, West }

enum Flags {
    None  = 0,
    Read  = 1,
    Write = 1 << 1,
    Both  = Read | Write,
    Next                       // 4, carries on from the previous value
}
```

Integer-backed, value types. A member with no value takes the previous one plus one, starting at zero. Explicit values can use literals, earlier members of the same enum, and the arithmetic and bitwise operators, which is enough for sequential tags and bit flags, which is what enums get used for.

```go
let Dir d = Dir.North;
let int n = d as int;
let Dir e = 2 as Dir;
```

`==` and `!=` work between values of one enum. Relational operators do not:

```go
if (a < b) { }                       // error
if (a as int < b as int) { }         // say what you mean
```

`North < East` only means something if the numbering was meant as an ordering, and most enum numbering is incidental, and inserting a member in the middle would silently change every comparison. The cast makes the claim explicit where it is being made.

A trailing comma after the last member is an error. Since a member's value can be omitted, a trailing comma is indistinguishable from a member whose name you forgot to type.

### Unions

An enum is a bare tag. A union carries a different payload per variant:

```go
union Shape {
    Circle(double r),
    Rect(double w, double h),
    Point
}

let Shape a = Shape.Circle(1.0);
let Shape b = Shape.Rect(2.0, 3.0);
let Shape c = Shape.Point();     // still a call, even with no payload
```

The parentheses on `Point()` are required, so a variant reads the same whether or not it has a payload, which matters when one gains a payload later.

A union is a value type: assigning copies it. Payload fields can be anything, including classes and strings.

A union cannot contain itself by value, because its size would have no finite answer. Hold it indirectly instead:

```go
union Tree { Leaf, Node(Tree left, Tree right) }   // error
union Tree { Leaf, Node(List[Tree] kids) }         // fine
```

### `match`

```go
double func Area(Shape s) {
    match (s) {
        case Circle(r)  { return r * r * 3.14159; }
        case Rect(w, h) { return w * h; }
        case Point      { return 0.0; }
    }
}
```

Bindings are positional and scoped to the arm. The binding count has to match the field count.

**A `match` with no `default` must cover every variant.** Missing one is an error that names it. This is the reason to reach for a union: adding a variant turns every incomplete `match` in the program into a compile error, so nothing is silently skipped.

Which is also why a `default` on an already-complete `match` warns. It is not harmless: it is the thing that would swallow that future error.

### Comparing unions

`==` between two values of one union compares the tag, then the live variant's fields. Two cases get a warning at the comparison site:

- a payload is a class with no `==` of its own, so it compares by identity rather than by value;
- a payload is a `float` or `double`, so it compares with floating-point `==`.

At the comparison site, not the declaration. A union nobody compares stays silent, and the warning appears in the code making the assumption.

### Generic unions

```go
union Optional[V] { Some(V v), None }
union Result[T, E] { Ok(T v), Err(E e) }

let Optional[int] m = Optional.Some(3);
let Optional[int] n = Optional[int].None();
```

`Optional[V]` ships in the standard library.

Note the two spellings. When you name the base type alone, the compiler picks the instantiation from the argument types, or failing that from the type of the variable you are assigning into. When neither settles it, which in practice means the payload-less variants, write it out as `Optional[int].None()`.

## 10. Generics

Generics are **monomorphized**: one real, concrete copy per set of type arguments you actually use.

```go
class Box[T] {
    public T v;
    func _init(T v) { self.v = v; }
    public T func Get() { return self.v; }
}

let Box[int]    a = new Box[int](5);
let Box[String] b = new Box[String]("hi");
```

`Box[int]` stores a real 32-bit integer, not a pointer to a boxed one, and `a.Get()` is a direct call. `Box` on its own is not a type; there is no `let Box b;`.

The cost is code size: every instantiation is real code in the image. For a target measured in tens of kilobytes that is the right trade: you pay for what you use, and nothing for dispatch.

### No constraints

There is no `T : Comparable`, no `where` clause. A generic body can use any operation on `T`, and nothing is checked until something makes it concrete:

```go
T func Max[T](T a, T b) { if (a > b) { return a; } return b; }

let int m = Max(3, 7);        // fine: int has >
```

Call `Max` on a type with no `>` and it fails then, reported once, with a note naming the instantiation that caused it. So you get "in `Max[List[int]]`, no `>` on `List[int]`" rather than an unexplained error inside a template you did not write.

### Inference

Type arguments are always inferred. There is no explicit form:

```go
let int a = Max(3, 7);        // fine
let int b = Max[int](3, 7);   // error
```

`[...]` after a name means generic arguments on a *type*, and a function is not a type. When inference cannot decide, give an argument the type you mean rather than annotating the call.

Inference binds `T` from a bare `T` parameter, a `T*` parameter, or one level of container, as in `List[T]` against a `List[int]` argument:

```go
T func First[T](List[T] xs) { return xs.Get(0); }
let int x = First(myIntList);       // T = int
```

Two arguments that bind `T` to different types is an error. `Max(3, 4L)` does not quietly widen the `int`; write `Max(3L, 4L)`.

A type parameter appearing in no parameter position cannot be inferred at all, so `T func Zero[T]()` is not writable.

### Generic methods

Methods can be generic independently of their class:

```go
module Algorithms {
    public T func Min[T](T a, T b) { if (a < b) { return a; } return b; }
}

let double m = Algorithms.Min(3.0, 5.0);
```

There is a real difference between a method's own type parameters and its class's, and it explains a piece of the standard library.

Every member of a generic class is stamped for every instantiation of that class, whether or not you call it. So a `Sort()` on `List[T]` using `<` on the class's own `T` would break `List[List[int]]`, since there is no `<` on `List[int]`, even though nobody ever sorted one. A method's own type parameters are stamped per call site instead, so `Algorithms.Sort[T]` is only ever built for the `T`s you actually sort.

### One rough edge

A generic function's body cannot introduce a brand-new generic *type* over its own type parameter:

```go
T func Wrap[T](T x) {
    let Box[T] b = new Box[T](x);   // error: Box[Widget] is never instantiated
    return b.Get();
}
```

Generic types get built earlier in the compile than generic functions, so by the time `T` is known to be `Widget`, the pass that would have created `Box[Widget]` has already run.

Name that instantiation once, anywhere outside a generic function, and everything works:

```go
let Box[Widget] _seed = new Box[Widget](new Widget());
```

Giving the helper a concrete parameter type is the other way out. Inside a generic *class* the problem does not arise.

## 11. Operators and Conversions

A class can define what the operators mean on it:

```go
class Money {
    int cents;

    public operator Money func +(Money o) {
        let Money m = new Money();
        m.cents = self.cents + o.cents;
        return m;
    }
    public operator bool func ==(Money o) { return self.cents == o.cents; }
}
```

The return type goes between `operator` and `func`. Omit it and it defaults: the class itself for arithmetic, `bool` for comparisons, `void` for `++`, `--`, and `[]=`.

Operators are class members, and follow the same private-by-default rule as any other member.

### The set

| | |
|---|---|
| arithmetic | `+` `-` `*` `/` `%` |
| bitwise | `&` `\|` `^` `<<` `>>` |
| comparison | `==` `!=` `<` `>` `<=` `>=` |
| unary | `!` `~` `-` |
| postfix | `++` `--` |
| indexing | `[]` `[]=` |
| conversion | `as` |

Unary `-` takes no parameter, binary `-` takes one, and a class can have both.

Not overloadable: `&&`, `||`, assignment, and compound assignment. `&&` and `||` short-circuit, and an overload would be a call with both sides already evaluated, so the operator would stop meaning what it says. Compound assignment does not need to be overloadable because it composes: `a += b` uses your `+`.

### How dispatch works

**On the left operand.** `money + money` finds `Money.+`; `int + money` does not. There is no reversed lookup, so an operator between two types has one home.

Four more rules:

- **`==` and `!=` derive from each other.** Define one and you get the other as its negation. One spelling can never quietly fall back to pointer identity while the other compares values.
- **Relational operators do not.** Defining `<` without `>` warns, and using the missing one is an error naming what the class does have. `!=` really is the negation of `==`, but `>` is not the negation of `<`, because that negation includes equality.
- **`+` with a string on either side is always concatenation**, with the other side converted. A user `+` does not intercept it.
- **Comparing against `null` never reaches an operator.** `x == null` is always a pointer check, even when the class defines `==`. That is what lets an `==` body start with `if (o == null) { return false; }` without recursing into itself. `String` relies on it: `a == b` compares contents, `a == null` compares the pointer.

Indexing comes in two halves. `[]` reads, `[]=` writes. A read-only indexer is fine; assigning through one is an error, and so is `xs[i] += v`, which needs both.

### Conversions

A class can define how other types convert *into* it. The declaration lives on the destination, takes the source as its parameter, and is implicitly static:

```go
class String {
    public operator String func as(int n)  { return Int.ToString(n); }
    public operator String func as(bool b) { return b ? "true" : "false"; }
}

let String s = 42 as String;
```

`as` is the only operator you can declare more than once, one per source type.

Conversions do not chain. If `A` converts to `B` and `B` to `C`, `a as C` will not compile. And they only point inward: converting a class *out* to a primitive is what a named method is for.

## 12. Text

`String` is a class from the standard library, and string literals have that type.

A literal is one static object, created once, never freed, never mutated. So writing `"hello"` in a loop allocates nothing, and returning a literal from a function that also returns freshly built strings is safe, because the reference counting knows to leave literals alone.

That also explains why **`String` has no `[]=`**. A string you were handed might be one of those shared immortal objects, so nothing may write through a `String` reference. Mutation lives in `StringBuilder`.

### Escapes

```
\n   \t   \r   \0   \'   \\   \"
```

That is the complete set. No `\x41`, no `\u`. Anything else after a backslash is an error.

A raw newline inside a string literal is an error too; the literal ends at the line.

### Interpolation

```go
let int n = 7;
let String s = $"n = {n}, twice = {n * 2}";
```

Any expression goes between the braces. Double a brace to write one literally: `$"{{literal}}"`.

The compiler picks the cheapest form for what it sees. One part is just that part's conversion. Two parts become a single concatenation. Three or more build through a `StringBuilder`, so a ten-part interpolation costs one growable buffer rather than nine intermediate strings.

There are no format specifiers inside the braces: no `{x:2}`, no padding, no precision. Interpolation converts, and that is all. For alignment or a fixed number of decimals, call `Format` inside the braces:

```go
let String s = $"pi = {Format.Double(pi, 4)}";
```

Keeping formatting in a library means it can grow and be type-checked, instead of becoming a second grammar living inside string literals.

If you drop the `$` and the string contains `{name}` where `name` is a real variable in scope, you get a warning. It only fires when the name resolves, so braces around anything else stay quiet.

### Converting to text

Where a string is required, values convert automatically: numbers, `char`, and `bool` have built-in conversions, and a class uses its own `String func ToString()`.

A class with no `ToString` used in an interpolation is an error naming exactly that signature, so the fix is a paste:

```go
class P {
    public int n;
    public String func ToString() { return $"P({self.n})"; }
}

let String s = $"{new P()}";
```

One warning worth knowing: `'a' + 'b'` adds codepoints, it does not join text. Convert a side with `as String`.

## 13. Handling Failure

Gata has no exceptions. A function that can fail says so in its signature, and the caller has to deal with it.

```go
throws int func Parse(String s) {
    if (s == null) { throw; }
    return 7;
}
```

`throws` goes before the return type. Underneath, the function returns a small struct holding a value and an error flag, and the compiler generates the check after every call. You never see that struct.

### `throw` carries no value

This is unusual if you are used to exceptions that hold error objects.

The reason: an error payload needs a type, and the only two candidates are bad. An exception object needs an allocation, and in a kernel, out-of-memory is exactly when you most need to report a failure and exactly when you cannot allocate. An error enum needs every library in the program to agree on one vocabulary.

So `throw;` means only "this failed." If you need to say *how* it failed, return a `Result[T, E]` union and match on it (Chapter 9).

What `throws` gives you over just returning a union is that the failure cannot be ignored. A union's `Err` case can be dropped on the floor; an unhandled `throws` call is a compile error.

### Three places a failing call can go

**Inside another `throws` function.** It propagates, and looks like an ordinary call:

```go
throws int func Outer(String s) {
    let int v = Parse(s);     // propagates on failure
    return v;
}
```

No `?` operator, no `try` at the call site. The signature already said this function can fail; repeating it at every call would be noise.

**Inside a `try` block:**

```go
try {
    let int a = Parse(s);
} catch {
    Console.PrintLine("caught");
}
```

`catch` binds nothing, because there is no error object to bind. `catch (e) { }` does not exist.

**Attached directly to the call**, which is the one you will use most:

```go
let int v = Parse(s) catch { assign 0; };
```

Anywhere else is an error.

### Why the third form exists

`try` introduces a scope, and that is wrong for the commonest case of all, which is to read one value and carry on:

```go
try {
    let String name = Console.InputLine();
    // everything using `name` is now stuck in here,
    // because `name` dies at the closing brace
} catch {
    Console.PrintLine("read failed");
}
```

Attaching the handler to the call leaves the declaration where it was:

```go
let String name = Console.InputLine() catch { assign "anonymous"; };
Console.PrintLine($"hello, {name}");         // still in scope
```

`assign` supplies the value and execution continues in the same scope. It is a separate keyword from `return` because inside a handler `return` still means "return from the enclosing function", and the two need to look different.

### Handler rules

Every path out of a handler must either `assign` a value, or leave some other way, through `return`, `throw`, `break`, or `continue`:

```go
let int port = Parse(s) catch {
    if (IsEmpty(s)) { assign 8080; }
    else            { assign 0; }
};

int func ReadPort(String s) {
    let int port = Parse(s) catch { return -1; };
    return port;
}

throws int func ReadPortOrFail(String s) {
    let int port = Parse(s) catch { throw; };
    return port;
}
```

A path that fell out of the bottom would leave the variable unset, so that is an error.

Handlers nest, and each `assign` belongs to its own declaration:

```go
let int x = Parse(a) catch {
    let int fallback = Parse(b) catch { assign 0; };   // fills fallback
    assign fallback;                                   // fills x
};
```

A handler on a call whose result you are discarding is pure control flow: there is nothing to `assign`, and trying is an error:

```go
Log.Flush() catch { debug "flush-failed"; };
```

And a `catch` on a call that cannot fail is an error rather than a no-op, so when a function stops being `throws` you find out where the dead handlers are.

### One restriction

A failing call cannot sit inside a larger expression:

```go
let int v = Parse(a) + Parse(b);        // error
let int w = f(Parse(a));                // error
let int z = c ? Parse(a) : 0;           // error
v += Parse(a);                          // error
```

```go
// instead
let int p = Parse(a) catch { assign 0; };
let int q = Parse(b) catch { assign 0; };
let int v = p + q;
```

The failure branch has to unwind the frame: release locals, run pending `defer`s, and either jump to a handler or return the failure. There is nowhere to put that halfway through evaluating a bigger expression, with some subexpressions computed into temporaries and others not.

The same reasoning covers arguments: in `Outer(Inner())`, `Inner` fails before `Outer` is entered, so a handler on `Outer` never sees it.

### What happens on the way out

When a `throw` fires, in order:

1. pending `defer` actions run, last-registered first;
2. the block's owned locals are released;
3. the failure reaches the handler, or the caller.

Steps 1 and 2 happen at every scope the unwind passes through, not just the innermost.

## 14. Cleanup with `defer`

`defer` runs a statement on every exit from the enclosing block:

```go
unsafe {
    let buf = alloc(1024 as usize) as char*;
    defer free(buf);
    // every path from here frees buf
}
```

Every exit means all of them: falling off the end, `return`, `break`, `continue`, and the error unwind from a `throw`.

Multiple `defer`s run in reverse order, last written first:

```go
void func Demo() {
    defer Console.PrintLine("first");
    defer Console.PrintLine("second");    // this one runs first
}
```

A block form works too:

```go
defer { Close(a); Close(b); }
```

Deferred statements run **before** the block's locals are released, so they can still use those locals.

A `defer` body cannot transfer control: no `return`, `break`, `continue`, `throw`, or `assign`. It runs on paths that are already leaving, so there is no target for it to jump to. It also cannot nest another `defer`, or be a declaration (`defer let x = 1;` would declare a variable that immediately goes out of scope).


*(Part III Systems and Part IV Reference chapters still being restructured.)*
