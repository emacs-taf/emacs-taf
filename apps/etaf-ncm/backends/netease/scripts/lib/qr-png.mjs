// qr-png.mjs — Zero-dependency QR Code (Versions 1..10, EC Level L, Byte Mode) PNG encoder
// and cross-platform system image viewer opener (macOS / Windows / Linux).
import { execFileSync } from 'node:child_process';
import zlib from 'node:zlib';

const QR_V_SPECS = [
  null,
  [1, 19, 7, 1, 19, 0, 0, []],
  [2, 34, 10, 1, 34, 0, 0, [6, 18]],
  [3, 55, 15, 1, 55, 0, 0, [6, 22]],
  [4, 80, 20, 1, 80, 0, 0, [6, 26]],
  [5, 108, 26, 1, 108, 0, 0, [6, 30]],
  [6, 136, 18, 2, 68, 0, 0, [6, 34]],
  [7, 156, 20, 2, 78, 0, 0, [6, 22, 38]],
  [8, 194, 24, 2, 97, 0, 0, [6, 24, 42]],
  [9, 232, 30, 2, 116, 0, 0, [6, 26, 46]],
  [10, 274, 18, 2, 68, 2, 69, [6, 28, 50]],
];

const GF_EXP = new Uint8Array(512);
const GF_LOG = new Uint8Array(256);
(() => {
  let x = 1;
  for (let i = 0; i < 255; i++) {
    GF_EXP[i] = x;
    GF_LOG[x] = i;
    x <<= 1;
    if (x & 0x100) x ^= 0x11d;
  }
  for (let i = 255; i < 512; i++) GF_EXP[i] = GF_EXP[i - 255];
})();

function gfMul(a, b) {
  return a === 0 || b === 0 ? 0 : GF_EXP[GF_LOG[a] + GF_LOG[b]];
}

function rsGeneratorPoly(degree) {
  let poly = [1];
  for (let i = 0; i < degree; i++) {
    const next = new Array(poly.length + 1).fill(0);
    const root = GF_EXP[i];
    for (let j = 0; j < poly.length; j++) {
      next[j] ^= poly[j];
      next[j + 1] ^= gfMul(poly[j], root);
    }
    poly = next;
  }
  return poly;
}

function rsRemainder(data, degree) {
  const gen = rsGeneratorPoly(degree);
  const rem = new Uint8Array(degree);
  for (const byte of data) {
    const factor = byte ^ rem[0];
    rem.copyWithin(0, 1);
    rem[degree - 1] = 0;
    for (let i = 0; i < degree; i++) {
      rem[i] ^= gfMul(gen[i + 1], factor);
    }
  }
  return rem;
}

function qrFormatBits(ecBits, mask) {
  const data = (ecBits << 3) | mask;
  let rem = data << 10;
  for (let i = 14; i >= 10; i--) {
    if ((rem >> i) & 1) rem ^= 0x537 << (i - 10);
  }
  return ((data << 10) | rem) ^ 0x5412;
}

function qrVersionBits(ver) {
  let rem = ver << 12;
  for (let i = 17; i >= 12; i--) {
    if ((rem >> i) & 1) rem ^= 0x1f25 << (i - 12);
  }
  return (ver << 12) | rem;
}

