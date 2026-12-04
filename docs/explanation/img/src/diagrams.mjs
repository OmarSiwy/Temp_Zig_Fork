// One entry per diagram: canvas size, a title (for the SVG <title>), and elements in drawing order.
//   { box: [x, y, w, h], text, fill, fillStyle, dashed, size, align }
//   { arrow: [[x, y], ...], label, labelAt: [x, y], anchor, dashed }
//   { text, at: [x, y], size, anchor, muted, halo }
//   { line: [[x, y], [x, y]], dashed }
// Fills: blue = work running in parallel or analysis, yellow = one thread, red = waiting or
// blocked, green = done, gray = structure.

const lane = (label, y) => ({ text: label, at: [20, y + 25], size: 16 });

export const diagrams = {
  '01-pipeline': {
    title: 'A Debug build with LLVM: stock Zig against the fork',
    width: 900,
    height: 440,
    elements: [
      { text: 'Stock Zig: one thread analyzes and builds all LLVM IR', at: [20, 24], size: 18 },
      lane('core 1', 45), lane('core 2', 95), lane('core 3', 145),
      { box: [110, 45, 80, 40], text: 'AstGen', fill: 'gray' },
      { box: [200, 45, 440, 40], text: 'Sema + LLVM IR for every function', fill: 'blue' },
      { box: [650, 45, 120, 40], text: 'LLVM emit', fill: 'yellow' },
      { box: [780, 45, 80, 40], text: 'link', fill: 'green' },
      { box: [110, 95, 80, 40], text: 'AstGen', fill: 'gray' },
      { line: [[200, 115], [860, 115]], dashed: true },
      { box: [110, 145, 80, 40], text: 'AstGen', fill: 'gray' },
      { line: [[200, 165], [860, 165]], dashed: true },
      { text: 'idle', at: [530, 115], size: 14, anchor: 'middle', muted: true, halo: true },
      { text: 'idle', at: [530, 165], size: 14, anchor: 'middle', muted: true, halo: true },

      { text: 'Fork: 3 analysis threads, -fllvm-parts=3', at: [20, 234], size: 18 },
      lane('core 1', 255), lane('core 2', 305), lane('core 3', 355),
      { box: [110, 255, 80, 40], text: 'AstGen', fill: 'gray' },
      { box: [200, 255, 220, 40], text: 'Sema + IR, part 0', fill: 'blue' },
      { box: [430, 255, 110, 40], text: 'emit 0', fill: 'blue' },
      { box: [550, 255, 80, 40], text: 'link', fill: 'green' },
      { box: [110, 305, 80, 40], text: 'AstGen', fill: 'gray' },
      { box: [200, 305, 220, 40], text: 'Sema + IR, part 1', fill: 'blue' },
      { box: [430, 305, 110, 40], text: 'emit 1', fill: 'blue' },
      { box: [110, 355, 80, 40], text: 'AstGen', fill: 'gray' },
      { box: [200, 355, 220, 40], text: 'Sema + IR, part 2', fill: 'blue' },
      { box: [430, 355, 110, 40], text: 'emit 2', fill: 'blue' },
      { text: 'Block widths show the shape, not measured times.', at: [20, 422], size: 14, muted: true },
    ],
  },

  '02-units': {
    title: 'The units of the running example and what each one needs',
    width: 1100,
    height: 360,
    elements: [
      { box: [110, 30, 190, 50], text: 'func first', fill: 'blue' },
      { box: [700, 30, 200, 50], text: 'func second', fill: 'blue' },
      { box: [230, 160, 190, 50], text: 'nav_val limit', fill: 'gray' },
      { box: [450, 160, 230, 50], text: 'type_layout Pair(u32)', fill: 'gray' },
      { box: [710, 160, 180, 50], text: 'nav_val first', fill: 'gray' },
      { box: [920, 160, 160, 60], text: 'type_layout\nstruct { x: u8 }', fill: 'gray' },
      { box: [200, 280, 250, 50], text: 'nav_val computeLimit', fill: 'gray' },
      { arrow: [[180, 80], [300, 158]] },
      { arrow: [[240, 80], [520, 158]] },
      { arrow: [[740, 80], [360, 158]] },
      { arrow: [[770, 80], [600, 158]] },
      { arrow: [[800, 80], [800, 158]] },
      { arrow: [[860, 80], [980, 158]] },
      { arrow: [[325, 210], [325, 278]], label: 'calls util.computeLimit()\nat comptime', labelAt: [345, 244], anchor: 'start' },
      { text: 'An arrow means "needs this unit before it can go on".', at: [520, 300], size: 14, muted: true },
    ],
  },

  '03-claim-and-wait': {
    title: 'Two threads need the same declaration',
    width: 900,
    height: 320,
    elements: [
      lane('T1', 50), lane('T2', 190),
      { box: [90, 50, 160, 50], text: 'func first', fill: 'blue' },
      { box: [260, 50, 300, 50], text: 'nav_val limit (owner: T1)', fill: 'yellow' },
      { box: [570, 50, 300, 50], text: 'func first, continued', fill: 'blue' },
      { box: [90, 190, 230, 50], text: 'func second', fill: 'blue' },
      { box: [330, 190, 230, 50], text: 'waits for limit', fill: 'red' },
      { box: [570, 190, 300, 50], text: 'func second, continued', fill: 'blue' },
      { arrow: [[340, 188], [340, 102]], label: 'beginUnit: claim is\n"running", owner T1', labelAt: [355, 145], anchor: 'start' },
      { arrow: [[560, 102], [585, 188]], label: 'endUnit: done_ok,\nwake T2', labelAt: [605, 145], anchor: 'start' },
      { arrow: [[90, 285], [870, 285]] },
      { text: 'time', at: [90, 305], size: 14, muted: true },
    ],
  },

  '03-unit-states': {
    title: 'The life of one claim while workers run',
    width: 1100,
    height: 410,
    elements: [
      { box: [200, 40, 170, 50], text: 'held', fill: 'violet' },
      { box: [200, 230, 170, 50], text: 'no claim', fill: 'gray' },
      { box: [560, 40, 170, 50], text: 'picked', fill: 'blue' },
      { box: [560, 230, 170, 50], text: 'running', fill: 'yellow' },
      { box: [880, 40, 170, 50], text: 'done_ok', fill: 'green' },
      { box: [880, 170, 170, 50], text: 'done_failed', fill: 'red' },
      { box: [880, 300, 170, 50], text: 'deferred', fill: 'red', fillStyle: 'hachure' },
      { arrow: [[250, 228], [250, 92]], label: 'queued while\nbuilding a type', labelAt: [238, 160], anchor: 'end' },
      { arrow: [[320, 92], [320, 228]], label: 'type finished', labelAt: [332, 160], anchor: 'start' },
      { arrow: [[372, 236], [558, 80]], label: 'a worker\npicks it', labelAt: [490, 150], anchor: 'start' },
      { arrow: [[372, 255], [558, 255]], label: 'a thread needs it', labelAt: [465, 276] },
      { arrow: [[645, 92], [645, 228]], label: 'decide', labelAt: [657, 160], anchor: 'start' },
      { arrow: [[732, 65], [878, 65]], label: 'needed no analysis', labelAt: [805, 50] },
      { arrow: [[732, 240], [878, 80]] },
      { arrow: [[732, 255], [878, 195]] },
      { arrow: [[732, 270], [878, 325]] },
      { text: 'endUnit', at: [770, 270], size: 14 },
      { text: 'retried in the serial tail', at: [965, 375], size: 14, anchor: 'middle', muted: true },
    ],
  },

  '05-lost-write': {
    title: 'How a write was lost while the owner grew its list',
    width: 900,
    height: 360,
    elements: [
      { text: 'main thread\n(owns the list)', at: [20, 75], size: 15 },
      { text: 'T2', at: [20, 175], size: 16 },
      { box: [160, 50, 280, 50], text: '1. copy old buffer to new', fill: 'gray' },
      { box: [450, 50, 260, 50], text: '3. publish new buffer', fill: 'blue' },
      { box: [300, 150, 360, 50], text: '2. resolveNav(limit): write type, value', fill: 'yellow' },
      { box: [160, 270, 300, 60], text: 'old buffer:\nlimit has its type and value', fill: 'gray' },
      { box: [520, 270, 340, 60], text: 'new buffer, now the real one:\nlimit.resolved is null', fill: 'red' },
      { arrow: [[360, 202], [330, 268]], label: 'lands here', labelAt: [355, 236], anchor: 'start' },
      { text: 'The numbers give the order in time.', at: [520, 236], size: 14, muted: true },
    ],
  },

  '07-llvm-modes': {
    title: 'What happens to N LLVM parts in each mode',
    width: 1100,
    height: 560,
    elements: [
      { text: 'Every row starts from N parts, each its own LLVM module, filled in parallel.', at: [20, 24], size: 16 },
      { text: 'Debug', at: [20, 80], size: 16 },
      { box: [230, 52, 210, 56], text: 'compile each part\nat O0, in parallel', fill: 'blue' },
      { box: [490, 52, 170, 56], text: 'N object files', fill: 'green' },
      { arrow: [[442, 80], [488, 80]] },

      { text: 'Release,\nsplit=codegen', at: [20, 170], size: 16 },
      { box: [230, 142, 210, 56], text: 'join into\none module', fill: 'gray' },
      { box: [490, 142, 170, 56], text: 'optimize whole\nmodule, 1 thread', fill: 'yellow' },
      { box: [710, 142, 170, 56], text: 'split, generate\ncode in parallel', fill: 'blue' },
      { box: [930, 142, 150, 56], text: 'N object files', fill: 'green' },
      { arrow: [[442, 170], [488, 170]] }, { arrow: [[662, 170], [708, 170]] }, { arrow: [[882, 170], [928, 170]] },

      { text: 'Release,\nsplit=thin', at: [20, 260], size: 16 },
      { box: [230, 232, 210, 56], text: 'thin modules\nwith summaries', fill: 'gray' },
      { box: [490, 232, 170, 56], text: 'thin link in\nthe compiler', fill: 'gray' },
      { box: [710, 232, 170, 56], text: 'optimize + codegen\nper part, parallel', fill: 'blue' },
      { box: [930, 232, 150, 56], text: 'N object files', fill: 'green' },
      { arrow: [[442, 260], [488, 260]] }, { arrow: [[662, 260], [708, 260]] }, { arrow: [[882, 260], [928, 260]] },

      { text: '-flto=full', at: [20, 350], size: 16 },
      { box: [230, 322, 210, 56], text: 'join into\none module', fill: 'gray' },
      { box: [490, 322, 170, 56], text: '1 bitcode file', fill: 'gray' },
      { box: [710, 322, 170, 56], text: 'LLD optimizes,\n1 thread', fill: 'yellow' },
      { arrow: [[442, 350], [488, 350]] }, { arrow: [[662, 350], [708, 350]] },

      { text: '-flto=thin', at: [20, 440], size: 16 },
      { box: [230, 412, 210, 56], text: 'thin modules\nwith summaries', fill: 'gray' },
      { box: [490, 412, 170, 56], text: 'N bitcode files', fill: 'gray' },
      { box: [710, 412, 170, 56], text: 'LLD ThinLTO,\nin parallel', fill: 'blue' },
      { arrow: [[442, 440], [488, 440]] }, { arrow: [[662, 440], [708, 440]] },

      { box: [230, 500, 30, 24], fill: 'blue' }, { text: 'parallel', at: [270, 512], size: 14 },
      { box: [370, 500, 30, 24], fill: 'yellow' }, { text: 'one thread', at: [410, 512], size: 14 },
      { text: 'Release means ReleaseFast or ReleaseSafe.', at: [560, 512], size: 14, muted: true },
    ],
  },

  '08-sort-at-flush': {
    title: 'Two runs place code in different orders; flush sorts both the same way',
    width: 880,
    height: 530,
    elements: [
      { text: 'run 1: .text in arrival order', at: [40, 32], size: 16 },
      { box: [40, 50, 270, 190], fill: 'gray', dashed: true },
      { box: [60, 70, 230, 44], text: 'main.second', fill: 'blue' },
      { box: [60, 124, 230, 44], text: '__anon_<hash>', fill: 'yellow' },
      { box: [60, 178, 230, 44], text: 'main.first', fill: 'blue' },

      { text: 'run 2: .text in arrival order', at: [40, 292], size: 16 },
      { box: [40, 310, 270, 190], fill: 'gray', dashed: true },
      { box: [60, 330, 230, 44], text: 'main.first', fill: 'blue' },
      { box: [60, 384, 230, 44], text: 'main.second', fill: 'blue' },
      { box: [60, 438, 230, 44], text: '__anon_<hash>', fill: 'yellow' },

      { text: 'both runs, after canonicalize', at: [570, 162], size: 16 },
      { box: [570, 180, 270, 190], fill: 'green', fillStyle: 'hachure', dashed: true },
      { box: [590, 200, 230, 44], text: '__anon_<hash>', fill: 'yellow' },
      { box: [590, 254, 230, 44], text: 'main.first', fill: 'blue' },
      { box: [590, 308, 230, 44], text: 'main.second', fill: 'blue' },

      { arrow: [[312, 145], [566, 250]] },
      { arrow: [[312, 405], [566, 310]] },
      { text: 'sort by name,\nthen by identity', at: [440, 278], size: 14, anchor: 'middle' },
    ],
  },

  '11-sync-bot': {
    title: 'sync-upstream.yml, every 6 hours',
    width: 1180,
    height: 330,
    elements: [
      { text: 'sync-upstream.yml, every 6 hours', at: [20, 26], size: 18 },
      { box: [20, 70, 170, 60], text: 'Codeberg\nmaster', fill: 'gray' },
      { box: [250, 70, 190, 60], text: 'merge into main\nin the runner', fill: 'blue' },
      { box: [500, 70, 190, 60], text: 'push to\nsync/upstream', fill: 'blue' },
      { box: [750, 70, 170, 60], text: 'validate.yml', fill: 'blue' },
      { box: [980, 70, 180, 60], text: 'move main and\nparallel-sema', fill: 'green' },
      { box: [250, 230, 190, 60], text: 'open or comment\non an issue', fill: 'red' },
      { box: [750, 230, 170, 60], text: 'open or comment\non an issue', fill: 'red' },
      { arrow: [[192, 100], [248, 100]], label: 'fetch', labelAt: [220, 82] },
      { arrow: [[442, 100], [498, 100]], label: 'clean', labelAt: [470, 82] },
      { arrow: [[692, 100], [748, 100]] },
      { arrow: [[922, 100], [978, 100]], label: 'pass', labelAt: [950, 82] },
      { arrow: [[345, 132], [345, 228]], label: 'conflict', labelAt: [357, 180], anchor: 'start' },
      { arrow: [[835, 132], [835, 228]], label: 'tests fail', labelAt: [847, 180], anchor: 'start' },
    ],
  },
};
