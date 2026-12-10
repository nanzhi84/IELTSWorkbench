"use strict";

const fs = require("fs");
const vm = require("vm");

const config = JSON.parse(fs.readFileSync(0, "utf8"));
const bridgePath = config.bridgePath;

function hrMsSince(startNs) {
  return Number(process.hrtime.bigint() - startNs) / 1e6;
}

function stripTags(str) {
  return String(str || "").replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim();
}

function extractTitle(markup) {
  const m = String(markup || "").match(/<title[^>]*>([\s\S]*?)<\/title>/i);
  return m ? stripTags(m[1]) : "";
}

function parseAttrs(attrsRaw) {
  const attrs = {};
  const attrRegex = /([a-zA-Z0-9_-]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/g;
  let am;
  while ((am = attrRegex.exec(attrsRaw || "")) !== null) {
    const key = am[1].toLowerCase();
    const val =
      am[2] !== undefined
        ? am[2]
        : am[3] !== undefined
          ? am[3]
          : am[4] !== undefined
            ? am[4]
            : "";
    attrs[key] = val;
  }
  const dataset = {};
  for (const [k, v] of Object.entries(attrs)) {
    if (k.startsWith("data-")) {
      const camel = k.slice(5).replace(/-([a-z])/g, (_, ch) => ch.toUpperCase());
      dataset[camel] = v;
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
        if (op === "*") {
          if (!val.includes(expected)) return false;
        } else if (op === "^") {
          if (!val.startsWith(expected)) return false;
        } else if (op === "$") {
          if (!val.endsWith(expected)) return false;
        } else {
          if (val !== expected) return false;
        }
      }
    }
    return matchedAny && lastEnd === s.length;
  }
  if (s.startsWith(".")) {
    const cls = s.slice(1);
    return (node.className || "").split(/\s+/).includes(cls);
  }
  if (s.startsWith("#")) {
    return node.id === s.slice(1);
  }
  if (s.includes(".")) {
    const parts = s.split(".");
    const tag = parts[0];
    const classes = parts.slice(1);
    if (tag && node.tagName !== tag.toUpperCase()) return false;
    const nodeClasses = (node.className || "").split(/\s+/);
    return classes.every((c) => nodeClasses.includes(c));
  }
  return node.tagName === s.toUpperCase();
}

function matchSingleSelector(node, sel) {
  const tokens = String(sel || "")
    .trim()
    .split(/\s+/)
    .filter(Boolean);
  if (tokens.length === 0) return false;
  if (!matchSimpleToken(node, tokens[tokens.length - 1])) return false;
  let cur = node.parentElement || null;
  for (let i = tokens.length - 2; i >= 0; i -= 1) {
    let matchedAncestor = false;
    while (cur) {
      if (matchSimpleToken(cur, tokens[i])) {
        matchedAncestor = true;
        cur = cur.parentElement || null;
        break;
      }
      cur = cur.parentElement || null;
    }
    if (!matchedAncestor) return false;
  }
  return true;
}

function matchSelector(nodes, selectorList) {
  const parts = String(selectorList)
    .split(",")
    .map((p) => p.trim())
    .filter(Boolean);
  return nodes.filter((node) => parts.some((part) => matchSingleSelector(node, part)));
}

function MockHTMLMediaElement() {}
MockHTMLMediaElement.prototype.play = function play() {
  return Promise.resolve();
};
Object.defineProperty(MockHTMLMediaElement.prototype, "src", {
  configurable: true,
  enumerable: true,
  get() {
    return this._src || "";
  },
  set(v) {
    this._src = String(v || "");
    this.currentSrc = this._src;
  },
});

const audioCtorCalls = [];
function MockAudio(src) {
  audioCtorCalls.push({
    argCount: arguments.length,
    hadUndefinedArg: arguments.length > 0 && src === undefined,
    src: arguments.length > 0 ? String(src) : "",
  });
  this._src = arguments.length > 0 ? String(src) : "";
  this.currentSrc = this._src;
}
MockAudio.prototype = Object.create(MockHTMLMediaElement.prototype);
MockAudio.prototype.constructor = MockAudio;

