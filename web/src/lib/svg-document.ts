/**
 * The part of the DOM that Observable Plot needs to draw a chart, so a chart
 * becomes SVG text at build time with no browser and no DOM package.
 */

const escape = (s: string): string => s.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;").replaceAll('"', "&quot;");

class TextNode {
  parentNode: ElementNode | null = null;
  readonly data: string;
  constructor(data: string) {
    this.data = data;
  }
  get textContent(): string {
    return this.data;
  }
  toString(): string {
    return escape(this.data);
  }
}

type Child = ElementNode | TextNode;

class ElementNode {
  parentNode: ElementNode | null = null;
  childNodes: Child[] = [];
  readonly attributes = new Map<string, string>();
  /** Plot writes inline styles both as properties and through setProperty. */
  readonly style: Record<string, unknown> = {
    setProperty(name: string, value: string) { this[name] = value; },
    removeProperty(name: string) { delete this[name]; },
  };
  readonly ownerDocument: SvgDocument;
  readonly tagName: string;
  readonly namespaceURI: string;

  constructor(ownerDocument: SvgDocument, tagName: string, namespaceURI: string) {
    this.ownerDocument = ownerDocument;
    this.tagName = tagName;
    this.namespaceURI = namespaceURI;
  }

  setAttribute(name: string, value: unknown): void {
    this.attributes.set(name, String(value));
  }
  setAttributeNS(_space: string | null, name: string, value: unknown): void {
    this.setAttribute(name, value);
  }
  getAttribute(name: string): string | null {
    return this.attributes.get(name) ?? null;
  }
  hasAttribute(name: string): boolean {
    return this.attributes.has(name);
  }
  removeAttribute(name: string): void {
    this.attributes.delete(name);
  }

  /** Pointer marks need a browser, and a chart here is only text. */
  addEventListener(): never {
    throw new Error("A chart is drawn at build time, so tip, crosshair and pointer do not work.\nFix: remove them. Use the title channel for hover text.");
  }

  get firstChild(): Child | null {
    return this.childNodes[0] ?? null;
  }
  get nextSibling(): Child | null {
    const siblings = this.parentNode?.childNodes ?? [];
    return siblings[siblings.indexOf(this) + 1] ?? null;
  }
  removeChild<T extends Child>(node: T): T {
    this.childNodes = this.childNodes.filter((child) => child !== node);
    node.parentNode = null;
    return node;
  }
  insertBefore<T extends Child>(node: T, next: Child | null): T {
    node.parentNode?.removeChild(node);
    const at = next ? this.childNodes.indexOf(next) : this.childNodes.length;
    this.childNodes.splice(at, 0, node);
    node.parentNode = this;
    return node;
  }
  appendChild<T extends Child>(node: T): T {
    return this.insertBefore(node, null);
  }
  append(...nodes: (Child | string)[]): void {
    for (const node of nodes) this.appendChild(typeof node === "string" ? new TextNode(node) : node);
  }

  get textContent(): string {
    return this.childNodes.map((child) => child.textContent).join("");
  }
  set textContent(value: string) {
    this.childNodes = [];
    if (value !== "") this.append(String(value));
  }

  toString(): string {
    const style = Object.entries(this.style)
      .filter(([, value]) => typeof value !== "function")
      .map(([name, value]) => `${name.replace(/[A-Z]/g, (c) => `-${c.toLowerCase()}`)}:${String(value)}`)
      .join(";");
    const attributes = style ? [...this.attributes, ["style", style] as const] : [...this.attributes];
    const open = attributes.map(([k, v]) => ` ${k}="${escape(v)}"`).join("");
    const raw = this.tagName === "style";
    const inside = this.childNodes.map((child) => (raw ? child.textContent : child.toString())).join("");
    return `<${this.tagName}${open}>${inside}</${this.tagName}>`;
  }
}

const SVG = "http://www.w3.org/2000/svg";

/** The `document` to give to `Plot.plot`. Turn the result into text with `String(svg)`. */
export class SvgDocument {
  readonly documentElement: ElementNode;
  constructor() {
    this.documentElement = new ElementNode(this, "svg", SVG);
  }
  createElement(name: string): ElementNode {
    return new ElementNode(this, name, "http://www.w3.org/1999/xhtml");
  }
  createElementNS(space: string, name: string): ElementNode {
    return new ElementNode(this, name, space);
  }
  createTextNode(data: string): TextNode {
    return new TextNode(data);
  }
}
