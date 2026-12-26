import { clock, stateAt } from "../lib/play.ts";

/** One row of the track that Replay.astro writes into the page. */
interface State { x: number; kills: number; hp: number; place: string }

/** A whole run takes this long to play, however long it was. */
const PLAY_MS = 20_000;
const still = matchMedia("(prefers-reduced-motion: reduce)");

/** Connect one replay. The returned function stops it. */
function connect(root: HTMLElement): () => void {
  const find = <T extends HTMLElement>(name: string) => root.querySelector<T>(`[data-${name}]`)!;
  const [plot, line, hero, now] = [find("plot"), find("line"), find("hero"), find("now")];
  const slider = find<HTMLInputElement>("slider");
  const button = find<HTMLButtonElement>("play");
  const [up, down] = [find("up"), find("down")];
  const dies = up.hidden;
  const end = Number(root.dataset.end);
  const track = JSON.parse(find("track").textContent!) as State[];
  const bosses = [...root.querySelectorAll<HTMLElement>("[data-from]")];
  let frame = 0;

  /** Show the run at `x` seconds. */
  function show(x: number): void {
    const state = stateAt(track, x);
    if (!state) return;
    const over = x >= end;
    const at = String(end > 0 ? (100 * x) / end : 100);
    line.hidden = over;
    line.style.setProperty("--now", at);
    hero.style.setProperty("--at", at);
    up.hidden = over && dies;
    down.hidden = !up.hidden;
    for (const boss of bosses) {
      boss.hidden = x < Number(boss.dataset.from) || x >= Number(boss.dataset.to ?? Infinity);
    }
    const text = `${clock(x)} | kills ${state.kills} | health ${state.hp} | ${over ? "end of the run" : state.place}`;
    now.textContent = text;
    slider.setAttribute("aria-valuetext", text);
  }
  function stop(): void {
    cancelAnimationFrame(frame);
    frame = 0;
    button.textContent = "Play this run";
  }
  /** The moment of the slider. A look with the mouse does not change it. */
  const chosen = () => Math.min(Number(slider.value), end);
  function play(): void {
    const from = Number(slider.value) >= end ? 0 : Number(slider.value);
    const start = performance.now();
    button.textContent = "Pause";
    const step = (time: number) => {
      const x = Math.min(end, from + (Math.max(0, time - start) / PLAY_MS) * end);
      slider.value = String(x);
      show(x);
      if (x < end) frame = requestAnimationFrame(step);
      else { slider.value = slider.max; stop(); }
    };
    frame = requestAnimationFrame(step);
  }

  slider.addEventListener("input", () => { stop(); show(chosen()); });
  button.addEventListener("click", () => (frame ? stop() : play()));
  // The mouse reads any moment. A finger scrolls the page, so touch uses the slider.
  plot.addEventListener("pointermove", (event) => {
    if (frame || event.pointerType !== "mouse") return;
    const box = plot.getBoundingClientRect();
    show(end * Math.min(1, Math.max(0, (event.clientX - box.left) / box.width)));
  });
  plot.addEventListener("pointerleave", () => { if (!frame) show(chosen()); });

  const allowMotion = () => { if (still.matches) stop(); button.hidden = still.matches; };
  still.addEventListener("change", allowMotion);
  allowMotion();
  find("controls").hidden = false;
  show(end);
  return stop;
}

const stops = [...document.querySelectorAll<HTMLElement>("[data-replay]")].map(connect);
for (const choice of document.querySelectorAll("[data-choose-run]")) {
  choice.addEventListener("change", () => stops.forEach((stop) => stop()));
}