function extractElements(markup) {
  const src = String(markup || "");
  const tokenRegex =
    /<(\/?)(h1|h2|h3|h4|div|section|article|span|p|li|ul|ol|header|main|nav|aside|textarea|input|button|a|table|thead|tbody|tr|td|th|img|audio|source|script|strong|em)\b([^>]*?)(\/?)>/gi;
  const voidTags = new Set(["IMG", "SOURCE", "INPUT"]);
  const nodes = [];
  const stack = [];
  let match;
  while ((match = tokenRegex.exec(src)) !== null) {
    const isClosing = match[1] === "/";
    const tagName = match[2].toUpperCase();
    const isSelfClosing = match[4] === "/" || voidTags.has(tagName);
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
        alt: attrs["alt"] || "",
        type: attrs["type"] || "",
        href: attrs["href"] || "",
        parentElement: parent,
        parentNode: parent,
        innerHTML: "",
        innerText: "",
        textContent: "",
        value: attrs["value"] || "",
        dataset,
        style: {},
        getAttribute(name) {
          const key = String(name).toLowerCase();
          return key in attrs ? attrs[key] : null;
        },
        querySelector(sel) {
          return matchSelector(nodes, sel)[0] || null;
        },
        querySelectorAll(sel) {
          return matchSelector(nodes, sel);
        },
        closest(sel) {
          let cur = this;
          while (cur) {
            if (matchSingleSelector(cur, sel)) return cur;
            cur = cur.parentElement || null;
          }
          return null;
        },
      });
      if (tagName === "AUDIO") {
        node._src = attrs["src"] || "";
        node.currentSrc = attrs["src"] || "";
      } else {
        node.src = attrs["src"] || "";
      }
      if (attrs["style"]) {
        const st = attrs["style"].toLowerCase();
        if (st.includes("display:none") || st.includes("display: none")) node.style.display = "none";
        if (st.includes("visibility:hidden") || st.includes("visibility: hidden")) {
          node.style.visibility = "hidden";
        }
      }
      nodes.push(node);
      if (!isSelfClosing) {
        stack.push({ tagName, node, innerStart: match.index + match[0].length });
      }
    } else {
      for (let i = stack.length - 1; i >= 0; i -= 1) {
        if (stack[i].tagName === tagName) {
          const frame = stack.splice(i, 1)[0];
          const innerHtml = src.slice(frame.innerStart, match.index);
          const text = tagName === "SCRIPT" ? innerHtml : stripTags(innerHtml);
          frame.node.innerHTML = innerHtml;
          frame.node.innerText = text;
          frame.node.textContent = text;
          if (tagName === "TEXTAREA") {
            frame.node.value = innerHtml;
          }
          break;
        }
      }
    }
  }
  return nodes;
}

let currentHtml = config.html || "<html><head><title></title></head><body></body></html>";
let allNodes = [];
let domFaultMode = null; // null | "query_throw" | "capture_throw"

const parsedInitial = new URL(config.pageUrl);
const locationObj = {
  href: parsedInitial.href,
  origin: parsedInitial.origin,
  protocol: parsedInitial.protocol,
  host: parsedInitial.host,
  hostname: parsedInitial.hostname,
  pathname: parsedInitial.pathname,
  search: parsedInitial.search,
  hash: parsedInitial.hash,
  toString() {
    return this.href;
  },
};

function updateLocation(nextUrl) {
  const parsed = new URL(String(nextUrl), locationObj.href);
  locationObj.href = parsed.href;
  locationObj.origin = parsed.origin;
  locationObj.protocol = parsed.protocol;
  locationObj.host = parsed.host;
  locationObj.hostname = parsed.hostname;
  locationObj.pathname = parsed.pathname;
  locationObj.search = parsed.search;
  locationObj.hash = parsed.hash;
  documentObj.URL = parsed.href;
}

function queryFirstSafe(sel) {
  if (domFaultMode === "query_throw") {
    throw new TypeError("Injected corrupt DOM querySelector fault");
  }
  return matchSelector(allNodes, sel)[0] || null;
}

function queryAllSafe(sel) {
  if (domFaultMode === "query_throw") {
    throw new TypeError("Injected corrupt DOM querySelectorAll fault");
  }
  return matchSelector(allNodes, sel);
}

const classSet = new Set();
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
    toggle: (c) => (classSet.has(c) ? (classSet.delete(c), false) : (classSet.add(c), true)),
  },
  querySelector: queryFirstSafe,
  querySelectorAll: queryAllSafe,
};

