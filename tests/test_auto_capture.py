from __future__ import annotations

import json
import shutil
import subprocess
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
BRIDGE_JS = REPO_ROOT / "app" / "Sources" / "Web" / "KoolearnCaptureBridge.js"
FIXTURES_DIR = Path(__file__).resolve().parent / "fixtures"

TIMELINE_BROWSER_HARNESS = r"""
const fs = require("fs");
const vm = require("vm");

const config = JSON.parse(fs.readFileSync(0, "utf8"));
const bridgePath = config.bridgePath;

function stripTags(str) {
  return String(str || "").replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim();
}

function extractTitle(markup) {
  const m = String(markup || "").match(/<title[^>]*>([\s\S]*?)<\/title>/i);
  return m ? stripTags(m[1]) : "";
}

function matchSimpleToken(node, sel) {
  const s = sel.trim();
  if (!s || !node) return false;
  const attrContains = s.match(/^([a-z0-9]*)?\[([a-zA-Z0-9_-]+)\*=["']([^"']*)["']\]$/i);
  if (attrContains) {
    const tagPart = attrContains[1];
    const attrName = attrContains[2].toLowerCase();
    const needle = attrContains[3];
    if (tagPart && node.tagName !== tagPart.toUpperCase()) return false;
    const val =
      attrName === "class"
        ? node.className || ""
        : String(typeof node.getAttribute === "function" ? node.getAttribute(attrName) || "" : "");
    return val.includes(needle);
  }
  const attrExact = s.match(/^([a-z0-9]*)?\[([a-zA-Z0-9_-]+)=["']([^"']*)["']\]$/i);
  if (attrExact) {
    const tagPart = attrExact[1];
    const attrName = attrExact[2].toLowerCase();
    const expected = attrExact[3];
    if (tagPart && node.tagName !== tagPart.toUpperCase()) return false;
    const val =
      attrName === "class"
        ? node.className || ""
        : String(typeof node.getAttribute === "function" ? node.getAttribute(attrName) || "" : "");
    return val === expected;
  }
  const attrPresence = s.match(/^([a-z0-9]*)?\[([a-zA-Z0-9_-]+)\]$/i);
  if (attrPresence) {
    const tagPart = attrPresence[1];
    const attrName = attrPresence[2].toLowerCase();
    if (tagPart && node.tagName !== tagPart.toUpperCase()) return false;
    return typeof node.getAttribute === "function" && node.getAttribute(attrName) !== null;
  }
  if (s.startsWith(".")) {
    const cls = s.slice(1);
    return (node.className || "").split(/\s+/).includes(cls);
  }
  if (s.startsWith("#")) {
    return node.id === s.slice(1);
  }
  if (s.includes(".")) {
    const [tag, cls] = s.split(".");
    return node.tagName === tag.toUpperCase() && (node.className || "").split(/\s+/).includes(cls);
  }
  return node.tagName === s.toUpperCase();
}

function matchSingleSelector(node, sel) {
  const tokens = String(sel || "").trim().split(/\s+/).filter(Boolean);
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
  const parts = String(selectorList).split(",").map((p) => p.trim()).filter(Boolean);
  return nodes.filter((node) => parts.some((part) => matchSingleSelector(node, part)));
}

function extractElements(markup) {
  const src = String(markup || "");
  const tokenRegex = /<(\/?)(h1|h2|h3|div|section|article|span|p|li|header|main|textarea)\b([^>]*)>/gi;
  const nodes = [];
  const stack = [];
  let match;
  while ((match = tokenRegex.exec(src)) !== null) {
    const isClosing = match[1] === "/";
    const tagName = match[2].toUpperCase();
    if (!isClosing) {
      const attrsRaw = match[3] || "";
      const attrs = {};
      const attrRegex = /([a-zA-Z0-9_-]+)\s*=\s*["']([^"']*)["']/g;
      let am;
      while ((am = attrRegex.exec(attrsRaw)) !== null) {
        attrs[am[1].toLowerCase()] = am[2];
      }
      const dataset = {};
      for (const [k, v] of Object.entries(attrs)) {
        if (k.startsWith("data-")) {
          const camel = k.slice(5).replace(/-([a-z])/g, (_, ch) => ch.toUpperCase());
          dataset[camel] = v;
        }
      }
      const parent = stack.length > 0 ? stack[stack.length - 1].node : null;
      const node = {
        nodeType: 1,
        tagName,
        className: attrs["class"] || "",
        id: attrs["id"] || "",
        parentElement: parent,
        parentNode: parent,
        innerHTML: "",
        innerText: "",
        textContent: "",
        value: "",
        dataset,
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
      };
      nodes.push(node);
      stack.push({ tagName, node, innerStart: match.index + match[0].length });
    } else {
      for (let i = stack.length - 1; i >= 0; i -= 1) {
        if (stack[i].tagName === tagName) {
          const frame = stack.splice(i, 1)[0];
          const innerHtml = src.slice(frame.innerStart, match.index);
          const text = stripTags(innerHtml);
          frame.node.innerHTML = innerHtml;
          frame.node.innerText = text;
          frame.node.textContent = text;
          frame.node.value = tagName === "TEXTAREA" ? innerHtml : "";
          break;
        }
      }
    }
  }
  return nodes;
}

let currentHtml = config.html || "<html><head><title></title></head><body></body></html>";
let bodyHtml = "";
let bodyText = "";
let allNodes = [];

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

const classSet = new Set();
const documentElement = {
  nodeType: 1,
  tagName: "HTML",
  innerText: "",
  textContent: "",
  outerHTML: "",
  classList: {
    add: (c) => classSet.add(c),
    remove: (c) => classSet.delete(c),
    contains: (c) => classSet.has(c),
    toggle: (c) => (classSet.has(c) ? (classSet.delete(c), false) : (classSet.add(c), true)),
  },
  querySelector: (sel) => matchSelector(allNodes, sel)[0] || null,
  querySelectorAll: (sel) => matchSelector(allNodes, sel),
};

const bodyElement = {
  nodeType: 1,
  tagName: "BODY",
  innerHTML: "",
  innerText: "",
  textContent: "",
  parentElement: documentElement,
  parentNode: documentElement,
  closest(sel) {
    return matchSingleSelector(this, sel) ? this : null;
  },
  querySelector: (sel) => matchSelector(allNodes, sel)[0] || null,
  querySelectorAll: (sel) => matchSelector(allNodes, sel),
};

const windowListeners = new Map();
const documentListeners = new Map();

function addListener(store, type, fn) {
  if (typeof fn !== "function") return;
  if (!store.has(type)) store.set(type, new Set());
  store.get(type).add(fn);
}

function removeListener(store, type, fn) {
  if (!store.has(type)) return;
  store.get(type).delete(fn);
}

function emitEvent(store, target, type, extra) {
  const evt = Object.assign({ type, target, currentTarget: target }, extra || {});
  const listeners = store.get(type);
  if (!listeners) return;
  for (const fn of Array.from(listeners)) {
    fn.call(target, evt);
  }
}

const documentObj = {
  title: "",
  URL: parsedInitial.href,
  readyState: "complete",
  documentElement,
  body: bodyElement,
  querySelector: (sel) => matchSelector(allNodes, sel)[0] || null,
  querySelectorAll: (sel) => matchSelector(allNodes, sel),
  getElementById: (id) => allNodes.find((n) => n.id === id) || null,
  addEventListener: (type, fn) => addListener(documentListeners, type, fn),
  removeEventListener: (type, fn) => removeListener(documentListeners, type, fn),
  dispatchEvent: (evt) => emitEvent(documentListeners, documentObj, evt.type, evt),
};

function applyHtml(markup, explicitTitle) {
  currentHtml = String(markup || "");
  const bodyMatch = currentHtml.match(/<body[^>]*>([\s\S]*?)<\/body>/i);
  bodyHtml = bodyMatch ? bodyMatch[1] : currentHtml;
  bodyText = stripTags(bodyHtml);
  allNodes = extractElements(bodyHtml);
  documentElement.innerText = bodyText;
  documentElement.textContent = bodyText;
  documentElement.outerHTML = currentHtml;
  bodyElement.innerHTML = bodyHtml;
  bodyElement.innerText = bodyText;
  bodyElement.textContent = bodyText;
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
    if (url !== undefined && url !== null) {
      updateLocation(url);
    }
  }
  replaceState(state, title, url) {
    this.state = state;
    if (url !== undefined && url !== null) {
      updateLocation(url);
    }
  }
}

const historyObj = new History();

// Controllable virtual clock for deterministic debounce & backoff testing
const startMs = 1700000000000;
let nowMs = startMs;
let nextTimerId = 1;
const activeTimers = new Map();
const timeoutDelays = [];
const intervalDelays = [];

function virtualSetTimeout(fn, delay, ...args) {
  const id = nextTimerId++;
  const normalizedDelay = Math.max(0, Number(delay) || 0);
  timeoutDelays.push({ id, delay: normalizedDelay, scheduledAt: nowMs - startMs });
  activeTimers.set(id, {
    id,
    fn,
    args,
    runAt: nowMs + normalizedDelay,
    interval: null,
  });
  return id;
}

function virtualClearTimeout(id) {
  activeTimers.delete(id);
}

function virtualSetInterval(fn, delay, ...args) {
  const id = nextTimerId++;
  const normalizedDelay = Math.max(1, Number(delay) || 1);
  intervalDelays.push({ id, delay: normalizedDelay, scheduledAt: nowMs - startMs });
  activeTimers.set(id, {
    id,
    fn,
    args,
    runAt: nowMs + normalizedDelay,
    interval: normalizedDelay,
  });
  return id;
}

function virtualClearInterval(id) {
  activeTimers.delete(id);
}

const OriginalDate = Date;
class VirtualDate extends OriginalDate {
  constructor(...args) {
    if (args.length === 0) {
      super(nowMs);
    } else {
      super(...args);
    }
  }
  static now() {
    return nowMs;
  }
}

async function flushMicrotasks() {
  for (let i = 0; i < 16; i += 1) {
    await Promise.resolve();
  }
}

async function advanceClock(ms) {
  await flushMicrotasks();
  const target = nowMs + Math.max(0, Number(ms) || 0);
  let guard = 0;
  while (guard < 5000) {
    guard += 1;
    let earliest = null;
    for (const timer of activeTimers.values()) {
      if (timer.runAt <= target) {
        if (!earliest || timer.runAt < earliest.runAt || (timer.runAt === earliest.runAt && timer.id < earliest.id)) {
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
      earliest.fn(...earliest.args);
    }
    await flushMicrotasks();
  }
}

// Scripted network transport with request body propagation
const responseQueues = new Map();
const lastResponseByUrl = new Map();
const transportStats = { fetchCalls: 0, xhrCalls: 0 };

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

const deferredTextResolvers = [];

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

// Simulated WebKit auto-capture & live selection receivers
const autoCaptureMessages = [];
const selectionEvents = [];
const webkitObj = {
  messageHandlers: {
    ieltsWorkbenchAutoCapture: {
      postMessage(msg) {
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
        autoCaptureMessages.push({
          atMs: nowMs - startMs,
          message: decoded,
        });
      },
    },
    ...(config.enableSelectionHandlers
      ? {
          ieltsWorkbenchSelection: {
            postMessage(msg) {
              selectionEvents.push({
                handler: "selection",
                atMs: nowMs - startMs,
                message: msg === null ? null : JSON.parse(JSON.stringify(msg)),
              });
            },
          },
          ieltsWorkbenchQuickSaveSelection: {
            postMessage(msg) {
              selectionEvents.push({
                handler: "quickSave",
                atMs: nowMs - startMs,
                message: msg === null ? null : JSON.parse(JSON.stringify(msg)),
              });
            },
          },
        }
      : {}),
  },
};
if (config.pureMode) {
  documentElement.classList.add("ielts-wb-pure");
}

// Controllable DOM selection for extractSelectionFromDOM()
let currentSelection = {
  isCollapsed: true,
  rangeCount: 0,
  anchorNode: null,
  focusNode: null,
  anchorOffset: 0,
  focusOffset: 0,
  toString() {
    return "";
  },
  getRangeAt() {
    return null;
  },
};

function configureSelection(spec) {
  if (!spec || spec.collapsed || !spec.selectedText) {
    currentSelection = {
      isCollapsed: true,
      rangeCount: 0,
      anchorNode: null,
      focusNode: null,
      anchorOffset: 0,
      focusOffset: 0,
      toString() {
        return "";
      },
      getRangeAt() {
        return null;
      },
    };
    return;
  }
  const blockText = String(spec.blockText || spec.selectedText);
  const selectedText = String(spec.selectedText);
  const startOffset = Math.max(0, blockText.indexOf(selectedText));
  const endOffset = startOffset + selectedText.length;
  const r = spec.rect || { x: 140, y: 260, width: 92, height: 18 };
  const rectObj = {
    x: r.x,
    y: r.y,
    left: r.x,
    top: r.y,
    right: r.x + r.width,
    bottom: r.y + r.height,
    width: r.width,
    height: r.height,
  };
  const paragraphEl = {
    nodeType: 1,
    tagName: "P",
    className: "reading-passage-paragraph",
    id: "",
    textContent: blockText,
    innerText: blockText,
    parentElement: bodyElement,
    parentNode: bodyElement,
    closest(selectorList) {
      const parts = String(selectorList || "").split(",").map((s) => s.trim().toLowerCase());
      if (parts.some((p) => p === "p" || p.startsWith("p.") || p === "*" || p === ".reading-passage-paragraph")) {
        return paragraphEl;
      }
      return bodyElement;
    },
  };
  const textNode = {
    nodeType: 3,
    nodeValue: blockText,
    data: blockText,
    textContent: blockText,
    parentElement: paragraphEl,
    parentNode: paragraphEl,
  };
  const rangeObj = {
    commonAncestorContainer: textNode,
    startContainer: textNode,
    endContainer: textNode,
    startOffset,
    endOffset,
    collapsed: false,
    toString() {
      return selectedText;
    },
    getBoundingClientRect() {
      return rectObj;
    },
    getClientRects() {
      return [rectObj];
    },
  };
  currentSelection = {
    isCollapsed: false,
    rangeCount: 1,
    anchorNode: textNode,
    focusNode: textNode,
    anchorOffset: startOffset,
    focusOffset: endOffset,
    toString() {
      return selectedText;
    },
    getRangeAt(index) {
      return index === 0 ? rangeObj : null;
    },
  };
}

const storageBacking = new Map();
const localStorageObj = {
  getItem: (k) => (storageBacking.has(String(k)) ? storageBacking.get(String(k)) : null),
  setItem: (k, v) => storageBacking.set(String(k), String(v)),
  removeItem: (k) => storageBacking.delete(String(k)),
  clear: () => storageBacking.clear(),
};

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
globalThis.webkit = webkitObj;
globalThis.Date = VirtualDate;
globalThis.setTimeout = virtualSetTimeout;
globalThis.clearTimeout = virtualClearTimeout;
globalThis.setInterval = virtualSetInterval;
globalThis.clearInterval = virtualClearInterval;
globalThis.getSelection = () => currentSelection;
documentObj.getSelection = () => currentSelection;
globalThis.addEventListener = (type, fn) => addListener(windowListeners, type, fn);
globalThis.removeEventListener = (type, fn) => removeListener(windowListeners, type, fn);
globalThis.dispatchEvent = (evt) => emitEvent(windowListeners, globalThis, evt.type, evt);

const bridgeSource = fs.readFileSync(bridgePath, "utf8");
vm.runInThisContext(bridgeSource, { filename: bridgePath });

async function runTimeline() {
  const checkpoints = {};
  const captures = {};
  const selectionResults = {};
  const syncResults = {};
  const actions = config.actions || [];

  await flushMicrotasks();

  for (const action of actions) {
    if (action.type === "advance") {
      await advanceClock(action.ms);
    } else if (action.type === "fetch") {
      enqueueResponse(action);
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
      if (!action.deferBody) {
        await resp.text();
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
      if (action.html !== undefined) {
        applyHtml(action.html, action.pageTitle);
      } else if (action.pageTitle !== undefined) {
        documentObj.title = action.pageTitle;
      }
      window.history.pushState(action.state || {}, "", action.url);
      await flushMicrotasks();
    } else if (action.type === "protoPushState") {
      if (action.html !== undefined) {
        applyHtml(action.html, action.pageTitle);
      } else if (action.pageTitle !== undefined) {
        documentObj.title = action.pageTitle;
      }
      History.prototype.pushState.call(window.history, action.state || {}, "", action.url);
      await flushMicrotasks();
    } else if (action.type === "bypassPushState") {
      if (action.html !== undefined) {
        applyHtml(action.html, action.pageTitle);
      } else if (action.pageTitle !== undefined) {
        documentObj.title = action.pageTitle;
      }
      updateLocation(action.url);
      await flushMicrotasks();
    } else if (action.type === "syncRouteFromHost") {
      const bridge = window.__ieltsWorkbenchBridge;
      if (!bridge || typeof bridge.syncRouteFromHost !== "function") {
        throw new Error("window.__ieltsWorkbenchBridge.syncRouteFromHost() is not registered");
      }
      const res =
        action.url !== undefined ? bridge.syncRouteFromHost(action.url) : bridge.syncRouteFromHost();
      if (action.name) {
        syncResults[action.name] = res;
      }
      await flushMicrotasks();
    } else if (action.type === "replaceState") {
      if (action.html !== undefined) {
        applyHtml(action.html, action.pageTitle);
      }
      window.history.replaceState(action.state || {}, "", action.url);
      await flushMicrotasks();
    } else if (action.type === "popstate") {
      updateLocation(action.url);
      if (action.html !== undefined) {
        applyHtml(action.html, action.pageTitle);
      }
      window.dispatchEvent({ type: "popstate", state: action.state || {} });
      await flushMicrotasks();
    } else if (action.type === "setHtml") {
      applyHtml(action.html, action.pageTitle);
    } else if (action.type === "checkpoint") {
      checkpoints[action.name] = {
        atMs: nowMs - startMs,
        messageCount: autoCaptureMessages.length,
        activeTimers: activeTimers.size,
        timeoutCount: timeoutDelays.length,
        intervalCount: intervalDelays.length,
        transportStats: { ...transportStats },
      };
    } else if (action.type === "manualCapture") {
      const bridge = window.__ieltsWorkbenchBridge;
      if (!bridge || typeof bridge.capture !== "function") {
        throw new Error("window.__ieltsWorkbenchBridge.capture() is not registered");
      }
      captures[action.name] = bridge.capture();
    } else if (action.type === "extractSelectionClip") {
      const bridge = window.__ieltsWorkbenchBridge;
      if (!bridge || typeof bridge.extractSelectionClip !== "function") {
        throw new Error("window.__ieltsWorkbenchBridge.extractSelectionClip() is not registered");
      }
      selectionResults[action.name] = bridge.extractSelectionClip(
        action.selectedText,
        action.blockText
      );
    } else if (action.type === "setSelection") {
      configureSelection(action);
    } else if (action.type === "extractSelectionFromDOM") {
      const bridge = window.__ieltsWorkbenchBridge;
      if (!bridge || typeof bridge.extractSelectionFromDOM !== "function") {
        throw new Error("window.__ieltsWorkbenchBridge.extractSelectionFromDOM() is not registered");
      }
      selectionResults[action.name] = bridge.extractSelectionFromDOM();
    } else if (action.type === "highlightSelection") {
      const bridge = window.__ieltsWorkbenchBridge;
      selectionResults[action.name] = bridge.highlightCurrentSelection();
    } else if (action.type === "getHighlightState") {
      const bridge = window.__ieltsWorkbenchBridge;
      selectionResults[action.name] = bridge.getPageHighlightState();
    } else if (action.type === "clearHighlights") {
      const bridge = window.__ieltsWorkbenchBridge;
      selectionResults[action.name] = bridge.clearPageHighlights();
    } else if (action.type === "dispatchDocEvent") {
      const extra = Object.assign(
        {
          preventDefault() {},
          stopPropagation() {},
        },
        action.event || {}
      );
      documentObj.dispatchEvent(extra);
      await flushMicrotasks();
    }
  }

  process.stdout.write(
    JSON.stringify({
      autoCaptureMessages,
      selectionEvents,
      checkpoints,
      captures,
      selectionResults,
      syncResults,
      timeoutDelays,
      intervalDelays,
      activeTimers: activeTimers.size,
      transportStats,
    })
  );
}

runTimeline().catch((err) => {
  process.stderr.write(String(err && err.stack ? err.stack : err));
  process.exit(1);
});
"""


