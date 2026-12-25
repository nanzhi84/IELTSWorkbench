"use strict";

const fs = require("fs");
const vm = require("vm");

const config = JSON.parse(fs.readFileSync(0, "utf8"));
const bridgePath = config.bridgePath;

const hrMsSince = (startNs) => Number(process.hrtime.bigint() - startNs) / 1e6;
const stripTags = (str) => String(str || "").replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim();
const extractTitle = (markup) => {
  const m = String(markup || "").match(/<title[^>]*>([\s\S]*?)<\/title>/i);
  return m ? stripTags(m[1]) : "";
};
const safeDecodeMsg = (msg) => {
  if (typeof msg === "string") {
    try { return JSON.parse(msg); } catch (_) { return msg; }
  }
  return msg && typeof msg === "object" ? JSON.parse(JSON.stringify(msg)) : msg;
};
const serializeBody = (body, fallback = "{}") =>
  body === undefined ? fallback : typeof body === "string" ? body : JSON.stringify(body);

function parseStyleMap(styleStr) {
  const map = {};
  for (const part of String(styleStr || "").split(";")) {
    const idx = part.indexOf(":");
    if (idx === -1) continue;
    const key = part.slice(0, idx).trim().toLowerCase();
    const val = part.slice(idx + 1).trim();
    if (key) map[key] = val;
  }
  return map;
}