let bodyTextBacking = "";
let bodyHtmlBacking = "";
const bodyElement = {
  nodeType: 1,
  tagName: "BODY",
  isConnected: true,
  parentElement: documentElement,
  parentNode: documentElement,
  get innerHTML() {
    if (domFaultMode === "capture_throw") {
      throw new TypeError("Injected corrupt DOM body.innerHTML fault");
    }
    return bodyHtmlBacking;
  },
  set innerHTML(v) {
    bodyHtmlBacking = String(v || "");
  },
  get innerText() {
    if (domFaultMode === "capture_throw") {
      throw new TypeError("Injected corrupt DOM body.innerText fault");
    }
    return bodyTextBacking;
  },
  set innerText(v) {
    bodyTextBacking = String(v || "");
  },
  get textContent() {
    if (domFaultMode === "capture_throw") {
      throw new TypeError("Injected corrupt DOM body.textContent fault");
    }
    return bodyTextBacking;
  },
  set textContent(v) {
    bodyTextBacking = String(v || "");
  },
  closest(sel) {
    return matchSingleSelector(this, sel) ? this : null;
  },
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
  if (!store.has(type)) return;
  store.get(type).delete(fn);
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
      uncaughtErrors.push({
        phase: `event:${type}`,
        atMs: nowMs - startMs,
        message: String(err && err.message ? err.message : err),
      });
    }
  }
}

let visibilityStateBacking = config.initialVisibilityState || "visible";
let bodyAttached = !config.initialBodyNull;

const documentObj = {
  title: "",
  URL: parsedInitial.href,
  readyState: config.initialReadyState || "complete",
  get visibilityState() {
    return visibilityStateBacking;
  },
  get hidden() {
    return visibilityStateBacking === "hidden";
  },
  documentElement,
  get body() {
    return bodyAttached ? bodyElement : null;
  },
  head: { appendChild: () => {} },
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
  const bodyText = stripTags(bodyHtml);
  allNodes = extractElements(bodyHtml);
  documentElement.innerText = bodyText;
  documentElement.textContent = bodyText;
  documentElement.outerHTML = currentHtml;
  bodyHtmlBacking = bodyHtml;
  bodyTextBacking = bodyText;
  documentObj.title = explicitTitle !== undefined ? explicitTitle : extractTitle(currentHtml);
}

applyHtml(currentHtml, config.pageTitle);

class History {
  constructor() {
    this.state = null;
    this.length = 1;
  }
  pushState(state, title, url) {
    this.state = state;
    this.length += 1;
    if (url !== undefined && url !== null) updateLocation(url);
  }
  replaceState(state, title, url) {
    this.state = state;
    if (url !== undefined && url !== null) updateLocation(url);
  }
}
const historyObj = new History();

// Deterministic virtual clock
const startMs = typeof config.startMs === "number" ? config.startMs : 1796700000000;
let nowMs = startMs;
let nextTimerId = 1;
const activeTimers = new Map();
const timeoutDelays = [];
const intervalDelays = [];
const uncaughtErrors = [];
const timerWallLatenciesMs = [];

function virtualSetTimeout(fn, delay, ...args) {
  const id = nextTimerId++;
  const normalizedDelay = Math.max(0, Number(delay) || 0);
  timeoutDelays.push({ id, delay: normalizedDelay, scheduledAt: nowMs - startMs });
  activeTimers.set(id, { id, fn, args, runAt: nowMs + normalizedDelay, interval: null });
  return id;
}

function virtualClearTimeout(id) {
  activeTimers.delete(id);
}

function virtualSetInterval(fn, delay, ...args) {
  const id = nextTimerId++;
  const normalizedDelay = Math.max(1, Number(delay) || 1);
  intervalDelays.push({ id, delay: normalizedDelay, scheduledAt: nowMs - startMs });
  activeTimers.set(id, { id, fn, args, runAt: nowMs + normalizedDelay, interval: normalizedDelay });
  return id;
}

function virtualClearInterval(id) {
  activeTimers.delete(id);
}

const OriginalDate = Date;
class VirtualDate extends OriginalDate {
  constructor(...args) {
    if (args.length === 0) super(nowMs);
    else super(...args);
  }
  static now() {
    return nowMs;
  }
}

async function flushMicrotasks() {
  for (let i = 0; i < 24; i += 1) {
    await Promise.resolve();
  }
}