function encodeQrMatrix(text) {
  const payload = Buffer.from(text, 'utf8');
  let spec = null;
  for (let v = 1; v <= 10; v++) {
    const s = QR_V_SPECS[v];
    const lenBits = v <= 9 ? 8 : 16;
    const availBytes = Math.floor((s[1] * 8 - 4 - lenBits) / 8);
    if (payload.length <= availBytes) {
      spec = s;
      break;
    }
  }
  if (!spec) throw new Error('QR payload exceeds capacity');
  const [ver, totalData, ecLen, b1, d1, b2, d2, aligns] = spec;
  const bits = [];
  const pushBits = (val, n) => {
    for (let i = n - 1; i >= 0; i--) bits.push((val >> i) & 1);
  };
  pushBits(0b0100, 4);
  pushBits(payload.length, ver <= 9 ? 8 : 16);
  for (const b of payload) pushBits(b, 8);
  const maxBits = totalData * 8;
  pushBits(0, Math.min(4, maxBits - bits.length));
  while (bits.length % 8 !== 0) bits.push(0);
  const dataBytes = new Uint8Array(totalData);
  for (let i = 0; i < bits.length / 8; i++) {
    let v = 0;
    for (let j = 0; j < 8; j++) v = (v << 1) | bits[i * 8 + j];
    dataBytes[i] = v;
  }
  let padIdx = 0;
  for (let i = bits.length / 8; i < totalData; i++) {
    dataBytes[i] = padIdx++ % 2 === 0 ? 0xec : 0x11;
  }

  const blocks = [];
  const ecBlocks = [];
  let offset = 0;
  for (let i = 0; i < b1; i++) {
    const blk = dataBytes.slice(offset, offset + d1);
    offset += d1;
    blocks.push(blk);
    ecBlocks.push(rsRemainder(blk, ecLen));
  }
  for (let i = 0; i < b2; i++) {
    const blk = dataBytes.slice(offset, offset + d2);
    offset += d2;
    blocks.push(blk);
    ecBlocks.push(rsRemainder(blk, ecLen));
  }

  const codewords = [];
  const maxDataLen = Math.max(d1, d2);
  for (let i = 0; i < maxDataLen; i++) {
    for (const blk of blocks) {
      if (i < blk.length) codewords.push(blk[i]);
    }
  }
  for (let i = 0; i < ecLen; i++) {
    for (const ec of ecBlocks) codewords.push(ec[i]);
  }

  const size = 17 + ver * 4;
  const grid = Array.from({ length: size }, () => new Uint8Array(size));
  const isFunc = Array.from({ length: size }, () => new Uint8Array(size));
  const setFn = (r, c, dark) => {
    if (r >= 0 && r < size && c >= 0 && c < size) {
      grid[r][c] = dark ? 1 : 0;
      isFunc[r][c] = 1;
    }
  };
  const placeFinder = (topR, leftC) => {
    for (let dr = -1; dr <= 7; dr++) {
      for (let dc = -1; dc <= 7; dc++) {
        const inOuter = dr >= 0 && dr <= 6 && dc >= 0 && dc <= 6;
        const onRing = dr === 0 || dr === 6 || dc === 0 || dc === 6;
        const inCenter = dr >= 2 && dr <= 4 && dc >= 2 && dc <= 4;
        setFn(topR + dr, leftC + dc, inOuter && (onRing || inCenter));
      }
    }
  };
  placeFinder(0, 0);
  placeFinder(0, size - 7);
  placeFinder(size - 7, 0);

  for (let i = 8; i < size - 8; i++) {
    setFn(6, i, i % 2 === 0);
    setFn(i, 6, i % 2 === 0);
  }

  for (const ar of aligns) {
    for (const ac of aligns) {
      if ((ar === 6 && ac === 6) || (ar === 6 && ac === size - 7) || (ar === size - 7 && ac === 6)) {
        continue;
      }
      for (let dr = -2; dr <= 2; dr++) {
        for (let dc = -2; dc <= 2; dc++) {
          const dark = Math.max(Math.abs(dr), Math.abs(dc)) !== 1;
          setFn(ar + dr, ac + dc, dark);
        }
      }
    }
  }

  for (let i = 0; i < 9; i++) {
    if (i !== 6) {
      setFn(8, i, false);
      setFn(i, 8, false);
    }
    if (i < 8) {
      setFn(8, size - 1 - i, false);
      setFn(size - 1 - i, 8, false);
    }
  }
  setFn(size - 8, 8, true);
  if (ver >= 7) {
    const vbits = qrVersionBits(ver);
    for (let i = 0; i < 18; i++) {
      const bit = ((vbits >> i) & 1) === 1;
      const a = size - 11 + (i % 3);
      const b = Math.floor(i / 3);
      setFn(b, a, bit);
      setFn(a, b, bit);
    }
  }

  let bitIdx = 0;
  const totalBits = codewords.length * 8;
  let upward = true;
  for (let right = size - 1; right >= 1; right -= 2) {
    if (right === 6) right = 5;
    for (let step = 0; step < size; step++) {
      const r = upward ? size - 1 - step : step;
      for (let dc = 0; dc < 2; dc++) {
        const c = right - dc;
        if (!isFunc[r][c]) {
          let dark = false;
          if (bitIdx < totalBits) {
            dark = ((codewords[bitIdx >> 3] >> (7 - (bitIdx & 7))) & 1) === 1;
            bitIdx++;
          }
          grid[r][c] = dark ? 1 : 0;
        }
      }
    }
    upward = !upward;
  }

  const maskFn = [
    (r, c) => (r + c) % 2 === 0,
    (r) => r % 2 === 0,
    (_r, c) => c % 3 === 0,
    (r, c) => (r + c) % 3 === 0,
    (r, c) => (Math.floor(r / 2) + Math.floor(c / 3)) % 2 === 0,
    (r, c) => ((r * c) % 2) + ((r * c) % 3) === 0,
    (r, c) => (((r * c) % 2) + ((r * c) % 3)) % 2 === 0,
    (r, c) => (((r + c) % 2) + ((r * c) % 3)) % 2 === 0,
  ];
  const writeFormat = (mGrid, mask) => {
    const fbits = qrFormatBits(0b01, mask);
    for (let i = 0; i <= 5; i++) mGrid[8][i] = (fbits >> (14 - i)) & 1;
    mGrid[8][7] = (fbits >> 8) & 1;
    mGrid[8][8] = (fbits >> 7) & 1;
    mGrid[7][8] = (fbits >> 6) & 1;
    for (let i = 0; i < 6; i++) mGrid[5 - i][8] = (fbits >> (5 - i)) & 1;
    for (let i = 0; i < 7; i++) mGrid[size - 1 - i][8] = (fbits >> (14 - i)) & 1;
    for (let i = 0; i < 8; i++) mGrid[8][size - 8 + i] = (fbits >> (7 - i)) & 1;
  };
  const penalty = (g) => {
    let p = 0;
    for (let r = 0; r < size; r++) {
      let runC = 1;
      let runR = 1;
      for (let c = 1; c < size; c++) {
        if (g[r][c] === g[r][c - 1]) {
          if (++runC === 5) p += 3;
          else if (runC > 5) p += 1;
        } else runC = 1;
        if (g[c][r] === g[c - 1][r]) {
          if (++runR === 5) p += 3;
          else if (runR > 5) p += 1;
        } else runR = 1;
      }
    }
    for (let r = 0; r < size - 1; r++) {
      for (let c = 0; c < size - 1; c++) {
        const v = g[r][c];
        if (v === g[r][c + 1] && v === g[r + 1][c] && v === g[r + 1][c + 1]) p += 3;
      }
    }
    return p;
  };

  let bestGrid = null;
  let bestScore = Infinity;
  for (let m = 0; m < 8; m++) {
    const cand = grid.map((row) => Uint8Array.from(row));
    for (let r = 0; r < size; r++) {
      for (let c = 0; c < size; c++) {
        if (!isFunc[r][c] && maskFn[m](r, c)) cand[r][c] ^= 1;
      }
    }
    writeFormat(cand, m);
    const sc = penalty(cand);
    if (sc < bestScore) {
      bestScore = sc;
      bestGrid = cand;
    }
  }
  return bestGrid;
}

