import assert from "node:assert/strict";
import { test } from "node:test";
import { ago, jobState, jobText, newestText } from "../src/lib/home.ts";

const NOW = Date.UTC(2030, 0, 10, 12);
const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;

test("an age is in the largest unit that fits, and one is singular", () => {
  assert.equal(ago(NOW, NOW), "less than a minute ago");
  assert.equal(ago(NOW - MINUTE, NOW), "1 minute ago");
  assert.equal(ago(NOW - 59 * MINUTE, NOW), "59 minutes ago");
  assert.equal(ago(NOW - HOUR, NOW), "1 hour ago");
  assert.equal(ago(NOW - 47 * HOUR, NOW), "47 hours ago");
  assert.equal(ago(NOW - 48 * HOUR, NOW), "2 days ago");
  assert.equal(ago(NOW - 400 * DAY, NOW), "400 days ago");
});

test("a time that is absent or in the future has no age", () => {
  assert.equal(ago(null, NOW), null);
  assert.equal(ago(Number.NaN, NOW), null);
  assert.equal(ago(NOW + HOUR, NOW), null);
});

test("the daily job never ran, ran in the last 48 hours, or is late", () => {
  assert.equal(jobState(null, NOW), "never");
  assert.equal(jobState(Number.NaN, NOW), "never");
  assert.equal(jobState(NOW - HOUR, NOW), "recent");
  assert.equal(jobState(NOW - 48 * HOUR, NOW), "recent");
  assert.equal(jobState(NOW - 48 * HOUR - 1, NOW), "late");
});

test("a reader whose clock is behind sees no false warning", () => {
  assert.equal(jobState(NOW + HOUR, NOW), "recent");
  assert.equal(jobText(NOW + HOUR, NOW), null);
});

test("the text names the age, and keeps the date of the page when there is none", () => {
  assert.equal(newestText(NOW - 98 * DAY, NOW), "Newest record: 98 days ago");
  assert.equal(newestText(NOW + DAY, NOW), null);
  assert.equal(jobText(NOW - 5 * HOUR, NOW), "The daily job ran 5 hours ago.");
  assert.equal(jobText(NOW - 3 * DAY, NOW), "Warning: the daily job last succeeded 3 days ago.");
  assert.equal(jobText(null, NOW), null);
});