async function advanceClock(ms) {
  await flushMicrotasks();
  const target = nowMs + Math.max(0, Number(ms) || 0);
  let guard = 0;
  while (guard < 8000) {
    guard += 1;
    let earliest = null;
    for (const timer of activeTimers.values()) {
      if (timer.runAt <= target) {
        if (
          !earliest ||
          timer.runAt < earliest.runAt ||
          (timer.runAt === earliest.runAt && timer.id < earliest.id)
        ) {
          earliest = timer;
        }
      }
    }
    if (!earliest) {
      nowMs = target;
      await flushMicrotasks();
      break;
    }
    nowMs = earliest.runAt;
    if (earliest.interval !== null) {
      earliest.runAt = nowMs + earliest.interval;
    } else {
      activeTimers.delete(earliest.id);
    }
    if (typeof earliest.fn === "function") {
      const t0 = process.hrtime.bigint();
      try {
        earliest.fn(...earliest.args);
      } catch (err) {
        uncaughtErrors.push({
          phase: "timer",
          atMs: nowMs - startMs,
          message: String(err && err.message ? err.message : err),
        });
      }
      timerWallLatenciesMs.push(hrMsSince(t0));
    }
    await flushMicrotasks();
  }
}

// Network mock (fetch + XHR)
const responseQueues = new Map();
const lastResponseByUrl = new Map();
const transportStats = { fetchCalls: 0, xhrCalls: 0 };
const deferredTextResolvers = [];

function enqueueResponse(spec) {
  const abs = new URL(spec.url, locationObj.href).href;
  if (!responseQueues.has(abs)) responseQueues.set(abs, []);
  responseQueues.get(abs).push(spec);
  lastResponseByUrl.set(abs, spec);
}

function dequeueResponse(absUrl) {
  const q = responseQueues.get(absUrl);
  if (q && q.length > 0) return q.shift();
  return lastResponseByUrl.get(absUrl) || null;
}

function hostFetch(input, init) {
  transportStats.fetchCalls += 1;
  const rawUrl = typeof input === "string" ? input : input && input.url ? input.url : String(input);
  const absUrl = new URL(rawUrl, locationObj.href).href;
  const spec = dequeueResponse(absUrl);
  if (!spec) {
    const notFound = new Response("Not Found", {
      status: 404,
      headers: { "content-type": "text/plain" },
    });
    Object.defineProperty(notFound, "url", { value: absUrl });
    return Promise.resolve(notFound);
  }
  const contentType = spec.contentType || "application/json";
  const bodyTextOut =
    typeof spec.responseBody === "string"
      ? spec.responseBody
      : JSON.stringify(spec.responseBody !== undefined ? spec.responseBody : {});
  if (spec.deferBody) {
    const makeDeferredResp = () => ({
      url: absUrl,
      status: spec.status || 200,
      headers: {
        get(name) {
          return String(name).toLowerCase() === "content-type" ? contentType : null;
        },
      },
      clone() {
        return makeDeferredResp();
      },
      text() {
        return new Promise((resolve) => {
          deferredTextResolvers.push(() => resolve(bodyTextOut));
        });
      },
    });
    return Promise.resolve(makeDeferredResp());
  }
  const resp = new Response(bodyTextOut, {
    status: spec.status || 200,
    headers: { "content-type": contentType },
  });
  Object.defineProperty(resp, "url", { value: absUrl });
  return Promise.resolve(resp);
}

