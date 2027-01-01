// SPDX-License-Identifier: AGPL-3.0-or-later

// Execute the emitted WebAssembly build of stdlib/algo.drg end-to-end.
//
// The script reads algo.wasm from the directory given as process.argv[2] (default /tmp),
// instantiates it with an empty import object, and exercises every exported helper of the
// deterministic i32 sorting and search standard library of issue #194.
//
// Every helper takes its array by pointer and length, so the harness lays its input words
// into the zero initialized page through the algo-word-write export of the module and reads
// the results back through the algo-word-read export. The module allocates nothing at all,
// so the bump pointer of the arena stays at its start and the scratch buffer at BASE 1024
// is never overlapped by anything.
//
// The same inputs, expected values, and final results line appear in
// tests/conformance/run_stdlib_algo_c99.c, so the Wasm and C99 backends are pinned to one
// behaviour for every helper:
//
//   algo-is-sorted     #t when n <= 1 or every a[i] <= a[i+1]
//   algo-sort-i32      deterministic in place heapsort, ascending
//   algo-lower-bound   smallest index i in [0, n] with a[i] >= target, or n
//   algo-binary-search the first index of target, or -1 when it is absent
//   algo-reverse       the array in reverse order
//   algo-sum-i32       the wrapping i32 sum
//   algo-count-lt      the count of elements strictly less than the pivot
//
// On top of the shared scenarios this harness pins every documented trap as a
// WebAssembly.RuntimeError: a negative length on every one of the seven algorithmic
// helpers.

import fs from "node:fs";
import path from "node:path";

const dir = process.argv[2] || "/tmp";

let assertions = 0;

function fail(message) {
  console.error("FAIL: " + message);
  process.exit(1);
}

function check(actual, expected, label) {
  assertions += 1;
  if (actual !== expected) {
    fail(label + ": expected " + String(expected) + ", got " + String(actual));
  }
}

function expectTrap(fn, label) {
  assertions += 1;
  let trapped = false;
  try {
    fn();
  } catch (error) {
    if (error instanceof WebAssembly.RuntimeError) {
      trapped = true;
    } else {
      fail(label + ": expected a WebAssembly.RuntimeError, got " + error);
    }
  }
  if (!trapped) {
    fail(label + ": expected a trap, but the call returned");
  }
}

const file = path.join(dir, "algo.wasm");
let bytes;
try {
  bytes = fs.readFileSync(file);
} catch (error) {
  fail("cannot read " + file + ": " + error.message);
}

let algo;
try {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  algo = instance.exports;
} catch (error) {
  fail("cannot instantiate " + file + ": " + error.message);
}

// The exports keep their surface names, including the hyphens.
const isSorted = algo["algo-is-sorted"];
const sortI32 = algo["algo-sort-i32"];
const lowerBound = algo["algo-lower-bound"];
const binarySearch = algo["algo-binary-search"];
const reverseArray = algo["algo-reverse"];
const sumI32 = algo["algo-sum-i32"];
const countLt = algo["algo-count-lt"];
const wordWrite = algo["algo-word-write"];
const wordRead = algo["algo-word-read"];

for (const [name, fn] of [
  ["algo-is-sorted", isSorted],
  ["algo-sort-i32", sortI32],
  ["algo-lower-bound", lowerBound],
  ["algo-binary-search", binarySearch],
  ["algo-reverse", reverseArray],
  ["algo-sum-i32", sumI32],
  ["algo-count-lt", countLt],
  ["algo-word-write", wordWrite],
  ["algo-word-read", wordRead],
]) {
  check(typeof fn, "function", "stdlib/algo export " + name);
}

// ---------------------------------------------------------------------------------------
// The scratch array
// ---------------------------------------------------------------------------------------

const BASE = 1024;

function writeWords(words) {
  for (let i = 0; i < words.length; i += 1) {
    wordWrite(BASE + i * 4, words[i]);
  }
}

function readWords(n) {
  const out = [];
  for (let i = 0; i < n; i += 1) {
    out.push(wordRead(BASE + i * 4));
  }
  return out;
}

function load(words) {
  writeWords(words);
  return words.length;
}

