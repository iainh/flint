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

## Your first program

If you already have `flint` on your path, skip to [Create a project](#create-a-project).

On x86-64 Linux, install [Zig 0.17.1](https://ziglang.org/download/), a C compiler available as `cc` and the libc development files. From the root of the Flint repository, run:

```sh
zig build -Doptimize=fast
export PATH="$PWD/zig-out/bin:$PATH"
```

The first command builds Flint. The second lets you run `flint` from any directory in this terminal.

### Create a project

Make a directory for the program and one for its source files:

```sh
mkdir -p duration/src
cd duration
```

Create `flint.toml` in `duration` and give the project a name:

```toml
name = "duration"
```

Now create `src/main.fl`:

```flint
import flint/io

pub fn main() -> Nil {
  io.println("1 h 35 min")
}
```

Save both files. Run the program from `duration`, the directory that contains `flint.toml`:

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
  let start = string.concat(int.to_string(hours), " h ")
  let end = string.concat(int.to_string(left), " min")
  string.concat(start, end)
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

`int.to_string` turns `1` into `"1"`. Then `string.concat` joins `"1"` and `" h "` to make `"1 h "`. The space after `h` separates the two parts when the last line joins them. That line returns the finished string to `main`.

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
    [Film(title, _), .._] -> title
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
3. `[Film(title, _), .._]` keeps the title and ignores both the running time and the remaining items. The function returns `"The Lake"`.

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

Replace `main` with this function:

```flint
pub fn main() -> Int {
  let first = schedule.Film("The Lake", 95)
  let second = schedule.Film("Night Train", 80)
  let evening = [first, schedule.Break(15), second]
  case io.read_line() {
    Error(_) -> {
      io.eprintln("Could not read a line.")
      1
    }
    Ok(line) -> case parse_minimum(line) {
      Error(message) -> {
        io.eprintln(message)
        1
      }
      Ok(n) -> {
        io.println_int(schedule.count_films(evening, at_least(n)))
        0
      }
    }
  }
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

This time `main` returns an `Int`. The shell uses it as the program’s **exit status**. We return `0` when we have an answer and `1` when something went wrong. `io.eprintln` sends a message to standard error, keeping it separate from the count on standard output.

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

`result.map_error` replaces the parser’s error message and leaves a successful result alone. `result.try` calls `check_minimum` only when it gets `Ok(n)`. If it gets an error, it returns that error unchanged.

Which inputs reach `check_minimum`? Make a prediction, then run the same three commands from [Error handling](#error-handling).

| Input | After `result.map_error` | After `result.try` |
| --- | --- | --- |
| `90` | `Ok(90)` | `Ok(90)` |
| `ninety` | `Error("Enter a whole number of minutes.")` | Same error |
| `-5` | `Ok(-5)` | `Error("The minimum cannot be negative.")` |

### Does the order matter?

Swap the two lines that start with `|>` in `parse_minimum`. Try `-5` and `ninety` again. Which message changed?

<details>
<summary>Check your answer</summary>

Both inputs now give `Enter a whole number of minutes.` With `result.map_error` last, it replaces errors from `check_minimum` as well as errors from `int.parse`. Move it back before `result.try` to keep the more precise message for negative numbers.

</details>

Try changing the program to count films that run for **at most** the number of minutes you enter. Keep the same input checks. Test `79`, `80` and `95`. You should get `0`, `1` and `2`. Which part of the program can you leave alone when the rule changes?