class HostXMLHttpRequest {
  constructor() {
    this.UNSENT = 0;
    this.OPENED = 1;
    this.HEADERS_RECEIVED = 2;
    this.LOADING = 3;
    this.DONE = 4;
    this.readyState = 0;
    this.status = 0;
    this.responseText = "";
    this.response = "";
    this.responseType = "";
    this.responseURL = "";
    this._method = "GET";
    this._headers = {};
    this._listeners = {};
    this._requestBody = null;
    this.onreadystatechange = null;
    this.onload = null;
    this.onloadend = null;
  }
  open(method, url) {
    this._method = method || "GET";
    this.responseURL = new URL(url, locationObj.href).href;
    this.readyState = 1;
  }
  setRequestHeader(k, v) {
    this._headers[String(k).toLowerCase()] = v;
  }
  getResponseHeader(name) {
    const key = String(name).toLowerCase();
    return this._respHeaders ? this._respHeaders[key] || null : null;
  }
  getAllResponseHeaders() {
    if (!this._respHeaders) return "";
    return Object.entries(this._respHeaders)
      .map(([k, v]) => `${k}: ${v}`)
      .join("\r\n");
  }
  addEventListener(type, fn) {
    if (!this._listeners[type]) this._listeners[type] = [];
    this._listeners[type].push(fn);
  }
  removeEventListener(type, fn) {
    if (!this._listeners[type]) return;
    this._listeners[type] = this._listeners[type].filter((f) => f !== fn);
  }
  _emit(type) {
    const evt = { type, target: this, currentTarget: this };
    if (type === "readystatechange" && typeof this.onreadystatechange === "function") {
      this.onreadystatechange(evt);
    }
    if (type === "load" && typeof this.onload === "function") {
      this.onload(evt);
    }
    if (type === "loadend" && typeof this.onloadend === "function") {
      this.onloadend(evt);
    }
    for (const fn of this._listeners[type] || []) {
      fn.call(this, evt);
    }
  }
  send(body) {
    transportStats.xhrCalls += 1;
    this._requestBody = body !== undefined ? body : null;
    const spec = dequeueResponse(this.responseURL);
    const contentType = (spec && spec.contentType) || "application/json";
    const rawBody = spec
      ? typeof spec.responseBody === "string"
        ? spec.responseBody
        : JSON.stringify(spec.responseBody !== undefined ? spec.responseBody : {})
      : "Not Found";
    this._respHeaders = { "content-type": contentType };
    this.status = spec ? spec.status || 200 : 404;
    this.responseText = rawBody;
    this.response =
      this.responseType === "json" && contentType.includes("json")
        ? JSON.parse(rawBody)
        : rawBody;
    this.readyState = 4;
    this._emit("readystatechange");
    this._emit("load");
    this._emit("loadend");
  }
}

// Simulated WebKit message handlers
const autoCaptureMessages = [];
const autoCaptureCaptures = [];
const autoCaptureFailures = [];
const mediaDiscoveredMessages = [];
const rawAutoCaptureMessages = [];

const webkitObj = {
  messageHandlers: {
    ieltsWorkbenchAutoCapture: {
      postMessage(msg) {
        const rawStr = typeof msg === "string" ? msg : JSON.stringify(msg);
        rawAutoCaptureMessages.push({
          atMs: nowMs - startMs,
          raw: typeof msg === "string" ? msg : null,
          byteLength: Buffer.byteLength(rawStr, "utf8"),
        });
        let decoded = msg;
        if (typeof msg === "string") {
          try {
            decoded = JSON.parse(msg);
          } catch (_) {
            decoded = msg;
          }
        } else if (msg && typeof msg === "object") {
          decoded = JSON.parse(JSON.stringify(msg));
        }
        const record = {
          atMs: nowMs - startMs,
          routeUrl: locationObj.href,
          byteLength: Buffer.byteLength(rawStr, "utf8"),
          message: decoded,
        };
        autoCaptureMessages.push(record);
        if (decoded && typeof decoded === "object" && decoded.event === "autoCaptureFailed") {
          autoCaptureFailures.push(record);
        } else {
          autoCaptureCaptures.push(record);
        }
      },
    },
    ...(config.enableMediaHandler !== false
      ? {
          ieltsWorkbenchMediaDiscovered: {
            postMessage(msg) {
              let decoded = msg;
              if (typeof msg === "string") {
                try {
                  decoded = JSON.parse(msg);
                } catch (_) {}
              } else if (msg && typeof msg === "object") {
                decoded = JSON.parse(JSON.stringify(msg));
              }
              mediaDiscoveredMessages.push({ atMs: nowMs - startMs, message: decoded });
            },
          },
        }
      : {}),
  },
};

const mockObservers = [];
if (config.enableMutationObserver !== false) {
  class MockMutationObserver {
    constructor(cb) {
      this._cb = cb;
      this._connected = false;
      this._targets = [];
      mockObservers.push(this);
    }
    observe(target, options) {
      this._connected = true;
      this._targets.push({ target, options: options || {} });
    }
    disconnect() {
      this._connected = false;
      this._targets = [];
    }
  }
  globalThis.MutationObserver = MockMutationObserver;
}

const storageBacking = new Map();
const localStorageObj = {
  getItem: (k) => (storageBacking.has(String(k)) ? storageBacking.get(String(k)) : null),
  setItem: (k, v) => storageBacking.set(String(k), String(v)),
  removeItem: (k) => storageBacking.delete(String(k)),
  clear: () => storageBacking.clear(),
};

const resourceEntries = Array.isArray(config.resourceEntries) ? config.resourceEntries.slice() : [];

