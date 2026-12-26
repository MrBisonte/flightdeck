/** One small file per old address. GitHub Pages has no redirects of its own. */
import type { APIRoute, GetStaticPaths } from "astro";
import { MOVED, movedPage } from "../lib/moved.ts";
import { url } from "../lib/site.ts";

export const getStaticPaths = (() => MOVED.map(({ file, to, rest }) => ({ params: { moved: file }, props: { to, rest } }))) satisfies GetStaticPaths;

export const GET: APIRoute = ({ props }) => new Response(movedPage(url(props.to), props.rest), { headers: { "content-type": "text/html" } });