function expectWords(expected, label) {
  const actual = readWords(expected.length);
  for (let i = 0; i < expected.length; i += 1) {
    check(actual[i], expected[i], label + " element " + String(i));
  }
}

// ---------------------------------------------------------------------------------------
// algo-word-write and algo-word-read
// ---------------------------------------------------------------------------------------

wordWrite(BASE, 123456789);
check(wordRead(BASE), 123456789, "word-write then word-read of 123456789");
wordWrite(BASE, -2147483648);
check(wordRead(BASE), -2147483648, "word-write then word-read of INT32_MIN");
wordWrite(BASE, 2147483647);
check(wordRead(BASE), 2147483647, "word-write then word-read of INT32_MAX");
wordWrite(BASE, 0);
check(wordRead(BASE), 0, "word-write then word-read of 0");
writeWords([11, 22, 33]);
check(wordRead(BASE), 11, "writeWords lays element 0 at BASE");
check(wordRead(BASE + 4), 22, "writeWords lays element 1 at BASE + 4");
check(wordRead(BASE + 8), 33, "writeWords lays element 2 at BASE + 8");

// ---------------------------------------------------------------------------------------
// algo-is-sorted
// ---------------------------------------------------------------------------------------

let n = load([]);
check(isSorted(BASE, n), 1, "is-sorted of the empty array");
n = load([7]);
check(isSorted(BASE, n), 1, "is-sorted of a single element");
n = load([1, 2, 3, 4, 5]);
check(isSorted(BASE, n), 1, "is-sorted of an ascending array");
n = load([5, 4, 3, 2, 1]);
check(isSorted(BASE, n), 0, "is-sorted of a descending array");
n = load([1, 2, 3, 5, 4]);
check(isSorted(BASE, n), 0, "is-sorted of an array whose last pair is inverted");
n = load([2, 1, 3, 4, 5]);
check(isSorted(BASE, n), 0, "is-sorted of an array whose first pair is inverted");
n = load([4, 4, 4, 4]);
check(isSorted(BASE, n), 1, "is-sorted of an all equal array");
n = load([1, 1, 2, 3, 3, 3]);
check(isSorted(BASE, n), 1, "is-sorted of an ascending array with duplicates");
n = load([-2147483648, -5, -1, 0, 2147483647]);
check(isSorted(BASE, n), 1, "is-sorted of an ascending array of negative and positive words");
n = load([-5, 0, -2147483648, 2147483647, -1]);
check(isSorted(BASE, n), 0, "is-sorted of an unsorted array of negative and positive words");
n = load([0, -1]);
check(isSorted(BASE, n), 0, "is-sorted of [0, -1]");
n = load([-1, 0]);
check(isSorted(BASE, n), 1, "is-sorted of [-1, 0]");

// ---------------------------------------------------------------------------------------
// algo-sort-i32
// ---------------------------------------------------------------------------------------

// A zero length sort writes nothing at all: the sentinel word stays put.
wordWrite(BASE, 555);
n = load([]);
check(sortI32(BASE, n), undefined, "sort-i32 of the empty array returns unit");
check(wordRead(BASE), 555, "sort-i32 of the empty array writes nothing");

n = load([7]);
check(sortI32(BASE, n), undefined, "sort-i32 of a single element returns unit");
expectWords([7], "sort-i32 of a single element");

// An ascending array stays ascending.
n = load([1, 2, 3, 4, 5]);
sortI32(BASE, n);
expectWords([1, 2, 3, 4, 5], "sort-i32 of an ascending array");
check(isSorted(BASE, n), 1, "is-sorted holds after sorting an ascending array");

// A descending array becomes ascending.
n = load([5, 4, 3, 2, 1]);
sortI32(BASE, n);
expectWords([1, 2, 3, 4, 5], "sort-i32 of a descending array");
check(isSorted(BASE, n), 1, "is-sorted holds after sorting a descending array");

// Duplicates collapse into one sorted run.
n = load([3, 1, 3, 1, 2, 3]);
sortI32(BASE, n);
expectWords([1, 1, 2, 3, 3, 3], "sort-i32 of an array with duplicates");

// An all equal array is unchanged.
n = load([4, 4, 4, 4]);
sortI32(BASE, n);
expectWords([4, 4, 4, 4], "sort-i32 of an all equal array");