globalThis.window = globalThis;
globalThis.self = globalThis;
globalThis.location = locationObj;
globalThis.document = documentObj;
if (config.nextData !== undefined) {
  globalThis.__NEXT_DATA__ = config.nextData;
}
globalThis.localStorage = localStorageObj;
globalThis.History = History;
globalThis.history = historyObj;
globalThis.fetch = hostFetch;
globalThis.XMLHttpRequest = HostXMLHttpRequest;
globalThis.HTMLMediaElement = MockHTMLMediaElement;
globalThis.Audio = MockAudio;
globalThis.webkit = webkitObj;
globalThis.Date = VirtualDate;
globalThis.setTimeout = virtualSetTimeout;
globalThis.clearTimeout = virtualClearTimeout;
globalThis.setInterval = virtualSetInterval;
globalThis.clearInterval = virtualClearInterval;
globalThis.performance = {
  now: () => nowMs - startMs,
  getEntriesByType: (t) => (t === "resource" ? resourceEntries : []),
};
globalThis.addEventListener = (type, fn, opts) => addListener(windowListeners, type, fn, opts);
globalThis.removeEventListener = (type, fn) => removeListener(windowListeners, type, fn);
globalThis.dispatchEvent = (evt) => emitEvent(windowListeners, globalThis, evt.type, evt);

const loadStartNs = process.hrtime.bigint();
const bridgeSource = fs.readFileSync(bridgePath, "utf8");
vm.runInThisContext(bridgeSource, { filename: bridgePath });
const bridgeInitWallMs = hrMsSince(loadStartNs);

