import assert from "node:assert/strict";
import { test } from "node:test";
import { turns } from "../src/lib/wasm.ts";

/** Work that ends when the test says so. */
function work() {
  let began = false;
  const { promise, resolve, reject } = Promise.withResolvers<string>();
  return { began: () => began, start: () => { began = true; return promise; }, resolve, reject };
}
const never = new AbortController().signal;
/** Let every waiting promise go on. */
const settle = () => new Promise((done) => setImmediate(done));

test("one piece of work runs at a time, in the order of the calls", async () => {
  const inTurn = turns();
  const [a, b] = [work(), work()];
  const [first, second] = [inTurn(a.start, never), inTurn(b.start, never)];
  await settle();
  assert.deepEqual([a.began(), b.began()], [true, false]);
  a.resolve("a");
  b.resolve("b");
  assert.deepEqual([await first, await second], ["a", "b"]);
});

test("a stop of work that waits takes it out of the queue and leaves the work that runs", async () => {
  const inTurn = turns();
  const [a, b, c] = [work(), work(), work()];
  const stop = new AbortController();
  const first = inTurn(a.start, never);
  const second = assert.rejects(inTurn(b.start, stop.signal), /stopped by the reader/);
  const third = inTurn(c.start, never);
  await settle();
  stop.abort(new Error("stopped by the reader"));
  await second;
  a.resolve("a");
  c.resolve("c");
  assert.deepEqual([await first, await third, b.began()], ["a", "c", false]);
});

test("work that fails, or that its own stop ends, lets the next one run", async () => {
  const inTurn = turns();
  const [a, b] = [work(), work()];
  const stop = new AbortController();
  stop.signal.addEventListener("abort", () => a.reject(new Error("the engine ended")));
  const first = assert.rejects(inTurn(a.start, stop.signal), /the engine ended/);
  const second = inTurn(b.start, never);
  await settle();
  stop.abort();
  await first;
  b.resolve("b");
  assert.equal(await second, "b");
});

test("a stop before the call starts nothing", async () => {
  const a = work();
  await assert.rejects(turns()(a.start, AbortSignal.abort(new Error("stopped by the reader"))), /stopped by the reader/);
  await settle();
  assert.equal(a.began(), false);
});