def _run_timeline(
    *,
    page_url: str,
    actions: list[dict[str, Any]],
    html: str = "<html><head><title>新东方在线雅思</title></head><body></body></html>",
    page_title: str | None = None,
    next_data: dict[str, Any] | None = None,
    enable_selection_handlers: bool = False,
    pure_mode: bool = False,
) -> dict[str, Any]:
    assert BRIDGE_JS.exists(), f"Capture bridge script missing: {BRIDGE_JS}"
    runtime = shutil.which("node")
    assert runtime is not None, "Script runtime executable not found on PATH"

    config: dict[str, Any] = {
        "pageUrl": page_url,
        "html": html,
        "actions": actions,
        "bridgePath": str(BRIDGE_JS),
        "enableSelectionHandlers": enable_selection_handlers,
        "pureMode": pure_mode,
    }
    if page_title is not None:
        config["pageTitle"] = page_title
    if next_data is not None:
        config["nextData"] = next_data

    result = subprocess.run(
        [runtime, "-e", TIMELINE_BROWSER_HARNESS],
        input=json.dumps(config, ensure_ascii=False),
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert result.returncode == 0, (
        f"Bridge timeline failed with exit code {result.returncode}\n"
        f"stdout: {result.stdout}\nstderr: {result.stderr}"
    )
    return json.loads(result.stdout)


def _extract_auto_capture_parts(entry: dict[str, Any]) -> tuple[str, dict[str, Any]]:
    msg = entry["message"]
    assert isinstance(msg, dict), f"Expected object message from auto-capture handler, got {msg!r}"
    fingerprint = msg.get("source_fingerprint")
    assert isinstance(fingerprint, str) and len(fingerprint.strip()) > 0, (
        f"Auto-capture message missing non-empty source_fingerprint: {msg!r}"
    )
    payload = msg.get("payload") if isinstance(msg.get("payload"), dict) else msg
    for required_key in ("source_url", "page_title", "skill_hint", "dom", "network_cache"):
        assert required_key in payload, (
            f"Auto-capture payload missing required key {required_key!r}: {payload!r}"
        )
    return fingerprint, payload


def _sample_listening_question_response(paper_id: int = 181) -> dict[str, Any]:
    return {
        "code": 0,
        "data": {
            "paperId": paper_id,
            "paperName": "剑18 Test 1",
            "questionList": [
                {"q_num": 1, "part": 1, "correct_answer": "45"},
                {"q_num": 2, "part": 1, "correct_answer": "Kemp"},
            ],
        },
    }


def _sample_listening_result_response(result_id: int = 9981) -> dict[str, Any]:
    return {
        "code": 0,
        "data": {
            "testResultId": result_id,
            "paperName": "剑18 Test 1",
            "skill": "listening",
            "totalCount": 40,
            "correctCount": 26,
            "userAnswers": [
                {"q_num": 1, "user_answer": "45", "is_correct": True},
                {"q_num": 2, "user_answer": "Kemp", "is_correct": True},
            ],
        },
    }


class TestEventDrivenAutoCapture:
    def test_objective_result_responses_trigger_debounced_auto_capture_with_stable_fingerprint(
        self,
    ) -> None:
        html = (FIXTURES_DIR / "koolearn_listening_dom_sample.html").read_text(encoding="utf-8")

        run_a = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?test=9981",
            html=html,
            actions=[
                {"type": "advance", "ms": 100},
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/question/getQuestionData?paperId=181",
                    "responseBody": _sample_listening_question_response(181),
                },
                {"type": "advance", "ms": 200},
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9981",
                    "responseBody": _sample_listening_result_response(9981),
                },
                {"type": "advance", "ms": 400},
                {"type": "checkpoint", "name": "before_debounce"},
                {"type": "advance", "ms": 600},
                {"type": "checkpoint", "name": "after_debounce"},
            ],
        )

        # Must debounce ~800ms after the last response (at t=300ms -> should NOT fire at t=700ms)
        assert run_a["checkpoints"]["before_debounce"]["messageCount"] == 0
        assert run_a["checkpoints"]["after_debounce"]["messageCount"] == 1
        assert len(run_a["autoCaptureMessages"]) == 1

        event = run_a["autoCaptureMessages"][0]
        assert event["atMs"] >= 1050, f"Expected ~800ms debounce after t=300ms, fired at {event['atMs']}ms"
        fp_a, payload_a = _extract_auto_capture_parts(event)
        assert "9981" in fp_a
        assert payload_a["skill_hint"] == "listening"
        assert "/ielts/listen/result/" in payload_a["source_url"]
        cached_urls = [entry["url"] for entry in payload_a["network_cache"]]
        assert any("getQuestionData" in u for u in cached_urls)
        assert any("getTestResultInfoByResultId" in u for u in cached_urls)
        # Bridge must remain strictly passive (only the page's own 2 calls)
        assert run_a["transportStats"] == {"fetchCalls": 2, "xhrCalls": 0}

        # Stability & distinctiveness check: same result ID -> same fingerprint; new result ID -> different fingerprint
        run_same = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?test=9981",
            html=html,
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9981",
                    "responseBody": _sample_listening_result_response(9981),
                },
                {"type": "advance", "ms": 1200},
            ],
        )
        run_other = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?test=9982",
            html=html,
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9982",
                    "responseBody": _sample_listening_result_response(9982),
                },
                {"type": "advance", "ms": 1200},
            ],
        )
        fp_same, _ = _extract_auto_capture_parts(run_same["autoCaptureMessages"][0])
        fp_other, _ = _extract_auto_capture_parts(run_other["autoCaptureMessages"][0])
        assert fp_same == fp_a
        assert fp_other != fp_a

    def test_reading_result_responses_trigger_auto_capture_with_reading_skill_hint(self) -> None:
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?testResultId=7742",
            html="<html><head><title>剑18 Test 1 阅读解析</title></head><body><h1>剑18 Test 1</h1></body></html>",
            actions=[
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/question/getQuestionData?paperId=281",
                    "responseBody": {"code": 0, "data": {"paperId": 281, "paperName": "剑18 Test 1"}},
                },
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=7742",
                    "responseBody": {
                        "code": 0,
                        "data": {"testResultId": 7742, "paperName": "剑18 Test 1", "correctCount": 31},
                    },
                },
                {"type": "advance", "ms": 1200},
            ],
        )

        assert len(outcome["autoCaptureMessages"]) == 1
        fp, payload = _extract_auto_capture_parts(outcome["autoCaptureMessages"][0])
        assert "7742" in fp
        assert payload["skill_hint"] == "reading"
        assert len(payload["network_cache"]) == 2

    def test_writing_final_submission_triggers_auto_capture_while_draft_autosave_stays_silent(
        self,
    ) -> None:
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/write/answer/?id=12452",
            html=(
                "<html><head><title>雅思写作真经 Task 2</title></head>"
                "<body><h1>2026/11/30 写作 Task 2</h1>"
                "<textarea>Final submitted essay text covering urban public transit.</textarea></body></html>"
            ),
            actions=[
                # 1. Draft autosave with status: 0 -> must NOT trigger auto-capture
                {
                    "type": "fetch",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    "requestBody": {"questionId": 12452, "content": "Draft paragraph 1...", "status": 0},
                    "responseBody": {"code": 0, "data": {"writingNoteId": 55601, "status": 0}},
                },
                {"type": "advance", "ms": 5000},
                {"type": "checkpoint", "name": "after_status_zero_draft"},
                # 2. Draft autosave with omitted status -> must NOT trigger auto-capture
                {
                    "type": "xhr",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    "requestBody": {"questionId": 12452, "content": "Draft paragraph 2..."},
                    "responseBody": {"code": 0, "data": {"writingNoteId": 55601}},
                },
                {"type": "advance", "ms": 5000},
                {"type": "checkpoint", "name": "after_omitted_status_draft"},
                # 3. Formal submission with status: 1 -> MUST trigger auto-capture after ~800ms debounce
                {
                    "type": "fetch",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    "requestBody": {
                        "questionId": 12452,
                        "content": "Final submitted essay text covering urban public transit.",
                        "status": 1,
                    },
                    "responseBody": {"code": 0, "data": {"writingNoteId": 55601, "status": 1}},
                },
                {"type": "advance", "ms": 400},
                {"type": "checkpoint", "name": "before_submit_debounce"},
                {"type": "advance", "ms": 800},
                {"type": "checkpoint", "name": "after_submit_debounce"},
            ],
        )

        assert outcome["checkpoints"]["after_status_zero_draft"]["messageCount"] == 0
        assert outcome["checkpoints"]["after_omitted_status_draft"]["messageCount"] == 0
        assert outcome["checkpoints"]["before_submit_debounce"]["messageCount"] == 0
        assert outcome["checkpoints"]["after_submit_debounce"]["messageCount"] == 1
        assert len(outcome["autoCaptureMessages"]) == 1

        fp, payload = _extract_auto_capture_parts(outcome["autoCaptureMessages"][0])
        assert len(fp) > 0
        assert payload["skill_hint"] == "writing"
        assert any("saveUserNote" in entry["url"] for entry in payload["network_cache"])

    def test_catalog_pages_run_zero_idle_polling_and_emit_no_auto_capture(self) -> None:
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html="<html><head><title>雅思听力真题列表</title></head><body><h1>雅思听力真题</h1></body></html>",
            actions=[
                {"type": "advance", "ms": 30000},
                {"type": "checkpoint", "name": "listen_catalog"},
                {"type": "pushState", "url": "/ielts/practice/read/"},
                {"type": "advance", "ms": 30000},
                {"type": "pushState", "url": "/ielts/practice/practical/write/"},
                {"type": "advance", "ms": 30000},
                {"type": "checkpoint", "name": "zhenjing_catalog"},
            ],
        )

        assert outcome["autoCaptureMessages"] == []
        assert outcome["intervalDelays"] == []
        assert outcome["checkpoints"]["listen_catalog"]["activeTimers"] == 0
        assert outcome["checkpoints"]["zhenjing_catalog"]["activeTimers"] == 0
        assert outcome["activeTimers"] == 0
        assert outcome["transportStats"] == {"fetchCalls": 0, "xhrCalls": 0}

    def test_spa_result_route_uses_bounded_three_attempt_backoff_and_stops_cleanly(self) -> None:
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html="<html><head><title>雅思真题列表</title></head><body><h1>题库列表</h1></body></html>",
            actions=[
                {
                    "type": "pushState",
                    "url": "/ielts/listen/result/?test=9981",
                    "html": "<html><head><title>加载中</title></head><body><div>Loading...</div></body></html>",
                },
                {"type": "advance", "ms": 20000},
                {"type": "checkpoint", "name": "after_backoff_exhausted"},
            ],
        )

        delays = [entry["delay"] for entry in outcome["timeoutDelays"]]
        # Must schedule bounded 1s -> 2s -> 4s backoff retries (at most 3 retry attempts) plus
        # one bounded 10s result-route watchdog (zero silent drop) and then stop cleanly
        assert 1000 in delays and 2000 in delays and 4000 in delays, (
            f"Expected bounded 1000 -> 2000 -> 4000 ms backoff sequence, got timer delays: {delays}"
        )
        assert 10000 in delays, f"Expected bounded 10s result-route watchdog timer, got: {delays}"
        idx_1s = delays.index(1000)
        idx_2s = delays.index(2000, idx_1s + 1)
        idx_4s = delays.index(4000, idx_2s + 1)
        assert idx_1s < idx_2s < idx_4s
        assert len(delays) <= 5, (
            f"Expected at most initial debounce + 3 retries + 1 watchdog (<=5 timers), got {delays}"
        )
        assert outcome["intervalDelays"] == []
        assert outcome["checkpoints"]["after_backoff_exhausted"]["activeTimers"] == 0
        capture_msgs = [
            m
            for m in outcome["autoCaptureMessages"]
            if not (isinstance(m.get("message"), dict) and m["message"].get("event") == "autoCaptureFailed")
        ]
        failure_msgs = [
            m["message"]
            for m in outcome["autoCaptureMessages"]
            if isinstance(m.get("message"), dict) and m["message"].get("event") == "autoCaptureFailed"
        ]
        assert capture_msgs == []
        assert len(failure_msgs) == 1
        assert failure_msgs[0]["reason"] == "readiness_timeout"
        assert failure_msgs[0]["pageKind"] == "listening_result"

    def test_late_arriving_result_data_during_backoff_window_completes_auto_capture_once(
        self,
    ) -> None:
        result_html = (FIXTURES_DIR / "koolearn_listening_dom_sample.html").read_text(encoding="utf-8")
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html="<html><head><title>雅思真题列表</title></head><body><h1>题库列表</h1></body></html>",
            actions=[
                {
                    "type": "pushState",
                    "url": "/ielts/listen/result/?test=9981",
                    "html": "<html><head><title>加载中</title></head><body><div>Loading...</div></body></html>",
                },
                # Initial 800ms attempt finds no data yet
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "before_late_data"},
                # Data arrives lazily during backoff window
                {"type": "setHtml", "html": result_html},
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/question/getQuestionData?paperId=181",
                    "responseBody": _sample_listening_question_response(181),
                },
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9981",
                    "responseBody": _sample_listening_result_response(9981),
                },
                {"type": "advance", "ms": 15000},
                {"type": "checkpoint", "name": "after_late_capture"},
            ],
        )

        assert outcome["checkpoints"]["before_late_data"]["messageCount"] == 0
        assert len(outcome["autoCaptureMessages"]) == 1
        assert outcome["checkpoints"]["after_late_capture"]["activeTimers"] == 0
        fp, payload = _extract_auto_capture_parts(outcome["autoCaptureMessages"][0])
        assert "9981" in fp
        assert payload["skill_hint"] == "listening"
        assert len(payload["network_cache"]) == 2

    def test_leaving_result_route_cancels_pending_backoff_retries_immediately(self) -> None:
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html="<html><head><title>雅思真题列表</title></head><body><h1>题库列表</h1></body></html>",
            actions=[
                {
                    "type": "pushState",
                    "url": "/ielts/listen/result/?test=9982",
                    "html": "<html><head><title>加载中</title></head><body><div>Loading...</div></body></html>",
                },
                {"type": "advance", "ms": 900},
                {"type": "checkpoint", "name": "while_retrying"},
                {
                    "type": "pushState",
                    "url": "/ielts/practice/listen/",
                    "html": "<html><head><title>雅思真题列表</title></head><body><h1>题库列表</h1></body></html>",
                },
                {"type": "checkpoint", "name": "right_after_leaving"},
                {"type": "advance", "ms": 15000},
            ],
        )

        assert outcome["checkpoints"]["while_retrying"]["activeTimers"] >= 1
        assert outcome["checkpoints"]["right_after_leaving"]["activeTimers"] == 0
        assert outcome["activeTimers"] == 0
        assert outcome["autoCaptureMessages"] == []

    def test_duplicate_fingerprint_suppresses_repeat_auto_capture_while_manual_capture_remains_available(
        self,
    ) -> None:
        html = (FIXTURES_DIR / "koolearn_listening_dom_sample.html").read_text(encoding="utf-8")
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?test=9981",
            html=html,
            actions=[
                # First visit to test=9981 -> triggers auto-capture once
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/question/getQuestionData?paperId=181",
                    "responseBody": _sample_listening_question_response(181),
                },
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9981",
                    "responseBody": _sample_listening_result_response(9981),
                },
                {"type": "advance", "ms": 1500},
                {"type": "checkpoint", "name": "after_first_visit"},
                # Leave and revisit the exact same test=9981 -> dedup must suppress second auto-capture
                {"type": "pushState", "url": "/ielts/practice/listen/"},
                {"type": "advance", "ms": 200},
                {"type": "pushState", "url": "/ielts/listen/result/?test=9981", "html": html},
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9981",
                    "responseBody": _sample_listening_result_response(9981),
                },
                {"type": "advance", "ms": 10000},
                {"type": "checkpoint", "name": "after_revisit_same_result"},
                # Manual capture MUST always work unconditionally despite dedup
                {"type": "manualCapture", "name": "manual_on_revisit"},
                # Navigating to a new distinct result test=9982 MUST auto-capture again
                {"type": "pushState", "url": "/ielts/listen/result/?test=9982", "html": html},
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9982",
                    "responseBody": _sample_listening_result_response(9982),
                },
                {"type": "advance", "ms": 1500},
                {"type": "checkpoint", "name": "after_new_result"},
            ],
        )

        assert outcome["checkpoints"]["after_first_visit"]["messageCount"] == 1
        assert outcome["checkpoints"]["after_revisit_same_result"]["messageCount"] == 1
        assert outcome["checkpoints"]["after_new_result"]["messageCount"] == 2

        fp_1, _ = _extract_auto_capture_parts(outcome["autoCaptureMessages"][0])
        fp_2, _ = _extract_auto_capture_parts(outcome["autoCaptureMessages"][1])
        assert fp_1 != fp_2

        manual = outcome["captures"]["manual_on_revisit"]
        assert "/ielts/listen/result/?test=9981" in manual["source_url"]
        assert manual["skill_hint"] == "listening"
        assert len(manual["network_cache"]) >= 1

    def test_speaking_practice_and_zhenjing_routes_infer_speaking_skill_hint(self) -> None:
        speaking_urls = [
            "https://liuxue.koolearn.com/ielts/speak/5491.html",
            "https://liuxue.koolearn.com/ielts/speak/answer/?id=1353",
            "https://liuxue.koolearn.com/ielts/practice/practical/speak/",
            "https://liuxue.koolearn.com/ielts/practice/practical/speak-2-0-0/",
        ]
        for url in speaking_urls:
            outcome = _run_timeline(
                page_url=url,
                html="<html><head><title>雅思口语当季题库</title></head><body><h1>口语题</h1></body></html>",
                actions=[{"type": "manualCapture", "name": "cap"}],
            )
            assert outcome["captures"]["cap"]["skill_hint"] == "speaking", (
                f"Expected speaking skill_hint for {url}, got {outcome['captures']['cap']['skill_hint']!r}"
            )

    def test_mock_writing_task1_and_task2_produce_distinct_fingerprints_while_single_task_stays_compatible(
        self,
    ) -> None:
        # 1. Mock writing analysis route sharing `?test=55001` across Task 1 and Task 2 tabs
        task1_html = (
            "<html><head><title>剑18 模考1 写作解析</title></head><body>"
            "<h1>Writing Task 1</h1>"
            '<div class="writing-prompt">You should spend about 20 minutes on this task. Write at least 150 words.</div>'
            '<div class="my-answer-warp"><div class="text-box"><p>The chart illustrates steady growth.</p></div></div>'
            "</body></html>"
        )
        task2_html = (
            "<html><head><title>剑18 模考1 写作解析</title></head><body>"
            "<h1>Writing Task 2</h1>"
            '<div class="writing-prompt">You should spend about 40 minutes on this task. Write at least 250 words.</div>'
            '<div class="my-answer-warp"><div class="text-box"><p>Public investment in education pays off.</p></div></div>'
            "</body></html>"
        )
        mock_outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/newmock/analysis/write/?test=55001",
            html=task1_html,
            actions=[
                {"type": "manualCapture", "name": "task1_cap"},
                {"type": "setHtml", "html": task2_html},
                {"type": "manualCapture", "name": "task2_cap"},
            ],
        )
        fp_t1 = mock_outcome["captures"]["task1_cap"]["source_fingerprint"]
        fp_t2 = mock_outcome["captures"]["task2_cap"]["source_fingerprint"]
        assert fp_t1 == "koolearn:writing:result:55001:task1"
        assert fp_t2 == "koolearn:writing:result:55001:task2"
        assert fp_t1 != fp_t2

        # 2. Mock writing submit route with generic DOM distinguishes tasks via questionId when taskType is absent
        generic_html = (
            "<html><head><title>雅思模考写作</title></head><body>"
            "<textarea>Essay text for mock submission.</textarea></body></html>"
        )
        qid_outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/newmock/write/answer/?test=55002",
            html=generic_html,
            actions=[
                {
                    "type": "fetch",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    "requestBody": {"questionId": 9001, "content": "Mock Task 1 essay.", "status": 1},
                    "responseBody": {"code": 0, "data": {"writingNoteId": 66101, "status": 1}},
                },
                {"type": "advance", "ms": 1200},
                {
                    "type": "fetch",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    "requestBody": {"questionId": 9002, "content": "Mock Task 2 essay.", "status": 1},
                    "responseBody": {"code": 0, "data": {"writingNoteId": 66102, "status": 1}},
                },
                {"type": "advance", "ms": 1200},
            ],
        )
        assert len(qid_outcome["autoCaptureMessages"]) == 2
        fp_q1, _ = _extract_auto_capture_parts(qid_outcome["autoCaptureMessages"][0])
        fp_q2, _ = _extract_auto_capture_parts(qid_outcome["autoCaptureMessages"][1])
        assert fp_q1 == "koolearn:writing:result:55002:q:9001"
        assert fp_q2 == "koolearn:writing:result:55002:q:9002"
        assert fp_q1 != fp_q2

        # 3. Single-task non-mock writing result keeps exact backward-compatible fingerprint
        single_outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/write/result/?id=4191&test=55601",
            html=task1_html,
            actions=[{"type": "manualCapture", "name": "single_cap"}],
        )
        assert single_outcome["captures"]["single_cap"]["source_fingerprint"] == "koolearn:writing:result:55601"

    def test_writing_revision_re_dispatches_on_save_user_note_status_one_with_reused_note_id(
        self,
    ) -> None:
        v1_essay = "Urban public transport helps reduce daily traffic."
        # Exact same character length as v1_essay to verify content hashing (not only length)
        v2_essay = "Urban public transit eases severe city congestion!"

        assert len(v1_essay) == len(v2_essay)
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/write/answer/?id=12452",
            html=(
                "<html><head><title>剑16 Test 1 Task 2</title></head><body>"
                '<div class="writing-prompt">Discuss urban public transport funding.</div>'
                f"<textarea>{v1_essay}</textarea>"
                "</body></html>"
            ),
            actions=[
                # 1. First formal submit -> dispatches #1
                {
                    "type": "fetch",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    "requestBody": {"questionId": 12452, "content": v1_essay, "status": 1},
                    "responseBody": {"code": 0, "data": {"writingNoteId": 55601, "status": 1}},
                },
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "after_v1_submit"},
                # 2. Duplicate formal submit with IDENTICAL essay text -> must NOT spam
                {
                    "type": "fetch",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    "requestBody": {"questionId": 12452, "content": v1_essay, "status": 1},
                    "responseBody": {"code": 0, "data": {"writingNoteId": 55601, "status": 1}},
                },
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "after_duplicate_v1"},
                # 3. Draft autosave (status: 0) with revised text -> MUST stay silent
                {
                    "type": "setHtml",
                    "html": (
                        "<html><head><title>剑16 Test 1 Task 2</title></head><body>"
                        '<div class="writing-prompt">Discuss urban public transport funding.</div>'
                        f"<textarea>{v2_essay}</textarea>"
                        "</body></html>"
                    ),
                },
                {
                    "type": "fetch",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    "requestBody": {"questionId": 12452, "content": v2_essay, "status": 0},
                    "responseBody": {"code": 0, "data": {"writingNoteId": 55601, "status": 0}},
                },
                {"type": "advance", "ms": 2000},
                {"type": "checkpoint", "name": "after_revised_draft"},
                # 4. Formal revision submit (status: 1) reusing writingNoteId 55601 -> MUST re-dispatch!
                {
                    "type": "fetch",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    "requestBody": {"questionId": 12452, "content": v2_essay, "status": 1},
                    "responseBody": {"code": 0, "data": {"writingNoteId": 55601, "status": 1}},
                },
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "after_v2_submit"},
            ],
        )

        assert outcome["checkpoints"]["after_v1_submit"]["messageCount"] == 1
        assert outcome["checkpoints"]["after_duplicate_v1"]["messageCount"] == 1
        assert outcome["checkpoints"]["after_revised_draft"]["messageCount"] == 1
        assert outcome["checkpoints"]["after_v2_submit"]["messageCount"] == 2

        fp1, payload1 = _extract_auto_capture_parts(outcome["autoCaptureMessages"][0])
        fp2, payload2 = _extract_auto_capture_parts(outcome["autoCaptureMessages"][1])
        assert fp1 == "koolearn:writing:note:55601"
        assert fp2 == "koolearn:writing:note:55601"
        assert payload1["dom"]["writing"]["essay_text"] == v1_essay
        assert payload2["dom"]["writing"]["essay_text"] == v2_essay

    def test_writing_answer_page_leave_to_result_deduplicates_preserves_paragraphs_and_full_title(
        self,
    ) -> None:
        p1 = "In some countries, more and more people are becoming interested in finding out about the history of the house they live in."
        p2 = "So how can people research their house history? First, they can visit the local museum or ask older relatives."
        p3 = "In conclusion, researching a building's history is rewarding and accessible."
        textarea_essay = f"{p1} \n\n{p2} \n\n{p3}"
        clean_essay = f"{p1}\n\n{p2}\n\n{p3}"

        overview_html = (
            "<html><head><title>Task 2 C16-T1-T2答案及解析_雅思写作练习「新东方雅思官方网校」</title></head><body>"
            '<div class="style_stem-question__a">'
            "<p>You should spend about 40 minutes on this task.</p>"
            "<p>In some countries, more and more people are becoming interested in finding out about the history of the house or building they live in.</p>"
            "<p>What are the reasons for this?</p>"
            "</div>"
            "</body></html>"
        )
        answer_html = (
            "<html><head><title>剑16 C16-T1-T2_雅思写作练习「新东方雅思官方网校」</title></head><body>"
            '<div class="style_stem-question__a">'
            "<p>In some countries, more and more people are becoming interested in finding out about the history of the house or building they live in.</p>"
            "<p>What are the reasons for this?</p>"
            "</div>"
            f'<div class="user-answer-card"><textarea>{textarea_essay}</textarea></div>'
            "</body></html>"
        )
        # Koolearn /write/result/ renders a generic title, coarse questionName="剑16",
        # and a single <p> using white-space: pre-wrap with raw \n\n paragraph breaks.
        result_html = (
            "<html><head><title>雅思写作练习_新东方雅思官方网校</title></head><body>"
            "<h1>剑16</h1>"
            '<div class="style_stem-question__a">'
            "<p>You should spend about 40 minutes on this task.</p>"
            "<p>In some countries, more and more people are becoming interested in finding out about the history of the house or building they live in.</p>"
            "<p>What are the reasons for this?</p>"
            "</div>"
            f'<div class="style_my-answer-warp__x"><div class="style_text-box__y"><p>{clean_essay}</p></div></div>'
            "</body></html>"
        )

        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/write/4192.html?tab=my",
            html=overview_html,
            next_data={
                "page": "/ielts/write/[questionCode]",
                "query": {"questionCode": "4192.html"},
                "props": {
                    "pageProps": {
                        "question": {
                            "id": 4192,
                            "question": {},
                            "questionName": "剑16",
                            "type": "analysis",
                        }
                    }
                },
            },
            actions=[
                # 1. Overview tab=my BEFORE writing: empty getUserNoteList + model essay -> MUST NOT trigger auto-capture
                {
                    "type": "fetch",
                    "method": "GET",
                    "url": "/chuguoapi/ielts/writeModelEssay/getTeacherModelEssay?questionCode=ielts--c16_xz_t1_t2",
                    "responseBody": {
                        "status": 0,
                        "message": "SUCCESS",
                        "data": {
                            "id": 386,
                            "questionCode": "ielts--c16_xz_t1_t2",
                            "teacherAnswer": "Model essay paragraph 1.<br/><br/>Model essay paragraph 2.",
                        },
                    },
                },
                {
                    "type": "fetch",
                    "method": "GET",
                    "url": "/chuguoapi/ielts/writeModelEssay/getUserNoteList?questionCode=ielts--c16_xz_t1_t2",
                    "responseBody": {"status": 0, "message": "SUCCESS", "data": {"count": 0, "list": []}},
                },
                {"type": "advance", "ms": 2000},
                {"type": "checkpoint", "name": "after_empty_tab_my"},
                # Draft-only status=0 note on overview tab=my must also stay silent
                {
                    "type": "fetch",
                    "method": "GET",
                    "url": "/chuguoapi/ielts/writeModelEssay/getUserNoteList?questionCode=ielts--c16_xz_t1_t2",
                    "responseBody": {
                        "status": 0,
                        "message": "SUCCESS",
                        "data": {"count": 1, "list": [{"id": 1001, "status": 0, "content": "Draft note"}]},
                    },
                },
                {"type": "advance", "ms": 1500},
                {"type": "checkpoint", "name": "after_draft_only_tab_my"},
                # 2. Navigate to /ielts/write/answer/?id=4192 and formally submit without writingNoteId
                {
                    "type": "pushState",
                    "url": "/ielts/write/answer/?id=4192",
                    "html": answer_html,
                },
                {
                    "type": "fetch",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    "requestBody": {"questionId": 4192, "content": textarea_essay, "status": 1},
                    "responseBody": {"status": 0, "message": "SUCCESS", "data": True},
                },
                # Fast SPA redirect (<800ms) -> triggers page_leave_flush on /answer/?id=4192
                {"type": "advance", "ms": 80},
                {
                    "type": "pushState",
                    "url": "/ielts/write/result/?id=4192",
                    "html": result_html,
                },
                {"type": "checkpoint", "name": "after_leave_flush"},
                # 3. Result page loads getUserNoteList ({ count: 1, list: [...] }) 1s later
                {
                    "type": "fetch",
                    "method": "GET",
                    "url": "/chuguoapi/ielts/writeModelEssay/getUserNoteList?questionCode=ielts--c16_xz_t1_t2",
                    "responseBody": {
                        "status": 0,
                        "message": "SUCCESS",
                        "data": {
                            "count": 1,
                            "list": [
                                {
                                    "id": 98765,
                                    "questionCode": "ielts--c16_xz_t1_t2",
                                    "content": clean_essay,
                                    "status": 1,
                                    "useTime": 1395,
                                    "wordCount": 52,
                                }
                            ],
                        },
                    },
                },
                {"type": "advance", "ms": 2500},
                {"type": "checkpoint", "name": "after_result_page"},
                {"type": "manualCapture", "name": "result_manual"},
            ],
        )

        assert outcome["checkpoints"]["after_empty_tab_my"]["messageCount"] == 0
        assert outcome["checkpoints"]["after_draft_only_tab_my"]["messageCount"] == 0
        assert outcome["checkpoints"]["after_leave_flush"]["messageCount"] == 1
        # Crucial: /write/result/?id=4192 must deduplicate cleanly -> STILL only 1 auto-capture message!
        assert outcome["checkpoints"]["after_result_page"]["messageCount"] == 1
        assert len(outcome["autoCaptureMessages"]) == 1

        answer_fp, answer_payload = _extract_auto_capture_parts(outcome["autoCaptureMessages"][0])
        result_manual = outcome["captures"]["result_manual"]

        assert answer_fp.startswith("koolearn:writing:hash:")
        assert result_manual["source_fingerprint"] == answer_fp
        assert answer_payload["dom"]["title"] == "剑16 Test 1 Task 2"
        assert result_manual["dom"]["title"] == "剑16 Test 1 Task 2"
        assert answer_payload["dom"]["writing"]["essay_text"] == clean_essay
        assert result_manual["dom"]["writing"]["essay_text"] == clean_essay
        assert "\n\n" in result_manual["dom"]["writing"]["prompt_text"]

    def test_writing_result_cold_load_preserves_paragraphs_across_dom_shapes_and_matches_answer_fingerprint(
        self,
    ) -> None:
        p1 = "Paragraph one introduces the growing interest in residential building history."
        p2 = "Paragraph two outlines museum archives, elderly relatives, and online tools."
        p3 = "Paragraph three concludes that exploring house history is practical and engaging."
        expected_essay = f"{p1}\n\n{p2}\n\n{p3}"

        # Cold-load /answer/?id=4192 (without "You should spend..." boilerplate, trailing spaces before \n\n)
        answer_out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/write/answer/?id=4192",
            html=(
                "<html><head><title>剑16 Test 1 Task 2</title></head><body>"
                '<div class="writing-prompt"><p>In some countries, people research their house history.</p></div>'
                f"<textarea>{p1} \n\n{p2} \n\n{p3}</textarea>"
                "</body></html>"
            ),
            actions=[{"type": "manualCapture", "name": "ans"}],
        )
        answer_fp = answer_out["captures"]["ans"]["source_fingerprint"]
        assert answer_fp.startswith("koolearn:writing:hash:")

        # Test all four real-world DOM paragraph shapes on a cold-loaded /result/?id=4192
        dom_variants = [
            f'<div class="style_my-answer-warp__1"><div class="style_text-box__1"><p>{p1}\n\n{p2}\n\n{p3}</p></div></div>',
            f'<div class="style_my-answer-warp__1"><div class="style_text-box__1"><p>{p1}<br/><br/>{p2}<br/><br/>{p3}</p></div></div>',
            f'<div class="style_my-answer-warp__1"><div class="style_text-box__1"><p>{p1}</p><p>{p2}</p><p>{p3}</p></div></div>',
            f'<div class="style_my-answer-warp__1"><div class="style_text-box__1"><div>{p1}</div><div>{p2}</div><div>{p3}</div></div></div>',
        ]
        for idx, answer_markup in enumerate(dom_variants):
            result_html = (
                "<html><head><title>雅思写作练习_新东方雅思官方网校</title></head><body>"
                "<h1>剑16</h1>"
                '<div class="writing-prompt"><p>You should spend about 40 minutes on this task.</p><p>In some countries, people research their house history.</p></div>'
                f"{answer_markup}"
                "</body></html>"
            )
            res_out = _run_timeline(
                page_url="https://liuxue.koolearn.com/ielts/write/result/?id=4192",
                html=result_html,
                next_data={
                    "page": "/ielts/write/result",
                    "query": {"id": "4192"},
                    "props": {"pageProps": {"question": {"id": 4192, "questionName": "剑16"}}},
                },
                actions=[
                    {
                        "type": "fetch",
                        "method": "GET",
                        "url": "/chuguoapi/ielts/writeModelEssay/getUserNoteList?questionCode=ielts--c16_xz_t1_t2",
                        "responseBody": {
                            "status": 0,
                            "data": {"count": 1, "list": [{"id": 700 + idx, "content": expected_essay, "status": 1}]},
                        },
                    },
                    {"type": "manualCapture", "name": "res"},
                ],
            )
            cap = res_out["captures"]["res"]
            assert cap["dom"]["title"] == "剑16 Test 1 Task 2", f"variant {idx}: {cap['dom']['title']!r}"
            assert cap["dom"]["writing"]["essay_text"] == expected_essay, f"variant {idx}: {cap['dom']['writing']['essay_text']!r}"
            assert cap["source_fingerprint"] == answer_fp, f"variant {idx} fp mismatch: {cap['source_fingerprint']} != {answer_fp}"
            assert cap["bridge_telemetry"]["completeness_tier"] == 3

    def test_writing_cross_task_isolation_overflow_hidden_and_empty_p_fallback(self) -> None:
        # 1. Cross-task isolation: Task 1 (write:4191) getUserNoteList must NEVER bleed into Task 2 (write:4192)
        t1_html = (
            "<html><head><title>雅思写作练习_新东方雅思官方网校</title></head><body>"
            '<div class="writing-prompt">You should spend about 20 minutes on this task. The bar chart shows sales.</div>'
            '<div class="style_my-answer-warp__1"><div class="style_text-box__1"><p>TASK ONE ESSAY ABOUT BAR CHART</p></div></div>'
            "</body></html>"
        )
        t2_html = (
            "<html><head><title>雅思写作练习_新东方雅思官方网校</title></head><body>"
            "<h1>剑16</h1>"
            '<div class="writing-prompt">You should spend about 40 minutes on this task. Discuss history of buildings.</div>'
            "<textarea>Task two original essay paragraph one.\n\nTask two original essay paragraph two.</textarea>"
            "</body></html>"
        )
        iso_out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/write/result/?id=4191",
            html=t1_html,
            actions=[
                {
                    "type": "fetch",
                    "method": "GET",
                    "url": "/chuguoapi/ielts/writeModelEssay/getUserNoteList?questionCode=ielts--c16_xz_t1_t1",
                    "responseBody": {
                        "status": 0,
                        "data": {
                            "count": 1,
                            "list": [
                                {
                                    "id": 419101,
                                    "questionCode": "ielts--c16_xz_t1_t1",
                                    "content": "TASK ONE ESSAY ABOUT BAR CHART",
                                    "status": 1,
                                }
                            ],
                        },
                    },
                },
                {"type": "advance", "ms": 1200},
                {"type": "manualCapture", "name": "t1_cap"},
                {
                    "type": "pushState",
                    "url": "/ielts/write/answer/?id=4192",
                    "html": t2_html,
                },
                {"type": "manualCapture", "name": "t2_before_submit"},
            ],
        )
        t1_cap = iso_out["captures"]["t1_cap"]
        t2_cap = iso_out["captures"]["t2_before_submit"]
        assert t1_cap["dom"]["title"] == "剑16 Test 1 Task 1"
        assert t2_cap["dom"]["title"] != "剑16 Test 1 Task 1"
        assert t2_cap["source_fingerprint"] != t1_cap["source_fingerprint"]
        assert "TASK ONE ESSAY" not in t2_cap["dom"]["writing"]["essay_text"]
        assert "Task two original essay paragraph one.\n\nTask two original essay paragraph two." == t2_cap["dom"]["writing"]["essay_text"]
        # Task 1's cached result must NOT falsely trigger auto-capture on Task 2 before Task 2 submits
        assert len(iso_out["autoCaptureMessages"]) == 1

        # 2. CSS class="overflow-hidden" and style="overflow: hidden;" must NEVER be stripped,
        #    while real HTML hidden / aria-hidden="true" elements ARE stripped cleanly.
        overflow_out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/write/result/?id=4192",
            html=(
                "<html><head><title>剑16 Test 1 Task 2</title></head><body>"
                '<div class="writing-prompt">Discuss building history.</div>'
                '<div class="style_my-answer-warp__1"><div class="style_text-box__1">'
                '<div class="style_wrap__a overflow-hidden"><span hidden>Hidden noise</span>'
                '<p>Paragraph one.</p><div aria-hidden="true"><div>Aria noise</div></div>'
                '<p style="overflow: hidden;">Paragraph two.</p></div>'
                "</div></div></body></html>"
            ),
            actions=[{"type": "manualCapture", "name": "overflow_box"}],
        )
        assert (
            overflow_out["captures"]["overflow_box"]["dom"]["writing"]["essay_text"]
            == "Paragraph one.\n\nParagraph two."
        )

        single_overflow_p = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/write/result/?id=4192",
            html=(
                "<html><head><title>剑16 Test 1 Task 2</title></head><body>"
                '<div class="writing-prompt">Discuss building history.</div>'
                '<div class="style_my-answer-warp__1"><div class="style_text-box__1">'
                '<p style="overflow: hidden;">The entire essay text.</p>'
                "</div></div></body></html>"
            ),
            actions=[{"type": "manualCapture", "name": "single_p"}],
        )
        assert single_overflow_p["captures"]["single_p"]["dom"]["writing"]["essay_text"] == "The entire essay text."

        # 3. Empty <p></p> sibling inside text-box must fall back to extracting the outer text-box div
        empty_p_out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/write/result/?id=4192",
            html=(
                "<html><head><title>剑16 Test 1 Task 2</title></head><body>"
                '<div class="writing-prompt">Discuss building history.</div>'
                '<div class="style_my-answer-warp__1"><div class="style_text-box__1">'
                "<p></p><div>Essay paragraph one.</div><div>Essay paragraph two.</div>"
                "</div></div></body></html>"
            ),
            actions=[{"type": "manualCapture", "name": "empty_p"}],
        )
        assert (
            empty_p_out["captures"]["empty_p"]["dom"]["writing"]["essay_text"]
            == "Essay paragraph one.\n\nEssay paragraph two."
        )

        # 4. Void HTML5 tags and self-closing /> tags with hidden/aria-hidden="true" must NOT eat following text
        #    Test both promptNode (which contains sibling <p>) and text-box (div-only so box itself is parsed, not inner <p>).
        void_cases = [
            ('<img src="a.png" aria-hidden="true"><div>Essay after hidden img.</div>', "Essay after hidden img."),
            ('<input type="text" hidden><div>Essay after hidden input.</div>', "Essay after hidden input."),
            ('<span hidden/><div>Essay after self-closing span.</div>', "Essay after self-closing span."),
            ('<svg aria-hidden="true" /><div>Essay after self-closing svg.</div>', "Essay after self-closing svg."),
        ]
        for idx, (inner_markup, expected_txt) in enumerate(void_cases):
            void_out = _run_timeline(
                page_url="https://liuxue.koolearn.com/ielts/write/result/?id=4192",
                html=(
                    "<html><head><title>剑16 Test 1 Task 2</title></head><body>"
                    f'<div class="writing-prompt">{inner_markup.replace("div>", "p>")}</div>'
                    f'<div class="style_my-answer-warp__1"><div class="style_text-box__1">{inner_markup}</div></div>'
                    "</body></html>"
                ),
                actions=[{"type": "manualCapture", "name": "void_cap"}],
            )
            w = void_out["captures"]["void_cap"]["dom"]["writing"]
            assert w["prompt_text"] == expected_txt, f"void case {idx} prompt: {w['prompt_text']!r}"
            assert w["essay_text"] == expected_txt, f"void case {idx} essay: {w['essay_text']!r}"