async function runTimeline() {
  const checkpoints = {};
  const captures = {};
  const hostSyncEvents = [];
  const captureWallMsList = [];
  const actions = config.actions || [];

  await flushMicrotasks();

  for (const action of actions) {
    if (action.type === "advance") {
      await advanceClock(action.ms || 0);
    } else if (action.type === "setClock") {
      nowMs = Number(action.ms);
    } else if (action.type === "fetch") {
      enqueueResponse(action);
      if (action.useRequestObject) {
        const absUrl = new URL(action.url, locationObj.href).href;
        const reqInit = {
          method: action.method || "GET",
          headers: action.headers || { "content-type": "application/json" },
        };
        if (action.requestBody !== undefined) {
          reqInit.body =
            typeof action.requestBody === "string"
              ? action.requestBody
              : JSON.stringify(action.requestBody);
        }
        const req = new Request(absUrl, reqInit);
        const resp = await window.fetch(req);
        if (!action.deferBody) await resp.text();
      } else {
        const init = {
          method: action.method || "GET",
          headers: action.headers || { "content-type": "application/json" },
        };
        if (action.requestBody !== undefined) {
          init.body =
            typeof action.requestBody === "string"
              ? action.requestBody
              : JSON.stringify(action.requestBody);
        }
        const resp = await window.fetch(action.url, init);
        if (!action.deferBody) await resp.text();
      }
      await flushMicrotasks();
    } else if (action.type === "resolveDeferredFetches") {
      while (deferredTextResolvers.length > 0) {
        const resolveFn = deferredTextResolvers.shift();
        resolveFn();
      }
      await flushMicrotasks();
    } else if (action.type === "xhr") {
      enqueueResponse(action);
      const xhr = new window.XMLHttpRequest();
      xhr.open(action.method || "GET", action.url, true);
      if (action.headers) {
        for (const [k, v] of Object.entries(action.headers)) {
          xhr.setRequestHeader(k, v);
        }
      }
      const payload =
        action.requestBody === undefined
          ? undefined
          : typeof action.requestBody === "string"
            ? action.requestBody
            : JSON.stringify(action.requestBody);
      xhr.send(payload);
      await flushMicrotasks();
    } else if (action.type === "pushState") {
      if (action.html !== undefined) applyHtml(action.html, action.pageTitle);
      if (action.nextData !== undefined) globalThis.__NEXT_DATA__ = action.nextData;
      window.history.pushState(action.state || {}, "", action.url);
      await flushMicrotasks();
    } else if (action.type === "replaceState") {
      if (action.html !== undefined) applyHtml(action.html, action.pageTitle);
      if (action.nextData !== undefined) globalThis.__NEXT_DATA__ = action.nextData;
      window.history.replaceState(action.state || {}, "", action.url);
      await flushMicrotasks();
    } else if (action.type === "popstate") {
      if (action.url) updateLocation(action.url);
      if (action.html !== undefined) applyHtml(action.html, action.pageTitle);
      if (action.nextData !== undefined) globalThis.__NEXT_DATA__ = action.nextData;
      window.dispatchEvent({ type: "popstate", state: action.state || null });
      await flushMicrotasks();
    } else if (action.type === "hostKvoNavigate") {
      // Simulates SPA navigation that bypassed history.pushState/replaceState,
      // followed by KoolearnWebView.swift KVO calling window.__ieltsWorkbenchBridge.syncRouteFromHost(href).
      if (action.html !== undefined) applyHtml(action.html, action.pageTitle);
      if (action.nextData !== undefined) globalThis.__NEXT_DATA__ = action.nextData;
      updateLocation(action.url);
      const bridge = window.__ieltsWorkbenchBridge;
      const available = Boolean(bridge && typeof bridge.syncRouteFromHost === "function");
      let returnValue = null;
      let syncError = null;
      if (available) {
        try {
          returnValue = bridge.syncRouteFromHost(action.syncHref || locationObj.href);
        } catch (err) {
          syncError = String(err && err.message ? err.message : err);
          uncaughtErrors.push({
            phase: "syncRouteFromHost",
            atMs: nowMs - startMs,
            message: syncError,
          });
        }
      }
      hostSyncEvents.push({
        atMs: nowMs - startMs,
        url: locationObj.href,
        available,
        returnValue,
        error: syncError,
      });
      await flushMicrotasks();
    } else if (action.type === "syncRouteFromHost") {
      const bridge = window.__ieltsWorkbenchBridge;
      const available = Boolean(bridge && typeof bridge.syncRouteFromHost === "function");
      let returnValue = null;
      if (available) {
        returnValue = bridge.syncRouteFromHost(action.href || locationObj.href);
      }
      hostSyncEvents.push({
        atMs: nowMs - startMs,
        url: action.href || locationObj.href,
        available,
        returnValue,
        error: null,
      });
      await flushMicrotasks();
    } else if (action.type === "domContentLoaded") {
      if (action.attachBody) bodyAttached = true;
      documentObj.readyState = action.readyState || "interactive";
      documentObj.dispatchEvent({ type: "DOMContentLoaded" });
      await flushMicrotasks();
    } else if (action.type === "windowLoad") {
      if (action.attachBody) bodyAttached = true;
      documentObj.readyState = "complete";
      window.dispatchEvent({ type: "load" });
      await flushMicrotasks();
    } else if (action.type === "setHtml") {
      applyHtml(action.html || "", action.pageTitle);
      if (action.nextData !== undefined) globalThis.__NEXT_DATA__ = action.nextData;
      await flushMicrotasks();
    } else if (action.type === "setNextData") {
      globalThis.__NEXT_DATA__ = action.nextData;
      await flushMicrotasks();
    } else if (action.type === "emitMutation") {
      const added = allNodes.map((n) => {
        if (n && n.nodeType === undefined) n.nodeType = 1;
        return n;
      });
      for (const obs of mockObservers) {
        if (obs._connected && typeof obs._cb === "function") {
          obs._cb(
            [{ type: "childList", target: bodyElement, addedNodes: added, removedNodes: [] }],
            obs
          );
        }
      }
      await flushMicrotasks();
    } else if (action.type === "setVisibility") {
      visibilityStateBacking = action.state || "visible";
      documentObj.dispatchEvent({ type: "visibilitychange" });
      await flushMicrotasks();
    } else if (action.type === "pagehide") {
      window.dispatchEvent({ type: "pagehide" });
      await flushMicrotasks();
    } else if (action.type === "pruneMemoryCaches") {
      if (
        window.__ieltsWorkbenchBridge &&
        typeof window.__ieltsWorkbenchBridge.pruneMemoryCaches === "function"
      ) {
        window.__ieltsWorkbenchBridge.pruneMemoryCaches();
      }
      await flushMicrotasks();
    } else if (action.type === "notifyAutoCaptureResult") {
      window.__ieltsWorkbenchBridge.notifyAutoCaptureResult(action.fingerprint, action.status);
      await flushMicrotasks();
    } else if (action.type === "resetFingerprint") {
      window.__ieltsWorkbenchBridge.resetFingerprint(action.fingerprint);
      await flushMicrotasks();
    } else if (action.type === "retryAutoCapture") {
      window.__ieltsWorkbenchBridge.retryAutoCapture();
      await flushMicrotasks();
    } else if (action.type === "manualCapture") {
      const t0 = process.hrtime.bigint();
      captures[action.name || "manual"] = window.__ieltsWorkbenchBridge.capture();
      captureWallMsList.push(hrMsSince(t0));
    } else if (action.type === "corruptDom") {
      domFaultMode = action.mode || "capture_throw";
      if (domFaultMode === "hostile_node") {
        const hostile = {
          nodeType: 1,
          tagName: "H1",
          isConnected: true,
          id: "hostile-node",
          parentElement: bodyElement,
          parentNode: bodyElement,
          get className() {
            throw new TypeError("Injected hostile DOM node.className fault");
          },
          get innerText() {
            throw new TypeError("Injected hostile DOM node.innerText fault");
          },
          get textContent() {
            throw new TypeError("Injected hostile DOM node.textContent fault");
          },
          getAttribute() {
            throw new TypeError("Injected hostile DOM node.getAttribute fault");
          },
          querySelector() {
            throw new TypeError("Injected hostile DOM node.querySelector fault");
          },
          querySelectorAll() {
            throw new TypeError("Injected hostile DOM node.querySelectorAll fault");
          },
        };
        allNodes.push(hostile);
      } else if (domFaultMode === "hostile_document") {
        Object.defineProperty(documentObj, "title", {
          configurable: true,
          get() {
            throw new TypeError("Injected hostile document.title fault");
          },
        });
      }
    } else if (action.type === "restoreDom") {
      domFaultMode = null;
      allNodes = allNodes.filter((n) => n.id !== "hostile-node");
      Object.defineProperty(documentObj, "title", {
        configurable: true,
        writable: true,
        value: extractTitle(currentHtml),
      });
    } else if (action.type === "detachBody") {
      bodyAttached = false;
    } else if (action.type === "attachBody") {
      bodyAttached = true;
    } else if (action.type === "newAudio") {
      const a = new window.Audio(action.url);
      if (action.play && typeof a.play === "function") {
        await a.play();
      }
    } else if (action.type === "playAudioSelector") {
      const node = documentObj.querySelector(action.selector);
      if (node && typeof node.play === "function") {
        await node.play();
      }
    } else if (action.type === "checkpoint") {
      const bridge = window.__ieltsWorkbenchBridge;
      checkpoints[action.name] = {
        atMs: nowMs - startMs,
        url: locationObj.href,
        messageCount: autoCaptureMessages.length,
        captureCount: autoCaptureCaptures.length,
        failureCount: autoCaptureFailures.length,
        mediaCount: mediaDiscoveredMessages.length,
        activeTimers: activeTimers.size,
        intervalCount: intervalDelays.length,
        uncaughtErrorCount: uncaughtErrors.length,
        domObserverStats: window.__ieltsWorkbenchDomObserver
          ? window.__ieltsWorkbenchDomObserver.getStats()
          : null,
        cacheStats:
          bridge && typeof bridge.getCacheStats === "function" ? bridge.getCacheStats() : null,
      };
    }
  }

  const bridge = window.__ieltsWorkbenchBridge;
  let finalCaptureWallMs = 0;
  let finalDiagnostics = null;
  if (bridge && typeof bridge.capture === "function" && domFaultMode === null) {
    try {
      const t0 = process.hrtime.bigint();
      const snap = bridge.capture();
      finalCaptureWallMs = hrMsSince(t0);
      finalDiagnostics =
        snap && snap.bridge_telemetry && snap.bridge_telemetry.diagnostics
          ? snap.bridge_telemetry.diagnostics
          : null;
    } catch (_) {}
  }

  process.stdout.write(
    JSON.stringify({
      bridgeInitWallMs,
      finalCaptureWallMs,
      captureWallMsList,
      timerWallLatenciesMs,
      autoCaptureMessages,
      autoCaptureCaptures,
      autoCaptureFailures,
      rawAutoCaptureMessages,
      mediaDiscoveredMessages,
      hostSyncEvents,
      checkpoints,
      captures,
      timeoutDelays,
      intervalDelays,
      activeTimers: activeTimers.size,
      transportStats,
      audioCtorCalls,
      uncaughtErrors,
      finalDiagnostics,
      finalUrl: locationObj.href,
      hasSyncRouteFromHost: Boolean(bridge && typeof bridge.syncRouteFromHost === "function"),
    })
  );
}

runTimeline().catch((err) => {
  process.stderr.write(String(err && err.stack ? err.stack : err));
  process.exit(1);
});
