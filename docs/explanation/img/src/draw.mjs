// Renders the diagrams in diagrams.mjs to ../<name>.svg in the hand-drawn style of Excalidraw.
//
// Shapes come from rough.js (the library Excalidraw uses), with a fixed seed per shape so the output
// is the same on every run. Text uses Excalifont, embedded as base64 in every SVG, because an SVG
// shown as an image cannot load fonts from elsewhere. Excalifont is licensed under the SIL Open Font
// License 1.1 (https://github.com/excalidraw/excalidraw).
//
// Usage (see README.md next to this file):
//   ROUGHJS=/path/to/node_modules/roughjs/bundled/rough.esm.js \
//   FONT=/path/to/Excalifont-Regular-<latin subset>.woff2 node draw.mjs [name...]
//
// The script checks its own layout and exits with an error if text does not fit its box, if two
// boxes partly overlap, or if a label overlaps a box.

import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import { pathToFileURL, fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const roughSpec = process.env.ROUGHJS ?? 'roughjs';
const rough = (await import(roughSpec.startsWith('/') ? pathToFileURL(roughSpec).href : roughSpec)).default;
const fontPath = process.env.FONT;
if (!fontPath) throw new Error('set FONT to the Latin subset of Excalifont (.woff2)');
const fontBytes = fs.readFileSync(fontPath);
const metrics = readMetrics(fontBytes);
const { diagrams } = await import(pathToFileURL(path.join(here, 'diagrams.mjs')).href);

export const colors = {
  stroke: '#1e1e1e',
  muted: '#495057',
  blue: '#a5d8ff',
  red: '#ffc9c9',
  green: '#b2f2bb',
  yellow: '#ffec99',
  violet: '#d0bfff',
  gray: '#e9ecef',
  white: '#ffffff',
};

const fontFamily = "Excalifont, Virgil, 'Segoe Print', 'Comic Sans MS', cursive";
const lineHeight = 1.25;
const pad = 10;

// ---------------------------------------------------------------------------------------------
// Font metrics: advance widths from the woff2's `cmap` (format 4) and `hmtx` tables, which this
// font stores untransformed. Kerning is ignored, so widths are slightly pessimistic.

function readMetrics(b) {
  const numTables = b.readUInt16BE(12);
  const known = ['cmap', 'head', 'hhea', 'hmtx', 'maxp', 'name', 'OS/2', 'post', 'cvt ', 'fpgm', 'glyf', 'loca', 'prep', 'CFF ', 'VORG', 'EBDT', 'EBLC', 'gasp', 'hdmx', 'kern', 'LTSH', 'PCLT', 'VDMX', 'vhea', 'vmtx', 'BASE', 'GDEF', 'GPOS', 'GSUB'];
  let off = 48;
  const base128 = () => {
    let v = 0;
    for (let i = 0; i < 5; i++) {
      const x = b[off++];
      v = v * 128 + (x & 127);
      if (!(x & 128)) return v;
    }
    throw new Error('bad UIntBase128');
  };
  const tables = [];
  for (let i = 0; i < numTables; i++) {
    const flags = b[off++];
    let tag;
    if ((flags & 63) === 63) { tag = b.toString('ascii', off, off + 4); off += 4; } else tag = known[flags & 63];
    const version = (flags >> 6) & 3;
    const length = base128();
    const transformed = tag === 'glyf' || tag === 'loca' ? version !== 3 : version !== 0;
    tables.push({ tag, length: transformed ? base128() : length });
  }
  const data = zlib.brotliDecompressSync(b.subarray(off, off + b.readUInt32BE(20)));
  const t = {};
  let at = 0;
  for (const { tag, length } of tables) { t[tag] = data.subarray(at, at + length); at += length; }
  const unitsPerEm = t.head.readUInt16BE(18);
  const numberOfHMetrics = t.hhea.readUInt16BE(34);
  const advance = (gid) => t.hmtx.readUInt16BE(4 * Math.min(gid, numberOfHMetrics - 1));
  const cmap = t.cmap;
  let sub = -1;
  for (let i = 0; i < cmap.readUInt16BE(2); i++) {
    const o = cmap.readUInt32BE(8 + i * 8);
    if (cmap.readUInt16BE(o) === 4) { sub = o; break; }
  }
  if (sub < 0) throw new Error('no format 4 cmap');
  const segX2 = cmap.readUInt16BE(sub + 6);
  const glyphOf = (code) => {
    for (let s = 0; s < segX2; s += 2) {
      const end = cmap.readUInt16BE(sub + 14 + s);
      if (code > end) continue;
      const start = cmap.readUInt16BE(sub + 16 + segX2 + s);
      if (code < start) return 0;
      const delta = cmap.readInt16BE(sub + 16 + 2 * segX2 + s);
      const roPos = sub + 16 + 3 * segX2 + s;
      const ro = cmap.readUInt16BE(roPos);
      if (ro === 0) return (code + delta) & 0xffff;
      const g = cmap.readUInt16BE(roPos + ro + 2 * (code - start));
      return g === 0 ? 0 : (g + delta) & 0xffff;
    }
    return 0;
  };
  return {
    width(text, size) {
      let w = 0;
      for (const ch of text) {
        const gid = glyphOf(ch.codePointAt(0));
        if (gid === 0) throw new Error(`character ${JSON.stringify(ch)} is not in the font subset`);
        w += advance(gid);
      }
      return (w * size) / unitsPerEm;
    },
  };
}

// ---------------------------------------------------------------------------------------------
// Drawing

function esc(s) {
  return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

function roundedRect(x, y, w, h, r) {
  return `M ${x + r} ${y} L ${x + w - r} ${y} Q ${x + w} ${y}, ${x + w} ${y + r} L ${x + w} ${y + h - r} ` +
    `Q ${x + w} ${y + h}, ${x + w - r} ${y + h} L ${x + r} ${y + h} Q ${x} ${y + h}, ${x} ${y + h - r} ` +
    `L ${x} ${y + r} Q ${x} ${y}, ${x + r} ${y}`;
}

function textBlock(lines, cx, cy, size, anchor, color, halo) {
  const total = lines.length * size * lineHeight;
  const first = cy - total / 2 + size * lineHeight / 2;
  const haloAttrs = halo ? ` stroke="#ffffff" stroke-width="5" stroke-linejoin="round" paint-order="stroke"` : '';
  return lines.map((line, i) =>
    `<text x="${cx.toFixed(1)}" y="${(first + i * size * lineHeight).toFixed(1)}" font-size="${size}" text-anchor="${anchor}" ` +
    `dominant-baseline="central" fill="${color}"${haloAttrs}>${esc(line)}</text>`).join('\n');
}

function render(name, d) {
  const gen = rough.generator();
  let seed = 1;
  const nextSeed = () => (seed += 7919) % 2147483647;
  const base = { roughness: 1, bowing: 1, strokeWidth: 1.6, stroke: colors.stroke };
  const out = [];
  const boxes = [];   // drawn rectangles, for the layout checks
  const labels = [];  // free text and arrow labels, for the layout checks
  const problems = [];

  const pathsOf = (drawable) => gen.toPaths(drawable).map((p) =>
    `<path d="${p.d}" stroke="${p.stroke}" stroke-width="${p.strokeWidth}" fill="${p.fill ?? 'none'}"` +
    `${drawable.options.strokeLineDash ? ` stroke-dasharray="${drawable.options.strokeLineDash.join(' ')}"` : ''}/>`).join('\n');

  for (const el of d.elements) {
    if (el.box) {
      const [x, y, w, h] = el.box;
      const opts = {
        ...base,
        seed: nextSeed(),
        fill: el.fill ? colors[el.fill] : undefined,
        fillStyle: el.fillStyle ?? 'solid',
        hachureGap: 7,
        fillWeight: 1,
        strokeLineDash: el.dashed ? [8, 6] : undefined,
      };
      out.push(pathsOf(gen.path(roundedRect(x, y, w, h, Math.min(14, h / 4)), opts)));
      boxes.push({ x, y, w, h, name: el.text ?? '(box)' });
      if (el.text) {
        const size = el.size ?? 16;
        const lines = el.text.split('\n');
        const widest = Math.max(...lines.map((l) => metrics.width(l, size)));
        if (widest + 2 * pad > w) problems.push(`text "${el.text}" is ${widest.toFixed(0)} px wide, box is ${w}`);
        if (lines.length * size * lineHeight + 8 > h) problems.push(`text "${el.text}" is too tall for its box`);
        const anchor = el.align === 'left' ? 'start' : 'middle';
        const tx = anchor === 'start' ? x + pad : x + w / 2;
        out.push(textBlock(lines, tx, el.textY ?? y + h / 2, size, anchor, colors.stroke, false));
      }
    } else if (el.arrow) {
      const pts = el.arrow;
      const opts = { ...base, seed: nextSeed(), strokeLineDash: el.dashed ? [8, 6] : undefined };
      out.push(pathsOf(pts.length === 2 ? gen.line(...pts[0], ...pts[1], opts) : gen.linearPath(pts, opts)));
      const [ax, ay] = pts[pts.length - 2];
      const [bx, by] = pts[pts.length - 1];
      const angle = Math.atan2(by - ay, bx - ax);
      for (const side of [-1, 1]) {
        const a = angle + Math.PI + side * 0.45;
        out.push(pathsOf(gen.line(bx, by, bx + 13 * Math.cos(a), by + 13 * Math.sin(a), { ...base, seed: nextSeed() })));
      }
      if (el.label) addText(el.label, el.labelAt, el.labelSize ?? 14, el.anchor ?? 'middle', colors.stroke, true);
    } else if (el.line) {
      const [[x1, y1], [x2, y2]] = el.line;
      out.push(pathsOf(gen.line(x1, y1, x2, y2, { ...base, strokeWidth: 1, stroke: colors.muted, seed: nextSeed(), strokeLineDash: el.dashed ? [6, 6] : undefined })));
    } else if (el.text) {
      addText(el.text, el.at, el.size ?? 16, el.anchor ?? 'start', el.muted ? colors.muted : colors.stroke, el.halo ?? false);
    }
  }

  function addText(text, [x, y], size, anchor, color, halo) {
    const lines = text.split('\n');
    const w = Math.max(...lines.map((l) => metrics.width(l, size)));
    const h = lines.length * size * lineHeight;
    const left = anchor === 'middle' ? x - w / 2 : anchor === 'end' ? x - w : x;
    labels.push({ x: left, y: y - h / 2, w, h, name: text });
    if (left < 0 || left + w > d.width || y - h / 2 < 0 || y + h / 2 > d.height) problems.push(`"${text}" leaves the canvas`);
    out.push(textBlock(lines, x, y, size, anchor, color, halo));
  }

  // Layout checks.
  const inter = (a, b) => a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h;
  const inside = (a, b) => a.x >= b.x && a.y >= b.y && a.x + a.w <= b.x + b.w && a.y + a.h <= b.y + b.h;
  for (let i = 0; i < boxes.length; i++) {
    const a = boxes[i];
    if (a.x < 0 || a.y < 0 || a.x + a.w > d.width || a.y + a.h > d.height) problems.push(`box "${a.name}" leaves the canvas`);
    for (let j = i + 1; j < boxes.length; j++) {
      const b = boxes[j];
      if (inter(a, b) && !inside(a, b) && !inside(b, a)) problems.push(`boxes "${a.name}" and "${b.name}" overlap`);
    }
  }
  for (const l of labels) {
    for (const b of boxes) {
      if (inter(l, b) && !inside(l, b)) problems.push(`label "${l.name}" overlaps box "${b.name}"`);
    }
    for (const m of labels) {
      if (m !== l && inter(l, m)) problems.push(`labels "${l.name}" and "${m.name}" overlap`);
    }
  }
  if (problems.length) throw new Error(`${name}:\n  ${[...new Set(problems)].join('\n  ')}`);

  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${d.width} ${d.height}" width="${d.width}" height="${d.height}">
<!-- Generated by docs/explanation/img/src/draw.mjs from diagrams.mjs. Do not edit by hand.
     Font: Excalifont, SIL Open Font License 1.1, https://github.com/excalidraw/excalidraw -->
<title>${esc(d.title)}</title>
<defs><style>
@font-face { font-family: Excalifont; src: url(data:font/woff2;base64,${fontBytes.toString('base64')}) format('woff2'); }
text { font-family: ${fontFamily}; }
</style></defs>
<rect x="0" y="0" width="${d.width}" height="${d.height}" fill="#ffffff"/>
${out.join('\n')}
</svg>
`;
}

const wanted = process.argv.slice(2);
let failed = false;
for (const [name, d] of Object.entries(diagrams)) {
  if (wanted.length && !wanted.includes(name)) continue;
  try {
    fs.writeFileSync(path.join(here, '..', `${name}.svg`), render(name, d));
    console.log(`wrote ${name}.svg`);
  } catch (e) {
    failed = true;
    console.error(e.message);
  }
}
process.exit(failed ? 1 : 0);
