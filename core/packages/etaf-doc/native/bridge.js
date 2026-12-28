/* SPDX-License-Identifier: GPL-3.0-or-later */
/* Host adapter for embedded QuickJS rendering in etaf-doc.
 *
 * The portableSvg CSS-custom-property resolver and native CoreText/Pango
 * text-measurement bridge are adapted from LuciusChen/pele.el
 * (https://github.com/LuciusChen/pele.el, MIT License).
 * Vendored vendor/pele/pele.global.js and vendor/mathjax/mathjax-tex-svg.global.js
 * are kept unmodified.
 */
"use strict";

(() => {
  const textWidths = new Map();
  const WIDEST = 1200;

  const decode = (value) =>
    value.replace(
      /&(?:quot|apos|lt|gt|amp);/g,
      (entity) =>
        ({ "&quot;": '"', "&apos;": "'", "&lt;": "<", "&gt;": ">", "&amp;": "&" })[entity]
    );

  const escape = (value) =>
    String(value).replace(
      /[&"<>]/g,
      (character) =>
        ({ "&": "&amp;", '"': "&quot;", "<": "&lt;", ">": "&gt;" })[character]
    );

  const MAX_CSS_VAR_EXPANSIONS = 1024;
  const MAX_CSS_VALUE_LENGTH = 131072;

  // Pele emits presentation attributes and inline CSS, not stylesheet rules.
  // Resolve scoped custom properties statically before handing SVG to librsvg.
  function resolve(value, variables, seen = new Set(), budget = { remaining: MAX_CSS_VAR_EXPANSIONS }) {
    let output = "";
    let offset = 0;
    while (offset < value.length) {
      const start = value.indexOf("var(", offset);
      if (start < 0) {
        const tail = output + value.slice(offset);
        if (tail.length > MAX_CSS_VALUE_LENGTH) {
          throw new Error("Resolved CSS value length limit exceeded");
        }
        return tail;
      }
      if (--budget.remaining < 0) {
        throw new Error("CSS variable expansion limit exceeded");
      }
      output += value.slice(offset, start);
      let depth = 1;
      let end = start + 4;
      let comma = -1;
      for (; end < value.length && depth; end++) {
        if (value[end] === "(") depth++;
        else if (value[end] === ")") depth--;
        else if (value[end] === "," && depth === 1 && comma < 0) comma = end;
      }
      if (depth) throw new Error("Unclosed CSS variable in generated SVG");
      const key = value.slice(start + 4, comma < 0 ? end - 1 : comma).trim();
      const fallback = comma < 0 ? "" : value.slice(comma + 1, end - 1).trim();
      const next = new Set(seen);
      const replacement =
        !seen.has(key) && Object.hasOwn(variables, key)
          ? (next.add(key), variables[key])
          : fallback;
      output += resolve(replacement, variables, next, budget);
      if (output.length > MAX_CSS_VALUE_LENGTH) {
        throw new Error("Resolved CSS value length limit exceeded");
      }
      offset = end;
    }
    return output;
  }

  function portableSvg(svg, theme, transparent, scaledWidth, scaledHeight) {
    const stack = [Object.assign(Object.create(null), theme)];
    return svg.replace(/<\/?[\w:-]+(?:\s[^<>]*?)?\s*\/?>/g, (tag) => {
      if (tag.startsWith("</")) {
        stack.pop();
        return tag;
      }
      const name = /^<([\w:-]+)/.exec(tag)[1];
      const attributes = [];
      for (const match of tag.matchAll(/([\w:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/g)) {
        attributes.push([match[1], decode(match[2] ?? match[3])]);
      }
      const parent = stack[stack.length - 1];
      const variables = Object.assign(Object.create(null), parent);
      const style = attributes.find(([key]) => key === "style")?.[1] ?? "";
      const declarations = style.split(";").flatMap((declaration) => {
        const colon = declaration.indexOf(":");
        return colon < 0
          ? []
          : [[declaration.slice(0, colon).trim(), declaration.slice(colon + 1).trim()]];
      });
      for (const [key, value] of declarations) {
        if (key.startsWith("--")) variables[key] = value;
      }
      const computed = Object.assign(Object.create(null), variables);
      for (const [key] of declarations) {
        if (key.startsWith("--")) computed[key] = resolve(variables[key], variables);
      }
      const plainStyle = declarations
        .filter(([key]) => !key.startsWith("--"))
        .map(([key, value]) => [key, resolve(value, computed)]);
      const radius = plainStyle.find(([key]) => key === "rx");
      if (radius && !attributes.some(([key]) => key === "rx")) {
        attributes.push(["rx", radius[1]]);
      }
      const root = name === "svg" && stack.length === 1;
      const output = attributes.flatMap(([key, value]) => {
        if (key === "style") {
          const css = plainStyle
            .filter(([property]) => {
              if (property === "rx") return false;
              if (root && (property === "max-width" || property === "height")) return false;
              return true;
            })
            .map(([property, text]) => `${property}:${text}`)
            .join(";");
          return css ? [[key, css]] : [];
        }
        if (root && key === "width" && scaledWidth > 0) {
          return [[key, String(scaledWidth)]];
        }
        if (root && key === "height" && scaledHeight > 0) {
          return [[key, String(scaledHeight)]];
        }
        return [[key, resolve(value, computed)]];
      });
      if (root && !attributes.some(([key]) => key === "xml:space")) {
        output.push(["xml:space", "preserve"]);
      }
      if (!tag.endsWith("/>")) stack.push(computed);
      const background =
        root && !transparent
          ? `<rect class="pele-background" width="100%" height="100%" fill="${escape(
              resolve("var(--_bg)", computed)
            )}"/>`
          : "";
      return `<${name}${output
        .map(([key, value]) => ` ${key}="${escape(value)}"`)
        .join("")}${tag.endsWith("/>") ? "/>" : ">"}${background}`;
    });
  }

  function renderMermaid(source, options) {
    const theme = options.theme ?? {};
    const transparent = options.transparentBackground !== false;
    const pixelScale = Math.max(1, Number(options.scale) || 2);
    const widest = Math.max(100, Number(options.widest) || WIDEST);
    const nativeText =
      options.measureText !== false && typeof __etafDocMeasureText === "function";
    const peleOptions = Object.assign({}, options);
    delete peleOptions.measureText;
    delete peleOptions.theme;
    delete peleOptions.transparentBackground;
    delete peleOptions.scale;
    delete peleOptions.widest;

    if (nativeText) {
      peleOptions.measurer = {
        width(text, size, style) {
          const family =
            (style & 4 ? peleOptions.fontFamilyMono : peleOptions.fontFamily) ?? "sans-serif";
          const effectiveSize = style & (8 | 16) ? size / 1.2 : size;
          const key = JSON.stringify([family, effectiveSize, style, text]);
          let width = textWidths.get(key);
          if (width === undefined) {
            width = __etafDocMeasureText(text, effectiveSize, style, family.replace(/["']/g, ""));
            if (textWidths.size >= 10000) textWidths.clear();
            textWidths.set(key, width);
          }
          return width;
        },
      };
    }

    // Never fetch external resources or execute diagram callbacks.
    peleOptions.images = false;
    peleOptions.links = false;
    peleOptions.responsive = false;
    peleOptions.limit = Math.min(peleOptions.limit ?? 50000, 50000);
    peleOptions.outputLimit = Math.min(peleOptions.outputLimit ?? 4000000, 4000000);
    peleOptions.maxEdges = Math.min(peleOptions.maxEdges ?? 5000, 5000);

    const result = pele.render(source, peleOptions);
    const natW = Math.max(1, Number(result.width) || 1);
    const natH = Math.max(1, Number(result.height) || 1);
    const fitScale = Math.min(1, widest / natW);
    const scaledW = Math.max(1, Math.round(natW * fitScale * pixelScale));
    const scaledH = Math.max(1, Math.round(natH * fitScale * pixelScale));

    const svg = portableSvg(result.svg, theme, transparent, scaledW, scaledH);
    return {
      ok: true,
      svg,
      width: natW,
      height: natH,
      type: result.type ?? "mermaid",
      textMeasurement: nativeText ? "native" : "estimate",
    };
  }

  const BANNED_SVG_TAGS = new Set([
    "script",
    "iframe",
    "object",
    "embed",
    "foreignobject",
    "animate",
    "animatemotion",
    "animatetransform",
    "set",
    "feimage",
    "handler",
    "listener",
    "meta",
    "base",
    "link",
  ]);
  const URI_ATTRS = new Set(["href", "src", "action", "formaction", "poster", "data"]);
  const COLOR_ATTRS = new Set([
    "fill",
    "stroke",
    "color",
    "stop-color",
    "flood-color",
    "lighting-color",
    "style",
  ]);
  const NAMED_ENTITIES = {
    amp: "&",
    lt: "<",
    gt: ">",
    quot: '"',
    apos: "'",
    colon: ":",
    tab: "\t",
    newline: "\n",
    nbsp: " ",
  };

  function localXmlName(name) {
    const lower = String(name || "").toLowerCase();
    const idx = lower.lastIndexOf(":");
    return idx >= 0 ? lower.slice(idx + 1) : lower;
  }

  function decodeHtmlEntities(value) {
    let cur = String(value || "");
    for (let pass = 0; pass < 4; pass++) {
      const next = cur.replace(
        /&(?:#x([0-9a-fA-F]+);?|#([0-9]+);?|([a-zA-Z]+);)/g,
        (match, hex, dec, named) => {
          if (hex) {
            const cp = Number.parseInt(hex, 16);
            if (cp >= 0 && cp <= 0x10ffff && !(cp >= 0xd800 && cp <= 0xdfff)) {
              return String.fromCodePoint(cp);
            }
            return "";
          }
          if (dec) {
            const cp = Number.parseInt(dec, 10);
            if (cp >= 0 && cp <= 0x10ffff && !(cp >= 0xd800 && cp <= 0xdfff)) {
              return String.fromCodePoint(cp);
            }
            return "";
          }
          const hit = NAMED_ENTITIES[named.toLowerCase()];
          return hit !== undefined ? hit : match;
        }
      );
      if (next === cur) break;
      cur = next;
    }
    return cur;
  }

  function isUnsafeUri(value) {
    const compact = decodeHtmlEntities(value)
      .replace(/[\x00-\x20\x7f]+/g, "")
      .toLowerCase();
    return (
      compact.startsWith("javascript:") ||
      compact.startsWith("vbscript:") ||
      compact.startsWith("data:") ||
      compact.startsWith("file:")
    );
  }

  function sanitizeCss(css) {
    let out = decodeHtmlEntities(css);
    out = out.replace(/\/\*[\s\S]*?\*\//g, "");
    out = out.replace(/@import\b[^;]*;?/gi, "");
    out = out.replace(/expression\s*\(/gi, "blocked(");
    out = out.replace(/url\s*\(\s*(?:"([^"]*)"|'([^']*)'|([^)]*))\s*\)/gi, (m, a, b, c) => {
      const target = a ?? b ?? c ?? "";
      return isUnsafeUri(target) ? "none" : m;
    });
    return out;
  }

  function parseTagAttrs(body) {
    const attrs = [];
    let i = 0;
    const len = body.length;
    while (i < len) {
      while (i < len && /[\s/]/.test(body[i])) i++;
      const nameStart = i;
      while (i < len && !/[\s=/>]/.test(body[i])) i++;
      if (i > nameStart) {
        const name = body.slice(nameStart, i);
        let val = "";
        while (i < len && /\s/.test(body[i])) i++;
        if (i < len && body[i] === "=") {
          i++;
          while (i < len && /\s/.test(body[i])) i++;
          if (i < len) {
            const q = body[i];
            if (q === '"' || q === "'") {
              i++;
              const vStart = i;
              while (i < len && body[i] !== q) i++;
              val = body.slice(vStart, i);
              if (i < len) i++;
            } else {
              const vStart = i;
              while (i < len && !/[\s>]/.test(body[i])) i++;
              val = body.slice(vStart, i);
            }
          }
        }
        attrs.push([name, val]);
      }
    }
    return attrs;
  }

  function stripDoctypes(markup) {
    let out = "";
    let i = 0;
    while (i < markup.length) {
      const idx = markup.slice(i).search(/<!(?:doctype|entity|element|attlist|notation)\b/i);
      if (idx < 0) {
        out += markup.slice(i);
        break;
      }
      out += markup.slice(i, i + idx);
      let j = i + idx + 2;
      let bracket = 0;
      let quote = "";
      while (j < markup.length) {
        const ch = markup[j++];
        if (quote) {
          if (ch === quote) quote = "";
        } else if (ch === '"' || ch === "'") {
          quote = ch;
        } else if (ch === "[") {
          bracket++;
        } else if (ch === "]" && bracket > 0) {
          bracket--;
        } else if (ch === ">" && bracket === 0) {
          break;
        }
      }
      i = j;
    }
    return out;
  }

  // MathJax 3's bundled `html' TeX extension allows \href and \style; strip
  // active content and dangerous URI schemes to a fixed point.
  function sanitizeMathSvg(markup) {
    let cur = String(markup ?? "");
    const tagAlt = Array.from(BANNED_SVG_TAGS).join("|");
    const pairedRe = new RegExp(
      `<(?:[a-z0-9_-]+:)?(${tagAlt})(?:[\\s/][^>]*)?>[\\s\\S]*?<\\/(?:[a-z0-9_-]+:)?\\1\\s*>`,
      "gi"
    );
    const selfRe = new RegExp(`<(?:[a-z0-9_-]+:)?(?:${tagAlt})(?:[\\s/][^>]*)?\\/\\s*>`, "gi");
    const openOrCloseRe = new RegExp(
      `<\\/?(?:[a-z0-9_-]+:)?(?:${tagAlt})(?:[\\s/][^>]*)?>`,
      "gi"
    );
    for (let pass = 0; pass < 16; pass++) {
      let next = cur
        .replace(/<!--[\s\S]*?(?:-->|$)/g, "")
        .replace(/<\?[\s\S]*?(?:\?>|$)/g, "");
      next = stripDoctypes(next);
      next = next.replace(pairedRe, "").replace(selfRe, "").replace(openOrCloseRe, "");
      next = next.replace(/<([a-zA-Z][a-zA-Z0-9_:-]*)((?:[\s/][^<>]*)?)>/g, (_m, tag, rawBody) => {
        if (BANNED_SVG_TAGS.has(localXmlName(tag))) return "";
        const selfClose = /\/\s*$/.test(rawBody);
        const body = selfClose ? rawBody.replace(/\/\s*$/, "") : rawBody;
        const kept = [];
        for (const [name, rawVal] of parseTagAttrs(body)) {
          const local = localXmlName(name);
          if (!local || local.startsWith("on")) continue;
          const decoded = decodeHtmlEntities(rawVal);
          if (URI_ATTRS.has(local)) {
            if (isUnsafeUri(decoded)) continue;
            kept.push(`${name}="${escape(decoded)}"`);
          } else if (local === "style") {
            const cleanCss = sanitizeCss(decoded).trim();
            if (cleanCss) kept.push(`${name}="${escape(cleanCss)}"`);
          } else if (/url\s*\(/i.test(decoded)) {
            kept.push(`${name}="${escape(sanitizeCss(decoded))}"`);
          } else {
            kept.push(`${name}="${escape(decoded)}"`);
          }
        }
        const attrText = kept.length ? " " + kept.join(" ") : "";
        return `<${tag}${attrText}${selfClose ? "/>" : ">"}`;
      });
      next = next.replace(/<style\b([^>]*)>([\s\S]*?)<\/style\s*>/gi, (_m, a, css) => {
        return `<style${a}>${sanitizeCss(css)}</style>`;
      });
      if (next === cur) break;
      cur = next;
    }
    return cur;
  }

  function replaceCurrentColorInTags(markup, ink) {
    return markup.replace(/<([a-zA-Z][a-zA-Z0-9_:-]*)((?:[\s/][^<>]*)?)>/g, (_m, tag, rawBody) => {
      const selfClose = /\/\s*$/.test(rawBody);
      const body = selfClose ? rawBody.replace(/\/\s*$/, "") : rawBody;
      const attrs = parseTagAttrs(body).map(([name, rawVal]) => {
        const decoded = decodeHtmlEntities(rawVal);
        const val = COLOR_ATTRS.has(localXmlName(name))
          ? decoded.replace(/\bcurrentColor\b/g, ink)
          : decoded;
        return `${name}="${escape(val)}"`;
      });
      const attrText = attrs.length ? " " + attrs.join(" ") : "";
      return `<${tag}${attrText}${selfClose ? "/>" : ">"}`;
    });
  }

  function renderMath(source, options) {
    if (typeof __etafMdMathJaxSvg !== "function") {
      throw new Error("MathJax TeX-to-SVG engine is not loaded");
    }
    const raw = __etafMdMathJaxSvg(source, true);
    const openMatch = /^<svg\b([^>]*)>/.exec(raw);
    const closeIndex = raw.lastIndexOf("</svg>");
    if (!openMatch || closeIndex < 0) {
      throw new Error("MathJax did not produce an SVG element");
    }
    const attrs = openMatch[1];
    const vbMatch = /\bviewBox="([^"]+)"/.exec(attrs);
    if (!vbMatch) {
      throw new Error("MathJax SVG is missing a viewBox");
    }
    const parts = vbMatch[1].trim().split(/[\s,]+/).map(Number);
    if (parts.length !== 4 || parts.some((n) => !Number.isFinite(n))) {
      throw new Error("Invalid MathJax viewBox");
    }
    const [vbX, vbY, vbW, vbH] = parts;
    const ink = String(options.ink || "#000000");
    const pixels = Math.max(8, Number(options.pixels) || 16);
    const row = Math.max(1, Number(options.cell) || Math.ceil(pixels * 1.35));
    const pixelScale = Math.max(1, Number(options.scale) || 2);
    const fontFamily = String(options.fontFamily || "sans-serif");

    // In MathJax TeX SVG output, 1000 viewBox units equal 1em.
    const pxPerUnit = (pixels * 1.08) / 1000.0;
    const safeW = Math.max(1, vbW);
    const safeH = Math.max(1, vbH);
    const natW = Math.max(1, safeW * pxPerUnit);
    const natH = Math.max(1, safeH * pxPerUnit);
    const padX = 4;
    const frameW = Math.max(1, Math.ceil(natW + padX * 2));
    const frameH = Math.max(row, Math.ceil((natH + 2) / row) * row);
    const dx = (frameW - natW) / 2;
    const dy = (frameH - natH) / 2;

    let inner = sanitizeMathSvg(raw.slice(openMatch[0].length, closeIndex));
    inner = replaceCurrentColorInTags(inner, ink);
    inner = inner.replace(/\bfont-family="serif"/g, `font-family="${escape(fontFamily)}"`);

    const scaledW = Math.max(1, Math.round(frameW * pixelScale));
    const scaledH = Math.max(1, Math.round(frameH * pixelScale));
    const svg =
      `<svg xmlns="http://www.w3.org/2000/svg" width="${scaledW}" height="${scaledH}" ` +
      `viewBox="0 0 ${frameW} ${frameH}">` +
      `<g transform="translate(${dx.toFixed(2)},${dy.toFixed(2)}) ` +
      `scale(${pxPerUnit.toFixed(6)}) translate(${(-vbX).toFixed(2)},${(-vbY).toFixed(2)})">` +
      `${inner}</g></svg>`;

    return {
      ok: true,
      svg,
      width: frameW,
      height: frameH,
      type: "math",
    };
  }

  globalThis.__etafDocRender = (kind, source, optionsJson) => {
    try {
      const options = optionsJson ? JSON.parse(optionsJson) : {};
      const result =
        kind === "math" ? renderMath(source, options) : renderMermaid(source, options);
      return JSON.stringify(result);
    } catch (error) {
      const code = error && error.code ? String(error.code) : "render";
      const message =
        error && error.message ? String(error.message) : String(error || "render failed");
      return JSON.stringify({
        ok: false,
        error: {
          code,
          message,
          type: (error && error.type) || null,
          line: (error && error.line) || 0,
          column: (error && error.column) || 0,
          snippet: (error && error.snippet) || "",
        },
      });
    }
  };
})();