class TestSelectionContextExtraction:
    def test_single_word_selection_extracts_full_sentence_and_exact_highlight_range(self) -> None:
        fixture = json.loads(
            (FIXTURES_DIR / "selection_context_cases.json").read_text(encoding="utf-8")
        )
        actions = [
            {
                "type": "extractSelectionClip",
                "name": case["label"],
                "selectedText": case["selected_text"],
                "blockText": case["block_text"],
            }
            for case in fixture["single_word_cases"]
        ]
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=181",
            actions=actions,
        )

        for case in fixture["single_word_cases"]:
            extracted = outcome["selectionResults"][case["label"]]
            assert extracted is not None, f"Case {case['label']} returned null"
            assert extracted["selected_text"] == case["selected_text"]
            assert extracted["context_sentence"] == case["expected_sentence"]
            assert extracted["highlight_start"] == case["expected_start"]
            assert extracted["highlight_end"] == case["expected_end"]
            assert (
                extracted["context_sentence"][
                    extracted["highlight_start"] : extracted["highlight_end"]
                ]
                == case["selected_text"]
            )

    def test_phrase_clause_and_full_sentence_selections_preserve_exact_highlight_slices(
        self,
    ) -> None:
        fixture = json.loads(
            (FIXTURES_DIR / "selection_context_cases.json").read_text(encoding="utf-8")
        )
        actions = [
            {
                "type": "extractSelectionClip",
                "name": case["label"],
                "selectedText": case["selected_text"],
                "blockText": case["block_text"],
            }
            for case in fixture["multi_granularity_cases"]
        ]
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=182",
            actions=actions,
        )

        for case in fixture["multi_granularity_cases"]:
            extracted = outcome["selectionResults"][case["label"]]
            assert extracted is not None, f"Case {case['label']} returned null"
            assert extracted["selected_text"] == case["selected_text"]
            assert extracted["context_sentence"] == case["expected_sentence"]
            assert extracted["highlight_start"] == case["expected_start"]
            assert extracted["highlight_end"] == case["expected_end"]
            assert (
                extracted["context_sentence"][
                    extracted["highlight_start"] : extracted["highlight_end"]
                ]
                == case["selected_text"]
            )

        full_sentence = outcome["selectionResults"]["full_sentence_exact"]
        assert full_sentence["highlight_start"] == 0
        assert full_sentence["highlight_end"] == len(full_sentence["context_sentence"])

    def test_common_abbreviations_do_not_prematurely_split_context_sentences(self) -> None:
        fixture = json.loads(
            (FIXTURES_DIR / "selection_context_cases.json").read_text(encoding="utf-8")
        )
        actions = [
            {
                "type": "extractSelectionClip",
                "name": case["label"],
                "selectedText": case["selected_text"],
                "blockText": case["block_text"],
            }
            for case in fixture["abbreviation_cases"]
        ]
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=183",
            actions=actions,
        )

        for case in fixture["abbreviation_cases"]:
            extracted = outcome["selectionResults"][case["label"]]
            assert extracted is not None, f"Case {case['label']} returned null"
            assert extracted["context_sentence"] == case["expected_sentence"], (
                f"{case['label']}: prematurely split abbreviation -> got {extracted['context_sentence']!r}"
            )
            assert extracted["highlight_start"] == case["expected_start"]
            assert extracted["highlight_end"] == case["expected_end"]
            assert (
                extracted["context_sentence"][
                    extracted["highlight_start"] : extracted["highlight_end"]
                ]
                == case["selected_text"]
            )

    def test_page_selection_extraction_returns_context_metadata_and_viewport_bounds(self) -> None:
        block = (
            "Early environmental sensors were bulky and expensive to deploy. "
            "Smartphone sensors have become ubiquitous in modern urban infrastructure monitoring. "
            "Cities now collect real-time noise data at minimal cost."
        )
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=18101",
            html=(
                "<html><head><title>剑18 Test 1 阅读真题 - 新东方在线雅思</title></head>"
                f"<body><h1>剑18 Test 1</h1><p>{block}</p></body></html>"
            ),
            actions=[
                {
                    "type": "setSelection",
                    "selectedText": "ubiquitous",
                    "blockText": block,
                    "rect": {"x": 210, "y": 320, "width": 84, "height": 18},
                },
                {"type": "extractSelectionFromDOM", "name": "active_selection"},
            ],
        )

        extracted = outcome["selectionResults"]["active_selection"]
        assert extracted is not None
        assert extracted["selected_text"] == "ubiquitous"
        assert (
            extracted["context_sentence"]
            == "Smartphone sensors have become ubiquitous in modern urban infrastructure monitoring."
        )
        assert extracted["highlight_start"] == 31
        assert extracted["highlight_end"] == 41
        assert (
            extracted["context_sentence"][extracted["highlight_start"] : extracted["highlight_end"]]
            == "ubiquitous"
        )
        assert extracted["skill"] == "reading"
        assert "剑18 Test 1" in extracted["source_test"]
        assert "/ielts/read/answer" in extracted["source_url"]
        rect = extracted["rect"]
        assert isinstance(rect, dict)
        assert rect["width"] > 0 and rect["height"] > 0
        assert rect["x"] == 210 and rect["y"] == 320

    def test_mid_word_drag_slips_snap_cleanly_to_word_boundaries(self) -> None:
        instinct_sentence = (
            "Alternative explorations – where experimentation and human instinct lead to progress "
            "and new ideas – are effectively discouraged."
        )
        deterred_sentence = (
            "Meanwhile, staff are deterred from experimenting and using their own 33, "
            "and are therefore prevented from achieving innovation. Next sentence starts here."
        )
        quote_sentence = (
            "'One way of learning about a job is \"legitimate peripheral participation\" – "
            "a novice stands next to experts and learns by observation."
        )
        hyphen_sentence = "The study demonstrates that bears are capable of agile and thought-out behaviours."

        cases = [
            # Trailing 1-letter & 2-letter accidental overshoot across space into next word
            ("trailing_one_letter", "instinct l", instinct_sentence, "instinct", instinct_sentence),
            ("trailing_two_letters", "instinct le", instinct_sentence, "instinct", instinct_sentence),
            # Leading 1-letter & 2-letter accidental overshoot from previous word
            ("leading_one_letter", "n instinct", instinct_sentence, "instinct", instinct_sentence),
            ("leading_two_letters", "an instinct", instinct_sentence, "instinct", instinct_sentence),
            # Simultaneous leading + trailing 1-letter overshoot
            ("both_sides_overshoot", "n instinct l", instinct_sentence, "instinct", instinct_sentence),
            # Partial-word undershoot snaps outward to complete word
            ("single_word_tail_undershoot", "instinc", instinct_sentence, "instinct", instinct_sentence),
            ("single_word_head_undershoot", "nstinct", instinct_sentence, "instinct", instinct_sentence),
            ("phrase_tail_undershoot", "deterred fro", deterred_sentence, "deterred from", deterred_sentence.split(". Next")[0] + "."),
            ("phrase_head_undershoot", "uman instinct", instinct_sentence, "human instinct", instinct_sentence),
            ("hyphen_compound_undershoot", "thought-o", hyphen_sentence, "thought-out", hyphen_sentence),
            # Trailing overshoot across sentence-ending period keeps single sentence context
            (
                "overshoot_across_period",
                "innovation. N",
                deterred_sentence,
                "innovation",
                "Meanwhile, staff are deterred from experimenting and using their own 33, and are therefore prevented from achieving innovation.",
            ),
            # Stray edge punctuation on words / unbalanced quotes trimmed; balanced quotes preserved
            (
                "single_word_trailing_period",
                "innovation.",
                deterred_sentence,
                "innovation",
                "Meanwhile, staff are deterred from experimenting and using their own 33, and are therefore prevented from achieving innovation.",
            ),
            (
                "unbalanced_leading_quote",
                '"legitimate peripheral',
                quote_sentence,
                "legitimate peripheral",
                quote_sentence,
            ),
            (
                "unbalanced_trailing_quote",
                'participation"',
                quote_sentence,
                "participation",
                quote_sentence,
            ),
            (
                "balanced_quotes_preserved",
                '"legitimate peripheral participation"',
                quote_sentence,
                '"legitimate peripheral participation"',
                quote_sentence,
            ),
            # Clean words & multi-word phrases stay untouched
            (
                "clean_phrase_untouched",
                "deterred from",
                deterred_sentence,
                "deterred from",
                "Meanwhile, staff are deterred from experimenting and using their own 33, and are therefore prevented from achieving innovation.",
            ),
        ]

        actions = [
            {
                "type": "extractSelectionClip",
                "name": name,
                "selectedText": sel,
                "blockText": block,
            }
            for name, sel, block, _, _ in cases
        ]
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4217",
            actions=actions,
        )

        for name, _, _, expected_sel, expected_sentence in cases:
            extracted = outcome["selectionResults"][name]
            assert extracted is not None, f"{name} returned null"
            assert extracted["selected_text"] == expected_sel, (
                f"{name}: expected selected_text={expected_sel!r}, got {extracted['selected_text']!r}"
            )
            assert extracted["context_sentence"] == expected_sentence, (
                f"{name}: expected context_sentence={expected_sentence!r}, got {extracted['context_sentence']!r}"
            )
            slice_text = extracted["context_sentence"][
                extracted["highlight_start"] : extracted["highlight_end"]
            ]
            assert slice_text == expected_sel, (
                f"{name}: highlight slice {slice_text!r} != {expected_sel!r}"
            )

    def test_empty_or_collapsed_page_selection_returns_null_cleanly(self) -> None:
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=18101",
            html="<html><head><title>剑18 Test 1</title></head><body><p>Sample passage.</p></body></html>",
            actions=[
                {"type": "setSelection", "collapsed": True},
                {"type": "extractSelectionFromDOM", "name": "empty_selection"},
            ],
        )

        assert outcome["selectionResults"]["empty_selection"] is None

    def test_sticky_source_test_survives_many_answer_saves_and_cleans_seo_titles(self) -> None:
        block = "The study demonstrates that bears are capable of agile and thought-out behaviours."
        actions: list[dict[str, Any]] = [
            {
                "type": "xhr",
                "url": "/chuguoapi/ielts/question/getQuestionData?id=4217&labelId=1097",
                "responseBody": {
                    "code": 0,
                    "data": {"questionInfo": {"questionName": "Test 1 Passage 1", "serialNumber": "ielts--app_c16_yd_t1_p1"}},
                },
            },
            {
                "type": "xhr",
                "url": "/chuguoapi/ielts/label/getIeltsTreeName?questionCode=ielts--app_c16_yd_t1_p1",
                "responseBody": {"code": 0, "data": {"ieltsTreeName": "剑16"}},
            },
        ]
        # Fire 20 per-question answer saves that previously evicted getIeltsTreeName & getQuestionData
        for i in range(1, 21):
            actions.append(
                {
                    "type": "xhr",
                    "method": "POST",
                    "url": f"/chuguoapi/ielts/study/submitSingleUserAnswer?seq={i}",
                    "responseBody": {"code": 0, "data": {"ok": True}},
                }
            )
        actions.extend(
            [
                {
                    "type": "setSelection",
                    "selectedText": "agile",
                    "blockText": block,
                    "rect": {"x": 160, "y": 240, "width": 44, "height": 18},
                },
                {"type": "extractSelectionFromDOM", "name": "after_many_answers"},
                {
                    "type": "pushState",
                    "url": "/ielts/read/4217.html",
                    "html": f"<html><head><title>剑16  Test 1 Passage 1答案及解析_雅思阅读练习「新东方雅思官方网校」</title></head><body><p>{block}</p></body></html>",
                },
                {"type": "extractSelectionFromDOM", "name": "on_detail_page"},
            ]
        )

        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4217&label=1097&source=order",
            html=(
                "<html><head><title>出国留学英语考试培训_托福网课_雅思辅导_GRE_GMAT_SAT_ACT_新东方在线出国留学</title></head>"
                f"<body><p>{block}</p></body></html>"
            ),
            actions=actions,
        )

        assert outcome["selectionResults"]["after_many_answers"]["source_test"] == "剑16 Test 1 Passage 1"
        assert outcome["selectionResults"]["on_detail_page"]["source_test"] == "剑16 Test 1 Passage 1"

    def test_end_summary_route_does_not_misfire_before_result_route(self) -> None:
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/end/?label=1097&id=4217&source=order&test=88991",
            html="<html><head><title>出国留学英语考试培训</title></head><body><div>答题结果</div></body></html>",
            actions=[
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=88991",
                    "responseBody": {"code": 0, "data": {"correctCount": 12, "subQuestionCount": 13}},
                },
                {"type": "advance", "ms": 5000},
                {"type": "checkpoint", "name": "after_end_page"},
                {
                    "type": "pushState",
                    "url": "/ielts/read/result/?id=4217&test=88991&source=order",
                    "html": "<html><head><title>剑16 Test 1 Passage 1</title></head><body><div>Result</div></body></html>",
                },
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=88991",
                    "responseBody": {"code": 0, "data": {"correctCount": 12, "subQuestionCount": 13}},
                },
                {"type": "advance", "ms": 1500},
                {"type": "checkpoint", "name": "after_result_page"},
            ],
        )
        assert outcome["checkpoints"]["after_end_page"]["messageCount"] == 0
        assert outcome["checkpoints"]["after_result_page"]["messageCount"] == 1
        fp, _ = _extract_auto_capture_parts(outcome["autoCaptureMessages"][0])
        assert "88991" in fp

    def test_local_passage_highlights_share_canonical_key_across_answer_result_and_detail(self) -> None:
        block = "One reason for this is that they have up to 11 centimetres of fat underneath their skin."
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4217&label=1097&source=order",
            html=f"<html><head><title>剑16 Test 1 Passage 1</title></head><body><p>{block}</p></body></html>",
            actions=[
                {
                    "type": "setSelection",
                    "selectedText": "up to 11 centimetres of fat",
                    "blockText": block,
                },
                {"type": "highlightSelection", "name": "hl_added"},
                {"type": "pushState", "url": "/ielts/read/result/?id=4217&test=88991&source=order"},
                {"type": "getHighlightState", "name": "on_result"},
                {"type": "pushState", "url": "/ielts/read/4217.html"},
                {"type": "getHighlightState", "name": "on_detail"},
                {"type": "clearHighlights", "name": "cleared"},
                {"type": "getHighlightState", "name": "after_clear"},
            ],
        )
        assert outcome["selectionResults"]["hl_added"]["ok"] is True
        assert outcome["selectionResults"]["hl_added"]["count"] == 1
        assert outcome["selectionResults"]["on_result"]["count"] == 1
        assert outcome["selectionResults"]["on_detail"]["count"] == 1
        assert outcome["selectionResults"]["cleared"]["ok"] is True
        assert outcome["selectionResults"]["after_clear"]["count"] == 0

    def test_spa_passage_transition_retains_pre_pushstate_next_data_and_combines_tree_name(
        self,
    ) -> None:
        seo_title = "出国留学英语考试培训_托福网课_雅思辅导_GRE_GMAT_SAT_ACT_新东方在线出国留学"
        p1_block = "The study demonstrates that bears are capable of agile and thought-out behaviours."
        p2_block = (
            "A The pyramids are the most famous monuments of ancient Egypt "
            "and still hold enormous interest for people in the present day."
        )
        stale_ssr_p1 = {
            "page": "/ielts/read/answer",
            "query": {"id": "4217", "label": "1097", "source": "order"},
            "props": {
                "pageProps": {
                    "question": {
                        "id": "4217",
                        "ieltsName": "剑16  Test 1 Passage 1",
                        "questionName": "Test 1 Passage 1",
                        "category": "read",
                        "serialNumber": "ielts--app_c16_yd_t1_p1",
                    }
                }
            },
        }

        # Case A: /_next/data/...?id=4218 arrives BEFORE pushState with questionName only (no ieltsName),
        # and only getIeltsTreeName ("剑16") arrives AFTER pushState -> must combine to "剑16 Test 1 Passage 2".
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4217&label=1097&source=order",
            html=f"<html><head><title>{seo_title}</title></head><body><p>{p1_block}</p></body></html>",
            next_data=stale_ssr_p1,
            actions=[
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/question/getQuestionData?id=4217&labelId=1097",
                    "responseBody": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "id": "4217",
                                "questionName": "Test 1 Passage 1",
                                "serialNumber": "ielts--app_c16_yd_t1_p1",
                            }
                        },
                    },
                },
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/label/getIeltsTreeName?questionCode=ielts--app_c16_yd_t1_p1",
                    "responseBody": {"code": 0, "data": {"ieltsTreeName": "剑16"}},
                },
                {
                    "type": "setSelection",
                    "selectedText": "agile",
                    "blockText": p1_block,
                },
                {"type": "extractSelectionFromDOM", "name": "passage1_before_nav"},
                # Next.js SPA fetches /_next/data/ for Passage 2 BEFORE calling history.pushState
                {
                    "type": "fetch",
                    "url": "/_next/data/build2026/ielts/read/answer.json?id=4218&label=1097&source=order",
                    "responseBody": {
                        "pageProps": {
                            "question": {
                                "id": "4218",
                                "questionName": "Test 1 Passage 2",
                                "category": "read",
                                "serialNumber": "ielts--app_c16_yd_t1_p2",
                            }
                        }
                    },
                },
                {
                    "type": "pushState",
                    "url": "/ielts/read/answer/?id=4218&label=1097&source=order",
                    "html": f"<html><head><title>{seo_title}</title></head><body><p>{p2_block}</p></body></html>",
                },
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/label/getIeltsTreeName?questionCode=ielts--app_c16_yd_t1_p2",
                    "responseBody": {"code": 0, "data": {"ieltsTreeName": "剑16"}},
                },
                {
                    "type": "setSelection",
                    "selectedText": "monuments",
                    "blockText": p2_block,
                },
                {"type": "extractSelectionFromDOM", "name": "passage2_after_nav"},
                # Navigating back to Passage 1 via popstate must still resolve Passage 1 cleanly
                {
                    "type": "popstate",
                    "url": "/ielts/read/answer/?id=4217&label=1097&source=order",
                    "html": f"<html><head><title>{seo_title}</title></head><body><p>{p1_block}</p></body></html>",
                },
                {
                    "type": "setSelection",
                    "selectedText": "agile",
                    "blockText": p1_block,
                },
                {"type": "extractSelectionFromDOM", "name": "passage1_after_back"},
            ],
        )

        assert outcome["selectionResults"]["passage1_before_nav"]["source_test"] == "剑16 Test 1 Passage 1"
        assert outcome["selectionResults"]["passage2_after_nav"]["source_test"] == "剑16 Test 1 Passage 2"
        assert outcome["selectionResults"]["passage1_after_back"]["source_test"] == "剑16 Test 1 Passage 1"

    def test_spa_catalog_to_passage_with_pre_pushstate_next_data_resolves_full_passage_name(
        self,
    ) -> None:
        seo_title = "出国留学英语考试培训_托福网课_雅思辅导_GRE_GMAT_SAT_ACT_新东方在线出国留学"
        p2_block = (
            "These grand, impressive tributes to the memory of the Egyptian kings "
            "have become linked with the country."
        )
        listen_block = "The local heritage centre opens every Tuesday morning at nine."
        catalog_ssr = {
            "page": "/ielts/practice/read",
            "query": {},
            "props": {"pageProps": {}},
        }

        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/practice/read/",
            html=f"<html><head><title>雅思阅读真题列表</title></head><body><h1>雅思阅读真题</h1></body></html>",
            next_data=catalog_ssr,
            actions=[
                # 1. Catalog -> Passage 2 answer page with pre-pushState /_next/data/ carrying ieltsName
                {
                    "type": "fetch",
                    "url": "/_next/data/build2026/ielts/read/answer.json?id=4218&label=1097&source=order",
                    "responseBody": {
                        "pageProps": {
                            "question": {
                                "id": "4218",
                                "ieltsName": "剑16  Test 1 Passage 2",
                                "questionName": "Test 1 Passage 2",
                                "category": "read",
                                "serialNumber": "ielts--app_c16_yd_t1_p2",
                            }
                        }
                    },
                },
                {
                    "type": "pushState",
                    "url": "/ielts/read/answer/?id=4218&label=1097&source=order",
                    "html": f"<html><head><title>{seo_title}</title></head><body><p>{p2_block}</p></body></html>",
                },
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/label/getIeltsTreeName?labelId=1097",
                    "responseBody": {"code": 0, "data": {"ieltsTreeName": "剑16"}},
                },
                {
                    "type": "setSelection",
                    "selectedText": "tributes",
                    "blockText": p2_block,
                },
                {"type": "extractSelectionFromDOM", "name": "catalog_to_answer"},
                {"type": "manualCapture", "name": "answer_capture"},
                # 2. Listening lyric route via /_next/data/.../ielts/listen/lyric.json?id=3100
                {
                    "type": "fetch",
                    "url": "/_next/data/build2026/ielts/listen/lyric.json?id=3100",
                    "responseBody": {
                        "pageProps": {
                            "question": {
                                "id": "3100",
                                "ieltsName": "剑16 Test 1 Part 2",
                                "questionName": "Test 1 Part 2",
                                "category": "listen",
                                "serialNumber": "ielts--app_c16_tl_t1_p2",
                            }
                        }
                    },
                },
                {
                    "type": "pushState",
                    "url": "/ielts/listen/lyric/?id=3100",
                    "html": f"<html><head><title>{seo_title}</title></head><body><p>{listen_block}</p></body></html>",
                },
                {
                    "type": "setSelection",
                    "selectedText": "heritage centre",
                    "blockText": listen_block,
                },
                {"type": "extractSelectionFromDOM", "name": "listening_lyric"},
                # 3. Detail HTML route via /_next/data/.../ielts/read/4219.json
                {
                    "type": "fetch",
                    "url": "/_next/data/build2026/ielts/read/4219.json",
                    "responseBody": {
                        "pageProps": {
                            "question": {
                                "id": "4219",
                                "ieltsName": "剑16  Test 1 Passage 3",
                                "questionName": "Test 1 Passage 3",
                                "category": "read",
                            }
                        }
                    },
                },
                {
                    "type": "pushState",
                    "url": "/ielts/read/4219.html",
                    "html": f"<html><head><title>{seo_title}</title></head><body><p>{p2_block}</p></body></html>",
                },
                {
                    "type": "setSelection",
                    "selectedText": "tributes",
                    "blockText": p2_block,
                },
                {"type": "extractSelectionFromDOM", "name": "detail_json_route"},
            ],
        )

        assert outcome["selectionResults"]["catalog_to_answer"]["source_test"] == "剑16 Test 1 Passage 2"
        assert outcome["captures"]["answer_capture"]["dom"]["title"] == "剑16 Test 1 Passage 2"
        assert outcome["selectionResults"]["listening_lyric"]["source_test"] == "剑16 Test 1 Part 2"
        assert outcome["selectionResults"]["listening_lyric"]["skill"] == "listening"
        assert outcome["selectionResults"]["detail_json_route"]["source_test"] == "剑16 Test 1 Passage 3"

    def test_partial_sticky_tree_name_combines_with_dom_title_instead_of_short_circuiting(
        self,
    ) -> None:
        seo_title = "出国留学英语考试培训_托福网课_雅思辅导_GRE_GMAT_SAT_ACT_新东方在线出国留学"
        p2_block = "A The pyramids are the most famous monuments of ancient Egypt."

        # 1. Partial stickyMeta (treeName="剑16", questionName="") + nested Koolearn DOM title bar
        dom_nested_html = (
            f"<html><head><title>{seo_title}</title></head><body>"
            '<div class="style_content-area__X1y2Z">'
            '<div class="style_title__A3b4C"><span class="style_text1__D5e6F">Test 1 Passage 2</span></div>'
            "</div>"
            f"<h1>The Step Pyramid of Djoser</h1><p>{p2_block}</p></body></html>"
        )
        outcome_dom = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4218&label=1097&source=order",
            html=dom_nested_html,
            actions=[
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/label/getIeltsTreeName?labelId=1097",
                    "responseBody": {"code": 0, "data": {"ieltsTreeName": "剑16"}},
                },
                {
                    "type": "setSelection",
                    "selectedText": "monuments",
                    "blockText": p2_block,
                },
                {"type": "extractSelectionFromDOM", "name": "from_nested_title_bar"},
            ],
        )
        assert (
            outcome_dom["selectionResults"]["from_nested_title_bar"]["source_test"]
            == "剑16 Test 1 Passage 2"
        )

        # 2. Partial stickyMeta (treeName="剑16") + header-left title bar
        dom_header_html = (
            f"<html><head><title>{seo_title}</title></head><body>"
            '<div class="style_header-left__Q9w8E">Test 1 Passage 2</div>'
            f"<p>{p2_block}</p></body></html>"
        )
        outcome_header = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4218&label=1097&source=order",
            html=dom_header_html,
            actions=[
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/label/getIeltsTreeName?labelId=1097",
                    "responseBody": {"code": 0, "data": {"ieltsTreeName": "剑16"}},
                },
                {
                    "type": "setSelection",
                    "selectedText": "monuments",
                    "blockText": p2_block,
                },
                {"type": "extractSelectionFromDOM", "name": "from_header_left"},
            ],
        )
        assert (
            outcome_header["selectionResults"]["from_header_left"]["source_test"]
            == "剑16 Test 1 Passage 2"
        )

        # 3. Partial stickyMeta (treeName="剑16") + unrelated passage prose <h1> must NOT corrupt into "剑16 The Step Pyramid..."
        prose_only_html = (
            f"<html><head><title>{seo_title}</title></head><body>"
            "<h1>The Step Pyramid of Djoser</h1>"
            f"<p>{p2_block}</p></body></html>"
        )
        outcome_prose = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4218&label=1097&source=order",
            html=prose_only_html,
            actions=[
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/label/getIeltsTreeName?labelId=1097",
                    "responseBody": {"code": 0, "data": {"ieltsTreeName": "剑16"}},
                },
                {
                    "type": "setSelection",
                    "selectedText": "monuments",
                    "blockText": p2_block,
                },
                {"type": "extractSelectionFromDOM", "name": "prose_heading_ignored"},
            ],
        )
        assert outcome_prose["selectionResults"]["prose_heading_ignored"]["source_test"] == "剑16"

    def test_cross_passage_isolation_prevents_stale_passage1_metadata_leaking_into_passage2(
        self,
    ) -> None:
        seo_title = "出国留学英语考试培训_托福网课_雅思辅导_GRE_GMAT_SAT_ACT_新东方在线出国留学"
        p1_block = "One reason for this is that they have up to 11 centimetres of fat underneath their skin."
        p2_block = "A The pyramids are the most famous monuments of ancient Egypt."
        stale_ssr_p1 = {
            "page": "/ielts/read/[questionCode]",
            "query": {"id": "4217"},
            "props": {
                "pageProps": {
                    "question": {
                        "id": "4217",
                        "ieltsName": "剑16  Test 1 Passage 1",
                        "questionName": "Test 1 Passage 1",
                        "category": "read",
                        "serialNumber": "ielts--app_c16_yd_t1_p1",
                    }
                }
            },
        }

        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4217&label=1097&source=order",
            html=f"<html><head><title>{seo_title}</title></head><body><p>{p1_block}</p></body></html>",
            next_data=stale_ssr_p1,
            actions=[
                {
                    "type": "fetch",
                    "url": "/_next/data/build2026/ielts/read/answer.json?id=4217&label=1097&source=order",
                    "responseBody": {
                        "pageProps": {
                            "question": {
                                "id": "4217",
                                "ieltsName": "剑16  Test 1 Passage 1",
                                "questionName": "Test 1 Passage 1",
                                "category": "read",
                                "serialNumber": "ielts--app_c16_yd_t1_p1",
                            }
                        }
                    },
                },
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/question/getQuestionData?id=4217&labelId=1097",
                    "responseBody": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "id": "4217",
                                "questionName": "Test 1 Passage 1",
                                "serialNumber": "ielts--app_c16_yd_t1_p1",
                            }
                        },
                    },
                },
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/label/getIeltsTreeName?questionCode=ielts--app_c16_yd_t1_p1",
                    "responseBody": {"code": 0, "data": {"ieltsTreeName": "剑16"}},
                },
                # Navigate to Passage 2 (?id=4218) with NO Passage 2 network data yet
                {
                    "type": "pushState",
                    "url": "/ielts/read/answer/?id=4218&label=1097&source=order",
                    "html": f"<html><head><title>{seo_title}</title></head><body><p>{p2_block}</p></body></html>",
                },
                # Simulate late-arriving stale Passage 1 responses AFTER pushState to Passage 2
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/label/getIeltsTreeName?questionCode=ielts--app_c16_yd_t1_p1",
                    "responseBody": {"code": 0, "data": {"ieltsTreeName": "剑16"}},
                },
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/question/getQuestionData?id=4217&labelId=1097",
                    "responseBody": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "id": "4217",
                                "ieltsName": "剑16 Test 1 Passage 1",
                                "questionName": "Test 1 Passage 1",
                                "serialNumber": "ielts--app_c16_yd_t1_p1",
                            }
                        },
                    },
                },
                {
                    "type": "setSelection",
                    "selectedText": "monuments",
                    "blockText": p2_block,
                },
                {"type": "extractSelectionFromDOM", "name": "passage2_without_p2_data"},
                # Also verify HTML detail route /ielts/read/4218.html rejects stale dynamic-route __NEXT_DATA__ for 4217
                {
                    "type": "pushState",
                    "url": "/ielts/read/4218.html",
                    "html": f"<html><head><title>{seo_title}</title></head><body><p>{p2_block}</p></body></html>",
                },
                {
                    "type": "setSelection",
                    "selectedText": "monuments",
                    "blockText": p2_block,
                },
                {"type": "extractSelectionFromDOM", "name": "detail_4218_without_p2_data"},
            ],
        )

        p2_source = outcome["selectionResults"]["passage2_without_p2_data"]["source_test"]
        assert "Passage 1" not in p2_source
        assert p2_source == ""

        detail_source = outcome["selectionResults"]["detail_4218_without_p2_data"]["source_test"]
        assert "Passage 1" not in detail_source
        assert detail_source == ""

    def test_next_data_html_json_build_id_report_index_and_case_normalization(self) -> None:
        seo_title = "出国留学英语考试培训_托福网课_雅思辅导_GRE_GMAT_SAT_ACT_新东方在线出国留学"
        sample_block = "A The pyramids are the most famous monuments of ancient Egypt."

        # 1. Real Next.js .html.json + ?questionCode=4219.html + buildId containing "read" + /write/report/index.json + case mismatch + pp.data
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/practice/read/",
            html=f"<html><head><title>{seo_title}</title></head><body><p>{sample_block}</p></body></html>",
            actions=[
                # (a) .html.json with ?questionCode=4219.html -> /ielts/read/4219.html
                {
                    "type": "fetch",
                    "url": "/_next/data/build2026/ielts/read/4219.html.json?questionCode=4219.html",
                    "responseBody": {
                        "pageProps": {
                            "question": {
                                "id": "4219",
                                "ieltsName": "剑16  Test 1 Passage 3",
                                "questionName": "Test 1 Passage 3",
                                "category": "read",
                            }
                        }
                    },
                },
                {
                    "type": "pushState",
                    "url": "/ielts/read/4219.html",
                    "html": f"<html><head><title>{seo_title}</title></head><body><p>{sample_block}</p></body></html>",
                },
                {"type": "setSelection", "selectedText": "monuments", "blockText": sample_block},
                {"type": "extractSelectionFromDOM", "name": "html_json_route"},
                # (b) buildId containing "read" on a listening route -> must NOT derive "read:3100"
                {
                    "type": "fetch",
                    "url": "/_next/data/read-2026/ielts/listen/answer.json?id=3100",
                    "responseBody": {
                        "pageProps": {
                            "question": {
                                "id": "3100",
                                "ieltsName": "剑16 Test 1 Part 2",
                                "questionName": "Test 1 Part 2",
                                "category": "listen",
                            }
                        }
                    },
                },
                {
                    "type": "pushState",
                    "url": "/ielts/listen/answer/?id=3100",
                    "html": f"<html><head><title>{seo_title}</title></head><body><p>{sample_block}</p></body></html>",
                },
                {"type": "setSelection", "selectedText": "monuments", "blockText": sample_block},
                {"type": "extractSelectionFromDOM", "name": "build_id_with_read"},
                # (c) /write/report/index.json?reportId=55 -> must derive write:result:55, not write:report:index
                {
                    "type": "fetch",
                    "url": "/_next/data/build2026/ielts/write/report/index.json?reportId=55",
                    "responseBody": {
                        "pageProps": {
                            "question": {
                                "ieltsName": "剑16 Test 1 Task 2",
                                "questionName": "Test 1 Task 2",
                                "category": "write",
                            }
                        }
                    },
                },
                {
                    "type": "pushState",
                    "url": "/ielts/write/report/?reportId=55",
                    "html": f"<html><head><title>{seo_title}</title></head><body><p>{sample_block}</p></body></html>",
                },
                {"type": "setSelection", "selectedText": "monuments", "blockText": sample_block},
                {"type": "extractSelectionFromDOM", "name": "write_report_index"},
                # (d) Case mismatch (ABC123.json vs ?id=ABC123) + pageProps.data.question fallback
                {
                    "type": "fetch",
                    "url": "/_next/data/build2026/ielts/read/ABC123.json",
                    "responseBody": {
                        "pageProps": {
                            "data": {
                                "question": {
                                    "id": "ABC123",
                                    "ieltsName": "剑17 Test 2 Passage 1",
                                    "questionName": "Test 2 Passage 1",
                                    "category": "read",
                                }
                            }
                        }
                    },
                },
                {
                    "type": "pushState",
                    "url": "/ielts/read/answer/?id=ABC123",
                    "html": f"<html><head><title>{seo_title}</title></head><body><p>{sample_block}</p></body></html>",
                },
                {"type": "setSelection", "selectedText": "monuments", "blockText": sample_block},
                {"type": "extractSelectionFromDOM", "name": "case_normalized_pp_data"},
            ],
        )

        assert outcome["selectionResults"]["html_json_route"]["source_test"] == "剑16 Test 1 Passage 3"
        assert outcome["selectionResults"]["build_id_with_read"]["source_test"] == "剑16 Test 1 Part 2"
        assert outcome["selectionResults"]["write_report_index"]["source_test"] == "剑16 Test 1 Task 2"
        assert (
            outcome["selectionResults"]["case_normalized_pp_data"]["source_test"]
            == "剑17 Test 2 Passage 1"
        )

        # 2. SSR __NEXT_DATA__ with questionCode="4219.html" must match /ielts/read/4219.html
        ssr_outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/4219.html",
            html=f"<html><head><title>{seo_title}</title></head><body><p>{sample_block}</p></body></html>",
            next_data={
                "page": "/ielts/read/[questionCode]",
                "query": {"questionCode": "4219.html"},
                "props": {
                    "pageProps": {
                        "question": {
                            "id": "4219",
                            "ieltsName": "剑16 Test 1 Passage 3",
                            "questionName": "Test 1 Passage 3",
                        }
                    }
                },
            },
            actions=[
                {"type": "setSelection", "selectedText": "monuments", "blockText": sample_block},
                {"type": "extractSelectionFromDOM", "name": "ssr_html_question_code"},
            ],
        )
        assert (
            ssr_outcome["selectionResults"]["ssr_html_question_code"]["source_test"]
            == "剑16 Test 1 Passage 3"
        )

    def test_result_id_takes_priority_over_shared_label_id_and_catalog_routes_never_collide(
        self,
    ) -> None:
        seo_title = "出国留学英语考试培训_托福网课_雅思辅导_GRE_GMAT_SAT_ACT_新东方在线出国留学"
        block = "A The pyramids are the most famous monuments of ancient Egypt."

        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?labelId=1097&test=88991",
            html=f"<html><head><title>{seo_title}</title></head><body><p>{block}</p></body></html>",
            actions=[
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/question/getQuestionData?testResultId=88991&labelId=1097",
                    "responseBody": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "ieltsName": "剑16 Test 1 Passage 1",
                                "questionName": "Test 1 Passage 1",
                                "category": "read",
                            }
                        },
                    },
                },
                {"type": "setSelection", "selectedText": "monuments", "blockText": block},
                {"type": "extractSelectionFromDOM", "name": "result_88991"},
                # Navigate to Passage 2 result sharing the SAME labelId=1097 but different test=88992
                {
                    "type": "pushState",
                    "url": "/ielts/read/result/?labelId=1097&test=88992",
                    "html": f"<html><head><title>{seo_title}</title></head><body><p>{block}</p></body></html>",
                },
                {"type": "setSelection", "selectedText": "monuments", "blockText": block},
                {"type": "extractSelectionFromDOM", "name": "result_88992_before_data"},
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/question/getQuestionData?testResultId=88992&labelId=1097",
                    "responseBody": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "ieltsName": "剑16 Test 1 Passage 2",
                                "questionName": "Test 1 Passage 2",
                                "category": "read",
                            }
                        },
                    },
                },
                {"type": "setSelection", "selectedText": "monuments", "blockText": block},
                {"type": "extractSelectionFromDOM", "name": "result_88992_after_data"},
            ],
        )

        assert outcome["selectionResults"]["result_88991"]["source_test"] == "剑16 Test 1 Passage 1"
        assert outcome["selectionResults"]["result_88992_before_data"]["source_test"] == ""
        assert (
            outcome["selectionResults"]["result_88992_after_data"]["source_test"]
            == "剑16 Test 1 Passage 2"
        )

    def test_get_question_by_code_resolves_full_passage_name_on_numeric_id_route(self) -> None:
        seo_title = "出国留学英语考试培训_托福网课_雅思辅导_GRE_GMAT_SAT_ACT_新东方在线出国留学"
        block = "A The pyramids are the most famous monuments of ancient Egypt."

        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4218&label=1097&source=order",
            html=f"<html><head><title>{seo_title}</title></head><body><p>{block}</p></body></html>",
            actions=[
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/label/getIeltsTreeName?labelId=1097",
                    "responseBody": {"code": 0, "data": {"ieltsTreeName": "剑16"}},
                },
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/mockTest/question/getQuestionByCode?questionCode=ielts--app_c16_yd_t1_p2",
                    "responseBody": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "questionName": "Test 1 Passage 2",
                                "serialNumber": "ielts--app_c16_yd_t1_p2",
                                "category": "read",
                            }
                        },
                    },
                },
                {"type": "setSelection", "selectedText": "monuments", "blockText": block},
                {"type": "extractSelectionFromDOM", "name": "after_get_question_by_code"},
            ],
        )

        assert (
            outcome["selectionResults"]["after_get_question_by_code"]["source_test"]
            == "剑16 Test 1 Passage 2"
        )

    def test_strict_isolation_for_ssr_result_dynamic_serial_label_skill_async_fetch_and_lru(
        self,
    ) -> None:
        seo_title = "出国留学英语考试培训_托福网课_雅思辅导_GRE_GMAT_SAT_ACT_新东方在线出国留学"
        block = "A The pyramids are the most famous monuments of ancient Egypt."

        # (a) SSR from /ielts/read/result/?test=88991 must NOT leak into ?test=88992
        res_ssr = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?test=88991",
            html=f"<html><head><title>{seo_title}</title></head><body><p>{block}</p></body></html>",
            next_data={
                "page": "/ielts/read/result",
                "query": {"test": "88991"},
                "props": {
                    "pageProps": {
                        "question": {
                            "ieltsName": "剑16 Test 1 Passage 1",
                            "questionName": "Test 1 Passage 1",
                        }
                    }
                },
            },
            actions=[
                {
                    "type": "pushState",
                    "url": "/ielts/read/result/?test=88992",
                    "html": f"<html><head><title>{seo_title}</title></head><body><p>{block}</p></body></html>",
                },
                {"type": "setSelection", "selectedText": "monuments", "blockText": block},
                {"type": "extractSelectionFromDOM", "name": "new_result"},
            ],
        )
        assert res_ssr["selectionResults"]["new_result"]["source_test"] == ""

        # (b) Dynamic SSR /ielts/read/[questionCode] must NOT leak into /ielts/read/result/?test=88992
        dyn_ssr = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/4217.html",
            html=f"<html><head><title>{seo_title}</title></head><body><p>{block}</p></body></html>",
            next_data={
                "page": "/ielts/read/[questionCode]",
                "query": {"questionCode": "4217.html"},
                "props": {
                    "pageProps": {
                        "question": {
                            "id": "4217",
                            "ieltsName": "剑16 Test 1 Passage 1",
                        }
                    }
                },
            },
            actions=[
                {
                    "type": "pushState",
                    "url": "/ielts/read/result/?test=88992",
                    "html": f"<html><head><title>{seo_title}</title></head><body><p>{block}</p></body></html>",
                },
                {"type": "setSelection", "selectedText": "monuments", "blockText": block},
                {"type": "extractSelectionFromDOM", "name": "result_after_dynamic"},
            ],
        )
        assert dyn_ssr["selectionResults"]["result_after_dynamic"]["source_test"] == ""

        # (c) Conflicting serialNumber, conflicting labelId, cross-skill questionData, delayed async fetch, LRU prefetching, and questionName non-downgrade
        prefetch_actions: list[dict[str, Any]] = [
            {
                "type": "fetch",
                "url": "/_next/data/build2026/ielts/read/answer.json?id=4218&label=1097&source=order",
                "responseBody": {
                    "pageProps": {
                        "question": {
                            "id": "4218",
                            "questionName": "Test 1 Passage 2",
                            "category": "read",
                            "serialNumber": "ielts--app_c16_yd_t1_p2",
                        }
                    }
                },
            },
            {
                "type": "xhr",
                "url": "/chuguoapi/ielts/label/getIeltsTreeName?questionCode=ielts--app_c16_yd_t1_p2",
                "responseBody": {"code": 0, "data": {"ieltsTreeName": "剑16"}},
            },
            # Late getIeltsTreeName for unknown serial from Book 15 -> must NOT corrupt Book 16 Passage 2
            {
                "type": "xhr",
                "url": "/chuguoapi/ielts/label/getIeltsTreeName?questionCode=ielts--app_c15_yd_t1_p1",
                "responseBody": {"code": 0, "data": {"ieltsTreeName": "剑15"}},
            },
            # Shorter questionName update -> must NOT downgrade "Test 1 Passage 2" to "Passage 2"
            {
                "type": "xhr",
                "url": "/chuguoapi/ielts/question/getQuestionData?id=4218&labelId=1097",
                "responseBody": {
                    "code": 0,
                    "data": {
                        "questionInfo": {
                            "id": "4218",
                            "questionName": "Passage 2",
                            "serialNumber": "ielts--app_c16_yd_t1_p2",
                        }
                    },
                },
            },
        ]
        # Prefetch 30 unrelated links -> must NOT evict active passage read:4218 from stickyMetaByKey
        for pid in range(9001, 9031):
            prefetch_actions.append(
                {
                    "type": "fetch",
                    "url": f"/_next/data/build2026/ielts/read/answer.json?id={pid}&label=1999",
                    "responseBody": {
                        "pageProps": {
                            "question": {
                                "id": str(pid),
                                "ieltsName": f"剑19 Test 1 Passage {pid}",
                                "category": "read",
                            }
                        }
                    },
                }
            )
        prefetch_actions.extend(
            [
                {"type": "setSelection", "selectedText": "monuments", "blockText": block},
                {"type": "extractSelectionFromDOM", "name": "p2_after_conflict_and_lru"},
                # Start an async fetch on read:4218 whose body resolves AFTER pushState to Book 17 (id=5100&label=1200)
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/label/getIeltsTreeName",
                    "deferBody": True,
                    "responseBody": {"code": 0, "data": {"ieltsTreeName": "剑16"}},
                },
                {
                    "type": "pushState",
                    "url": "/ielts/read/answer/?id=5100&label=1200&source=order",
                    "html": f"<html><head><title>{seo_title}</title></head><body><p>{block}</p></body></html>",
                },
                {"type": "resolveDeferredFetches"},
                # Also fire a late Book 16 labelId=1097 response on Book 17 (label=1200)
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/label/getIeltsTreeName?labelId=1097",
                    "responseBody": {"code": 0, "data": {"ieltsTreeName": "剑16"}},
                },
                {"type": "setSelection", "selectedText": "monuments", "blockText": block},
                {"type": "extractSelectionFromDOM", "name": "book17_isolated"},
                # Navigate to Listening result ?test=9981; a Reading getQuestionData must NOT leak into Listening
                {
                    "type": "pushState",
                    "url": "/ielts/listen/result/?test=9981",
                    "html": f"<html><head><title>{seo_title}</title></head><body><p>{block}</p></body></html>",
                },
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/question/getQuestionData?id=4217&labelId=1097",
                    "responseBody": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "id": "4217",
                                "ieltsName": "剑16 Test 1 Passage 1",
                                "category": "read",
                                "serialNumber": "ielts--app_c16_yd_t1_p1",
                            }
                        },
                    },
                },
                {"type": "setSelection", "selectedText": "monuments", "blockText": block},
                {"type": "extractSelectionFromDOM", "name": "listening_isolated_from_reading"},
            ]
        )

        iso = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4218&label=1097&source=order",
            html=f"<html><head><title>{seo_title}</title></head><body><p>{block}</p></body></html>",
            actions=prefetch_actions,
        )

        assert (
            iso["selectionResults"]["p2_after_conflict_and_lru"]["source_test"]
            == "剑16 Test 1 Passage 2"
        )
        assert iso["selectionResults"]["book17_isolated"]["source_test"] == ""
        assert iso["selectionResults"]["listening_isolated_from_reading"]["source_test"] == ""

    def test_prose_h1_and_question_headers_do_not_override_clean_page_title(self) -> None:
        block = "A The pyramids are the most famous monuments of ancient Egypt."
        html = (
            "<html><head><title>剑16 Test 1 Passage 2答案及解析_雅思阅读练习「新东方」</title></head>"
            "<body><h1>The Step Pyramid of Djoser</h1><h2>Questions 1-7</h2>"
            f"<p>{block}</p></body></html>"
        )
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/4218.html",
            html=html,
            actions=[
                {"type": "setSelection", "selectedText": "monuments", "blockText": block},
                {"type": "extractSelectionFromDOM", "name": "clean_page_title_wins"},
            ],
        )

        assert (
            outcome["selectionResults"]["clean_page_title_wins"]["source_test"]
            == "剑16 Test 1 Passage 2"
        )

    def test_cmd_s_quick_save_preserves_active_selection_popover_before_posting_clip(self) -> None:
        """Regression test: pressing Cmd+S in WKWebView must NOT post null to
        ieltsWorkbenchSelection before ieltsWorkbenchQuickSaveSelection, which
        previously wiped any note typed in the floating capture popover."""
        block = "Happiness could be achieved by leading a virtuous life."
        html = (
            "<html><head><title>剑16 Test 1 Part 4</title></head>"
            f"<body><p>{block}</p></body></html>"
        )
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/listen/answer/?id=4203",
            html=html,
            page_title="剑16 Test 1 Part 4",
            enable_selection_handlers=True,
            pure_mode=True,
            actions=[
                {"type": "setSelection", "selectedText": "virtuous", "blockText": block},
                {"type": "dispatchDocEvent", "event": {"type": "mouseup", "button": 0}},
                {"type": "advance", "ms": 200},
                {
                    "type": "dispatchDocEvent",
                    "event": {
                        "type": "keydown",
                        "key": "s",
                        "metaKey": True,
                        "ctrlKey": False,
                        "altKey": False,
                    },
                },
            ],
        )
        events = outcome["selectionEvents"]
        assert len(events) == 2, f"Expected [selection, quickSave], got: {events}"
        assert events[0]["handler"] == "selection"
        assert events[0]["message"]["selected_text"] == "virtuous"
        assert events[1]["handler"] == "quickSave"
        assert events[1]["message"]["selected_text"] == "virtuous"
        assert not any(
            ev["handler"] == "selection" and ev["message"] is None for ev in events
        ), "Cmd+S must not clear ieltsWorkbenchSelection before quickSave delivers the clip"

    def test_writing_source_code_normalizes_c16_t1_t1_on_capture(self) -> None:
        block = "The charts below show the changes in ownership of electrical appliances in households."
        html = (
            "<html><head><title>剑16 C16-T1-T1答案及解析_雅思写作练习「新东方」</title></head>"
            f"<body><p>{block}</p></body></html>"
        )
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/write/answer/?id=4191",
            html=html,
            next_data={
                "props": {
                    "pageProps": {
                        "questionInfo": {
                            "id": "4191",
                            "ieltsTreeName": "剑16",
                            "questionName": "C16-T1-T1",
                        }
                    }
                }
            },
            actions=[
                {"type": "setSelection", "selectedText": "households", "blockText": block},
                {"type": "extractSelectionFromDOM", "name": "writing_task1"},
            ],
        )
        clip = outcome["selectionResults"]["writing_task1"]
        assert clip["skill"] == "writing"
        assert clip["source_test"] == "剑16 Test 1 Task 1"

    def test_end_to_result_reuses_exact_result_id_cache_without_second_xhr_and_isolates_passages(
        self,
    ) -> None:
        """2026-12-08 C16 T2 Reading P2 regression:
        When getTestResultInfoByResultId (or getMockReport) arrives on /end or summary hub BEFORE
        entering /result, the exact resultId-matched cache entry MUST satisfy readiness even though
        entry.__seq <= routeEnteredSeq, while never misfiring on /end or bleeding into Passage 3."""
        p1_question = {
            "code": 0,
            "data": {
                "questionInfo": {
                    "id": 4220,
                    "ieltsName": "剑16 Test 2 Passage 1",
                    "questionType": "read",
                    "stem": "<p>" + ("The Timber Beacons of Northport synthetic passage text. " * 10) + "</p>",
                }
            },
        }
        p2_question = {
            "code": 0,
            "data": {
                "questionInfo": {
                    "id": 4221,
                    "ieltsName": "剑16 Test 2 Passage 2",
                    "questionType": "read",
                    "stem": "<p>" + ("Networks Beneath the Canopy synthetic passage text. " * 10) + "</p>",
                }
            },
        }
        p1_result = {
            "code": 0,
            "data": {
                "testResultId": 90001011,
                "testResultProcessVos": [
                    {"childQuestionCode": "c16_t2_p1_q1", "userAnswer": ["TRUE"], "userResults": ["1"]}
                ],
            },
        }
        p2_result = {
            "code": 0,
            "data": {
                "testResultId": 90001012,
                "testResultProcessVos": [
                    {"childQuestionCode": "c16_t2_p2_q14", "userAnswer": ["D"], "userResults": ["1"]}
                ],
            },
        }

        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4220&source=order",
            html="<html><head><title>剑16 Test 2 Passage 1</title></head><body><div>Answering P1</div></body></html>",
            actions=[
                # Passage 1 baseline: result arrives on /result
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/question/getQuestionData?id=4220",
                    "responseBody": p1_question,
                },
                {
                    "type": "pushState",
                    "url": "/ielts/read/end/?id=4220&test=90001011&source=order",
                    "html": "<html><head><title>答题结果</title></head><body><div>End P1</div></body></html>",
                },
                {
                    "type": "pushState",
                    "url": "/ielts/read/result/?id=4220&test=90001011&source=order",
                    "html": "<html><head><title>剑16 Test 2 Passage 1</title></head><body><div>Result P1</div></body></html>",
                },
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=90001011",
                    "responseBody": p1_result,
                },
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "after_p1_result"},
                # Passage 2 incident: /answer -> /end (fetches result!) -> /result (NO 2nd XHR!)
                {
                    "type": "pushState",
                    "url": "/ielts/read/answer/?id=4221&source=order",
                    "html": "<html><head><title>剑16 Test 2 Passage 2</title></head><body><div>Answering P2</div></body></html>",
                },
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/question/getQuestionData?id=4221",
                    "responseBody": p2_question,
                },
                {
                    "type": "pushState",
                    "url": "/ielts/read/end/?id=4221&test=90001012&source=order",
                    "html": "<html><head><title>答题结果</title></head><body><div>End P2</div></body></html>",
                },
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=90001012",
                    "responseBody": p2_result,
                },
                {"type": "advance", "ms": 3000},
                {"type": "checkpoint", "name": "after_p2_end"},
                {
                    "type": "pushState",
                    "url": "/ielts/read/result/?id=4221&test=90001012&source=order",
                    "html": "<html><head><title>答题结果</title></head><body><div>Result P2</div></body></html>",
                },
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "after_p2_result_cached_reuse"},
                # Passage 3 isolation: entering P3 /result BEFORE P3 result arrives must NOT match P2 cache!
                {
                    "type": "pushState",
                    "url": "/ielts/read/result/?id=4222&test=90001003&source=order",
                    "html": "<html><head><title>加载中</title></head><body><div>Loading P3</div></body></html>",
                },
                {"type": "advance", "ms": 1500},
                {"type": "checkpoint", "name": "p3_before_own_result"},
            ],
        )

        assert outcome["checkpoints"]["after_p1_result"]["messageCount"] == 1
        assert outcome["checkpoints"]["after_p2_end"]["messageCount"] == 1
        assert outcome["checkpoints"]["after_p2_result_cached_reuse"]["messageCount"] == 2
        assert outcome["checkpoints"]["p3_before_own_result"]["messageCount"] == 2

        p1_fp, p1_payload = _extract_auto_capture_parts(outcome["autoCaptureMessages"][0])
        p2_fp, p2_payload = _extract_auto_capture_parts(outcome["autoCaptureMessages"][1])
        assert p1_fp == "koolearn:reading:result:90001011"
        assert p2_fp == "koolearn:reading:result:90001012"
        assert p2_payload["dom"]["title"] == "剑16 Test 2 Passage 2"
        p2_urls = [e["url"] for e in p2_payload["network_cache"]] + [
            e["url"] for e in p2_payload["pinned_cache"]
        ]
        assert any("getTestResultInfoByResultId?testResultId=90001012" in u for u in p2_urls)
        assert any("getQuestionData?id=4221" in u for u in p2_urls)

        # Also verify getMockReport cached on summary hub is reused on /analysis/read/ without 2nd XHR
        mock_outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/newmock/result/?test=55099",
            html="<html><head><title>模考总报告</title></head><body><div>Summary Hub</div></body></html>",
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/mock/getMockReport?testResultId=55099",
                    "responseBody": {"code": 0, "data": {"testResultId": 55099, "labelName": "剑16 模考2"}},
                },
                {"type": "advance", "ms": 2500},
                {"type": "checkpoint", "name": "on_hub"},
                {
                    "type": "pushState",
                    "url": "/ielts/newmock/analysis/read/?test=55099",
                    "html": "<html><head><title>剑16 模考2 阅读解析</title></head><body><div>Mock Read</div></body></html>",
                },
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "on_analysis_reused"},
            ],
        )
        assert mock_outcome["checkpoints"]["on_hub"]["messageCount"] == 0
        assert mock_outcome["checkpoints"]["on_analysis_reused"]["messageCount"] == 1
        mock_fp, _ = _extract_auto_capture_parts(mock_outcome["autoCaptureMessages"][0])
        assert "55099" in mock_fp

    def test_host_kvo_sync_route_from_host_recovers_bypassed_pushstate_and_is_idempotent(
        self,
    ) -> None:
        """2026-12-08 C16 T2 Reading P3 regression:
        When SPA navigates /end -> /result bypassing window.history.pushState, host-driven
        syncRouteFromHost(href) recovers capture cleanly with trigger_source='host_route_sync'
        and repeated host calls remain strictly idempotent."""
        p3_question = {
            "code": 0,
            "data": {
                "questionInfo": {
                    "id": 4222,
                    "ieltsName": "剑16 Test 2 Passage 3",
                    "questionType": "read",
                    "stem": "<p>" + ("Designing Resilient Civic Plazas synthetic passage text. " * 10) + "</p>",
                }
            },
        }
        p3_result = {
            "code": 0,
            "data": {
                "testResultId": 90001003,
                "testResultProcessVos": [
                    {"childQuestionCode": "c16_t2_p3_q27", "userAnswer": ["B"], "userResults": ["1"]}
                ],
            },
        }
        target_result_url = "https://liuxue.koolearn.com/ielts/read/result/?id=4222&test=90001003&source=order"

        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4222&source=order",
            html="<html><head><title>剑16 Test 2 Passage 3</title></head><body><div>Answering P3</div></body></html>",
            actions=[
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/question/getQuestionData?id=4222",
                    "responseBody": p3_question,
                },
                {
                    "type": "pushState",
                    "url": "/ielts/read/end/?id=4222&test=90001003&source=order",
                    "html": "<html><head><title>答题结果</title></head><body><div>End P3</div></body></html>",
                },
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=90001003",
                    "responseBody": p3_result,
                },
                # Premature pre-commit host sync while JS document is still on /end must be ignored cleanly
                {"type": "syncRouteFromHost", "url": target_result_url, "name": "pre_commit_guard"},
                {"type": "advance", "ms": 1500},
                {"type": "checkpoint", "name": "still_on_end"},
                # SPA bypasses window.history.pushState wrapper -> location changes silently
                {
                    "type": "bypassPushState",
                    "url": target_result_url,
                    "html": "<html><head><title>答题结果</title></head><body><div>Result P3</div></body></html>",
                },
                # Host KVO invokes syncRouteFromHost(href); duplicate call from didFinish must be a no-op
                {"type": "syncRouteFromHost", "url": target_result_url, "name": "kvo_sync"},
                {"type": "syncRouteFromHost", "url": target_result_url, "name": "did_finish_idempotent"},
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "after_host_sync_capture"},
                # Post-dispatch sync call remains strictly idempotent
                {"type": "syncRouteFromHost", "url": target_result_url, "name": "post_dispatch_idempotent"},
                {"type": "advance", "ms": 12000},
                {"type": "checkpoint", "name": "after_long_dwell"},
            ],
        )

        assert outcome["syncResults"]["pre_commit_guard"] is False
        assert outcome["checkpoints"]["still_on_end"]["messageCount"] == 0
        assert outcome["syncResults"]["kvo_sync"] is True
        assert outcome["syncResults"]["did_finish_idempotent"] is False
        assert outcome["syncResults"]["post_dispatch_idempotent"] is False
        assert outcome["checkpoints"]["after_host_sync_capture"]["messageCount"] == 1
        assert outcome["checkpoints"]["after_long_dwell"]["messageCount"] == 1

        msg = outcome["autoCaptureMessages"][0]["message"]
        fp, payload = _extract_auto_capture_parts(outcome["autoCaptureMessages"][0])
        assert fp == "koolearn:reading:result:90001003"
        assert msg["bridge_telemetry"]["trigger_source"] == "host_route_sync"
        assert payload["dom"]["title"] == "剑16 Test 2 Passage 3"

        # Also verify History.prototype.pushState.call(window.history, ...) is intercepted directly
        proto_outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/end/?id=4222&test=90001014&source=order",
            html="<html><head><title>答题结果</title></head><body><div>End</div></body></html>",
            actions=[
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=90001014",
                    "responseBody": {
                        "code": 0,
                        "data": [{"childQuestionCode": "q27", "userAnswer": ["A"], "userResults": ["1"]}],
                    },
                },
                {
                    "type": "protoPushState",
                    "url": "/ielts/read/result/?id=4222&test=90001014&source=order",
                    "html": "<html><head><title>剑16 Test 2 Passage 3</title></head><body><div>Result</div></body></html>",
                },
                {"type": "advance", "ms": 1200},
            ],
        )
        assert len(proto_outcome["autoCaptureMessages"]) == 1
        proto_fp, _ = _extract_auto_capture_parts(proto_outcome["autoCaptureMessages"][0])
        assert proto_fp == "koolearn:reading:result:90001014"