function parseAttrs(attrsRaw) {
  const attrs = {};
  const attrRegex = /([a-zA-Z0-9_-]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/g;
  let am;
  while ((am = attrRegex.exec(attrsRaw || "")) !== null) {
    attrs[am[1].toLowerCase()] = am[2] ?? am[3] ?? am[4] ?? "";
  }
  const dataset = {};
  for (const [k, v] of Object.entries(attrs)) {
    if (k.startsWith("data-")) {
      dataset[k.slice(5).replace(/-([a-z])/g, (_, ch) => ch.toUpperCase())] = v;
    }
  }
  return { attrs, dataset };
}

function matchSimpleToken(node, sel) {
  const s = sel.trim();
  if (!s || !node) return false;
  if (s.includes("[")) {
    const firstBracket = s.indexOf("[");
    const tagPart = s.slice(0, firstBracket);
    if (tagPart && !matchSimpleToken(node, tagPart)) return false;
    const attrRegex = /\[([a-zA-Z0-9_-]+)(?:(\*|\^|\$)?=["']([^"']*)["'])?\]/g;
    let matchedAny = false;
    let lastEnd = firstBracket;
    attrRegex.lastIndex = firstBracket;
    let m;
    while ((m = attrRegex.exec(s)) !== null) {
      if (m.index !== lastEnd) return false;
      matchedAny = true;
      lastEnd = m.index + m[0].length;
      const attrName = m[1].toLowerCase();
      const op = m[2] || "";
      const expected = m[3];
      const rawVal =
        attrName === "class"
          ? node.className || ""
          : typeof node.getAttribute === "function"
            ? node.getAttribute(attrName)
            : null;
      if (expected === undefined) {
        if (rawVal === null || rawVal === undefined) return false;
      } else {
        const val = String(rawVal || "");
        const mismatch =
          op === "*" ? !val.includes(expected)
          : op === "^" ? !val.startsWith(expected)
          : op === "$" ? !val.endsWith(expected)
          : val !== expected;
        if (mismatch) {
          return false;
        }
      }
    }
    return matchedAny && lastEnd === s.length;
  }
  if (s.startsWith(".")) return (node.className || "").split(/\s+/).includes(s.slice(1));
  if (s.startsWith("#")) return node.id === s.slice(1);
  if (s.includes(".")) {
    const [tag, ...classes] = s.split(".");
    if (tag && node.tagName !== tag.toUpperCase()) return false;
    const nodeClasses = (node.className || "").split(/\s+/);
    return classes.every((c) => nodeClasses.includes(c));
  }
  return node.tagName === s.toUpperCase();
}

function matchSingleSelector(node, sel) {
  const tokens = String(sel || "").trim().split(/\s+/).filter(Boolean);
  if (tokens.length === 0 || !matchSimpleToken(node, tokens[tokens.length - 1])) return false;
  let cur = node.parentElement || null;
  for (let i = tokens.length - 2; i >= 0; i -= 1) {
    let matched = false;
    while (cur) {
      const hit = matchSimpleToken(cur, tokens[i]);
      cur = cur.parentElement || null;
      if (hit) { matched = true; break; }
    }
    if (!matched) return false;
  }
  return true;
}

function matchSelector(nodes, selectorList) {
  const parts = String(selectorList).split(",").map((p) => p.trim()).filter(Boolean);
  return nodes.filter((node) => parts.some((part) => matchSingleSelector(node, part)));
}

function descendantsOf(root) {
  const out = [];
  const walk = (n) => {
    for (const ch of n.children || []) {
      out.push(ch);
      walk(ch);
    }
  };
  walk(root);
  return out;
}

function MockHTMLMediaElement() {
  this._mediaListeners = {};
  this.currentTime = 0;
  this.duration = 120;
  this.playbackRate = 1;
  this.paused = true;
}
MockHTMLMediaElement.prototype.play = function play() { this.paused = false; return Promise.resolve(); };
MockHTMLMediaElement.prototype.pause = function pause() { this.paused = true; };
MockHTMLMediaElement.prototype.addEventListener = function addEventListener(type, fn) {
  if (typeof fn !== "function") return;
  this._mediaListeners ||= {};
  (this._mediaListeners[type] ||= []).push(fn);
};
MockHTMLMediaElement.prototype.removeEventListener = function removeEventListener(type, fn) {
  if (this._mediaListeners?.[type]) {
    this._mediaListeners[type] = this._mediaListeners[type].filter((f) => f !== fn);
  }
};
MockHTMLMediaElement.prototype.dispatchEvent = function dispatchEvent(evt) {
  const type = evt?.type;
  if (!type || !this._mediaListeners?.[type]) return;
  for (const fn of this._mediaListeners[type].slice()) fn.call(this, Object.assign({ target: this, currentTarget: this }, evt));
};
Object.defineProperty(MockHTMLMediaElement.prototype, "src", {
  configurable: true,
  enumerable: true,
  get() { return this._src || ""; },
  set(v) { this._src = String(v || ""); this.currentSrc = this._src; },
});

const audioCtorCalls = [];
function MockAudio(src) {
  audioCtorCalls.push({
    argCount: arguments.length,
    hadUndefinedArg: arguments.length > 0 && src === undefined,
    src: arguments.length > 0 ? String(src) : "",
  });
  this._mediaListeners = {};
  this.currentTime = 0;
  this.duration = 120;
  this.playbackRate = 1;
  this.paused = true;
  this._src = arguments.length > 0 ? String(src) : "";
  this.currentSrc = this._src;
}
MockAudio.prototype = Object.create(MockHTMLMediaElement.prototype);
MockAudio.prototype.constructor = MockAudio;

const TOKEN_REGEX =
  /<(\/?)(body|h1|h2|h3|h4|div|section|article|span|p|li|ul|ol|header|main|nav|aside|form|label|select|option|textarea|input|button|a|table|thead|tbody|tr|td|th|img|audio|source|script|strong|em)\b([^>]*?)(\/?)>/gi;
const VOID_TAGS = new Set(["IMG", "SOURCE", "INPUT"]);

function extractElements(markup, rootBody) {
  const src = String(markup || "");
  const nodes = [];
  const stack = rootBody ? [{ tagName: "BODY", node: rootBody, innerStart: 0 }] : [];
  if (rootBody) rootBody.children = [];
  TOKEN_REGEX.lastIndex = 0;
  let match;
  while ((match = TOKEN_REGEX.exec(src)) !== null) {
    const isClosing = match[1] === "/";
    const tagName = match[2].toUpperCase();
    if (tagName === "BODY") continue;
    const isSelfClosing = match[4] === "/" || VOID_TAGS.has(tagName);
    if (!isClosing) {
      const { attrs, dataset } = parseAttrs(match[3] || "");
      const parent = stack.length > 0 ? stack[stack.length - 1].node : null;
      const node = tagName === "AUDIO" ? Object.create(MockHTMLMediaElement.prototype) : {};
      Object.assign(node, {
        nodeType: 1,
        tagName,
        isConnected: true,
        className: attrs["class"] || "",
        id: attrs["id"] || "",
        name: attrs["name"] || "",
        alt: attrs["alt"] || "",
        type: attrs["type"] || "",
        href: attrs["href"] || "",
        placeholder: attrs["placeholder"] || "",
        autocomplete: attrs["autocomplete"] || "",
        checked: "checked" in attrs && attrs["checked"] !== "false",
        isContentEditable: attrs["contenteditable"] === "" || String(attrs["contenteditable"] || "").toLowerCase() === "true",
        parentElement: parent,
        parentNode: parent,
        children: [],
        attrs,
        hidden: "hidden" in attrs && attrs["hidden"] !== "false",
        innerHTML: "",
        innerText: "",
        textContent: "",
        value: attrs["value"] || "",
        dataset,
        style: parseStyleMap(attrs["style"] || ""),
        getAttribute(name) {
          const key = String(name).toLowerCase();
          return key in this.attrs ? this.attrs[key] : null;
        },
        querySelector(sel) {
          return matchSelector(descendantsOf(this), sel)[0] || null;
        },
        querySelectorAll(sel) {
          return matchSelector(descendantsOf(this), sel);
        },
        closest(sel) {
          const parts = String(sel || "").split(",").map((p) => p.trim()).filter(Boolean);
          let cur = this;
          while (cur) {
            if (parts.some((part) => matchSingleSelector(cur, part))) return cur;
            cur = cur.parentElement || null;
          }
          return null;
        },
      });
      Object.defineProperty(node, "childElementCount", {
        configurable: true,
        enumerable: true,
        get() { return this.children.length; },
      });
      if (tagName === "AUDIO") {
        node._mediaListeners = {};
        node.currentTime = 0;
        node.duration = Number(attrs["data-duration"] || 120);
        node.playbackRate = 1;
        node.paused = true;
        node._src = attrs["src"] || "";
        node.currentSrc = attrs["src"] || "";
      } else {
        node.src = attrs["src"] || "";
      }
      if (parent && Array.isArray(parent.children)) parent.children.push(node);
      nodes.push(node);
      if (!isSelfClosing) stack.push({ tagName, node, innerStart: match.index + match[0].length });
    } else {
      const minIdx = rootBody ? 1 : 0;
      for (let i = stack.length - 1; i >= minIdx; i -= 1) {
        if (stack[i].tagName === tagName) {
          const frame = stack.splice(i, 1)[0];
          const innerHtml = src.slice(frame.innerStart, match.index);
          const text = tagName === "SCRIPT" ? innerHtml : stripTags(innerHtml);
          frame.node.innerHTML = innerHtml;
          frame.node.innerText = text;
          frame.node.textContent = text;
          if (tagName === "TEXTAREA") frame.node.value = innerHtml;
          break;
        }
      }
    }
  }
  return nodes;
}

let currentHtml = config.html || "<html><head><title></title></head><body></body></html>";
let allNodes = [];
let domFaultMode = null;

const locationObj = { toString() { return this.href; }, reload() {} };
function setLocationFields(parsed) {
  for (const k of ["href", "origin", "protocol", "host", "hostname", "pathname", "search", "hash"]) {
    locationObj[k] = parsed[k];
  }
}
setLocationFields(new URL(config.pageUrl));

function updateLocation(nextUrl) {
  const parsed = new URL(String(nextUrl), locationObj.href);
  setLocationFields(parsed);
  documentObj.URL = parsed.href;
}

function queryFirstSafe(sel) {
  if (domFaultMode === "query_throw") throw new TypeError("Injected corrupt DOM querySelector fault");
  return matchSelector(allNodes, sel)[0] || null;
}
function queryAllSafe(sel) {
  if (domFaultMode === "query_throw") throw new TypeError("Injected corrupt DOM querySelectorAll fault");
  return matchSelector(allNodes, sel);
}

const classSet = new Set(config.pureMode ? ["ielts-wb-pure"] : []);
const documentElement = {
  nodeType: 1,
  tagName: "HTML",
  isConnected: true,
  innerText: "",
  textContent: "",
  outerHTML: "",
  classList: {
    add: (c) => classSet.add(c),
    remove: (c) => classSet.delete(c),
    contains: (c) => classSet.has(c),
    toggle: (c, force) => {
      if (force === true) { classSet.add(c); return true; }
      if (force === false) { classSet.delete(c); return false; }
      return classSet.has(c) ? (classSet.delete(c), false) : (classSet.add(c), true);
    },
  },
  querySelector: queryFirstSafe,
  querySelectorAll: queryAllSafe,
};

let bodyTextBacking = "";
let bodyHtmlBacking = "";
const bodyElement = {
  nodeType: 1,
  tagName: "BODY",
  className: "",
  id: "",
  isConnected: true,
  parentElement: documentElement,
  parentNode: documentElement,
  children: [],
  attrs: {},
  style: {},
  hidden: false,
  get childElementCount() { return this.children.length; },
  getAttribute(name) {
    const k = String(name).toLowerCase();
    return k in this.attrs ? this.attrs[k] : null;
  },
  get innerHTML() {
    if (domFaultMode === "capture_throw") throw new TypeError("Injected corrupt DOM body.innerHTML fault");
    return bodyHtmlBacking;
  },
  set innerHTML(v) { bodyHtmlBacking = String(v || ""); },
  get innerText() {
    if (domFaultMode === "capture_throw") throw new TypeError("Injected corrupt DOM body.innerText fault");
    return bodyTextBacking;
  },
  set innerText(v) { bodyTextBacking = String(v || ""); },
  get textContent() {
    if (domFaultMode === "capture_throw") throw new TypeError("Injected corrupt DOM body.textContent fault");
    return bodyTextBacking;
  },
  set textContent(v) { bodyTextBacking = String(v || ""); },
  closest(sel) { return matchSingleSelector(this, sel) ? this : null; },
  querySelector: queryFirstSafe,
  querySelectorAll: queryAllSafe,
};

const windowListeners = new Map();
const documentListeners = new Map();
function addListener(store, type, fn, opts) {
  if (typeof fn !== "function") return;
  if (!store.has(type)) store.set(type, new Map());
  store.get(type).set(fn, Boolean(opts && opts.once));
}
function removeListener(store, type, fn) {
  if (store.has(type)) store.get(type).delete(fn);
}
function emitEvent(store, target, type, extra) {
  const evt = Object.assign({ type, target, currentTarget: target }, extra || {});
  const listeners = store.get(type);
  if (!listeners) return;
  for (const [fn, once] of Array.from(listeners.entries())) {
    if (once) listeners.delete(fn);
    try {
      fn.call(target, evt);
    } catch (err) {
      uncaughtErrors.push({ phase: `event:${type}`, atMs: nowMs - startMs, message: String(err?.message || err) });
    }
  }
}

let visibilityStateBacking = config.initialVisibilityState || config.visibilityState || "visible";
let bodyAttached = !config.initialBodyNull;

const documentObj = {
  title: "",
  URL: locationObj.href,
  readyState: config.initialReadyState || "complete",
  get visibilityState() { return visibilityStateBacking; },
  get hidden() { return visibilityStateBacking === "hidden"; },
  documentElement,
  get body() { return bodyAttached ? bodyElement : null; },
  head: { appendChild: () => {} },
  createElement: () => ({ style: {}, setAttribute: () => {}, appendChild: () => {} }),
  querySelector: queryFirstSafe,
  querySelectorAll: queryAllSafe,
  getElementById: (id) => allNodes.find((n) => n.id === id) || null,
  addEventListener: (type, fn, opts) => addListener(documentListeners, type, fn, opts),
  removeEventListener: (type, fn) => removeListener(documentListeners, type, fn),
  dispatchEvent: (evt) => emitEvent(documentListeners, documentObj, evt.type, evt),
};

function applyHtml(markup, explicitTitle) {
  currentHtml = String(markup || "");
  const bodyMatch = currentHtml.match(/<body[^>]*>([\s\S]*?)<\/body>/i);
  const bodyHtml = bodyMatch ? bodyMatch[1] : currentHtml;
  const bodyText = config.bodyText !== undefined && !markup ? String(config.bodyText) : stripTags(bodyHtml);
  allNodes = extractElements(bodyHtml, bodyElement);
  documentElement.innerText = bodyText;
  documentElement.textContent = bodyText;
  documentElement.outerHTML = currentHtml;
  bodyHtmlBacking = bodyHtml;
  bodyTextBacking = bodyText;
  documentObj.title = explicitTitle !== undefined ? explicitTitle : extractTitle(currentHtml);
}

applyHtml(config.html || "", config.pageTitle !== undefined ? config.pageTitle : config.title);
if (config.bodyText !== undefined) {
  bodyTextBacking = String(config.bodyText);
  documentElement.innerText = bodyTextBacking;
  documentElement.textContent = bodyTextBacking;
}

function fakeGetComputedStyle(el) {
  const inlineDisp = (el && el.style && el.style.display) || "";
  const inlineVis = (el && el.style && el.style.visibility) || "";
  const cls = (el && el.className) || "";
  const isPurifierCls =
    Boolean(config.emulatePurifierHidden) &&
    documentElement.classList.contains("ielts-wb-pure") &&
    /(?:style_header-wrap__|style_head-warp__|style_home-wrapper-right__|List_sider__)/.test(cls);
  const customHidden = config.computedHiddenSelector
    ? matchSelector([el], config.computedHiddenSelector).length > 0
    : false;
  return {
    display: inlineDisp || (isPurifierCls || customHidden ? "none" : "block"),
    visibility: inlineVis || "visible",
  };
}

class History {
  constructor() { this.state = null; this.length = 1; }
  pushState(state, _title, url) {
    this.state = state;
    this.length += 1;
    if (url !== undefined && url !== null) updateLocation(url);
  }
  replaceState(state, _title, url) {
    this.state = state;
    if (url !== undefined && url !== null) updateLocation(url);
  }
}
const historyObj = new History();

let currentSelection = {
  isCollapsed: true, rangeCount: 0, anchorNode: null, focusNode: null, anchorOffset: 0, focusOffset: 0,
  toString() { return ""; },
  getRangeAt() { return null; },
};

function configureSelection(spec) {
  if (!spec || spec.collapsed || !spec.selectedText) {
    currentSelection = {
      isCollapsed: true, rangeCount: 0, anchorNode: null, focusNode: null, anchorOffset: 0, focusOffset: 0,
      toString() { return ""; },
      getRangeAt() { return null; },
    };
    return;
  }
  const blockText = String(spec.blockText || spec.selectedText);
  const selectedText = String(spec.selectedText);
  const startOffset = Math.max(0, blockText.indexOf(selectedText));
  const endOffset = startOffset + selectedText.length;
  const r = spec.rect || { x: 140, y: 260, width: 92, height: 18 };
  const rectObj = { x: r.x, y: r.y, left: r.x, top: r.y, right: r.x + r.width, bottom: r.y + r.height, width: r.width, height: r.height };
  const paragraphEl = {
    nodeType: 1, tagName: "P", className: "reading-passage-paragraph", id: "",
    textContent: blockText, innerText: blockText, parentElement: bodyElement, parentNode: bodyElement,
    closest(selectorList) {
      const parts = String(selectorList || "").split(",").map((s) => s.trim().toLowerCase());
      return parts.some((p) => p === "p" || p.startsWith("p.") || p === "*" || p === ".reading-passage-paragraph")
        ? paragraphEl
        : bodyElement;
    },
  };
  const textNode = {
    nodeType: 3, nodeValue: blockText, data: blockText, textContent: blockText,
    parentElement: paragraphEl, parentNode: paragraphEl,
  };
  const rangeObj = {
    commonAncestorContainer: textNode, startContainer: textNode, endContainer: textNode,
    startOffset, endOffset, collapsed: false,
    toString: () => selectedText,
    getBoundingClientRect: () => rectObj,
    getClientRects: () => [rectObj],
  };
  currentSelection = {
    isCollapsed: false, rangeCount: 1, anchorNode: textNode, focusNode: textNode,
    anchorOffset: startOffset, focusOffset: endOffset,
    toString: () => selectedText,
    getRangeAt: (idx) => (idx === 0 ? rangeObj : null),
  };
}

const startMs = typeof config.startMs === "number" ? config.startMs : 1796700000000;
let nowMs = startMs;
let nextTimerId = 1;
const activeTimers = new Map();
const timeoutDelays = [];
const intervalDelays = [];
const uncaughtErrors = [];
const timerWallLatenciesMs = [];
let failNextSetTimeoutError = null;

function virtualSetTimeout(fn, delay, ...args) {
  if (failNextSetTimeoutError) {
    const msg = failNextSetTimeoutError;
    failNextSetTimeoutError = null;
    throw new Error(msg);
  }
  const id = nextTimerId++;
  const normalizedDelay = Math.max(0, Number(delay) || 0);
  timeoutDelays.push({ id, delay: normalizedDelay, scheduledAt: nowMs - startMs });
  activeTimers.set(id, { id, fn, args, runAt: nowMs + normalizedDelay, interval: null });
  return id;
}
function virtualClearTimeout(id) { activeTimers.delete(id); }
function virtualSetInterval(fn, delay, ...args) {
  const id = nextTimerId++;
  const normalizedDelay = Math.max(1, Number(delay) || 1);
  intervalDelays.push({ id, delay: normalizedDelay, scheduledAt: nowMs - startMs });
  activeTimers.set(id, { id, fn, args, runAt: nowMs + normalizedDelay, interval: normalizedDelay });
  return id;
}
function virtualClearInterval(id) { activeTimers.delete(id); }

const OriginalDate = Date;
class VirtualDate extends OriginalDate {
  constructor(...args) { super(...(args.length === 0 ? [nowMs] : args)); }
  static now() { return nowMs; }
}

async function flushMicrotasks() {
  for (let i = 0; i < 24; i += 1) await Promise.resolve();
}

async function advanceClock(ms) {
  await flushMicrotasks();
  const target = nowMs + Math.max(0, Number(ms) || 0);
  for (let guard = 0; guard < 8000; guard += 1) {
    let earliest = null;
    for (const timer of activeTimers.values()) {
      const isEarlier =
        !earliest ||
        timer.runAt < earliest.runAt ||
        (timer.runAt === earliest.runAt && timer.id < earliest.id);
      if (timer.runAt <= target && isEarlier) {
        earliest = timer;
      }
    }
    if (!earliest) {
      nowMs = target;
      await flushMicrotasks();
      break;
    }
    nowMs = earliest.runAt;
    if (earliest.interval !== null) earliest.runAt = nowMs + earliest.interval;
    else activeTimers.delete(earliest.id);
    if (typeof earliest.fn === "function") {
      const t0 = process.hrtime.bigint();
      try {
        earliest.fn(...earliest.args);
      } catch (err) {
        uncaughtErrors.push({ phase: "timer", atMs: nowMs - startMs, message: String(err?.message || err) });
      }
      timerWallLatenciesMs.push(hrMsSince(t0));
    }
    await flushMicrotasks();
  }
}

const responseQueues = new Map();
const lastResponseByUrl = new Map();
const transportStats = { fetchCalls: 0, xhrCalls: 0 };
const deferredTextResolvers = [];

function enqueueResponse(spec) {
  const abs = new URL(spec.url, locationObj.href).href;
  const normalized = {
    ...spec,
    responseBody: spec.responseBody !== undefined ? spec.responseBody : spec.body,
  };
  if (!responseQueues.has(abs)) responseQueues.set(abs, []);
  responseQueues.get(abs).push(normalized);
  lastResponseByUrl.set(abs, normalized);
}

function dequeueResponse(absUrl) {
  const q = responseQueues.get(absUrl);
  if (q && q.length > 0) return q.shift();
  if (lastResponseByUrl.has(absUrl)) return lastResponseByUrl.get(absUrl);
  if (config.fetchResponses && absUrl in config.fetchResponses) {
    return { status: 200, contentType: "application/json", responseBody: config.fetchResponses[absUrl] };
  }
  return null;
}

if (Array.isArray(config.requests)) {
  for (const req of config.requests) enqueueResponse(req);
}

function hostFetch(input) {
  transportStats.fetchCalls += 1;
  const rawUrl = typeof input === "string" ? input : input?.url ? input.url : String(input);
  const absUrl = new URL(rawUrl, locationObj.href).href;
  const spec = dequeueResponse(absUrl);
  if (!spec) {
    const notFound = new Response("Not Found", { status: 404, headers: { "content-type": "text/plain" } });
    Object.defineProperty(notFound, "url", { value: absUrl });
    return Promise.resolve(notFound);
  }
  if (spec.rejectNetwork) {
    return Promise.reject(new TypeError(spec.rejectMessage || "Simulated network error"));
  }
  const contentType = spec.contentType || "application/json";
  const bodyTextOut = serializeBody(spec.responseBody);
  if (spec.deferBody) {
    const makeDeferredResp = () => ({
      url: absUrl,
      status: spec.status ?? 200,
      headers: { get: (name) => (String(name).toLowerCase() === "content-type" ? contentType : null) },
      clone: () => makeDeferredResp(),
      text: () => new Promise((resolve) => deferredTextResolvers.push(() => resolve(bodyTextOut))),
    });
    return Promise.resolve(makeDeferredResp());
  }
  const resp = new Response(bodyTextOut, { status: spec.status ?? 200, headers: { "content-type": contentType } });
  Object.defineProperty(resp, "url", { value: absUrl });
  return Promise.resolve(resp);
}

class HostXMLHttpRequest {
  constructor() {
    Object.assign(this, {
      UNSENT: 0, OPENED: 1, HEADERS_RECEIVED: 2, LOADING: 3, DONE: 4,
      readyState: 0, status: 0, responseText: "", response: "", responseType: "", responseURL: "",
      _method: "GET", _headers: {}, _listeners: {}, _requestBody: null,
      onreadystatechange: null, onload: null, onloadend: null,
    });
  }
  open(method, url) {
    this._method = method || "GET";
    this.responseURL = new URL(url, locationObj.href).href;
    this.readyState = 1;
  }
  setRequestHeader(k, v) { this._headers[String(k).toLowerCase()] = v; }
  getResponseHeader(name) { return this._respHeaders?.[String(name).toLowerCase()] || null; }
  getAllResponseHeaders() {
    return this._respHeaders ? Object.entries(this._respHeaders).map(([k, v]) => `${k}: ${v}`).join("\r\n") : "";
  }
  addEventListener(type, fn) { (this._listeners[type] ||= []).push(fn); }
  removeEventListener(type, fn) {
    if (this._listeners[type]) this._listeners[type] = this._listeners[type].filter((f) => f !== fn);
  }
  _emit(type) {
    const evt = { type, target: this, currentTarget: this };
    if (type === "readystatechange" && typeof this.onreadystatechange === "function") this.onreadystatechange(evt);
    if (type === "load" && typeof this.onload === "function") this.onload(evt);
    if (type === "loadend" && typeof this.onloadend === "function") this.onloadend(evt);
    for (const fn of this._listeners[type] || []) fn.call(this, evt);
  }
  send(body) {
    transportStats.xhrCalls += 1;
    this._requestBody = body !== undefined ? body : null;
    const spec = dequeueResponse(this.responseURL);
    if (spec?.rejectNetwork) {
      this.status = 0;
      this.readyState = 4;
      this._emit("error");
      this._emit("loadend");
      return;
    }
    const contentType = spec?.contentType || "application/json";
    const rawBody = spec ? serializeBody(spec.responseBody) : "Not Found";
    this._respHeaders = { "content-type": contentType };
    this.status = spec ? (spec.status ?? 200) : 404;
    this.responseText = rawBody;
    this.response = this.responseType === "json" && contentType.includes("json") ? JSON.parse(rawBody) : rawBody;
    this.readyState = 4;
    this._emit("readystatechange");
    this._emit("load");
    this._emit("loadend");
  }
}

const autoCaptureMessages = [];
const autoCaptureCaptures = [];
const autoCaptureFailures = [];
const mediaDiscoveredMessages = [];
const rawAutoCaptureMessages = [];
const selectionEvents = [];
const loginMessages = [];
const practiceActivityMessages = [];
let failNextCapturePostMessage = false;

const messageHandlers = {};
if (config.enableAutoCaptureHandler !== false) {
  messageHandlers.ieltsWorkbenchAutoCapture = {
    postMessage(msg) {
      const decoded = safeDecodeMsg(msg);
      const isFailure = Boolean(decoded && typeof decoded === "object" && decoded.event === "autoCaptureFailed");
      if (!isFailure && failNextCapturePostMessage) throw new Error("simulated WebKit IPC failure");
      const rawStr = typeof msg === "string" ? msg : JSON.stringify(msg);
      const byteLength = Buffer.byteLength(rawStr, "utf8");
      rawAutoCaptureMessages.push({ atMs: nowMs - startMs, raw: typeof msg === "string" ? msg : null, byteLength });
      const record = { atMs: nowMs - startMs, routeUrl: locationObj.href, byteLength, message: decoded };
      autoCaptureMessages.push(record);
      (isFailure ? autoCaptureFailures : autoCaptureCaptures).push(record);
    },
  };
}
if (config.enableMediaHandler !== false) {
  messageHandlers.ieltsWorkbenchMediaDiscovered = {
    postMessage(msg) {
      mediaDiscoveredMessages.push({ atMs: nowMs - startMs, message: safeDecodeMsg(msg) });
    },
  };
}
if (config.enableLoginHandler) {
  messageHandlers.ieltsWorkbenchLoginState = {
    postMessage(msg) {
      loginMessages.push({ atMs: nowMs - startMs, message: safeDecodeMsg(msg) });
    },
  };
}
if (config.enableSelectionHandlers) {
  messageHandlers.ieltsWorkbenchSelection = {
    postMessage(msg) {
      selectionEvents.push({
        handler: "selection",
        atMs: nowMs - startMs,
        message: msg === null ? null : safeDecodeMsg(msg),
      });
    },
  };
  messageHandlers.ieltsWorkbenchQuickSaveSelection = {
    postMessage(msg) {
      selectionEvents.push({
        handler: "quickSave",
        atMs: nowMs - startMs,
        message: msg === null ? null : safeDecodeMsg(msg),
      });
    },
  };
}
if (config.enablePracticeActivityHandler) {
  messageHandlers.ieltsWorkbenchPracticeActivity = {
    postMessage(msg) {
      const rawStr = typeof msg === "string" ? msg : JSON.stringify(msg);
      practiceActivityMessages.push({
        atMs: nowMs - startMs,
        routeUrl: locationObj.href,
        byteLength: Buffer.byteLength(rawStr, "utf8"),
        message: safeDecodeMsg(msg),
      });
    },
  };
}
const webkitObj = { messageHandlers };

const mockObservers = [];
if (config.enableMutationObserver !== false) {
  class MockMutationObserver {
    constructor(cb) {
      this._cb = cb;
      this._connected = false;
      this.disconnected = true;
      this._targets = [];
      mockObservers.push(this);
    }
    observe(target, options) {
      this._connected = true;
      this.disconnected = false;
      this._targets.push({ target, options: options || {} });
    }
    disconnect() {
      this._connected = false;
      this.disconnected = true;
      this._targets = [];
    }
  }
  globalThis.MutationObserver = MockMutationObserver;
}

function isTargetMatch(obsTarget, recordTarget, options) {
  if (obsTarget === recordTarget) return true;
  if (options && options.subtree) {
    let cur = recordTarget;
    while (cur) {
      if (cur === obsTarget) return true;
      cur = cur.parentElement;
    }
  }
  return false;
}

function emitMutations(records) {
  for (const obs of mockObservers) {
    if (!obs._connected || obs._targets.length === 0 || typeof obs._cb !== "function") continue;
    const matching = records.filter((rec) =>
      obs._targets.some((entry) => {
        if (rec.type === "attributes" && !entry.options.attributes) return false;
        if (rec.type === "childList" && !entry.options.childList) return false;
        return isTargetMatch(entry.target, rec.target, entry.options);
      })
    );
    if (matching.length > 0) obs._cb(matching, obs);
  }
}

function countBodySubtreeObservers() {
  return mockObservers.filter(
    (o) => o._connected && o._targets.some((t) => t.target === bodyElement && Boolean(t.options?.subtree))
  ).length;
}

const storageBacking = new Map();
const localStorageObj = {
  getItem: (k) => (storageBacking.has(String(k)) ? storageBacking.get(String(k)) : null),
  setItem: (k, v) => storageBacking.set(String(k), String(v)),
  removeItem: (k) => storageBacking.delete(String(k)),
  clear: () => storageBacking.clear(),
};

const resourceEntries = Array.isArray(config.resourceEntries)
  ? config.resourceEntries.slice()
  : Array.isArray(config.performanceResources)
    ? config.performanceResources.slice()
    : [];

Object.assign(globalThis, {
  window: globalThis,
  self: globalThis,
  location: locationObj,
  document: documentObj,
  localStorage: localStorageObj,
  History,
  history: historyObj,
  fetch: hostFetch,
  XMLHttpRequest: HostXMLHttpRequest,
  HTMLMediaElement: MockHTMLMediaElement,
  Audio: MockAudio,
  webkit: webkitObj,
  Date: VirtualDate,
  setTimeout: virtualSetTimeout,
  clearTimeout: virtualClearTimeout,
  setInterval: virtualSetInterval,
  clearInterval: virtualClearInterval,
  getSelection: () => currentSelection,
  getComputedStyle: fakeGetComputedStyle,
  performance: {
    now: () => (
      typeof config.perfNow === "number"
        ? config.perfNow
        : config.useRealPerfNow
          ? hrMsSince(loadStartNs)
          : nowMs - startMs
    ),
    getEntriesByType: (t) => (t === "resource" ? resourceEntries : []),
  },
  addEventListener: (type, fn, opts) => addListener(windowListeners, type, fn, opts),
  removeEventListener: (type, fn) => removeListener(windowListeners, type, fn),
  dispatchEvent: (evt) => emitEvent(windowListeners, globalThis, evt.type, evt),
});
documentObj.getSelection = () => currentSelection;
if (config.nextData !== undefined) globalThis.__NEXT_DATA__ = config.nextData;

const captureMetricCounts = { computeLoadedQuestionCoverage: 0, computeCompletenessTier: 0 };
const jsonStringifyStats = {
  totalCalls: 0,
  networkCacheSerializations: 0,
  pinnedCacheSerializations: 0,
  domSerializations: 0,
  fullPayloadSerializations: 0,
};
globalThis.__ieltsHarnessMetricCounts = captureMetricCounts;

const origJsonStringify = JSON.stringify;
if (config.instrumentJsonStringify || config.throwOnPayloadStringify) {
  let inStringify = false;
  JSON.stringify = function instrumentedStringify(value, replacer, space) {
    if (!inStringify) {
      inStringify = true;
      try {
        if (
          config.throwOnPayloadStringify &&
          value &&
          typeof value === "object" &&
          (Object.prototype.hasOwnProperty.call(value, "network_cache") ||
            Object.prototype.hasOwnProperty.call(value, "text_excerpt"))
        ) {
          throw new TypeError("Simulated JSON.stringify failure");
        }
        if (config.instrumentJsonStringify) {
          jsonStringifyStats.totalCalls += 1;
          if (value && typeof value === "object") {
            if (Array.isArray(value)) {
              if (
                value.length > 0 &&
                value.every((e) => e && typeof e === "object" && typeof e.url === "string" && typeof e.method === "string")
              ) {
                if (value.some((e) => String(e.url || "").includes("pinned=1") || e.method === "SSR")) {
                  jsonStringifyStats.pinnedCacheSerializations += 1;
                } else {
                  jsonStringifyStats.networkCacheSerializations += 1;
                }
              }
            } else {
              if (Object.prototype.hasOwnProperty.call(value, "network_cache") && Array.isArray(value.network_cache)) {
                jsonStringifyStats.fullPayloadSerializations += 1;
                if (value.network_cache.length > 0) jsonStringifyStats.networkCacheSerializations += 1;
              }
              if (Object.prototype.hasOwnProperty.call(value, "pinned_cache") && Array.isArray(value.pinned_cache)) {
                if (value.pinned_cache.length > 0) jsonStringifyStats.pinnedCacheSerializations += 1;
              }
              if (Object.prototype.hasOwnProperty.call(value, "text_excerpt")) {
                jsonStringifyStats.domSerializations += 1;
              } else if (value.dom && typeof value.dom === "object" && Object.prototype.hasOwnProperty.call(value.dom, "text_excerpt")) {
                jsonStringifyStats.domSerializations += 1;
              }
            }
          }
        }
        return origJsonStringify.call(JSON, value, replacer, space);
      } finally {
        inStringify = false;
      }
    }
    return origJsonStringify.call(JSON, value, replacer, space);
  };
}

const loadStartNs = process.hrtime.bigint();
let bridgeSource = fs.readFileSync(bridgePath, "utf8");
const extractDomStats = { extractDomCalls: 0 };
globalThis.__ieltsHarnessExtractDomStats = extractDomStats;
if (config.instrumentCaptureMetrics) {
  const covPat = "function computeLoadedQuestionCoverage(payload) {";
  const tierPat = "function computeCompletenessTier(payload) {";
  if (!bridgeSource.includes(covPat) || !bridgeSource.includes(tierPat)) {
    throw new Error("Failed to locate computeLoadedQuestionCoverage or computeCompletenessTier for instrumentation");
  }
  bridgeSource = bridgeSource
    .replace(covPat, `${covPat} globalThis.__ieltsHarnessMetricCounts.computeLoadedQuestionCoverage += 1;`)
    .replace(tierPat, `${tierPat} globalThis.__ieltsHarnessMetricCounts.computeCompletenessTier += 1;`);
}
if (config.instrumentExtractDom) {
  const domPat = "function extractDom() {";
  if (!bridgeSource.includes(domPat)) {
    throw new Error("Failed to locate extractDom for instrumentation");
  }
  bridgeSource = bridgeSource.replace(domPat, `${domPat} globalThis.__ieltsHarnessExtractDomStats.extractDomCalls += 1;`);
}
vm.runInThisContext(bridgeSource, { filename: bridgePath });
const bridgeInitWallMs = hrMsSince(loadStartNs);
const statsAfterLoad = { ...transportStats };

function applyNavHtmlAndMeta(action) {
  if (action.html !== undefined) applyHtml(action.html, action.pageTitle);
  else if (action.pageTitle !== undefined) documentObj.title = action.pageTitle;
  if (action.nextData !== undefined) globalThis.__NEXT_DATA__ = action.nextData;
}

async function runTimeline() {
  const checkpoints = {};
  const captures = {};
  const selectionResults = {};
  const syncResults = {};
  const hostSyncEvents = [];
  const captureWallMsList = [];
  const callerObservations = [];
  const actions = config.actions || config.steps || [];

  await flushMicrotasks();

  let statsBeforeCapture = null;
  let statsAfterCapture = null;
  let captured = null;
  if (Array.isArray(config.requests)) {
    for (const req of config.requests) {
      if (req.transport === "xhr") {
        const xhr = new window.XMLHttpRequest();
        xhr.open(req.method || "GET", req.url, true);
        xhr.send();
        callerObservations.push({ url: req.url, status: xhr.status, textLength: (xhr.responseText || "").length });
      } else {
        const resp = await window.fetch(req.url, { method: req.method || "GET" });
        const text = await resp.text();
        callerObservations.push({ url: req.url, status: resp.status, textLength: text.length });
      }
    }
    await flushMicrotasks();
    statsBeforeCapture = { ...transportStats };
    captured = window.__ieltsWorkbenchBridge.capture();
    statsAfterCapture = { ...transportStats };
  }

  const namedAudioInstances = {};
  let lastAudioInstance = null;
  const resolveTargetNode = (sel) => (sel ? documentObj.querySelector(sel) : bodyElement);
  const buildPathFrom = (node) => {
    const path = [];
    for (let cur = node; cur; cur = cur.parentElement || null) path.push(cur);
    path.push(documentObj, globalThis);
    return path;
  };

  for (let idx = 0; idx < actions.length; idx += 1) {
    const action = actions[idx];
    const bridge = window.__ieltsWorkbenchBridge;
    const t = action.type;

    if (t === "advance") {
      await advanceClock(action.ms || 0);
    } else if (t === "setClock") {
      nowMs = Number(action.ms);
    } else if (t === "fetch") {
      if (action.responseBody !== undefined || action.body !== undefined || action.status !== undefined || action.rejectNetwork) {
        enqueueResponse(action);
      }
      const reqBody = action.requestBody !== undefined ? action.requestBody : action.reqBody;
      const init = action.init ? { ...action.init } : {
        method: action.method || "GET",
        headers: action.headers || { "content-type": "application/json" },
      };
      if (reqBody !== undefined) init.body = serializeBody(reqBody, "");
      const target = action.useRequestObject ? new Request(new URL(action.url, locationObj.href).href, init) : action.url;
      try {
        const resp = action.useRequestObject ? await window.fetch(target) : await window.fetch(target, init);
        if (!action.deferBody && !action.skipCallerRead) await resp.text();
      } catch (err) {
        if (!action.rejectNetwork) throw err;
      }
      await flushMicrotasks();
    } else if (t === "resolveDeferredFetches") {
      while (deferredTextResolvers.length > 0) deferredTextResolvers.shift()();
      await flushMicrotasks();
    } else if (t === "xhr") {
      if (action.responseBody !== undefined || action.body !== undefined || action.status !== undefined || action.rejectNetwork) {
        enqueueResponse(action);
      }
      const xhr = new window.XMLHttpRequest();
      if (action.responseType) xhr.responseType = action.responseType;
      xhr.open(action.method || "GET", action.url, true);
      if (action.headers) {
        for (const [k, v] of Object.entries(action.headers)) xhr.setRequestHeader(k, v);
      }
      const reqBody = action.requestBody !== undefined ? action.requestBody : action.reqBody;
      xhr.send(reqBody === undefined ? undefined : serializeBody(reqBody, ""));
      await flushMicrotasks();
    } else if (t === "pushState" || t === "replaceState" || t === "protoPushState" || t === "bypassPushState") {
      applyNavHtmlAndMeta(action);
      if (t === "pushState") window.history.pushState(action.state || {}, "", action.url);
      else if (t === "replaceState") window.history.replaceState(action.state || {}, "", action.url);
      else if (t === "protoPushState") History.prototype.pushState.call(window.history, action.state || {}, "", action.url);
      else updateLocation(action.url);
      await flushMicrotasks();
    } else if (t === "popstate") {
      if (action.url) updateLocation(action.url);
      applyNavHtmlAndMeta(action);
      window.dispatchEvent({ type: "popstate", state: action.state || null });
      await flushMicrotasks();
    } else if (t === "hostKvoNavigate" || t === "syncRouteFromHost") {
      if (t === "hostKvoNavigate") {
        applyNavHtmlAndMeta(action);
        updateLocation(action.url);
      }
      const available = Boolean(bridge && typeof bridge.syncRouteFromHost === "function");
      const hrefArg = t === "hostKvoNavigate"
        ? (action.syncHref || locationObj.href)
        : (action.href ?? action.url);
      let returnValue = null;
      let syncError = null;
      if (available) {
        try {
          returnValue = hrefArg !== undefined ? bridge.syncRouteFromHost(hrefArg) : bridge.syncRouteFromHost();
        } catch (err) {
          syncError = String(err?.message || err);
          uncaughtErrors.push({ phase: "syncRouteFromHost", atMs: nowMs - startMs, message: syncError });
        }
      }
      if (action.name) syncResults[action.name] = returnValue;
      hostSyncEvents.push({ atMs: nowMs - startMs, url: hrefArg || locationObj.href, available, returnValue, error: syncError });
      await flushMicrotasks();
    } else if (t === "domContentLoaded") {
      if (action.attachBody || action.mountBody) bodyAttached = true;
      documentObj.readyState = action.readyState || "interactive";
      documentObj.dispatchEvent({ type: "DOMContentLoaded" });
      await flushMicrotasks();
    } else if (t === "windowLoad") {
      if (action.attachBody || action.mountBody) bodyAttached = true;
      documentObj.readyState = "complete";
      window.dispatchEvent({ type: "load" });
      await flushMicrotasks();
    } else if (t === "setHtml") {
      applyHtml(action.html || "", action.pageTitle);
      if (action.nextData !== undefined) globalThis.__NEXT_DATA__ = action.nextData;
      await flushMicrotasks();
    } else if (t === "setBodyText") {
      bodyTextBacking = String(action.text || "");
      documentElement.innerText = bodyTextBacking;
      documentElement.textContent = bodyTextBacking;
    } else if (t === "setNextData") {
      globalThis.__NEXT_DATA__ = action.nextData;
      await flushMicrotasks();
    } else if (t === "emitMutation") {
      const added = allNodes.map((n) => { if (n && n.nodeType === undefined) n.nodeType = 1; return n; });
      for (const obs of mockObservers) {
        if (obs._connected && typeof obs._cb === "function") {
          obs._cb([{ type: "childList", target: bodyElement, addedNodes: added, removedNodes: [] }], obs);
        }
      }
      await flushMicrotasks();
    } else if (t === "mutateHtml") {
      const prevNodes = allNodes.slice();
      applyHtml(action.html || "", action.pageTitle);
      const addedNodes = action.addedClass ? matchSelector(allNodes, `[class*="${action.addedClass}"]`) : bodyElement.children;
      const removedNodes = action.removedClass ? matchSelector(prevNodes, `[class*="${action.removedClass}"]`) : [];
      const target = action.targetSelector ? (matchSelector(prevNodes, action.targetSelector)[0] || bodyElement) : bodyElement;
      emitMutations([{ type: action.mutationType || "childList", target, addedNodes, removedNodes }]);
      await flushMicrotasks();
    } else if (t === "mountDxLogin") {
      const dxNode = {
        nodeType: 1, tagName: "DIV", isConnected: true, className: "dxlogin-root", id: "",
        parentElement: bodyElement, parentNode: bodyElement, children: [],
        get childElementCount() { return this.children.length; },
        attrs: { class: "dxlogin-root" }, style: {}, hidden: false, innerHTML: "", textContent: "登录",
        getAttribute: (name) => (String(name).toLowerCase() === "class" ? "dxlogin-root" : null),
      };
      bodyElement.children.push(dxNode);
      allNodes.push(dxNode);
      emitMutations([{ type: "childList", target: bodyElement, addedNodes: [dxNode], removedNodes: [] }]);
      await flushMicrotasks();
    } else if (t === "unmountDxLogin") {
      const i = bodyElement.children.findIndex((n) => n.className === "dxlogin-root");
      const removed = i !== -1 ? bodyElement.children.splice(i, 1) : [];
      allNodes = allNodes.filter((n) => n.className !== "dxlogin-root");
      emitMutations([{ type: "childList", target: bodyElement, addedNodes: [], removedNodes: removed }]);
      await flushMicrotasks();
    } else if (t === "setVisibility") {
      visibilityStateBacking = action.state || "visible";
      documentObj.dispatchEvent({ type: "visibilitychange" });
      await flushMicrotasks();
    } else if (t === "pagehide") {
      window.dispatchEvent({ type: "pagehide" });
      await flushMicrotasks();
    } else if (t === "dispatchDocEvent") {
      documentObj.dispatchEvent(Object.assign({ preventDefault() {}, stopPropagation() {} }, action.event || {}));
      await flushMicrotasks();
    } else if (t === "pruneMemoryCaches") {
      if (bridge && typeof bridge.pruneMemoryCaches === "function") bridge.pruneMemoryCaches();
      await flushMicrotasks();
    } else if (t === "notifyAutoCaptureResult" || t === "ack" || t === "nack") {
      bridge.notifyAutoCaptureResult(action.fingerprint, action.status || (t === "ack" ? "accepted" : "incomplete"));
      await flushMicrotasks();
    } else if (t === "resetFingerprint") {
      bridge.resetFingerprint(action.fingerprint);
      await flushMicrotasks();
    } else if (t === "retryAutoCapture" || t === "retry") {
      bridge.retryAutoCapture();
      await flushMicrotasks();
    } else if (t === "manualCapture" || t === "capture") {
      const t0 = process.hrtime.bigint();
      captures[action.name || `cap_${idx}`] = bridge.capture();
      captureWallMsList.push(hrMsSince(t0));
    } else if (t === "armLoginWatch") {
      bridge.armLoginWatch();
      await flushMicrotasks();
    } else if (t === "checkLoginState") {
      bridge.checkLoginState(action.reason || "manual");
      await flushMicrotasks();
    } else if (t === "setSelection") {
      configureSelection(action);
    } else if (t === "extractSelectionClip") {
      selectionResults[action.name] = bridge.extractSelectionClip(action.selectedText, action.blockText);
    } else if (t === "extractSelectionFromDOM") {
      selectionResults[action.name] = bridge.extractSelectionFromDOM();
    } else if (t === "highlightSelection") {
      selectionResults[action.name] = bridge.highlightCurrentSelection();
    } else if (t === "getHighlightState") {
      selectionResults[action.name] = bridge.getPageHighlightState();
    } else if (t === "clearHighlights") {
      selectionResults[action.name] = bridge.clearPageHighlights();
    } else if (t === "corruptDom" || t === "injectHostileHeadingNode") {
      const mode = t === "injectHostileHeadingNode" ? "hostile_heading" : (action.mode || "capture_throw");
      if (t === "corruptDom") domFaultMode = mode;
      if (mode === "hostile_node" || mode === "hostile_heading") {
        const errMsg = String(action.message || "Injected hostile DOM node fault");
        const throwErr = () => { throw new TypeError(errMsg); };
        const hostile = {
          nodeType: 1, tagName: "H1", isConnected: true,
          id: mode === "hostile_heading" ? "hostile-heading" : "hostile-node",
          parentElement: bodyElement, parentNode: bodyElement,
          get className() { throwErr(); },
          get style() { throwErr(); },
          get innerText() { throwErr(); },
          get textContent() { throwErr(); },
          getAttribute: throwErr, querySelector: throwErr, querySelectorAll: throwErr,
        };
        if (mode === "hostile_heading") allNodes.unshift(hostile);
        else allNodes.push(hostile);
      } else if (mode === "hostile_document") {
        Object.defineProperty(documentObj, "title", {
          configurable: true,
          get() {
            throw new TypeError("Injected hostile document.title fault");
          },
        });
      }
    } else if (t === "restoreDom") {
      domFaultMode = null;
      allNodes = allNodes.filter((n) => n.id !== "hostile-node" && n.id !== "hostile-heading");
      Object.defineProperty(documentObj, "title", { configurable: true, writable: true, value: extractTitle(currentHtml) });
    } else if (t === "failNextSetTimeout") {
      failNextSetTimeoutError = String(action.message || "simulated timer error");
    } else if (t === "setFailCapturePostMessage") {
      failNextCapturePostMessage = Boolean(action.enabled);
    } else if (t === "detachBody") {
      bodyAttached = false;
    } else if (t === "attachBody" || t === "mountBody") {
      bodyAttached = true;
    } else if (t === "newAudio") {
      const a = new window.Audio(action.url);
      if (action.duration !== undefined) a.duration = Number(action.duration);
      if (action.playbackRate !== undefined) a.playbackRate = Number(action.playbackRate);
      lastAudioInstance = a;
      if (action.name) namedAudioInstances[action.name] = a;
      if (action.play && typeof a.play === "function") await a.play();
    } else if (t === "newAudioNoArg") {
      lastAudioInstance = new window.Audio();
    } else if (t === "playAudioSelector") {
      const node = documentObj.querySelector(action.selector);
      if (node && typeof node.play === "function") await node.play();
    } else if (t === "click") {
      const target = resolveTargetNode(action.selector);
      const path = target ? buildPathFrom(target) : [documentObj, globalThis];
      window.dispatchEvent({
        type: "click",
        target,
        isTrusted: action.isTrusted !== false,
        composedPath: () => path,
        ...(action.extra || {}),
      });
      await flushMicrotasks();
    } else if (t === "setInputValue") {
      const target = resolveTargetNode(action.selector);
      if (target) {
        if (action.value !== undefined) {
          if (target.isContentEditable) {
            target.innerHTML = String(action.value);
            target.textContent = stripTags(action.value);
            target.innerText = target.textContent;
          } else {
            target.value = String(action.value);
          }
        }
        if (action.checked !== undefined) target.checked = Boolean(action.checked);
        const evTypes = Array.isArray(action.events) ? action.events : (action.event ? [action.event] : ["input"]);
        for (const evType of evTypes) {
          window.dispatchEvent({
            type: evType,
            target,
            isTrusted: action.isTrusted !== false,
            isComposing: Boolean(action.isComposing),
          });
        }
      }
      await flushMicrotasks();
    } else if (t === "dispatchWindowEvent") {
      const target = action.selector ? resolveTargetNode(action.selector) : globalThis;
      window.dispatchEvent(Object.assign({ target, isTrusted: action.isTrusted !== false }, action.event || {}));
      await flushMicrotasks();
    } else if (t === "dispatchMediaEvent") {
      const el = action.audioName
        ? namedAudioInstances[action.audioName]
        : action.selector
          ? documentObj.querySelector(action.selector)
          : lastAudioInstance;
      if (el) {
        if (action.src !== undefined) el.src = action.src;
        if (action.currentTime !== undefined) el.currentTime = Number(action.currentTime);
        if (action.duration !== undefined) el.duration = Number(action.duration);
        if (action.playbackRate !== undefined) el.playbackRate = Number(action.playbackRate);
        const evObj = { type: action.event || action.mediaEvent || "play", target: el, isTrusted: true };
        if (el.isConnected) documentObj.dispatchEvent(evObj);
        else if (typeof el.dispatchEvent === "function") el.dispatchEvent(evObj);
      }
      await flushMicrotasks();
    } else if (t === "hashchange") {
      if (action.url) updateLocation(action.url);
      else if (action.hash !== undefined) {
        const nextHash = String(action.hash).startsWith("#") ? String(action.hash) : `#${action.hash}`;
        updateLocation(`${locationObj.origin}${locationObj.pathname}${locationObj.search}${nextHash}`);
      }
      window.dispatchEvent({ type: "hashchange", isTrusted: true });
      await flushMicrotasks();
    } else if (t === "beforeunload") {
      window.dispatchEvent({ type: "beforeunload", isTrusted: true });
      await flushMicrotasks();
    } else if (t === "submitForm") {
      const formEl = resolveTargetNode(action.selector);
      window.dispatchEvent({ type: "submit", target: formEl, isTrusted: action.isTrusted !== false });
      await flushMicrotasks();
    } else if (t === "flushPracticeActivity") {
      if (bridge && typeof bridge.flushPracticeActivity === "function") bridge.flushPracticeActivity();
      await flushMicrotasks();
    } else if (t === "checkpoint") {
      const activeObs = mockObservers.filter((o) => o._connected);
      checkpoints[action.name] = {
        atMs: nowMs - startMs,
        url: locationObj.href,
        messageCount: config.enableLoginHandler ? loginMessages.length : autoCaptureMessages.length,
        captureCount: autoCaptureCaptures.length,
        failureCount: autoCaptureFailures.length,
        mediaCount: mediaDiscoveredMessages.length,
        ...(config.enablePracticeActivityHandler ? {
          practiceActivityPostCount: practiceActivityMessages.length,
          practiceActivityEventCount: practiceActivityMessages.reduce(
            (acc, m) => acc + (Array.isArray(m.message?.events) ? m.message.events.length : 0),
            0
          ),
        } : {}),
        activeTimers: activeTimers.size,
        timeoutCount: timeoutDelays.length,
        intervalCount: intervalDelays.length,
        uncaughtErrorCount: uncaughtErrors.length,
        transportStats: { ...transportStats },
        domObserverStats: window.__ieltsWorkbenchDomObserver ? window.__ieltsWorkbenchDomObserver.getStats() : null,
        cacheStats: bridge && typeof bridge.getCacheStats === "function" ? bridge.getCacheStats() : null,
        ...(config.instrumentCaptureMetrics ? { captureMetricCounts: { ...captureMetricCounts } } : {}),
        ...(config.instrumentExtractDom ? { extractDomStats: { ...extractDomStats } } : {}),
        ...(config.instrumentJsonStringify ? { jsonStringifyStats: { ...jsonStringifyStats } } : {}),
        ...(config.enableLoginHandler ? {
          detect: bridge.detectLoginState(),
          lastMessage: loginMessages.length ? loginMessages[loginMessages.length - 1].message : null,
          cachedNetworkCount: bridge.getCachedResponses().length,
          activeObserverCount: activeObs.length,
          activeObservedTargetCount: activeObs.reduce((acc, o) => acc + o._targets.length, 0),
          bodySubtreeObserverCount: countBodySubtreeObservers(),
        } : {}),
      };
    }
  }

  const bridge = window.__ieltsWorkbenchBridge;
  let finalCaptureWallMs = 0;
  let finalDiagnostics = null;
  let manualCapture = null;
  if (bridge && typeof bridge.capture === "function" && domFaultMode === null && !config.enableLoginHandler) {
    try {
      const t0 = process.hrtime.bigint();
      manualCapture = bridge.capture();
      finalCaptureWallMs = hrMsSince(t0);
      finalDiagnostics = manualCapture?.bridge_telemetry?.diagnostics || null;
    } catch (_) {}
  }

  const activeObs = mockObservers.filter((o) => o._connected);
  process.stdout.write(
    JSON.stringify({
      bridgeInitWallMs,
      finalCaptureWallMs,
      captureWallMsList,
      timerWallLatenciesMs,
      autoCaptureMessages,
      autoCaptureCaptures,
      autoCaptureFailures,
      autoCaptureFailureMessages: autoCaptureFailures,
      rawAutoCaptureMessages,
      mediaDiscoveredMessages,
      selectionEvents,
      loginMessages,
      practiceActivityMessages,
      hostSyncEvents,
      syncResults,
      selectionResults,
      checkpoints,
      captures,
      manualCapture,
      timeoutDelays,
      intervalDelays,
      activeTimers: activeTimers.size,
      transportStats,
      audioCtorCalls,
      uncaughtErrors,
      finalDiagnostics,
      finalUrl: locationObj.href,
      ...(config.instrumentCaptureMetrics ? { captureMetricCounts: { ...captureMetricCounts } } : {}),
      ...(config.instrumentExtractDom ? { extractDomStats: { ...extractDomStats } } : {}),
      ...(config.instrumentJsonStringify ? { jsonStringifyStats: { ...jsonStringifyStats } } : {}),
      hasSyncRouteFromHost: Boolean(bridge && typeof bridge.syncRouteFromHost === "function"),
      cachedUrls: bridge && typeof bridge.getCachedResponses === "function" ? bridge.getCachedResponses().map((e) => e.url) : [],
      pinnedUrls: bridge && typeof bridge.getPinnedResponses === "function" ? bridge.getPinnedResponses().map((e) => e.url) : [],
      ...(Array.isArray(config.requests) ? { statsAfterLoad, statsBeforeCapture, statsAfterCapture, callerObservations, captured } : {}),
      ...(config.enableLoginHandler ? {
        finalDetect: bridge.detectLoginState(),
        fetchCallCount: transportStats.fetchCalls,
        xhrCallCount: transportStats.xhrCalls,
        cachedNetworkCount: bridge.getCachedResponses().length,
        activeObserverCount: activeObs.length,
        bodySubtreeObserverCount: countBodySubtreeObservers(),
      } : {}),
    })
  );
}

runTimeline().catch((err) => {
  process.stderr.write(String(err?.stack || err));
  process.exit(1);
});
