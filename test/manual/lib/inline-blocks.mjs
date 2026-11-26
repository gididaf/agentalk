// Extract inline <script>/<style> bodies from HTML the way a BROWSER's
// tokenizer finds them — not the way a regex over the raw file does
// (CLAUDE.md gotcha 9: prose ABOUT <script> inside an HTML comment made a
// naive regex hash comment text, and the CSP killed the page in production).
//
// Handles: comments (skipped), quoted attribute values containing '>',
// RCDATA/RAWTEXT elements whose content is not markup (title, textarea,
// script, style), case-insensitive end tags. Good enough for our own pages;
// it flags (via `warnings`) the constructs it does not model.
export function inlineBlocks(html) {
  const out = { scripts: [], styles: [], externalScripts: [], warnings: [], tags: [] };
  const lower = html.toLowerCase();
  const n = html.length;
  let i = 0;
  while (i < n) {
    const lt = html.indexOf("<", i);
    if (lt < 0) break;
    if (html.startsWith("<!--", lt)) {
      const e = html.indexOf("-->", lt + 4);
      i = e < 0 ? n : e + 3;
      continue;
    }
    if (html.startsWith("<!", lt) || html.startsWith("<?", lt)) {
      const e = html.indexOf(">", lt);
      i = e < 0 ? n : e + 1;
      continue;
    }
    const m = /^<([a-zA-Z][a-zA-Z0-9-]*)/.exec(html.slice(lt, lt + 64));
    if (!m) {
      i = lt + 1;
      continue;
    }
    let j = lt + m[0].length;
    let q = null;
    while (j < n) {
      const c = html[j];
      if (q) {
        if (c === q) q = null;
      } else if (c === '"' || c === "'") q = c;
      else if (c === ">") break;
      j++;
    }
    const tag = m[1].toLowerCase();
    const attrs = html.slice(lt + m[0].length, j);
    out.tags.push({ tag, attrs });
    i = j + 1;
    if (tag === "script" || tag === "style" || tag === "title" || tag === "textarea") {
      const close = lower.indexOf("</" + tag, i);
      const body = html.slice(i, close < 0 ? n : close);
      if (tag === "script") {
        if (/(^|\s)src\s*=/i.test(attrs)) out.externalScripts.push(attrs);
        else out.scripts.push(body);
        if (body.includes("<!--")) out.warnings.push("script body contains '<!--' (script-data-escaped state not modelled)");
      } else if (tag === "style") out.styles.push(body);
      i = close < 0 ? n : close;
    }
  }
  return out;
}

// CSP header -> { directive: [tokens] }
export function parseCsp(h) {
  const d = {};
  for (const part of String(h || "").split(";")) {
    const toks = part.trim().split(/\s+/).filter(Boolean);
    if (toks.length) d[toks[0].toLowerCase()] = toks.slice(1);
  }
  return d;
}