// The extreme words of the i32 range sort by their signed value.
n = load([-5, 0, -2147483648, 2147483647, -1]);
sortI32(BASE, n);
expectWords([-2147483648, -5, -1, 0, 2147483647], "sort-i32 of the extreme words");
check(isSorted(BASE, n), 1, "is-sorted holds after sorting the extreme words");

// A sixteen element array pushes the heap past a single level.
n = load([17, -3, 42, 0, -2147483648, 2147483647, 17, 5,
          -9, 8, 42, 1, 0, -500, 999, 7]);
sortI32(BASE, n);
expectWords([-2147483648, -500, -9, -3, 0, 0, 1, 5,
             7, 8, 17, 17, 42, 42, 999, 2147483647], "sort-i32 of sixteen elements");
check(isSorted(BASE, n), 1, "is-sorted holds after sorting sixteen elements");

// Sorting the already sorted result again leaves it unchanged, so the sort is idempotent.
sortI32(BASE, n);
expectWords([-2147483648, -500, -9, -3, 0, 0, 1, 5,
             7, 8, 17, 17, 42, 42, 999, 2147483647], "sort-i32 is idempotent");
check(isSorted(BASE, n), 1, "is-sorted holds after sorting a sorted array");

// ---------------------------------------------------------------------------------------
// algo-lower-bound
// ---------------------------------------------------------------------------------------

n = load([1, 2, 3, 4, 5]);
check(lowerBound(BASE, n, 3), 2, "lower-bound of 3 in [1..5]");
check(lowerBound(BASE, n, 1), 0, "lower-bound of the first element");
check(lowerBound(BASE, n, 5), 4, "lower-bound of the last element");
check(lowerBound(BASE, n, 0), 0, "lower-bound of an element below every element");
check(lowerBound(BASE, n, 6), 5, "lower-bound of an element above every element");
check(lowerBound(BASE, n, -2147483648), 0, "lower-bound of INT32_MIN");
check(lowerBound(BASE, n, 2147483647), 5, "lower-bound of INT32_MAX");

n = load([]);
check(lowerBound(BASE, n, 5), 0, "lower-bound in the empty array is 0");
check(lowerBound(BASE, n, 0), 0, "lower-bound of 0 in the empty array is 0");

n = load([7]);
check(lowerBound(BASE, n, 7), 0, "lower-bound of the only element");
check(lowerBound(BASE, n, 6), 0, "lower-bound below the only element");
check(lowerBound(BASE, n, 8), 1, "lower-bound above the only element");

// Duplicates: the bound is the first of the equal run.
n = load([1, 1, 2, 3, 3, 3]);
check(lowerBound(BASE, n, 1), 0, "lower-bound of the duplicated 1 run");
check(lowerBound(BASE, n, 2), 2, "lower-bound of the single 2");
check(lowerBound(BASE, n, 3), 3, "lower-bound of the duplicated 3 run");
check(lowerBound(BASE, n, 0), 0, "lower-bound below every duplicated element");
check(lowerBound(BASE, n, 4), 6, "lower-bound above every duplicated element");

n = load([-2147483648, -5, -1, 0, 2147483647]);
check(lowerBound(BASE, n, -1), 2, "lower-bound of -1 among extreme words");
check(lowerBound(BASE, n, -6), 1, "lower-bound of -6 among extreme words");
check(lowerBound(BASE, n, 0), 3, "lower-bound of 0 among extreme words");
check(lowerBound(BASE, n, 2147483646), 4, "lower-bound of 2147483646 among extreme words");

// ---------------------------------------------------------------------------------------
// algo-binary-search
// ---------------------------------------------------------------------------------------

n = load([1, 2, 3, 4, 5]);
check(binarySearch(BASE, n, 3), 2, "binary-search finds the middle element");
check(binarySearch(BASE, n, 1), 0, "binary-search finds the first element");
check(binarySearch(BASE, n, 5), 4, "binary-search finds the last element");
check(binarySearch(BASE, n, 0), -1, "binary-search misses below every element");
check(binarySearch(BASE, n, 6), -1, "binary-search misses above every element");
check(binarySearch(BASE, n, -2147483648), -1, "binary-search misses INT32_MIN");
check(binarySearch(BASE, n, 2147483647), -1, "binary-search misses INT32_MAX");

