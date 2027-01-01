# Writing Flint

A film runs for 95 minutes. How long is that in hours and minutes? Let’s write a Flint program that tells us:

```console
$ printf '95\n' | flint run
1 h 35 min
```

You’ll need a text editor and a terminal. You don’t need to know Flint. We’ll start with one film, then plan a whole evening at the cinema.

1. [Your first program](#your-first-program): [calculate a running time](#hours-and-minutes) and [read a number from the terminal](#reading-a-line).
2. [Data types](#data-types): describe a film or a break.
3. [Lists](#lists): add up the minutes in a schedule.
4. [Modules](#modules): give the schedule its own file.
5. [Pattern matching](#pattern-matching): find the first film on the schedule.
6. [Functions](#functions): pass a rule to a function that counts films.
7. [Closures](#closures): choose the minimum running time.
8. [Error handling](#error-handling): check a number from the terminal.
9. [Pipelines](#pipelines): put the steps in the order they run.
10. [Generics](#generics): use one function for seat numbers and names.
11. [Recursion](#recursion): find the first seat that meets a condition.
12. [Dictionaries](#dictionaries): look up a booking by seat number.
13. [Sets](#sets): check whether someone has already arrived.
14. [Arrays](#arrays): lay out a row of seats.
15. [Immutability](#immutability): undo a change to the seating chart.
16. [Ownership](#ownership): see when Flint can reuse storage.
17. [Borrowing](#borrowing): read a ticket without keeping it.
18. [Callbacks](#callbacks): decide what to do with a valid seat number.
19. [Use expressions](#use-expressions): write a callback as the rest of a block.
20. [SQLite](#sqlite): look up a guest by seat number.
21. [Resource management](#resource-management): return a name and close the database.
22. [Concurrency](#concurrency): calculate ticket and snack sales independently.
23. [Tasks](#tasks): wait for two results and add them together.
24. [Parallel processing](#parallel-processing): process a list of screenings with a worker limit.
25. [Cancellation](#cancellation): stop a batch when a count is invalid.
26. [C interoperability](#c-interoperability): call a C pricing function from Flint.
27. [Libraries](#libraries): call the same rule from a C program.
28. [Builds](#builds): make and run a standalone executable.
29. [Cross-compilation](#cross-compilation): build for ARM64 Linux on an x86-64 computer.
30. [Testing your programs](#testing-your-programs): catch a mistake at the price change.
31. [Compiler errors and runtime traps](#compiler-errors-and-runtime-traps): find out why a program stopped.
32. [Organizing a project](#organizing-a-project): separate pricing from terminal input.
33. [Command-line arguments](#command-line-arguments): add a `--rates` option.
34. [The development workflow](#the-development-workflow): check, run and rebuild as you edit.
35. [Graphics with raylib](#graphics-with-raylib): follow a click through a tile editor.
36. [Hosting Flint in C](#hosting-flint-in-c): give SQLite a clock it can call.
37. [A box office report](#a-box-office-report): turn a list of showtimes into a sales total.

## Your first program

If you already have `flint` on your path, skip to [Create a project](#create-a-project).

On x86-64 Linux, install [Zig 0.17.1](https://ziglang.org/download/), a C compiler available as `cc` and the libc development files. From the root of the Flint repository, run:

```sh
zig build -Doptimize=fast
export PATH="$PWD/zig-out/bin:$PATH"
```

The first command builds Flint. The second lets you run `flint` from any directory in this terminal.

### Create a project

Create a project called `duration`. If you don't have Git installed, add `--vcs none` to the first command.

```sh
flint new duration
cd duration
flint check
flint run
```

You should see `Hello, world!`. Flint wrote the project name and version to `flint.toml` and the program to `src/main.fl`. `flint check` checks your code without building an executable. `flint run` builds it and runs it.

Open `src/main.fl` and change the greeting to `1 h 35 min`:

```flint
import flint/io

pub fn main() -> Nil {
  io.println("1 h 35 min")
}
```

Save the file. Run the program from `duration`, the directory that contains `flint.toml`:

```console
$ flint run
1 h 35 min
```

Flint starts at `main`. The words `pub fn` define a public function. The empty parentheses mean `main` takes no arguments. The braces enclose the code that runs when you call it.

`import flint/io` gives us the `io` module. Its `println` function prints the text between the quotes and starts a new line. It returns `Nil`, which means there’s no value we need to use. Since this call is the last expression in `main`, `main` returns `Nil` too. That’s what `-> Nil` tells us.

Change the text to `2 h 5 min`, save the file and run `flint run` again. Flint rebuilds the program each time you run it.

### Hours and minutes

So far, we’ve done the arithmetic ourselves. Let’s give Flint the number of minutes instead. Replace `src/main.fl` with this code:

```flint
import flint/int
import flint/io
import flint/string

fn duration(minutes: Int) -> String {
  let hours = minutes / 60
  let left = minutes % 60
  let start = string.append(int.to_string(hours), " h ")
  let end = string.append(int.to_string(left), " min")
  string.append(start, end)
}

pub fn main() -> Nil {
  io.println(duration(95))
}
```

Run `flint run`. You should see `1 h 35 min` again. This time, `duration(95)` does the work.

`duration` takes a whole number (`Int`) and returns text (`String`). We left off `pub` because we only call it from this file.

`let` gives a value a name. When `minutes` is `95`, the first two lines give us two parts of the same calculation:

| Expression | Value | What it counts |
| --- | --- | --- |
| `minutes / 60` | `1` | Complete hours |
| `minutes % 60` | `35` | Minutes left over |

`int.to_string` turns `1` into `"1"`. Then `string.append` joins `"1"` and `" h "` to make `"1 h "`. The space after `h` separates the two parts when the last line joins them. That line returns the finished string to `main`.

What will `duration(60)` return? Try it, then try `59`. At exactly 60 minutes, the hour count goes up and the remainder drops to zero. You should see `1 h 0 min` and `0 h 59 min`.

#### Fix a type error

Change the call to `duration("95")` and run the program. Flint stops before the program runs:

```text
src/main.fl:14:23: type mismatch: expected Int, got String
```

The numbers point to line 14, column 23. Find that spot in your file. Which type did `duration` expect? Which one did you give it?

The quotes make `"95"` a `String`. Remove them and run the program again. That fixes the call in our source file. When someone types `95` in a terminal, though, we get text. How do we turn it into an `Int`?

### Reading a line

Keep the imports and `duration` as they are. Replace just `main` with these two functions:

```flint
fn show_duration(line: String) -> Nil {
  case int.parse(line) {
    Ok(minutes) -> io.println(duration(minutes))
    Error(_) -> io.println("Enter a whole number of minutes.")
  }
}

pub fn main() -> Nil {
  case io.read_line() {
    Ok(line) -> show_duration(line)
    Error(_) -> io.println("Could not read a line.")
  }
}
```

Run `flint run`, type `125` and press Enter. You should see `2 h 5 min`. You can also send a line straight to the program with `printf` and a pipe (`|`):

```console
$ printf '95\n' | flint run
1 h 35 min
$ printf 'ninety\n' | flint run
Enter a whole number of minutes.
```

Both `io.read_line()` and `int.parse(line)` return a `Result`. A result can be `Ok(value)` if the operation worked or `Error(reason)` if it failed. A `case` expression picks the branch that matches the result. We use `_` when we don’t need the reason.

For `ninety`, **reading succeeds and parsing fails**. The first `case` we reach, in `main`, gets `Ok("ninety")`. It passes `"ninety"` to `show_duration`, where `int.parse` returns an error.

What happens if there’s no line to read? Compare these two runs:

```console
$ flint run < /dev/null
Could not read a line.
$ printf '\n' | flint run
Enter a whole number of minutes.
```

`/dev/null` gives us no input at all. The second command sends a blank line. Flint reads it as `Ok("")`, but the empty string contains no digits.

### Try it yourself

Run the program with `-5`. It’s a valid integer, but a film can’t have a negative running time. Change `show_duration` to reject negative numbers and still accept zero. Try `-5`, `0` and `61` before you look at the solution.

<details>
<summary>Check your solution</summary>

```flint
fn show_duration(line: String) -> Nil {
  case int.parse(line) {
    Ok(minutes) -> case minutes < 0 {
      True -> io.println("Minutes cannot be negative.")
      False -> io.println(duration(minutes))
    }
    Error(_) -> io.println("Enter a whole number of minutes.")
  }
}
```

The comparison gives us a `Bool`, either `True` or `False`. Only `-5` should print the warning. Zero passes the check because `0 < 0` is `False`. You should get `0 h 0 min` for `0` and `1 h 1 min` for `61`.

</details>

Next time, try writing a function that splits a distance in metres into kilometres and metres. Start with `1250` and aim for `1 km 250 m`. Which two calculations need to change? Check your answer with `999` and `1000` as well.

For another example of reading a number, see the [receipt calculator](examples/receipt/src/main.fl). It puts the arithmetic in a [separate module](examples/receipt/src/pricing.fl).

## Data types

You’re showing two films with a break in between. A film has a title and a running time. A break takes time too, but it doesn’t need a title. How can we describe both without making up a title for the break?

Keep the `duration` project. Save a copy of your first program outside `src` if you’d like to keep it. Replace `src/main.fl` with this program:

```flint
import flint/io

type Item {
  Film(String, Int)
  Break(Int)
}

fn minutes(item: Item) -> Int {
  case item {
    Film(_, length) -> length
    Break(length) -> length
  }
}

pub fn main() -> Nil {
  let opening = Film("The Lake", 95)
  let pause = Break(15)
  io.println_int(minutes(opening))
  io.println_int(minutes(pause))
}
```

Run it from the directory that contains `flint.toml`:

```console
$ flint run
95
15
```

`String` and `Int` come with Flint. We’ve defined a type of our own, `Item`. It has two **constructors**, `Film` and `Break`. A constructor makes a value. Both `Film("The Lake", 95)` and `Break(15)` make values of type `Item`, so we can pass either one to `minutes`.

The order of the fields matters. Try swapping `"The Lake"` and `95` in `main` and run the program again. Flint reports `expected String, got Int` because the first field in `Film(String, Int)` holds the title. Put the title back first before you continue.

### Taking a value apart

In `main`, `Film("The Lake", 95)` puts two values together. In `minutes`, the pattern `Film(_, length)` takes them apart. It ignores the title and gives the name `length` to `95`. The `Break` pattern only needs one field.

Try adding a third item, `Film("Night Train", 80)`. Print its length with `io.println_int`. You should get a third line containing `80` without changing `minutes`.

## Lists

How long will the whole evening take? We could add three calls to `minutes`, but we’d have to change the calculation every time we added a film. Let’s put the items in a list instead.

Add `import flint/list` below `import flint/io`. Keep `Item` and `minutes`. Replace `main` with these two functions:

```flint
fn total(items: List(Item)) -> Int {
  let lengths = list.map(items, minutes)
  list.fold(lengths, 0, fn(sum, length) { sum + length })
}

pub fn main() -> Nil {
  let evening = [Film("The Lake", 95), Break(15), Film("Night Train", 80)]
  io.println_int(total(evening))
}
```

```console
$ flint run
190
```

The square brackets make a list. All its elements have the same type. Here that’s `Item`, so the type of `evening` is `List(Item)`. A bare `15` wouldn’t fit in this list. `Break(15)` does.

### One result per item

`list.map(items, minutes)` calls `minutes` on each item in order. We pass the function itself, so there are no parentheses after `minutes`. The result is a new list, `[95, 15, 80]`. Its type is `List(Int)`.

### One result for the whole list

`list.fold` starts with `0` and keeps a running total. The small function `fn(sum, length) { sum + length }` takes the total so far and the next length. Its answer becomes the new total.

| Total so far | Next length | New total |
| --- | --- | --- |
| 0 | 95 | 95 |
| 95 | 15 | 110 |
| 110 | 80 | 190 |

What would `total([])` give you? Try it in place of `total(evening)`. With no items, `list.fold` never calls the function, so you get the starting value, `0`.

If you only need the total, you can skip building `lengths`. Replace the body of `total` with this line:

```flint
  list.map_reduce(items, 0, minutes, fn(sum, length) { sum + length })
```

`list.map_reduce` calls `minutes` on the first item, adds that length to the total and then moves to the next item. It makes one pass and returns `0` for an empty list. If both functions print, you’ll see their output alternate. Flint never combines separate `list.map` and `list.fold` calls automatically: in the original version, every call to `minutes` finishes before the first addition.

### Add a short film

Keep the line that defines `evening`. Replace the print call in `main` with these lines:

```flint
  let longer = [Film("Snow", 8), ..evening]
  io.println_int(total(longer))
  io.println_int(total(evening))
```

Predict both numbers before you run the program. `..evening` supplies the rest of the list after the short film. You get `198` and then `190` because building `longer` leaves `evening` unchanged.

## Modules

Our program now has two jobs. It works out how long a schedule lasts and it prints the answer. Let’s move the schedule into its own module so we can use it without printing anything.

Create `src/schedule.fl`. Here’s the whole file:

```flint
import flint/list

pub type Item {
  Film(String, Int)
  Break(Int)
}

fn minutes(item: Item) -> Int {
  case item {
    Film(_, length) -> length
    Break(length) -> length
  }
}

pub fn total(items: List(Item)) -> Int {
  let lengths = list.map(items, minutes)
  list.fold(lengths, 0, fn(sum, length) { sum + length })
}
```

Replace `src/main.fl` with this shorter file:

```flint
import flint/io
import schedule

pub fn main() -> Nil {
  let first = schedule.Film("The Lake", 95)
  let second = schedule.Film("Night Train", 80)
  let evening = [first, schedule.Break(15), second]
  io.println_int(schedule.total(evening))
}
```

Run `flint run`. You should still get `190` for the two films and the break.

`import schedule` tells Flint to look for `src/schedule.fl`. Each file has its own imports. Only `schedule` uses `list.map` and `list.fold`, so only `schedule.fl` needs `import flint/list`.

### What should be public?

`main` needs to build a schedule and ask for its total. That’s why we wrote `pub type Item` and `pub fn total`. The public type lets `main` use `schedule.Film` and `schedule.Break`. We can keep `minutes` private because only `total` calls it.

Add `io.println_int(schedule.minutes(first))` after the last print call in `main`. Run the program and look for `private declaration 'schedule.minutes'`. Remove that line. How could you print the length of the first film using only the public function?

<details>
<summary>Check your answer</summary>

`schedule.minutes` is private. Pass a list with one item to `schedule.total` instead: `io.println_int(schedule.total([first]))` prints `95`. Remove the extra print call before moving on.

</details>

## Pattern matching

Suppose the doors open 10 minutes before the first film. We’ll put `Break(10)` at the start of the schedule. If someone asks what’s showing first, we still want to tell them the film’s title.

Add this function to the end of `src/schedule.fl`:

```flint
pub fn first_film(items: List(Item)) -> String {
  case items {
    [] -> "No films scheduled"
    [Film(title, _), ..] -> title
    [Break(_), ..rest] -> first_film(rest)
  }
}
```

In `src/main.fl`, keep the imports and the lines that define `first`, `second` and `evening`. Replace the print call with these lines:

```flint
  let early = [schedule.Break(10), ..evening]
  io.println(schedule.first_film(early))
  io.println(schedule.first_film([schedule.Break(10)]))
  io.println(schedule.first_film([]))
```

```console
$ flint run
The Lake
No films scheduled
No films scheduled
```

### Follow the first call

The pattern `[first, ..rest]` matches any non-empty list. It gives us the first item and a list of everything after it. We can put a more specific pattern where `first` goes.

1. The first item in `early` is `Break(10)`. The pattern `[Break(_), ..rest]` ignores the length of the break and names the remaining list `rest`.
2. `first_film(rest)` calls the same function again. This time the list starts with `Film("The Lake", 95)`.
3. `[Film(title, _), ..]` keeps the title. `_` ignores the running time and `..` ignores the remaining items. The function returns `"The Lake"`.

Calling a function from inside itself is called **recursion**. Each time we skip a break, the list gets shorter. Even if every item is a break, we’ll eventually reach `[]`.

Try removing the `[]` branch and run the program. Look for `non-exhaustive case` before the long type name in the error message. It means there’s a value that none of the patterns match. Here, both remaining patterns need a first item, so neither can match an empty list. Restore the branch and run the program again.

### Count only the films

Write `schedule.film_count` without looking back at `first_film`. A break adds nothing to the count. A film adds one, and you still need to check the rest of the list. Try an empty list, a list of breaks and `early`. You should get `0`, `0` and `2`.

<details>
<summary>Check your solution</summary>

Add this function to `src/schedule.fl`:

```flint
pub fn film_count(items: List(Item)) -> Int {
  case items {
    [] -> 0
    [Film(_, _), ..rest] -> 1 + film_count(rest)
    [Break(_), ..rest] -> film_count(rest)
  }
}
```

In `main`, try `io.println_int(schedule.film_count(early))`. Unlike `first_film`, this function keeps going after it finds a film. Otherwise it would miss `"Night Train"`.

</details>

Next time, bring back the `duration` function from [Hours and minutes](#hours-and-minutes). Add it to `src/main.fl` along with the imports for `flint/int` and `flint/string`. Use it to print the length of `early` in hours and minutes. Remember to include the time before the first film. You should get `3 h 20 min`.

## Functions

How many films run for at least 90 minutes? We could write a new counting function for every question we have about the films. Instead, let’s write one function that counts films and give it a rule to decide which ones count.

Keep `src/schedule.fl` from [Modules](#modules). It’s fine to leave `first_film` and `film_count` in place. Add this function at the end of the file:

```flint
pub fn count_films(items: List(Item), matches: fn(Int) -> Bool) -> Int {
  list.fold(items, 0, fn(count, item) {
    case item {
      Break(_) -> count
      Film(_, length) -> case matches(length) {
        True -> count + 1
        False -> count
      }
    }
  })
}
```

Look at the second parameter, `matches: fn(Int) -> Bool`. It tells us what kind of function to pass in. Give that function a running time and it must answer `True` or `False`. The final `-> Int` belongs to `count_films` itself. It returns the count.

Replace `src/main.fl` with this file:

```flint
import flint/io
import schedule

fn at_least_90(length: Int) -> Bool {
  length >= 90
}

pub fn main() -> Nil {
  let first = schedule.Film("The Lake", 95)
  let second = schedule.Film("Night Train", 80)
  let evening = [first, schedule.Break(15), second]
  io.println_int(schedule.count_films(evening, at_least_90))
}
```

```console
$ flint run
1
```

### Passing a function and calling it

In `main`, we pass `at_least_90` to `count_films`. Inside `count_films`, we call it by its local name, `matches`. The first call, `matches(95)`, gives us `True`, so the count goes up to one. We skip the break. The last call, `matches(80)`, gives us `False`, so the count stays at one.

Try passing `at_least_90(95)` instead of `at_least_90`. Why won’t Flint accept it? The parentheses make the call right away. The answer is a `Bool`, and `count_films` still needs a function it can call for each film. Remove `(95)` before you continue.

### Try a different rule

Count films that run for less than 20 minutes. The break lasts 15 minutes. Should it count? Try the rule on `evening`, then add an eight-minute film.

<details>
<summary>Check your answer</summary>

Add this function above `main`:

```flint
fn under_20(length: Int) -> Bool {
  length < 20
}
```

Replace the print call in `main` with these lines:

```flint
  io.println_int(schedule.count_films(evening, under_20))
  let longer = [schedule.Film("Snow", 8), ..evening]
  io.println_int(schedule.count_films(longer, under_20))
```

You should get `0` and `1`. The `Break` branch returns the count unchanged without calling `under_20`.

</details>

## Closures

Suppose you want to try several minimum running times. Rather than write `at_least_80`, `at_least_90` and `at_least_100`, let’s write a function that makes the rule for us.

Keep the imports in `src/main.fl` and replace everything below them with this code:

```flint
fn at_least(minimum: Int) -> fn(Int) -> Bool {
  fn(length) { length >= minimum }
}

pub fn main() -> Nil {
  let first = schedule.Film("The Lake", 95)
  let second = schedule.Film("Night Train", 80)
  let evening = [first, schedule.Break(15), second]
  let long = at_least(90)
  let both = at_least(80)
  io.println_int(schedule.count_films(evening, long))
  io.println_int(schedule.count_films(evening, both))
}
```

Before you run it, decide whether the second count includes *Night Train*. It runs for exactly 80 minutes.

```console
$ flint run
1
2
```

`at_least(90)` returns a function. That function takes `length` as its argument, but it also uses `minimum` from the surrounding function. We call this a **closure**. It keeps the value of `minimum` after `at_least` returns.

We made two closures. Calling `long(80)` compares `80 >= 90`. Calling `both(80)` compares `80 >= 80`. The second comparison is true because `>=` includes equality. Making the second closure didn’t change the first one.

You can also make a closure where you need it. Replace the four lines starting at `let long` with one line:

```flint
  io.println_int(schedule.count_films(evening, at_least(95)))
```

Try `95`, then `96`. The count drops from one to zero. Why does `at_least(95)` work here when `at_least_90(95)` gave us a type error? Check the return type of each function.

## Error handling

Let’s read the minimum from the terminal. There are two ways a line can go wrong. `ninety` isn’t an integer. `-5` is an integer, but we don’t want a negative minimum. We’ll give each problem its own message.

Add `import flint/int` to `src/main.fl`. Keep `at_least` and add these functions above `main`:

```flint
fn check_minimum(n: Int) -> Result(Int, String) {
  case n < 0 {
    True -> Error("The minimum cannot be negative.")
    False -> Ok(n)
  }
}

fn parse_minimum(line: String) -> Result(Int, String) {
  case int.parse(line) {
    Ok(n) -> check_minimum(n)
    Error(_) -> Error("Enter a whole number of minutes.")
  }
}
```

Read `Result(Int, String)` as two possibilities. `Ok` carries an `Int` we can use to make a rule. `Error` carries a `String` we can show to the person running the program. Neither function prints anything. The caller decides what to do with the result.

Add `import flint/process` and replace `main` with this function:

```flint
pub fn main() -> Nil {
  let first = schedule.Film("The Lake", 95)
  let second = schedule.Film("Night Train", 80)
  let evening = [first, schedule.Break(15), second]
  let status = case io.read_line() {
    Error(_) -> {
      io.println_error("Could not read a line.")
      1
    }
    Ok(line) -> case parse_minimum(line) {
      Error(message) -> {
        io.println_error(message)
        1
      }
      Ok(n) -> {
        io.println_int(schedule.count_films(evening, at_least(n)))
        0
      }
    }
  }
  process.set_exit_status(status)
}
```

```console
$ printf '90\n' | flint run
1
$ printf 'ninety\n' | flint run
Enter a whole number of minutes.
$ printf '%s\n' '-5' | flint run
The minimum cannot be negative.
```

### A count of zero is a success

The shell ignores the value returned by `main`. `process.set_exit_status` tells it how the program finished: `0` when we have an answer and `1` when something went wrong. The call lets the program finish normally. `io.println_error` sends a message to standard error, keeping it separate from the count on standard output.

In your shell, `echo $?` prints the status of the command you just ran. Try these commands in order:

```console
$ printf '100\n' | flint run
0
$ echo $?
0
$ printf 'oops\n' | flint run
Enter a whole number of minutes.
$ echo $?
1
```

The first zero is the number of films that ran for at least 100 minutes. The second zero tells us the program finished successfully. Try a minimum of `0`. What should the count and exit status be? Both films qualify, so you should see `2` followed by `0`.

## Pipelines

Read this call from the inside out: `io.println_int(schedule.count_films(evening, at_least(n)))`. We start with the schedule, count the films that meet the minimum and print the count. A pipeline lets us write those steps in that order.

In the `Ok(n)` branch of `main`, replace just the print call with these lines. Keep the `0` that follows it.

```flint
        evening
        |> schedule.count_films(at_least(n))
        |> io.println_int
```

The pipe operator `|>` passes the value on its left as the **first argument** to the function on its right. The first step calls `schedule.count_films(evening, at_least(n))`. The second passes the resulting `Int` to `io.println_int`. Try `90` again. You should still get `1`.

### Pass a result along

What happens if the value on the left is a `Result`? The pipe passes the whole result along, including an error. We need a function that knows what to do with it.

Add `import flint/result` to `src/main.fl`. Replace `parse_minimum` with this version:

```flint
fn parse_minimum(line: String) -> Result(Int, String) {
  int.parse(line)
  |> result.map_error(fn(_) { "Enter a whole number of minutes." })
  |> result.try(check_minimum)
}
```

`result.map_error` turns the parser’s `Error(Nil)` into an error with a message and leaves a successful result alone. `result.try` calls `check_minimum` only when it gets `Ok(n)`. If it gets an error, it returns that error unchanged.

Which inputs reach `check_minimum`? Make a prediction, then run the same three commands from [Error handling](#error-handling).

| Input | After `result.map_error` | After `result.try` |
| --- | --- | --- |
| `90` | `Ok(90)` | `Ok(90)` |
| `ninety` | `Error("Enter a whole number of minutes.")` | Same error |
| `-5` | `Ok(-5)` | `Error("The minimum cannot be negative.")` |

### Does the order matter?

Swap the two lines that start with `|>` in `parse_minimum`. Run `flint check`. Why does it reject the change?

<details>
<summary>Check your answer</summary>

`result.try` needs the same error type on both sides. `int.parse` returns `Error(Nil)` on failure, while `check_minimum` returns an error with a `String`. Move `result.map_error` back before `result.try` so the types match.

</details>

Try changing the program to count films that run for **at most** the number of minutes you enter. Keep the same input checks. Test `79`, `80` and `95`. You should get `0`, `1` and `2`. Which part of the program can you leave alone when the rule changes?

## Generics

The films are booked. Now we need to seat the audience. We have a list of available seats and a waiting list of names. How do we get the first item from either list?

Let’s start a second project so we can keep the film schedule. From the `duration` directory, run:

```sh
cd ..
mkdir -p tickets/src
cd tickets
```

Create `flint.toml` with one line:

```toml
name = "tickets"
```

In `src/main.fl`, write a function that takes a list and a value to use if the list is empty:

```flint
import flint/io

fn first_or(items: List(a), fallback: a) -> a {
  case items {
    [] -> fallback
    [first, .._] -> first
  }
}

pub fn main() -> Nil {
  let seats = [12, 7, 19]
  let waiting = ["Mina", "Sam"]
  io.println_int(first_or(seats, 0))
  io.println(first_or(waiting, "No one waiting"))
}
```

```console
$ flint run
12
Mina
```

`first_or` is a **generic function**. The lowercase `a` stands for a type. It appears three times in the signature because the list elements, the fallback and the answer must all have the same type.

| Call | What `a` stands for | Answer |
| --- | --- | --- |
| `first_or(seats, 0)` | `Int` | `12` |
| `first_or(waiting, "No one waiting")` | `String` | `"Mina"` |

Flint works out the type separately for each call. Try `first_or(seats, "None")`. Even though `seats` has three items, Flint rejects the call. The function promises to return an `Int` for this list, and `"None"` would break that promise if the list were empty.

### What does zero mean?

Change the first print call to `io.println_int(first_or([], 0))`. You get `0`. Now try `first_or([0], 42)`. You get `0` again, this time from the list itself. If seat zero is a real seat, how could we tell the two answers apart?

## Recursion

Someone wants the first available seat numbered 10 or higher. The seats are in the order we’d like to offer them, so `[7, 19, 12]` should give us `19`. We’ll use `Ok` for a seat and `Error(Nil)` when no seat qualifies. That leaves every integer available as a seat number.

Keep `import flint/io` in `src/main.fl`. Replace everything below it with this code:

```flint
fn find_seat(seats: List(Int), minimum: Int) -> Result(Int, Nil) {
  case seats {
    [] -> Error(Nil)
    [seat, ..rest] -> case seat >= minimum {
      True -> Ok(seat)
      False -> find_seat(rest, minimum)
    }
  }
}

pub fn main() -> Nil {
  case find_seat([7, 19, 12], 10) {
    Ok(seat) -> io.println_int(seat)
    Error(_) -> io.println("No seat available")
  }
}
```

```console
$ flint run
19
```

We used recursion in [Pattern matching](#pattern-matching) to skip breaks. Here we skip seats. The first call checks `7`. It’s too low, so the next call gets `[19, 12]` and the same minimum, `10`. The second call returns `Ok(19)` without checking `12`.

### When does the search stop?

There are two ways to stop: find a suitable seat or run out of seats. The only branch that calls `find_seat` again passes `rest`. That list is one item shorter, so even a search that never finds a seat finishes.

Try a minimum of `20`. Write down the list each call receives before you run the program. You should have four lists, including the empty one:

```text
[7, 19, 12]
[19, 12]
[12]
[]
```

The program prints `No seat available`. Now compare `find_seat([0], 0)` with `find_seat([], 0)`. The first gives `Ok(0)` and the second gives `Error(Nil)`. We no longer need a special number to mean “no seat”.

### Find the first match in any list

Can you use the same search to find the first film that runs for at least 90 minutes? Write a function called `find` that takes a `List(a)` and a rule of type `fn(a) -> Bool`. Return `Result(a, Nil)`. Try it with seat numbers first, then with the running times `[80, 95, 100]`.

<details>
<summary>Check your solution</summary>

Replace `find_seat` with this function:

```flint
fn find(items: List(a), matches: fn(a) -> Bool) -> Result(a, Nil) {
  case items {
    [] -> Error(Nil)
    [first, ..rest] -> case matches(first) {
      True -> Ok(first)
      False -> find(rest, matches)
    }
  }
}
```

In `main`, replace the call to `find_seat` with `find([7, 19, 12], fn(n) { n >= 10 })`. You should still see `19`. The call `find([80, 95, 100], fn(n) { n >= 90 })` gives `Ok(95)`. Only the list and the rule changed.

</details>

## Dictionaries

Mina has booked seat 19. When someone shows us a ticket for that seat, we want the name on the booking. A **dictionary** lets us look up a value by a key. Here the key is the seat number and the value is the name.

Replace `src/main.fl` in `tickets` with this file:

```flint
import flint/dict
import flint/io

fn guest(bookings: Dict(Int, String), seat: Int) -> String {
  case dict.get(bookings, seat) {
    Ok(name) -> name
    Error(_) -> "Available"
  }
}

pub fn main() -> Nil {
  let bookings = dict.new()
    |> dict.insert(19, "Mina")
    |> dict.insert(7, "Sam")
  io.println(guest(bookings, 19))
  io.println(guest(bookings, 12))
}
```

```console
$ flint run
Mina
Available
```

`dict.new()` creates an empty dictionary. The first `dict.insert` associates seat `19` with `"Mina"`. Flint infers that the keys are integers and the values are strings. The next call adds a booking for seat `7`.

`dict.get` returns a `Result`. For seat `19`, we get `Ok("Mina")`. For seat `12`, we get `Error(Nil)`. The word `Available` comes from `guest`. We didn’t store it in the dictionary.

### Change a booking

Mina gives her ticket to Jo. Keep the lines that create `bookings` and replace the print calls with these lines:

```flint
  let updated = dict.insert(bookings, 19, "Jo")
  io.println(guest(updated, 19))
  io.println(guest(bookings, 19))
  io.println(guest(updated, 7))
```

Predict all three names. A key can have only one value in a given dictionary. Inserting another name for seat `19` replaces the old name in `updated`. The original `bookings` still has Mina’s name. Seat `7` hasn’t changed. You should see `Jo`, `Mina` and `Sam`.

Sam cancels. Add `let cancelled = dict.delete(updated, 7)` and look up seats `7` and `19` in `cancelled`. You should get `Available` and `Jo`. Which dictionary would you use to undo the cancellation?

## Sets

At the door, we need to know whether we’ve already scanned a ticket. We only need a yes or no for each seat number. A **set** keeps track of which values are present. Each value can appear only once.

For now, assume every ticket has a booking. Replace `src/main.fl` with this program:

```flint
import flint/io
import flint/set

fn status(arrivals: Set(Int), seat: Int) -> String {
  case set.contains(arrivals, seat) {
    True -> "Already scanned"
    False -> "Welcome"
  }
}

pub fn main() -> Nil {
  let empty = set.new()
  let arrivals = set.insert(empty, 19)
  io.println(status(empty, 19))
  io.println(status(arrivals, 19))
  io.println(status(arrivals, 7))
}
```

```console
$ flint run
Welcome
Already scanned
Welcome
```

`set.contains` returns a `Bool`. Checking a ticket doesn’t record an arrival. We have to keep the set that `set.insert` returns for the next check.

### Scan the same ticket twice

Add these lines before the closing brace of `main`:

```flint
  let twice = set.insert(arrivals, 19)
  let left = set.delete(twice, 19)
  io.println(status(left, 19))
```

What would you expect if the set kept two copies of `19`? Run the program. The last line says `Welcome`. Inserting `19` twice still leaves just one entry, so one deletion removes it.

### Check a booking at the door

Bring the dictionary and the set together. Write a function that takes the bookings, the arrivals and a seat number. If there’s no booking, return `No booking`. If the ticket has already been scanned, return `Already scanned`. Otherwise, return the guest’s name.

Try it with Mina in seat 19 and Sam in seat 7. Only Mina has arrived. Check seats `19`, `7` and `12` before looking at the solution.

<details>
<summary>Check your solution</summary>

Add `import flint/dict` to the imports. Replace `status` and `main` with these functions:

```flint
fn check(bookings: Dict(Int, String), arrivals: Set(Int), seat: Int) -> String {
  case dict.get(bookings, seat) {
    Error(_) -> "No booking"
    Ok(name) -> case set.contains(arrivals, seat) {
      True -> "Already scanned"
      False -> name
    }
  }
}

pub fn main() -> Nil {
  let bookings = dict.new()
    |> dict.insert(19, "Mina")
    |> dict.insert(7, "Sam")
  let arrivals = set.insert(set.new(), 19)
  io.println(check(bookings, arrivals, 19))
  io.println(check(bookings, arrivals, 7))
  io.println(check(bookings, arrivals, 12))
}
```

You should see `Already scanned`, `Sam` and `No booking`. Checking the dictionary first means an unbooked seat can never get a welcome, even if its number is in `arrivals`.

</details>

Try the program again after Sam arrives. Keep the original set and make a new one that includes seat `7`. Check Sam’s ticket against both sets. Which one would you pass to the next person working at the door?

## Arrays

The front row has four seats, numbered 1 to 4. We want to show every seat on a seating chart, including the empty ones. An **array** gives us a fixed number of positions, each holding a value of the same type.

Replace `src/main.fl` in the `tickets` project with this file:

```flint
import flint/array
import flint/io

fn label(row: Array(String), seat: Int) -> String {
  case array.get(row, seat - 1) {
    Ok(name) -> name
    Error(_) -> "No such seat"
  }
}

pub fn main() -> Nil {
  let row = array.new(4, "Available")
  io.println_int(array.length(row))
  io.println(label(row, 4))
  io.println(label(row, 5))
}
```

```console
$ flint run
4
Available
No such seat
```

`array.new(4, "Available")` puts the same string in all four positions. The number we use to look up a position is its **index**. Flint starts counting at zero, so `label` subtracts one from the number on the ticket.

| Seat number | 1 | 2 | 3 | 4 |
| --- | --- | --- | --- | --- |
| Array index | 0 | 1 | 2 | 3 |

`array.get` returns `Ok(value)` for a position in the array and `Error(Nil)` for an index outside it. Try seat `0`. Which index does `label` ask for? It asks for `-1`, so you should see `No such seat`.

### Book a seat

Mina wants seat 2. Keep the line that creates `row` and replace the three print calls with this `case` expression:

```flint
  case array.set(row, 1, "Mina") {
    Ok(booked) -> io.println(label(booked, 2))
    Error(_) -> io.println("Could not book that seat")
  }
```

Run `flint run`. You should see `Mina`. `array.set` takes an index, just like `array.get`. On success, it gives us the updated array inside `Ok`. Try index `4`. You should see the error message because the last index is `3`.

## Immutability

Sam asks for seat 4, then changes his mind. How can we undo Sam’s booking without losing Mina’s?

Keep the imports and `label` from [Arrays](#arrays). Replace `main` with this function:

```flint
pub fn main() -> Nil {
  let empty = array.new(4, "Available")
  let morning = array.set_or_keep(empty, 1, "Mina")
  let afternoon = array.set_or_keep(morning, 3, "Sam")
  io.println(label(afternoon, 4))
  io.println(label(morning, 4))
  io.println(label(morning, 2))
}
```

Before you run it, write down the names you expect to see. Which version of the row includes both bookings?

```console
$ flint run
Sam
Available
Mina
```

The row is **immutable**. Making `afternoon` leaves `morning` as it was. To undo the last booking, we can go back to using `morning`. We don’t need to remember what was in seat 4 or write it back ourselves.

We used `array.set_or_keep` because we know the positions on this chart. It returns an array directly. If the index is outside the array, it returns the original array. Use `array.set` when you need to tell someone that a booking failed.

### Make a different booking

Jo wants seat 1. Start from the version where Mina has a seat and Sam doesn’t. Add a line to create `evening`, then print the labels for seats 1, 2 and 4.

<details>
<summary>Check your solution</summary>

Add these lines at the end of `main`, before the closing brace:

```flint
  let evening = array.set_or_keep(morning, 0, "Jo")
  io.println(label(evening, 1))
  io.println(label(evening, 2))
  io.println(label(evening, 4))
```

The last three lines should say `Jo`, `Mina` and `Available`. If you see `Sam`, check which row you passed to `array.set_or_keep`.

</details>

## Ownership

Does Flint have to copy all four seats every time we change one booking? It depends on whether anything else still needs the old row.

Keep `label` and the imports. This time we only want the finished chart. Replace `main` with this function:

```flint
pub fn main() -> Nil {
  let empty = array.new(4, "Available")
  let morning = array.set_or_keep(empty, 1, "Mina")
  let afternoon = array.set_or_keep(morning, 3, "Sam")
  io.println(label(afternoon, 4))
}
```

Run the program. It prints `Sam`. Now find the last place we use `morning`. It’s the call that makes `afternoon`. We don’t need `morning` after that call.

Flint keeps track of who still needs a value. An **owner** keeps the value alive. Several owners can share the same storage. Flint’s compiler arranges for the program to release each reference when it’s no longer needed. You don’t have to free the row yourself.

When the native program updates an array, it checks how many references to the array remain. If the update has the only one, it can reuse the space and change just one position. If the old row is still shared, the program copies the array before changing the booking.

### Keep the old row

Add `io.println(label(morning, 4))` after the call that prints Sam’s name. Predict the second line, then run the program again.

You should see `Sam` followed by `Available`. The call that makes `afternoon` is no longer the last use of `morning`. Flint has to preserve the old row for the second print call.

The output tells us which values survived. It doesn’t tell us how many copies the program made. If you’re curious about the storage check, see [`try_array_set` in the runtime](src/runtime.c).

Try moving the call that prints `morning` to just **before** the line that creates `afternoon`. Which call now uses `morning` for the last time? You should see `Available` and then `Sam`. The update can reuse the row again if no other owner needs it.

## Borrowing

An usher needs to read the seat number on a ticket. We want the function that reads it to promise that it won’t keep the ticket after the call. Flint lets us put that promise in the function’s signature with `@borrow`.

Replace `src/main.fl` with this file:

```flint
import flint/io

type Ticket {
  Ticket(String, Int)
}

fn seat_number(@borrow ticket: Ticket) -> Int {
  case ticket {
    Ticket(_, seat) -> seat
  }
}

fn guest_name(ticket: Ticket) -> String {
  case ticket {
    Ticket(name, _) -> name
  }
}

pub fn main() -> Nil {
  let ticket = Ticket("Mina", 2)
  io.println_int(seat_number(ticket))
  io.println(guest_name(ticket))
}
```

```console
$ flint run
2
Mina
```

The caller writes `seat_number(ticket)` as usual. Inside `seat_number`, the function can read the ticket for the duration of the call. It returns a copy of the integer `2`. That number doesn’t need the ticket to stay alive.

### What can leave the function?

The two functions look almost the same. Why doesn’t `guest_name` borrow the ticket too? Try adding `@borrow` before `ticket` in the `guest_name` parameter list. Save the file and run `flint run`.

Flint reports that the borrowed value escapes. The name is a `String`, and returning the field directly would let the caller keep a reference to part of the borrowed ticket. Flint rejects that return even though `main` only wants to print the name.

Remove `@borrow` from `guest_name` and run the program again. The ordinary parameter lets the function return the name. You don’t need to mark a parameter `@borrow` just to use the same value twice. The annotation limits what the function can keep or pass on.

### Check the row

Write a function called `in_front_row` that borrows a ticket and returns a `Bool`. Seats 1 through 4 are in the front row. Call `seat_number` rather than taking the ticket apart again. Try seats `0`, `1`, `4` and `5`.

<details>
<summary>Check your solution</summary>

Add this function above `main`:

```flint
fn in_front_row(@borrow ticket: Ticket) -> Bool {
  let seat = seat_number(ticket)
  case seat < 1 {
    True -> False
    False -> seat <= 4
  }
}
```

Add these lines just after `let ticket = Ticket("Mina", 2)` in `main`:

```flint
  case in_front_row(ticket) {
    True -> io.println("Front row")
    False -> io.println("Check the seat number")
  }
```

Change the number on Mina’s ticket for each run. Only `1` and `4` from the four test cases should print `Front row`. The function passes the ticket to another borrower and returns only the answer to the comparison.

</details>

## Callbacks

The ticket desk gets a seat number as text. Before we look up a booking, we need to know whether the text is a number and whether that number is in the front row. Let’s do those checks once and let the caller decide what happens next.

Replace `src/main.fl` in `tickets` with this program:

```flint
import flint/int
import flint/io

fn with_seat(text: String, @noescape next: fn(Int) -> String) -> String {
  case int.parse(text) {
    Error(_) -> "Enter a number"
    Ok(seat) -> case seat < 1 {
      True -> "No such seat"
      False -> case seat > 4 {
        True -> "No such seat"
        False -> next(seat)
      }
    }
  }
}

fn booking(text: String) -> String {
  with_seat(text, fn(seat) {
    case seat {
      2 -> "Mina"
      _ -> "Available"
    }
  })
}

pub fn main() -> Nil {
  io.println(booking("2"))
  io.println(booking("3"))
  io.println(booking("5"))
  io.println(booking("two"))
}
```

```console
$ flint run
Mina
Available
No such seat
Enter a number
```

The function we pass to `with_seat` is a **callback**. We give it the name `next` in the parameter list. `with_seat` decides when to call it. For `"2"`, it calls `next(2)` and returns `"Mina"`. For `"two"`, parsing fails before the callback gets a turn.

`@noescape` means `with_seat` can’t keep `next` for later. It says nothing about how many times the callback runs. Here, only one branch calls `next`, and it calls it once.

### See which calls get through

Add `io.println_int(seat)` just before `case seat` in `booking`. Predict where the numbers will appear, then run the program. You should see `2` before `Mina` and `3` before `Available`. Neither error message should have a number before it. Remove the extra print call.

## Use expressions

In `booking`, most of the work happens inside `fn(seat) { ... }`. Flint lets us write that callback as the rest of the function body. Replace just `booking` with this version:

```flint
fn booking(text: String) -> String {
  use seat <- with_seat(text)
  case seat {
    2 -> "Mina"
    _ -> "Available"
  }
}
```

Run `flint run` again. You should get the same four lines. Compare the two versions:

| In the original call | In the `use` expression |
| --- | --- |
| `with_seat(text, …)` | `with_seat(text)` takes the callback as its last argument, supplied by `use`. |
| `fn(seat)` | The name to the left of `<-` is the callback parameter. |
| The code inside the callback’s braces | The rest of the block becomes the callback body. |

It’s tempting to read `use seat <- with_seat(text)` as “put the answer from `with_seat` in `seat`”. Check the types. `with_seat` returns a `String`, but `seat` is an `Int`. It’s the number passed to `next`.

### Try a different callback

Write `index(text: String) -> String` using `with_seat`. For a valid seat, return its array index as text. For invalid input, keep the messages from `with_seat`. Try `"1"`, `"4"` and `"0"`.

<details>
<summary>Check your solution</summary>

Add this function above `main`:

```flint
fn index(text: String) -> String {
  use seat <- with_seat(text)
  int.to_string(seat - 1)
}
```

In `main`, try `io.println(index("1"))` and change the input for each run. You should see `0`, `3` and `No such seat`. For `"0"`, `with_seat` skips the subtraction entirely.

</details>

## SQLite

So far we’ve written Mina’s seat number directly into a `case` expression. Let’s put the bookings in a table and ask SQLite for the name that goes with a seat.

You’ll need Clang and the SQLite development files. On Debian, the packages are `clang` and `libsqlite3-dev`. Use `flint run` for these examples. The interpreter can’t call SQLite.

Copy `c/sqlite_shim.h`, `c/sqlite_shim.c` and `src/sqlite.fl` from `examples/directory` into `tickets/`, then replace `tickets/flint.toml` with this file:

```toml
name = "tickets"

[c.sqlite_shim]
headers = ["c/sqlite_shim.h"]
sources = ["c/sqlite_shim.c"]
pkg_config = "sqlite3"
```

The header and C source wrap SQLite in scalar C calls, and `pkg_config` discovers the installed `sqlite3` library. We’ll call those functions through `src/sqlite.fl`.

Replace `src/main.fl` with this program. We’ll start with a seat number we already know so we can concentrate on the query.

```flint
import flint/io
import flint/process
import flint/result
import sqlite

@no_suspend
fn booking(seat: Int) -> Result(String, sqlite.Error) {
  use db <- sqlite.with_connection(":memory:")
  let create = "CREATE TABLE bookings(seat INTEGER PRIMARY KEY, name TEXT)"
  let fill = "INSERT INTO bookings VALUES (2, 'Mina'), (4, 'Sam')"
  use _ <- result.try(sqlite.exec(db, create))
  use _ <- result.try(sqlite.exec(db, fill))

  let query = "SELECT name FROM bookings WHERE seat = ?"
  use stmt <- sqlite.with_statement(db, query)
  let bound = sqlite.bind_int(stmt, 1, seat)
  use _ <- result.try(result.map_error(bound, sqlite.BindFailed))
  sqlite.query_string(stmt)
}

@native_only @no_suspend
pub fn main() -> Nil {
  let status = case booking(2) {
    Ok(name) -> { io.println(name) 0 }
    Error(sqlite.NoRow) -> { io.println("Available") 0 }
    Error(_) -> { io.println_error("Could not check the booking") 1 }
  }
  process.set_exit_status(status)
}
```

```console
$ flint run
Mina
```

`":memory:"` gives us a fresh database for this connection. `create` describes the two columns and `fill` adds two rows. The bookings disappear when the connection closes, so you can run the example again without clearing the table.

`sqlite.exec` returns `Ok(Nil)` on success. As in [Pipelines](#pipelines), `result.try` calls the next function only on success. In `use _ <- result.try(...)`, the underscore ignores `Nil`. An error still stops the remaining steps.

### Give the query a seat number

`sqlite.with_statement` prepares the query for execution. The `?` marks a spot for a value. `sqlite.bind_int(stmt, 1, seat)` puts the seat number in the first spot. The `1` is the position of the question mark, even when the ticket says seat 2 or 4.

If binding fails, `sqlite.bind_int` gives us an error string. `result.map_error` wraps it in `sqlite.BindFailed` so that `booking` can return the same error type at every step. Finally, `sqlite.query_string` reads the first column of the first row.

Try `booking(4)` and `booking(3)`. You should see `Sam` and `Available`. What would `booking(5)` print? The table has no row for either 3 or 5. Only the seat check from the previous chapter knows that seat 5 doesn’t exist.

### Why the annotations?

`@native_only` tells Flint that `main` needs the native thread to call SQLite. Flint infers this restriction for the private `booking` function. `@no_suspend` says the function won’t pause to let another task run. A database call can still take time. While we’re using a connection or statement, SQLite’s callbacks require that we don’t suspend.

## Resource management

By the time `main` prints `Mina`, the database is already closed. How can we still use the name?

`sqlite.query_string` copies the text into a Flint `String`. The string can outlive the statement that produced it. The statement itself is only valid inside the callback passed to `sqlite.with_statement`.

### Follow the two callbacks

Read `booking` again, starting at the first `use`. The connection callback includes the rest of `booking`. The statement callback starts later, inside the connection callback. When the query finishes, the callbacks return in reverse order:

1. The statement callback returns the query result. `sqlite.with_statement` finalizes the statement, which releases the prepared query.
2. The connection callback returns that result. `sqlite.with_connection` closes the database.
3. `main` receives the result and decides what to print.

`use` supplies the callbacks. The [SQLite module](examples/directory/src/sqlite.fl) marks `Connection` and `Statement` as `@scoped pub opaque type` and does the cleanup. It also runs cleanup when a callback returns `Error`. If the operation succeeds but cleanup fails, the caller gets a cleanup error. If both fail, the caller gets the original error.

### Make a binding fail

Restore `booking(2)` in `main`. The query has one `?`. Change `sqlite.bind_int(stmt, 1, seat)` to `sqlite.bind_int(stmt, 2, seat)` and run the program.

```console
$ flint run
Could not check the booking
$ echo $?
1
```

There’s no second spot to fill. `result.try` skips `sqlite.query_string`, but we’ve already opened the connection and prepared the statement. Both still need cleanup. Restore the `1` and check that you get `Mina` again.

### Can we keep the statement?

Add this function just before the `@native_only @no_suspend` line that belongs to `main`. You don’t need to call it.

```flint
@no_suspend
fn keep_statement() -> Result(sqlite.Statement, sqlite.Error) {
  use db <- sqlite.with_connection(":memory:")
  use stmt <- sqlite.with_statement(db, "SELECT 'Mina'")
  Ok(stmt)
}
```

Run `flint build`. Flint rejects the function because the statement would escape the callback that lends it to us. Wrapping it in `Ok` doesn’t extend its lifetime.

Fix the function so it returns the name instead. Which two lines need to change?

<details>
<summary>Check your solution</summary>

Change the return type to `Result(String, sqlite.Error)` and replace `Ok(stmt)` with `sqlite.query_string(stmt)`. Rename the function `read_name` and try `case read_name() {` in place of `case booking(2) {` in `main`. The program prints `Mina` after both callbacks have returned.

</details>

For a version that reads a number from the terminal and opens a database file twice, see the [directory example](examples/directory/src/main.fl). Find the `use` expression that keeps the file around while both connections do their work.

## Concurrency

At closing time, the cinema has sold three tickets at $12 each and two bags of popcorn at $5 each. We can work out the ticket sales without knowing how much popcorn we sold. The two calculations are independent.

Flint lets us group independent calculations with `task.all`. Each expression in the group can return its own type. We’ll use whole cents so we can check the arithmetic by hand. In a real program, starting tasks for two multiplications would cost more than doing the arithmetic ourselves.

Keep the booking program in `tickets` and start a new project alongside it. From the `tickets` directory, run:

```sh
cd ..
mkdir -p takings/src
cd takings
```

Create `flint.toml`:

```toml
name = "takings"
```

Create `src/main.fl`:

```flint
import flint/io
import flint/task

fn tickets(count: Int) -> Int { count * 1200 }
fn popcorn(count: Int) -> Int { count * 500 }

@native_only
pub fn main() -> Nil {
  case task.all { tickets(3), popcorn(2) } {
    Ok(#(ticket_cents, popcorn_cents)) -> {
      io.println_int(ticket_cents)
      io.println_int(popcorn_cents)
    }
    Error(_) -> io.println_error("Could not calculate sales")
  }
}
```

Use `flint run` for this project. The interpreter can’t run tasks. Try the same program with one worker and then with two:

```console
$ FLINT_WORKERS=1 flint run
3600
1000
$ FLINT_WORKERS=2 flint run
3600
1000
```

**Concurrency** means the two calculations can make progress independently. **Parallelism** means they run at the same time. One worker can do both jobs in turn. Two workers can run them in parallel, but the output doesn’t tell us whether they did.

### Which result comes first?

`task.all` waits for the group and returns a tuple with one value per expression, in the order we wrote them. Even if the popcorn calculation finishes first, the ticket sales still come first in the tuple. If one of the calculations returned a `String` instead, its position in the tuple would hold a `String`.

Swap the two expressions inside `task.all` and run the program again. You should see `1000` followed by `3600`. Put the tickets first again.

We print from `main` because terminal output can block a worker. In a program that imports `flint/task`, Flint requires public functions that print to declare `@native_only`. Keep the calculations that run on workers separate from the code that prints their results.

## Tasks

The manager wants a single total. We could add the amounts from `task.all`. Let’s try another way that lets us choose when to wait for each calculation.

Keep `tickets` and `popcorn` in `src/main.fl`. Replace `main`, including its `@native_only` line, with these two functions:

```flint
fn total() -> Result(Int, task.RuntimeFailure) {
  task.scope(fn(s) {
    let sales = task.start(s, fn() { tickets(3) })
    let snacks = task.start(s, fn() { popcorn(2) })
    task.await(sales) + task.await(snacks)
  })
}

@native_only
pub fn main() -> Nil {
  case total() {
    Ok(cents) -> io.println_int(cents)
    Error(_) -> io.println_error("Could not calculate sales")
  }
}
```

```console
$ flint run
4600
```

`task.scope` gives the two tasks a common lifetime. Both calls to `task.start` happen before the first wait. Each call returns a **handle**. Think of it as a claim ticket for one result. `sales` is the handle for the ticket calculation. `task.await(sales)` waits for that task and gives us its amount, `3600`.

If a task can’t produce its amount, `task.await` doesn’t return at all. The scope stops running our function there, waits for the other task and returns an `Error`. That’s why `total` returns a `Result` even though the function inside the scope just adds two numbers.

### Account for both handles

Suppose the manager only wants the snack sales on Mondays. Replace the last line inside the scope with this `case`, and add a `monday: Bool` parameter to `total`:

```flint
    case monday {
      True -> {
        task.discard(sales)
        task.await(snacks)
      }
      False -> task.await(sales) + task.await(snacks)
    }
```

On Mondays we call `task.discard(sales)` because we no longer need that result. **Discarding a result doesn’t stop the task.** The scope still waits for its children before returning. Each path must use each handle exactly once, either with `task.await` or with `task.discard`.

Call `total(False)` in `main` and run the program. You should still get `4600`. Now remove `task.discard(sales)` and run `flint build`. Which path leaves a handle unused? Flint checks every path, even one this run never takes. Restore the line and try `FLINT_WORKERS=1 flint run`.

## Parallel processing

Four screenings sold 3, 1, 4 and 2 tickets. We want a sales figure for each screening, in that order. Instead of writing four calls to `tickets`, we can pass a list of counts and one function to `task.map`.

Replace `src/main.fl` with this file:

```flint
import flint/int
import flint/io
import flint/list
import flint/option.{Some}
import flint/process
import flint/task

fn tickets(count: Int) -> Int { count * 1200 }

@native_only
fn report(sales: Result(List(Int), task.RuntimeFailure)) -> Int {
  case sales {
    Ok(amounts) -> {
      list.fold(amounts, Nil, fn(_, cents) { io.println_int(cents) })
      0
    }
    Error(task.TaskFailure(Some(task.TaskInvalidConcurrency(_)), _)) -> {
      io.println_error("Choose a positive limit")
      1
    }
    Error(_) -> { io.println_error("Could not start the work") 1 }
  }
}

@native_only
pub fn main() -> Nil {
  let counts = [3, 1, 4, 2]
  process.set_exit_status(report(task.map(counts, tickets)))
}
```

```console
$ flint run
3600
1200
4800
2400
```

Like `list.map`, `task.map` applies a function to each item and keeps the results in input order. Unlike `list.map`, it can run several calls at once and returns a `Result`. We’ve put the printing and error messages in `report` so we can try different ways of running the same batch.

A `task.RuntimeFailure` is a `task.TaskFailure`. Its first field holds the first runtime cause, such as `Some(task.TaskInvalidConcurrency(0))`. Its second field lists mandatory cleanup failures in child order. If only cleanup failed, you get `task.TaskFailure(None, reports)`. Check the reports even when a race had a winner: a losing branch can fail during cleanup.

The input and output types can differ. For example, if `format_sales` takes an `Int` and returns a `String`, `task.map(counts, format_sales)` gives us a `Result(List(String), task.RuntimeFailure)`. We’d change `report` to print those strings instead of integers.

### Limit one batch

Replace the call to `report` in `main` with this line:

```flint
  process.set_exit_status(report(task.map_limit(counts, tickets, concurrency: 2)))
```

`concurrency: 2` lets this batch run at most two callbacks at a time. `FLINT_WORKERS` sets the worker budget for the whole program. Which limit matters if you have only one worker?

```sh
FLINT_WORKERS=1 flint run
FLINT_WORKERS=4 flint run
```

Both runs print the same four amounts. The first has only one worker. The second has four workers available, but the batch still allows only two active callbacks.

Try `concurrency: 0`. You should see `Choose a positive limit`. Now replace the list with `[]` and try again. Flint checks the limit even when there’s no work. Restore `concurrency: 2` with the empty list. This time the batch succeeds and prints nothing.

## Cancellation

One screening reports a negative ticket count. We don’t want to publish a partial sales report. How can a worker tell the group to stop?

Keep `tickets` and `report`. Add this function just below `tickets`:

```flint
fn checked_tickets(count: Int) -> Result(Int, Int) {
  case count < 0 {
    True -> Error(count)
    False -> Ok(tickets(count))
  }
}
```

Both sides of this `Result` carry an integer. `Ok` holds sales in cents. `Error` holds the invalid ticket count. A batch of these calls can fail in a new way, so add a second report just below `report`:

```flint
@native_only
fn report_checked(sales: Result(List(Int), task.TryTaskFailure(Int))) -> Int {
  case sales {
    Ok(amounts) -> report(Ok(amounts))
    Error(task.TryChildFailed(n, _)) -> {
      io.println_error("Invalid ticket count")
      io.println_error(int.to_string(n))
      1
    }
    Error(task.TryRuntimeFailed(failure)) -> report(Error(failure))
  }
}
```

`TryChildFailed` carries the `Error` that a worker returned. `TryRuntimeFailed` wraps the same `TaskFailure` that `report` already handles. Replace `main`, including its annotation, with this version:

```flint
@native_only
pub fn main() -> Nil {
  let counts = [3, -1, 4, 2]
  process.set_exit_status(report_checked(task.try_map_limit(counts, checked_tickets, concurrency: 2)))
}
```

```console
$ flint run
Invalid ticket count
-1
```

`task.try_map_limit` accepts a function that can fail. When a worker reports `Error(-1)`, the group stops taking on new work. Calls already under way can finish. The group waits for them before returning `Error(task.TryChildFailed(-1, []))` to `report_checked`.

### What happened to the first screening?

The first calculation may have finished, but `report` gets one error for the whole batch. It never gets a list of partial amounts. Cancellation doesn’t undo work that already ran. That’s why we wait for a successful batch before printing sales figures.

Change `-1` to `0` and predict the second line. A screening can sell no tickets. You should get `3600`, `0`, `4800` and `2400`.

### Which error wins?

Try `[3, -1, -7, 2]` with `concurrency: 1`, then with `concurrency: 2`. Do you always get the error nearest the start of the list?

<details>
<summary>Check your answer</summary>

With one callback at a time, the worker reaches `-1` first. With two, the group reports the first failure it observes. That could be `-1` or `-7`, even if you see the same answer every time you run it. Successful results follow input order. Competing errors depend on which worker reports a failure first.

</details>

For a batch that reads numbers from the terminal, see the [batch calculator](examples/batch/src/main.fl). Find where it reads the input, where it starts the work and where it prints the results. Which of those steps would you change to calculate ticket sales instead of tax?

## Channels

Two box-office desks sell tickets through the evening, and one till adds up the takings. The desks don't produce one result at the end. They hand over each sale as it happens. A **channel** carries values from one task to another in the order they were sent.

Replace `src/main.fl` with this file:

```flint
import flint/channel
import flint/io
import flint/list
import flint/task

fn till(sales: channel.Receiver(Int), total: Int) -> Int {
  case channel.receive(sales) {
    Ok(cents) -> till(sales, total + cents)
    Error(_) -> total
  }
}

fn desk(sales: channel.Sender(Int), counts: List(Int)) -> Nil {
  list.each(counts, fn(count) {
    let _ = channel.send(sales, count * 1200)
    Nil
  })
}

@native_only
pub fn main() -> Nil {
  let assert Ok(#(sales, takings)) = channel.bounded(capacity: 2)
  let total = task.scope(fn(s) {
    let counter = task.start(s, fn() { till(takings, 0) })
    let front = task.start(s, fn() { desk(sales, [3, 1]) })
    let side = task.start(s, fn() { desk(sales, [4, 2]) })
    task.await(front)
    task.await(side)
    channel.close_sender(sales)
    task.await(counter)
  })
  case total {
    Ok(cents) -> io.println_int(cents)
    Error(_) -> io.println_error("Could not add up the takings")
  }
}
```

```console
$ FLINT_WORKERS=1 flint run
12000
```

`channel.bounded(capacity: 2)` returns two ends. Both desks share the `Sender`, and the till holds the `Receiver`. `channel.send` waits while two sales are already waiting, and `channel.receive` waits while there are none. A waiting task lends its worker to the others, so even one worker is enough here.

Once both desks have finished, `channel.close_sender` tells the till that no more sales are coming. The till takes what is left in the channel. Then `receive` returns `Error(channel.ReceiveClosed)` and `till` returns its total.

### What if nobody closes the channel?

Delete the `channel.close_sender(sales)` line and run the program again. Do you still get `12000`?

<details>
<summary>Check your answer</summary>

Yes. Flint releases a value after its last use. Once both desks finish, no task holds the `Sender` any more, and dropping its last copy closes the sending side. Closing it yourself makes the end of the sales explicit, which matters when a copy lives on somewhere else.

</details>

### Take whichever sale comes first

The snack bar now sells popcorn on its own channel. The till should take the next sale from either channel, whichever is ready. `flint/select` waits on several channels at once and takes exactly one value. Add `import flint/select` and replace `till` and `main`:

```flint
type Sale {
  Tickets(Int)
  Snacks(Int)
}

fn till(next: select.Selector(Sale), tickets: Int, snacks: Int) -> #(Int, Int) {
  case select.wait(next) {
    Ok(Tickets(cents)) -> till(next, tickets + cents, snacks)
    Ok(Snacks(cents)) -> till(next, tickets, snacks + cents)
    Error(_) -> #(tickets, snacks)
  }
}

@native_only
pub fn main() -> Nil {
  let assert Ok(#(sales, ticket_rx)) = channel.bounded(capacity: 2)
  let assert Ok(#(popcorn, snack_rx)) = channel.bounded(capacity: 2)
  let total = task.scope(fn(s) {
    let counter = task.start(s, fn() {
      let next = select.new()
        |> select.select_map(select.on_receive(ticket_rx), Tickets)
        |> select.select_map(select.on_receive(snack_rx), Snacks)
      till(next, 0, 0)
    })
    let front = task.start(s, fn() { desk(sales, [3, 1]) })
    let bar = task.start(s, fn() {
      list.each([2, 1], fn(bags) {
        let _ = channel.send(popcorn, bags * 500)
        Nil
      })
    })
    task.await(front)
    task.await(bar)
    task.await(counter)
  })
  case total {
    Ok(#(tickets, snacks)) -> {
      io.println_int(tickets)
      io.println_int(snacks)
    }
    Error(_) -> io.println_error("Could not add up the takings")
  }
}
```

```console
$ flint run
4800
1500
```

`select.select_map` adds one channel to the selector and says how to turn its value into a `Sale`. The constructors `Tickets` and `Snacks` are functions, so we can pass them directly. `select.wait` returns the first value that arrives on either channel. When both channels are closed and empty, it returns `Error(select.AllClosed)`, and the till stops.

We build the selector inside the till's task. A selector holds functions such as `Tickets`, so Flint won't let a worker capture one from outside. The channel ends themselves can go anywhere.

For a single answer instead of a stream, `channel.oneshot()` returns a `Reply` that one task answers with `channel.respond` and an `Awaiter` that another task reads with `channel.await_reply(wait, within: 1000)`.

### Give the till its own state

If the till needs to keep a running total, a [scoped receiver](src/actor.fl) can own it. Build one with `actor.receiver(0, on_message: add)` and call `actor.start(builder, in: s)` inside `task.scope(fn(s) { ... })`. Each call to `add` receives the previous total and one sale. Return `actor.Continue(total + sale)` to accept another message or `actor.Stop(total + sale)` to close the till. An idle till holds no worker thread.

`actor.try_send(to: box, message: sale)` returns immediately. If the mailbox is full, use `actor.send(to: box, message: sale)` to wait for space or `actor.send_within(to: box, message: sale, within: 50)` to wait up to 50 ms. A zero timeout checks once. Each error returns the sale so you can retry. If an enclosing task cancels the wait, the sender exits without running its retry code.

The mailbox admits waiting senders in order. `receiver_mailbox` sets `max_waiters` separately from the number of buffered sales. When that limit is reached, `send` returns `SendWaitersFull` and `send_within` returns `TimedSendMailboxFull`. A worker that can’t get a replacement instead gets `SendWaitCapacityFull` or `TimedSendWaitCapacityFull`. A handler can send to its own mailbox while there’s room, but Flint rejects a wait on that same mailbox, even through an alias. Use timed or nonblocking sends between handlers to avoid cycles.

**Wait for a receipt before leaving the scope** if you need to know the till recorded the sale. `Ok(Nil)` means only that the sale entered the mailbox. The handler can send the receipt on a channel. Once the scope body returns, Flint discards unread sales and cancels a handler that’s still running.

Use `actor.receiver_on_stop` for cleanup that can’t suspend. It runs once with `Some(total)` if the handler returned a final state, or `None` if it exited abnormally after taking the previous state.

### Ask the till for its total

A server adds a request handler to the receiver pattern. Its `Address` accepts requests, while `actor.mailbox_of` exposes only one-way messages. Both enter the same FIFO, so a request sent after a sale sees the updated total.

```flint
import flint/actor
import flint/task

fn add(total: Int, sale: Int) -> actor.Next(Int, Nil) {
  actor.Continue(total + sale)
}

fn read_total(total: Int, _: Nil) -> actor.CallNext(Int, Int, Nil) {
  actor.Reply(total, total)
}

@native_only pub fn main() -> Nil {
  let assert Ok(Nil) = task.scope(fn(s) {
    let assert Ok(till) = actor.server(0, on_message: add, on_call: read_total)
      |> actor.server_mailbox(capacity: 64, max_waiters: 256)
      |> actor.start_server(in: s)
    assert actor.send(to: actor.mailbox_of(till), message: 800) == Ok(Nil)
    assert actor.call(to: till, request: Nil, within: 1000) == Ok(800)
  })
  Nil
}
```

`Reply(state, value)` keeps the till open. `ReplyAndStop(state, value)` closes admission before returning the final answer; `FailAndStop(state, error)` stops without an answer and reports a child failure at scope join. Use `server_on_stop` for non-suspending cleanup, just as with a receiver.

`call` uses one millisecond deadline for queue admission and the reply. A timeout does not retract an admitted request or undo its effects. `try_call` checks queue space once but can still suspend waiting for the reply. For a callback marked `@no_suspend`, use `actor.submit(to: till, request: Nil)`: success returns a `Ticket` without waiting. Outside that callback, use `actor.await_ticket(ticket, within: 1000)` or probe with `actor.try_take(ticket)`. A pending probe leaves the claim available. All ticket aliases share one claim: taking the reply consumes it, and a wait timeout or `cancel_ticket` retires it for every alias without cancelling the request. Ticket waits return `channel.ReplyError`, not `actor.CallError`.

### Keep a C connection on its own thread

Some C libraries, such as SQLite, expect one thread to open, use and close each connection. A native owner gives that connection a dedicated OS thread inside the scope. `actor.start_native(path, capacity: 1, setup: connection, in: s)` starts the thread and runs `connection(path, loop)` there. The setup callback opens the connection, calls `actor.dispatch_loop(loop, handler)` and closes the connection after the loop returns. Both callbacks are `@native_only @no_suspend`: they may block in C but never suspend a Flint task.

The owner becomes live when setup first enters the loop. If setup returns before then, `start_native` returns `Error(actor.InitFailed(e))` or another `StartError`. After that, the scope reports a failed setup or close at join. Return `actor.NativeTeardownFailed(report, [], None)` when a close fails so the scope records the library's numeric code.

Submitting, collecting and cancelling never wait. `actor.try_submit_native(to: owner, request: q)` returns a `RequestId` or gives the request back with `NativeQueueFull` or `NativeOwnerStopped`. The capacity includes completions you have not collected with `actor.take_completed`, so read replies before submitting more. `actor.cancel_native_request` sets a flag that the handler reads through its `RequestCancel`. A cancelled request that is still queued completes as `DispatchInterrupted` without running.

Return `DispatchFailed(e)` when the connection can still serve the next request. A handler can end its owner with `DispatchCompletedAndStop(reply)` or `DispatchFailedAndStop(e)`. That reply is the last one: later submissions return `NativeOwnerStopped`, queued requests go unanswered and `take_completed` returns `TryReceiveClosed` once you read the final reply.

When `dispatch_loop` returns, setup closes the connection. The supervisor uses setup’s `NativeExit` to decide whether to restart. A replacement gets a new handle. You can still collect unread completions through the old handle after the supervisor joins the owner. Dropping the last handle releases any completions left unread.

Cancellation can’t make C return from a blocking call. For that, register a reviewed interrupt with `actor.with_interrupt(function, context, fn(i) { actor.dispatch_loop_with_interrupt(loop, i, handler) })`. The scope calls it at most once, from another thread, when it stops the owner. To collect replies from an event loop, lend its wake descriptor with `actor.with_wake(fd, fn(wake) { ... })` and start owners with `actor.start_native_with_wake`. The loop, cancellation flag, wake target and interrupt are loans: Flint rejects code that returns, stores or sends them, or captures them in another thread. [examples/lookup](examples/lookup/src/lookup.fl) runs two SQLite owners this way.

### Restart the till when it fails

A [supervisor](src/supervisor.fl) starts the till again after a failure. Give it a stable name with `supervisor.new_name("till")`, describe the child with `supervisor.named_worker`, and start the tree inside the scope that owns it. Each start callback receives a fresh `ChildScope` and must start exactly one actor in it.

```flint
import flint/actor
import flint/supervisor
import flint/task

pub type TillRequest {
  Total
  Jam
}

fn add(total: Int, sale: Int) -> actor.Next(Int, String) {
  actor.Continue(total + sale)
}

fn ask(total: Int, request: TillRequest) -> actor.CallNext(Int, Int, String) {
  case request {
    Total -> actor.Reply(total, total)
    Jam -> actor.FailAndStop(total, "paper jam")
  }
}

fn total(till: actor.Address(Int, TillRequest, Int)) -> Int {
  case actor.call(to: till, request: Total, within: 1000) {
    Ok(n) -> n
    Error(actor.CallRestarting) -> total(till)
    Error(_) -> -1
  }
}

@native_only pub fn main() -> Nil {
  let name = supervisor.new_name("till")
  let assert Ok(Nil) = task.scope(fn(s) {
    let assert Ok(Nil) = supervisor.new(supervisor.OneForOne)
      |> supervisor.max_restarts(count: 3, within_ms: 5000)
      |> supervisor.add(supervisor.named_worker(name, fn(scope) {
        actor.server(0, on_message: add, on_call: ask) |> supervisor.start_child_server(in: scope)
      }))
      |> supervisor.start(in: s)
    let till = supervisor.address(name)
    assert actor.send(to: supervisor.mailbox(name), message: 800) == Ok(Nil)
    assert actor.call(to: till, request: Jam, within: 1000) == Error(actor.CallStopped)
    assert total(till) == 0
  })
  Nil
}
```

The restarted till starts from its initial state, so the total is 0 again. While one generation stops and the next starts, sends and calls through the name return `SendRestarting` or `CallRestarting` instead of reaching the old till. Nothing sent to the old generation moves to the new one.

`OneForOne` restarts only the failed child. `RestForOne` also stops and restarts the children added after it, newest first; `OneForAll` restarts every child. A `Permanent` child restarts after any exit, `Transient` only after a failure and `Temporary` never; a `Temporary` child stopped by its siblings’ restart leaves the tree. If more than `count` restarts happen within `within_ms`, the supervisor stops every child in reverse order and its scope returns `TaskSupervisorEscalated(label)`. `supervisor.backoff` waits between restarts; leaving the scope cancels the wait.

When a child fails to start, `supervisor.start` stops the children already started, newest first, and returns `SupChildStartFailed(index, cause)`. During a restart, a failed replacement stops the replacements that batch already started, counts against the budget and tries again. Use `named_receiver(name, builder)` for a one-way child. A name reaches only the actor its own `ChildScope` started, and one name can belong to only one child.

For a pool of similar children, `supervisor.start_factory(fn(scope, arg) { ... }, max_children: 8, in: s)` starts one on each `spawn_child(in: factory, arg: arg)`. The returned address follows that child’s restarts. `stop_child` stops it for good without using the restart budget.

A native owner can be a child too: `supervisor.start_child_native(path, capacity: 1, setup: connection, in: scope)` returns the owner and its `ChildHandle`. Pass the owner out through a channel, because a name only follows actors. The owner restarts with its siblings under `RestForOne` and `OneForAll`, and a refused setup rolls back the tree like any failed start. Each `NativeTeardownFailed` report, from a restart or from the final shutdown, still reaches the enclosing scope.

A handler that calls or waits to send to its own name gets `CallSelfDeadlock`, `SendSelfDeadlock` or `TimedSendSelfDeadlock`, just as with its direct address. Supervisors recover only from failures Flint can clean up after. A crash inside native code still ends the process.

## C interoperability

The cinema charges $8 for films that start before 5 p.m. and $12 for later shows. The ticket desk already has a C function that picks the price. Let’s call it from Flint.

You’ll need Clang 15 or later for these chapters. Keep `flint` on your path. From `takings`, start a project alongside it:

```sh
cd ..
mkdir -p prices/src
cd prices
```

Create `flint.toml`:

```toml
name = "prices"

[c.box_office]
headers = ["rates.h"]
```

Create `rates.h` beside `flint.toml`. A C header usually tells us how to call a function. This one also contains the whole calculation, so we don’t need a separate library.

```c
int price_cents(int hour) {
    if (hour < 17) {
        return 800;
    }
    return 1200;
}
```

We’ll use a 24-hour clock. A show at 4 p.m. starts at hour `16`. What will the function charge for a show at exactly `17`?

Create `src/main.fl`:

```flint
import c/box_office
import flint/io

@native_only
pub fn main() -> Nil {
  io.println_int(unsafe { box_office.price_cents(16) })
  io.println_int(unsafe { box_office.price_cents(17) })
}
```

```console
$ flint run
800
1200
```

`import c/box_office` gets its name from `[c.box_office]` in `flint.toml`. Flint uses Clang to read `rates.h`. The call in `main` uses the function’s C name, `price_cents`.

### What does `unsafe` mean here?

Remove `unsafe` and the surrounding braces from the first call so the line reads `io.println_int(box_office.price_cents(16))`. Run `flint build`. Flint rejects the direct C call outside an `unsafe` block. Restore the block before continuing.

Flint can check the number of arguments against the header. It can’t check that the C code handles every value we might send it. For example, the C function accepts `25` and charges the evening price, even though there’s no hour 25. Try it, then put `16` back.

Keep the `unsafe` block around just the C call. If the hour comes from a customer, check that it’s between `0` and `23` in Flint first. The C parameter is also narrower than Flint’s `Int` on this machine. All 24 valid hours fit in both types.

## Libraries

Now suppose the ticket desk runs a C program and we want to write the pricing rule in Flint. We’ll build a **library**: code another program can call. The C program will supply `main` this time.

You’ll need a C compiler called `cc` and GNU binutils. Keep `prices` for the next chapter. From `prices`, run:

```sh
cd ..
mkdir -p fares/src
cd fares
```

Create `flint.toml`:

```toml
name = "fares"
```

Create `src/api.fl`:

```flint
@export(c, "price_cents")
pub fn price(hour: Int) -> Int {
  case hour < 17 {
    True -> 800
    False -> 1200
  }
}
```

`pub` lets other Flint modules call `price`. `@export` gives C callers the name `price_cents`. Build the library and ask Flint to write a C header:

```sh
flint build --lib --header
```

Look in `build` for three files:

| File | What it’s for |
| --- | --- |
| `fares.h` | Declares the functions C can call. |
| `libfares.a` | A static library. The linker copies the code our program needs into the executable. |
| `libfares.so` | A shared library. The program loads it at run time. |

### Call Flint from C

Open `build/fares.h` and find `price_cents`. Both the hour and the price use `int64_t`, C’s signed 64-bit integer type. Include the generated header so the C compiler sees the right types.

Create `desk.c` beside `flint.toml`:

```c
#include "fares.h"
#include <inttypes.h>
#include <stdio.h>

int main(void) {
    printf("%" PRId64 "\n", price_cents(16));
    printf("%" PRId64 "\n", price_cents(17));
    return 0;
}
```

`PRId64` gives `printf` the right format for an `int64_t`. Compile the program and link it with the static library:

```console
$ cc -Ibuild desk.c build/libfares.a -o desk
$ ./desk
800
1200
```

`-Ibuild` tells the C compiler where to find `fares.h`. Passing `build/libfares.a` by name selects the static library. `-o desk` names the executable.

### Change the price

Change `800` to `900` in `src/api.fl`. Run `flint build --lib --header` again, then run `./desk` without compiling it again. Which price does it print first?

<details>
<summary>Check your answer</summary>

It still prints `800`. We rebuilt the library, but `desk` contains the code we linked earlier. Run the `cc` command again and then `./desk`. The first price should now be `900` and the second should still be `1200`.

</details>

## Builds

Go back to the `prices` project. It still has the original $8 price in `rates.h`. This time we’ll build the program and run it as two separate steps.

```console
$ cd ../prices
$ flint build
$ ./build/prices
800
1200
```

`flint build` reads the project name from `flint.toml` and writes the executable to `build/prices`. Running `./build/prices` starts that file directly. It doesn’t check whether you’ve edited the source.

### Which version am I running?

Change `hour < 17` to `hour < 18` in `rates.h`. The cheaper price now applies until 6 p.m. Predict the second number in each run:

```console
$ ./build/prices
800
1200
$ flint run
800
800
```

The first command runs the old executable. `flint run` builds before it runs, so it picks up the change to the C header. Restore `hour < 17` before you continue.

### Make a release build

```console
$ flint build --release
$ ./build/prices
800
1200
```

An ordinary development build can reuse machine code from earlier builds. A release build uses Clang to optimize the whole program. Both commands write the host executable to the same place. If you want to run a release build in one step, use `flint run --release`.

Try `flint build` once more. Which file would you run to check the development build? It’s still `./build/prices`. The most recent successful build determines which version is there.

## Cross-compilation

The ticket desk uses an ARM64 Linux computer. We’re building on x86-64 Linux. Building a program on one system to run on another is called **cross-compilation**. The computer doing the build is the *host*. The system that will run the program is the *target*.

Stay in `prices`. You’ll need Zig 0.17.1 and Clang 15 or later with AArch64 support on your path. To run the ARM64 program on the host, install `qemu-user`, which provides `qemu-aarch64` on Debian.

```sh
flint build --release --target aarch64-linux-musl
```

`aarch64` is another name for ARM64. `linux` names the operating system and `musl` names the C library. Flint links musl into the executable. The first build can take longer while Zig prepares the library.

### Check the target

Before running either file, use `file` to see which processor each one needs:

```sh
file build/prices
file build/aarch64-linux-musl/release/prices
```

Look for `x86-64` in the first line and `ARM aarch64` in the second. The cross-build leaves the host program in place. Run both and compare their answers:

```console
$ ./build/prices
800
1200
$ qemu-aarch64 build/aarch64-linux-musl/release/prices
800
1200
```

QEMU runs the ARM64 instructions on the host. On an ARM64 Linux computer, copy just the target executable and run it directly. You don’t need Flint or `rates.h` there.

### Choose a project to cross-compile

Could we use the same command for the SQLite booking program or the `fares` library? Check what each project needs before looking at the answer.

<details>
<summary>Check your answer</summary>

Flint currently builds ARM64 release executables with C functions from local headers or musl. `prices` fits because `rates.h` contains the whole function. The booking program links an external SQLite library, and `fares` needs `--lib`. Both still require a host build.

</details>

## Testing your programs

The price changes at 5 p.m. If we accidentally charge the cheaper price at 5, a test for a 3 p.m. show won’t catch it. We need a show just before the change and another right at the change.

Let’s make a small ticket desk program in Flint. From the directory where you keep your projects, run:

```sh
flint new desk
cd desk
```

Replace `src/main.fl` with this file. For now, assume the hour is between 0 and 23. We’ll check that assumption later.

```flint
import flint/int
import flint/io
import flint/process

fn price(hour: Int) -> Int {
  case hour < 17 {
    True -> 800
    False -> 1200
  }
}

pub fn main() -> Nil {
  let status = case io.read_line() {
    Error(_) -> { io.println_error("Missing hour") 1 }
    Ok(line) -> case int.parse(line) {
      Error(_) -> { io.println_error("Enter a number") 1 }
      Ok(hour) -> { io.println_int(price(hour)) 0 }
    }
  }
  process.set_exit_status(status)
}
```

```console
$ printf '16\n' | flint run
800
$ printf '17\n' | flint run
1200
```

### Turn the examples into a test

Flint doesn’t have a `flint test` command yet. We can test the program the same way a customer would use it: give it an hour and check the answer. Save this shell script as `test.sh` beside `flint.toml`:

```sh
set -eu
flint build

check_price() {
  actual=$(printf '%s\n' "$1" | ./build/desk)
  if [ "$actual" != "$2" ]; then
    printf 'Hour %s: expected %s, got %s\n' "$1" "$2" "$actual" >&2
    exit 1
  fi
}

check_price 16 800
check_price 17 1200
echo 'Prices passed'
```

The shell gives `check_price` two arguments. `$1` is the hour and `$2` is the expected price in cents. `$(...)` collects the program’s output without the final newline. `set -e` stops the script if the build or the program fails. `set -u` catches a missing argument.

```console
$ sh test.sh
Prices passed
```

### Make sure the test can fail

Change `<` to `<=` in `price`. Which test should catch the mistake?

```console
$ sh test.sh
Hour 17: expected 1200, got 800
```

Restore `<` and run the script again. Keep `test.sh` around. We’ll use it to check that moving code between files doesn’t change the prices.

## Compiler errors and runtime traps

A test can catch a program that gives the wrong answer. Sometimes we don’t get an answer at all. Let’s cause two different failures and see when Flint catches each one.

### A mistake Flint can find before running

In `src/main.fl`, change `True -> 800` to `True -> "800"`. Run `flint check`. Look for the file name, line and column at the start of the message, then find `Int` and `String`.

```text
src/main.fl:7:14: type mismatch: expected String, got Int
```

Why does Flint point to `1200` when we changed `800`? It checks that the two branches agree. The first branch now gives a `String`, so Flint expects the second to give a `String` too. Check the function’s return type before deciding which line to fix. We promised an `Int`, so remove the quotes around `800` and run `flint check` again.

### A mistake that depends on the input

Suppose we want to divide an $8 ticket between several people. Temporarily replace the whole `price` function with this version. We’ll use the number from the terminal as the group size instead of the hour.

```flint
fn price(people: Int) -> Int {
  800 / people
}
```

```console
$ flint check
$ printf '2\n' | flint run
400
```

Now run `printf '0\n' | flint run`, then `echo $?`. Both commands print `0`. Division by zero gives zero, so the desk silently offers a free ticket. Checking the types couldn’t tell us that the group size was invalid.

Where could you reject a group size of zero and give the customer a useful message? Try replacing the `Ok(hour)` branch of `main` with this one:

```flint
      Ok(people) -> case people < 1 {
        True -> { io.println_error("Enter at least one person") 1 }
        False -> { io.println_int(price(people)) 0 }
      }
```

Try `0` and `2` again. Zero now gives `Enter at least one person` and status `1`. Two still gives `400`. We checked the value before dividing. A `case` around the answer would be too late.

To see a **trap**, change `800 / people` to `800 * people` and try `printf '9223372036854775807\n' | flint run`. That input fits in an `Int`, but the product does not. Flint stops at the multiplication and reports `integer overflow`. Run `echo $?` to see status `70`.

Restore the original `src/main.fl` from [Testing your programs](#testing-your-programs) and run `sh test.sh` before moving on.

## Organizing a project

The ticket desk needs to read a line. A sales report needs to read many prices. Both should use the same rule for deciding when the evening price starts.

From `desk`, run `mkdir -p src/cinema`. Create `src/cinema/pricing.fl`:

```flint
pub fn price(hour: Int) -> Int {
  case hour < 17 {
    True -> 800
    False -> 1200
  }
}
```

Replace `src/main.fl` with this file:

```flint
import cinema/pricing
import flint/int
import flint/io
import flint/process

fn quote() -> Int {
  case io.read_line() {
    Error(_) -> { io.println_error("Missing hour") 1 }
    Ok(line) -> case int.parse(line) {
      Error(_) -> { io.println_error("Enter a number") 1 }
      Ok(hour) -> { io.println_int(pricing.price(hour)) 0 }
    }
  }
}

pub fn main() -> Nil {
  process.set_exit_status(quote())
}
```

`import cinema/pricing` follows the path below `src` without the `.fl` ending. At the call site we use just the last part, `pricing`. The `pub` on `price` makes it available outside that file. Only `main` needs `quote`, so we kept it private.

Run `sh test.sh`. The same two tests should pass without changes. They describe what the ticket desk does, so they still work after we move the calculation.

### Where does a change belong?

Suppose the evening price goes up to $13 and the desk should say `Enter an hour` for text it can’t parse. Which file would you edit for each change? Try both, then run `sh test.sh` and `printf 'noon\n' | flint run`.

The price belongs in `cinema/pricing.fl`. The test for 17 should now report `got 1300`. The message belongs in `main.fl`. The two price tests don’t cover that message. Restore both changes and check the prices again.

## Command-line arguments

Customers sometimes want to see both rates before picking a show. Let’s add `--rates` so they don’t have to enter an hour.

Add `import flint/args` to the imports in `src/main.fl`. Keep `quote` and replace `main` with this function:

```flint
@native_only
pub fn main() -> Nil {
  let status = case args.matches("--rates") {
    True -> {
      io.println_int(pricing.price(16))
      io.println_int(pricing.price(17))
      0
    }
    False -> quote()
  }
  process.set_exit_status(status)
}
```

```console
$ flint run -- --rates
800
1200
$ printf '17\n' | flint run
1200
```

The first `--` ends Flint’s options. Everything after it goes to the program. `args.matches` needs the native process arguments, so we mark the public caller `@native_only`.

### What counts as a match?

`args.matches("--rates")` is true only when the program receives exactly one argument and it’s `--rates`. The program’s own name doesn’t count. Predict what the extra word `today` will do:

```console
$ printf '16\n' | flint run -- --rates today
800
$ ./build/desk --rates
800
1200
```

With two arguments, we take the `False` branch and read the hour. The second command runs the executable directly, so we leave out the separator. Run `sh test.sh` to check that the original input still works.

## The development workflow

When you’re editing a program, choose the command that answers your question. We’ll try each one in `desk`.

### Check an edit without building

Run `flint check`. It checks the saved files without writing an executable. To see the difference, run these commands:

```sh
flint clean
flint check
test ! -e build/desk && echo 'No executable yet'
```

`flint clean` removes generated files and the build cache for this project. It leaves your sources and `test.sh` alone. The last command should print `No executable yet`. Run `sh test.sh` to build again and check the prices.

### Rebuild when a file changes

Open two terminals in `desk`. Make sure both can find `flint`. Run `flint watch` in the first. Wait for a line starting with `built:`. In the second, run `./build/desk --rates`.

Change `800` to `900` in `src/cinema/pricing.fl` and save. Wait for the next `built:` line. Run the executable again in the second terminal. You should see `900` and `1200`. The watcher builds the program. You decide when to run it.

Now put quotes around `900`. The watcher reports a type error. Run `./build/desk --rates` again. You’re still running the last successful build, so the first number is still `900`. Restore `800` without quotes, wait for the build and press Ctrl+C in the first terminal. Run `sh test.sh` in the second.

### Try a calculation without linking

`flint interpret` runs checked Flint code without making a native executable. Use it for a calculation that doesn’t need native calls. Let’s try the pricing module on its own. From `desk`, run:

```sh
flint new trial --vcs none
cp src/cinema/pricing.fl trial/src/pricing.fl
cd trial
```

Replace `trial`’s `src/main.fl` with this file:

```flint
import flint/io
import pricing

pub fn main() -> Nil {
  io.println_int(pricing.price(17))
}
```

```console
$ flint interpret
1200
$ flint run
1200
$ cd ..
```

The two answers agree. The first run uses the interpreter and the second runs a native program. Use a native build for tasks, C calls and the next two chapters. Those chapters use the `examples` directory that comes with Flint. You can skip them and go straight to [the final project](#a-box-office-report) without changing `desk`.

## Graphics with raylib

In [Immutability](#immutability), we kept an earlier seating chart so we could undo a booking. The [tile editor](examples/tiles/src/main.fl) does the same thing with a picture. Let’s trace one click from the mouse to the screen.

You’ll need an x86-64 Linux desktop with X11 and OpenGL, Clang and the [raylib 5.5 headers and shared library](https://github.com/raysan5/raylib/wiki/Working-on-GNU-Linux). Make sure Clang can find `raylib.h` and the system can load `libraylib.so`. From the root of the Flint checkout or unpacked release, run:

```sh
cd examples/tiles
flint run
```

Click the top left tile, then the bottom right tile. Both should turn blue. Press **U**. Only the top left tile should stay blue. Press **Escape** to close the window.

### Follow one frame

Open `src/main.fl` and find `loop`. The program draws the current board, then calls `unsafe { tiles.tiles_poll() }` to decide what to do next. The local C shim in `c/tiles.c` is a small raylib adapter for this example. It gives us an eight-column grid with six rows.

| Result from `tiles_poll` | What `loop` does |
| --- | --- |
| `-3` | Returns `Nil` so `main` can close the window. |
| `-2` | Restores the most recent board if there is one. |
| `-1` | Draws another frame without changing the board. |
| `0` through `47` | Changes the tile at that index and saves the old board. |

Here’s the last branch of the `case` in `loop`:

```flint
index -> loop(edit(current, index), [current, ..history], depth + 1)
```

The next frame gets the edited board. The first item in `history` is the board **before** the click. `depth` counts the edits we can undo. When `edit` changes a tile, it updates a dictionary of colours, a set of selected positions and the array used for drawing.

### Make a different edit after undoing

Run `flint run` again. Paint the top left tile and a tile in the middle. Press **U**, then paint the bottom right tile. Which two tiles are blue? What should the undo depth be?

The first and last tiles should be blue and the depth should be `2`. The middle tile belonged to the version you undid. Press **Escape**. Back in `main`, find the call to `unsafe { tiles.tiles_close() }` that runs after `loop` returns.

## Hosting Flint in C

In [Libraries](#libraries), C passed an integer to Flint and got an integer back. What if C needs to keep a Flint value between calls? The [clock example](examples/clock) gives SQLite a function called `hour()` that reads a clock created in Flint.

You’ll need GNU Make, `cc`, GNU binutils and the SQLite development files. Start at the root of the Flint checkout or unpacked release:

```console
$ cd examples/clock
$ flint check --lib
$ flint build --lib --header
$ make run
hours=9,17,17 destroyed=3
```

### Read the same clock twice

Open `src/api.fl`. `fixed` makes a `Clock` containing an hour. `hour` borrows the clock and returns the integer inside it. The C host can ask for the hour more than once because reading the clock doesn’t use it up.

Look at `build/clock.h`. The C program holds a `clock_context *`, a reference to a Flint value whose contents are private. It also needs a `clock_runtime *` to make calls into Flint. Find the call to `clock_hour` in `clock_sqlite.h`. The function returns a status and writes the hour through a separate output parameter. The caller reads that output only when the status is `clock_ok`.

### Why does 17 appear twice?

Follow the calls to `register_hour` in `host.c`. Each one asks SQLite to use a new clock for `SELECT hour()`.

| Request | Hour returned by the next query | What SQLite releases |
| --- | --- | --- |
| Register a clock set to 9 | 9 | Nothing yet. |
| Replace it with one set to 17 | 17 | The clock set to 9. |
| Try to register 23 with an invalid argument count | 17 | The rejected clock set to 23. |

The third request fails, so SQLite keeps the second clock. Closing the database releases that last clock. That’s where `destroyed=3` comes from. The host counts releases separately from successful queries.

### Shut down in order

Find `done:` in `host.c`. In this single-threaded example, all the queries have returned. `clock_runtime_close` stops new calls. `sqlite3_close` lets SQLite release its remaining registration. Only then does `clock_runtime_free` free the runtime. Look at `destroy_hour` in `clock_sqlite.h`. Why does the runtime have to stay alive until SQLite finishes closing?

The destructor calls `clock_context_drop` with that runtime. Closing it to new calls still allows cleanup. Freeing it earlier would leave the destructor with a pointer it could no longer use.

## A box office report

At the end of the day we have one showtime for each ticket sold. We need a single total in cents. A ticket for 4 p.m. costs 800 cents. Two tickets for 5 p.m. cost 2400 cents together. Our first report should look like this:

```console
$ printf '16 17 17\n' | flint run
3200
```

Go back to `desk`. We’ll build a second executable alongside it. From `desk`, run:

```sh
cd ..
flint new report
cd report
mkdir -p src/cinema
cp ../desk/src/cinema/pricing.fl src/cinema/pricing.fl
```

This copies the [pricing module](#organizing-a-project) as it stands today. Later changes to `desk` won’t change `report`. Check that the two prices are still `800` and `1200`.

### Decide what a good report looks like

Try writing the program before opening the solution. Use `task.read_ints()` to read whole numbers separated by spaces or newlines until the input ends. It returns `Ok(hours)` or `Error(Nil)`. Use `list.fold` to add the prices. The input is small, so we can do the arithmetic on one thread.

| Input | Expected output | Exit status |
| --- | --- | --- |
| `16 17 17` | `3200` | 0 |
| `0 23` | `2000` | 0 |
| No tickets | `0` | 0 |
| `16 noon` | `Enter whole hours` on standard error | 1 |
| `16 24` or `-1` | `Hour outside 0 to 23` on standard error | 1 |

If any item is invalid, leave standard output empty. In particular, `16 24` must never print a subtotal of `800`. Think about where the program should print its answer.

<details>
<summary>Build the report</summary>

Replace `src/main.fl` with this file:

```flint
import cinema/pricing
import flint/io
import flint/list
import flint/process
import flint/task

fn valid(hour: Int) -> Bool {
  case hour < 0 {
    True -> False
    False -> hour < 24
  }
}

fn total(hours: List(Int)) -> Result(Int, Nil) {
  let all_valid = list.fold(hours, True, fn(ok, hour) {
    case ok {
      False -> False
      True -> valid(hour)
    }
  })
  case all_valid {
    False -> Error(Nil)
    True -> Ok(list.fold(hours, 0, fn(sum, hour) {
      sum + pricing.price(hour)
    }))
  }
}

@native_only
pub fn main() -> Nil {
  let status = case task.read_ints() {
    Error(_) -> { io.println_error("Enter whole hours") 1 }
    Ok(hours) -> case total(hours) {
      Error(_) -> { io.println_error("Hour outside 0 to 23") 1 }
      Ok(cents) -> { io.println_int(cents) 0 }
    }
  }
  process.set_exit_status(status)
}
```

The first fold answers one question: are all the hours valid? Once the answer is `False`, a later valid hour can’t change it back. The second fold runs only if all the hours passed. With no tickets, the folds keep their starting values, `True` and `0`.

</details>

### Check the whole program

Run the first example, then try splitting the same input across two lines. Build once and run the executable directly for the remaining checks:

```console
$ flint build --release
$ printf '16\n17 17\n' | ./build/report
3200
$ ./build/report < /dev/null
0
$ printf '16 24 17\n' | ./build/report
Hour outside 0 to 23
$ echo $?
1
```

To check that an error never prints a subtotal, send the two streams to different files. Run these commands in a terminal in `report`:

```sh
printf '16 24\n' | ./build/report > build/total.txt 2> build/message.txt
echo $?
test ! -s build/total.txt && echo 'No partial total'
cat build/message.txt
```

You should see `1`, `No partial total` and `Hour outside 0 to 23`. Try the same check with `16 noon`. Which message changes? Which two checks stay the same?

### One last change

The cinema wants to charge the afternoon price until 6 p.m. Write down the total for `16 17 18` under each rule before editing the code. Run the report, change the cut-off in `src/cinema/pricing.fl` and run it again with `flint run`. The total should fall from `3200` to `2800`. You changed the price of one ticket without touching the input, validation or printing code.
