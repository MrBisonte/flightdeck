/** One tag of a page, with the tags around it. */
export interface Tag {
  name: string;
  attributes: Record<string, string>;
  /** The outer tags, from the root to the parent. */
  outside: Tag[];
  /** The text inside it. */
  text: string;
}

const VOID = new Set(["meta", "link", "br", "img", "input", "hr", "source"]);
const ENTITIES: Record<string, string> = { "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": '"', "&#39;": "'", "&#x27;": "'", "&#34;": '"' };
const decode = (s: string): string => s.replace(/&(?:amp|lt|gt|quot|#39|#x27|#34);/g, (e) => ENTITIES[e]!);

function attributes(source: string): Record<string, string> {
  const found = [...source.matchAll(/([^\s=/]+)(?:="([^"]*)")?/g)];
  return Object.fromEntries(found.map((m) => [m[1]!, decode(m[2] ?? "")]));
}

/**
 * Read a page that Astro wrote. Returns every tag, and every piece of text with
 * the tags around it. The input is this site's own output, not any HTML.
 */
export function read(html: string): { tags: Tag[]; texts: { text: string; outside: Tag[] }[] } {
  const tags: Tag[] = [];
  const texts: { text: string; outside: Tag[] }[] = [];
  let open: Tag[] = [];
  const add = (raw: string) => {
    if (raw === "") return;
    const text = decode(raw);
    for (const tag of open) tag.text += text;
    texts.push({ text, outside: [...open] });
  };
  let at = 0;
  for (const m of html.matchAll(/<!--[\s\S]*?-->|<!doctype[^>]*>|<(script|style)\b([^>]*)>([\s\S]*?)<\/\1>|<\/([\w-]+)>|<([\w-]+)((?:\s+[^\s=>/]+(?:="[^"]*")?)*)\s*(\/?)>/gi)) {
    add(html.slice(at, m.index));
    at = m.index + m[0].length;
    if (m[1]) tags.push({ name: m[1], attributes: attributes(m[2]!), outside: [...open], text: m[3]! });
    else if (m[4]) open = open.slice(0, open.findLastIndex((t) => t.name === m[4]));
    else if (m[5]) {
      const tag: Tag = { name: m[5], attributes: attributes(m[6]!), outside: [...open], text: "" };
      tags.push(tag);
      if (!m[7] && !VOID.has(tag.name)) open.push(tag);
    }
  }
  return { tags, texts };
}