n = load([]);
check(binarySearch(BASE, n, 5), -1, "binary-search in the empty array misses");
check(binarySearch(BASE, n, 0), -1, "binary-search of 0 in the empty array misses");

n = load([7]);
check(binarySearch(BASE, n, 7), 0, "binary-search finds the only element");
check(binarySearch(BASE, n, 6), -1, "binary-search misses below the only element");
check(binarySearch(BASE, n, 8), -1, "binary-search misses above the only element");

// Duplicates: the search reports the first occurrence of the equal run.
n = load([1, 1, 2, 3, 3, 3]);
check(binarySearch(BASE, n, 1), 0, "binary-search finds the first of the duplicated 1s");
check(binarySearch(BASE, n, 2), 2, "binary-search finds the single 2");
check(binarySearch(BASE, n, 3), 3, "binary-search finds the first of the duplicated 3s");
check(binarySearch(BASE, n, 4), -1, "binary-search misses above the duplicated array");
check(binarySearch(BASE, n, 0), -1, "binary-search misses below the duplicated array");

n = load([-2147483648, -5, -1, 0, 2147483647]);
check(binarySearch(BASE, n, -2147483648), 0, "binary-search finds INT32_MIN");
check(binarySearch(BASE, n, -1), 2, "binary-search finds -1");
check(binarySearch(BASE, n, 2147483647), 4, "binary-search finds INT32_MAX");
check(binarySearch(BASE, n, -6), -1, "binary-search misses -6");

// The search only reads the array: every word of the last loaded array is still there.
expectWords([-2147483648, -5, -1, 0, 2147483647],
            "binary-search leaves the array untouched");

// ---------------------------------------------------------------------------------------
// algo-reverse
// ---------------------------------------------------------------------------------------

// A zero length reversal writes nothing at all: the sentinel word stays put.
wordWrite(BASE, 555);
n = load([]);
check(reverseArray(BASE, n), undefined, "reverse of the empty array returns unit");
check(wordRead(BASE), 555, "reverse of the empty array writes nothing");

n = load([7]);
reverseArray(BASE, n);
expectWords([7], "reverse of a single element");

n = load([1, 2, 3, 4, 5]);
reverseArray(BASE, n);
expectWords([5, 4, 3, 2, 1], "reverse of an odd length array");

n = load([1, 2, 3, 4]);
reverseArray(BASE, n);
expectWords([4, 3, 2, 1], "reverse of an even length array");

n = load([4, 4, 4, 4]);
reverseArray(BASE, n);
expectWords([4, 4, 4, 4], "reverse of an all equal array");

n = load([3, 1, 3, 1, 2, 3]);
reverseArray(BASE, n);
expectWords([3, 2, 1, 3, 1, 3], "reverse of an array with duplicates");

n = load([-5, 0, -2147483648, 2147483647, -1]);
reverseArray(BASE, n);
expectWords([-1, 2147483647, -2147483648, 0, -5], "reverse of the extreme words");

// Reversing twice restores the original array.
reverseArray(BASE, n);
expectWords([-5, 0, -2147483648, 2147483647, -1], "reverse is its own inverse");

// ---------------------------------------------------------------------------------------
// algo-sum-i32
// ---------------------------------------------------------------------------------------

n = load([]);
check(sumI32(BASE, n), 0, "sum of the empty array is 0");

n = load([7]);
check(sumI32(BASE, n), 7, "sum of a single element");

n = load([1, 2, 3, 4, 5]);
check(sumI32(BASE, n), 15, "sum of [1..5]");

n = load([3, 1, 3, 1, 2, 3]);
check(sumI32(BASE, n), 13, "sum of an array with duplicates");

n = load([4, 4, 4, 4]);
check(sumI32(BASE, n), 16, "sum of an all equal array");

n = load([-5, 0, -2147483648, 2147483647, -1]);
check(sumI32(BASE, n), -7, "sum of the extreme words");

n = load([17, -3, 42, 0, -2147483648, 2147483647, 17, 5,
          -9, 8, 42, 1, 0, -500, 999, 7]);
check(sumI32(BASE, n), 625, "sum of sixteen elements");

