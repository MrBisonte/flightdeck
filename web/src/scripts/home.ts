/** Turn the dates on the title screen into ages, and warn when the daily job is late. */
import { jobState, jobText, newestText } from "../lib/home.ts";

const feed = document.getElementById("feed");
const time = (value: string | undefined): number | null => (value ? Number(value) : null);
const write = (id: string, text: string | null): void => {
  const place = document.getElementById(id);
  if (place && text) place.textContent = text;
};

if (feed) {
  const now = Date.now();
  const job = time(feed.dataset.job);
  feed.dataset.state = jobState(job, now);
  write("newest", newestText(time(feed.dataset.newest), now));
  write("job", jobText(job, now));
}
