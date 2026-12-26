import assert from "node:assert/strict";
import { createServer, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import { after, before, test } from "node:test";
import { setTimeout as sleep } from "node:timers/promises";
import { download, within } from "../src/lib/wasm.ts";

/** What each address of the test server does. */
const ANSWERS: Record<string, (r: ServerResponse) => unknown> = {
  "/whole": (r) => r.end("abc"),
  "/missing": (r) => r.writeHead(404).end("no"),
  "/silent": () => {},
  "/stops": (r) => r.write("a"),
  "/slow": async (r) => { for (const c of "abcdefgh") { r.write(c); await sleep(60); } r.end(); },
  "/cut": (r) => { r.writeHead(200, { "content-length": "9" }); r.write("a", () => r.destroy()); },
};
const server = createServer((q, r) => void ANSWERS[q.url!]!(r));
let at = "";
before(async () => {
  await new Promise<void>((done) => server.listen(0, "127.0.0.1", done));
  at = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
});
after(() => { server.closeAllConnections(); server.close(); });

const never = new AbortController().signal;
const text = async (path: string, idle: number, signal = never) => new TextDecoder().decode(await download(at + path, idle, signal));

test("a download gives every byte", async () => assert.equal(await text("/whole", 5000), "abc"));

test("a slow download that keeps coming has no time limit", async () => assert.equal(await text("/slow", 300), "abcdefgh"));

test("a download ends when nothing arrives, before the first byte or after it", async () => {
  for (const path of ["/silent", "/stops"]) await assert.rejects(text(path, 100), /^Error: Nothing arrived for 0 seconds, so the download stopped\. Check the connection/);
});

test("a missing file and a cut line fail", async () => {
  await assert.rejects(text("/missing", 5000), /missing did not load \(HTTP 404\)/);
  await assert.rejects(text("/cut", 5000));
});

test("a stop ends the download with its reason", async () => {
  const stop = new AbortController();
  const waiting = assert.rejects(text("/silent", 5000, stop.signal), /^Error: stopped by the reader/);
  await sleep(20);
  stop.abort(new Error("stopped by the reader"));
  await waiting;
  await assert.rejects(text("/whole", 5000, stop.signal), /stopped by the reader/);
});

test("an answer in time passes, and a late one fails", async () => {
  assert.equal(await within(1000, Promise.resolve(5), "late"), 5);
  await assert.rejects(within(10, new Promise(() => {}), "late"), /^Error: late/);
});