// The sum wraps with the two's-complement add rule instead of trapping.
n = load([2147483647, 1]);
check(sumI32(BASE, n), -2147483648, "sum wraps past INT32_MAX to INT32_MIN");
n = load([-2147483648, -1]);
check(sumI32(BASE, n), 2147483647, "sum wraps below INT32_MIN to INT32_MAX");
n = load([2147483647, 2147483647, -2147483648, -2147483648]);
check(sumI32(BASE, n), -2, "sum of two INT32_MAX and two INT32_MIN words");

// ---------------------------------------------------------------------------------------
// algo-count-lt
// ---------------------------------------------------------------------------------------

n = load([]);
check(countLt(BASE, n, 0), 0, "count-lt in the empty array is 0");

n = load([1, 2, 3, 4, 5]);
check(countLt(BASE, n, 1), 0, "count-lt with a pivot below every element");
check(countLt(BASE, n, 3), 2, "count-lt with a pivot on an element");
check(countLt(BASE, n, 4), 3, "count-lt with a pivot between elements");
check(countLt(BASE, n, 6), 5, "count-lt with a pivot above every element");
check(countLt(BASE, n, -2147483648), 0, "count-lt with INT32_MIN as the pivot");
check(countLt(BASE, n, 2147483647), 5, "count-lt with INT32_MAX as the pivot");

// The count is over the whole array, sorted or not.
n = load([3, 1, 3, 1, 2, 3]);
check(countLt(BASE, n, 1), 0, "count-lt of 1 in the duplicated array");
check(countLt(BASE, n, 2), 2, "count-lt of 2 in the duplicated array");
check(countLt(BASE, n, 3), 3, "count-lt of 3 in the duplicated array");
check(countLt(BASE, n, 4), 6, "count-lt of 4 in the duplicated array");

n = load([-5, 0, -2147483648, 2147483647, -1]);
check(countLt(BASE, n, 0), 3, "count-lt of 0 among the extreme words");
check(countLt(BASE, n, -1), 2, "count-lt of -1 among the extreme words");
check(countLt(BASE, n, 5), 4, "count-lt of 5 among the extreme words");
check(countLt(BASE, n, -2147483648), 0, "count-lt of INT32_MIN among the extreme words");
check(countLt(BASE, n, 2147483647), 4, "count-lt of INT32_MAX among the extreme words");

// ---------------------------------------------------------------------------------------
// Documented traps
// ---------------------------------------------------------------------------------------

// Every algorithmic helper rejects a negative length with the divide by zero trap.
writeWords([1, 2, 3]);
expectTrap(() => isSorted(BASE, -1), "is-sorted(-1) traps");
expectTrap(() => sortI32(BASE, -1), "sort-i32(-1) traps");
expectTrap(() => lowerBound(BASE, -1, 2), "lower-bound(-1) traps");
expectTrap(() => binarySearch(BASE, -1, 2), "binary-search(-1) traps");
expectTrap(() => reverseArray(BASE, -1), "reverse(-1) traps");
expectTrap(() => sumI32(BASE, -1), "sum-i32(-1) traps");
expectTrap(() => countLt(BASE, -1, 2), "count-lt(-1) traps");

// The trap fires before any word of the array is touched, for a length far below zero as
// well.
expectTrap(() => isSorted(BASE, -2147483648), "is-sorted(INT32_MIN) traps");
expectTrap(() => sortI32(BASE, -2147483648), "sort-i32(INT32_MIN) traps");
expectTrap(() => lowerBound(BASE, -2147483648, 0), "lower-bound(INT32_MIN) traps");
expectTrap(() => binarySearch(BASE, -2147483648, 0), "binary-search(INT32_MIN) traps");
expectTrap(() => reverseArray(BASE, -2147483648), "reverse(INT32_MIN) traps");
expectTrap(() => sumI32(BASE, -2147483648), "sum-i32(INT32_MIN) traps");
expectTrap(() => countLt(BASE, -2147483648, 0), "count-lt(INT32_MIN) traps");

// The array is unchanged after the trapping calls.
expectWords([1, 2, 3], "the scratch array survives the trapping calls");

console.log("WASM stdlib algo exec tests passed: " + assertions + " assertions");
