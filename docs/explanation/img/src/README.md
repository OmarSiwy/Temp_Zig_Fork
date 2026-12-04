# Diagram sources

`diagrams.mjs` describes every diagram (boxes, arrows, text, with coordinates). `draw.mjs` turns each
into `../<name>.svg` in the hand-drawn style of Excalidraw: shapes from rough.js with a fixed seed per
shape, and Excalifont embedded in each file as a base64 `@font-face`. It also checks the layout and
refuses to write a diagram whose text does not fit its box or whose labels overlap.

To regenerate, outside the repository:

```sh
mkdir -p /tmp/diagrams && cd /tmp/diagrams
npm init -y && npm install roughjs@4.6.6
npm pack @excalidraw/excalidraw@0.18.1 && tar xzf excalidraw-excalidraw-0.18.1.tgz
# The Latin subset of Excalifont (unicode-range U+20-7e and Latin-1) in that version:
font=package/dist/prod/fonts/Excalifont/Excalifont-Regular-a88b72a24fb54c9f94e3b5fdaa7481c9.woff2

cd <repo>/docs/explanation/img/src
ROUGHJS=/tmp/diagrams/node_modules/roughjs/bundled/rough.esm.js FONT=/tmp/diagrams/$font node draw.mjs [name...]
```

Labels may only use characters in that subset; `draw.mjs` stops with an error otherwise.
Excalifont is under the SIL Open Font License 1.1.