const CRC_TABLE = new Uint32Array(256);
for (let n = 0; n < 256; n++) {
  let c = n;
  for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
  CRC_TABLE[n] = c >>> 0;
}

function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) c = CRC_TABLE[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

function pngChunk(type, data) {
  const t = Buffer.from(type, 'ascii');
  const len = Buffer.alloc(4);
  len.writeUInt32BE(data.length, 0);
  const crc = Buffer.alloc(4);
  crc.writeUInt32BE(crc32(Buffer.concat([t, data])), 0);
  return Buffer.concat([len, t, data, crc]);
}

export function renderQrPngBuffer(text, scale = 8, margin = 2) {
  const matrix = encodeQrMatrix(text);
  const n = matrix.length;
  const dim = (n + margin * 2) * scale;
  const rowStride = 1 + dim * 3;
  const raw = Buffer.alloc(dim * rowStride, 255);
  for (let y = 0; y < dim; y++) {
    const rowOff = y * rowStride;
    raw[rowOff] = 0;
    const mr = Math.floor(y / scale) - margin;
    if (mr < 0 || mr >= n) continue;
    for (let x = 0; x < dim; x++) {
      const mc = Math.floor(x / scale) - margin;
      if (mc >= 0 && mc < n && matrix[mr][mc]) {
        const px = rowOff + 1 + x * 3;
        raw[px] = 17;
        raw[px + 1] = 24;
        raw[px + 2] = 39;
      }
    }
  }
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(dim, 0);
  ihdr.writeUInt32BE(dim, 4);
  ihdr[8] = 8;
  ihdr[9] = 2;
  const sig = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);
  const idat = zlib.deflateSync(raw, { level: 6 });
  return Buffer.concat([
    sig,
    pngChunk('IHDR', ihdr),
    pngChunk('IDAT', idat),
    pngChunk('IEND', Buffer.alloc(0)),
  ]);
}

export function openImageFile(pngPath) {
  if (process.platform === 'darwin') {
    execFileSync('open', [pngPath], { stdio: 'ignore' });
  } else if (process.platform === 'win32') {
    execFileSync('cmd.exe', ['/d', '/s', '/c', 'start', '', pngPath], {
      stdio: 'ignore',
      windowsHide: true,
    });
  } else {
    execFileSync('xdg-open', [pngPath], { stdio: 'ignore' });
  }
}
