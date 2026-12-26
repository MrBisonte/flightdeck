/** The state of the daily job. `late` means no success for over 48 hours. */
export type JobState = "never" | "recent" | "late";

const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;
/** The job runs once a day. One missed run is not a warning, two are. */
const LATE_AFTER = 48 * HOUR;

const count = (n: number, unit: string): string => `${n} ${unit}${n === 1 ? "" : "s"} ago`;

/** The age of a moment in words. Null when there is no moment, or it is after `now`. */
export function ago(then: number | null, now: number): string | null {
  if (then === null || Number.isNaN(then) || then > now) return null;
  const age = now - then;
  if (age < MINUTE) return "less than a minute ago";
  if (age < HOUR) return count(Math.floor(age / MINUTE), "minute");
  if (age < 2 * DAY) return count(Math.floor(age / HOUR), "hour");
  return count(Math.floor(age / DAY), "day");
}

/** The state of the daily job, from its last success in epoch milliseconds. */
export function jobState(lastSuccess: number | null, now: number): JobState {
  if (lastSuccess === null || Number.isNaN(lastSuccess)) return "never";
  return now - lastSuccess > LATE_AFTER ? "late" : "recent";
}

/** The headline on the newest record. Null keeps the date that the page already shows. */
export function newestText(newest: number | null, now: number): string | null {
  const age = ago(newest, now);
  return age && `Newest record: ${age}`;
}

/** The sentence on the daily job. Null keeps the sentence that the page already shows. */
export function jobText(lastSuccess: number | null, now: number): string | null {
  const age = ago(lastSuccess, now);
  if (!age) return null;
  return jobState(lastSuccess, now) === "late" ? `Warning: the daily job last succeeded ${age}.` : `The daily job ran ${age}.`;
}
