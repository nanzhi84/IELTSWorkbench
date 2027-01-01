from __future__ import annotations

import json
import shutil
import subprocess
from typing import Any

from conftest import BRIDGE_JS, WEBVIEW_SWIFT

DOM_HARNESS_JS = r"""
const fs = require("fs");
const vm = require("vm");
const config = JSON.parse(fs.readFileSync(0, "utf8"));
const bridgeCode = fs.readFileSync(config.bridgePath, "utf8");

class Node {
  constructor(nodeType) {
    this.nodeType = nodeType;
    this.parentNode = null;
    this.childNodes = [];
  }
  get parentElement() {
    return this.parentNode && this.parentNode.nodeType === 1 ? this.parentNode : null;
  }
  get firstChild() {
    return this.childNodes[0] || null;
  }
  get nextSibling() {
    if (!this.parentNode) return null;
    const idx = this.parentNode.childNodes.indexOf(this);
    return idx >= 0 && idx + 1 < this.parentNode.childNodes.length
      ? this.parentNode.childNodes[idx + 1]
      : null;
  }
  get isConnected() {
    for (let c = this; c; c = c.parentNode) {
      if (c === documentObj.documentElement || c === documentObj) return true;
    }
    return false;
  }
  appendChild(child) {
    if (child.parentNode) child.parentNode.removeChild(child);
    child.parentNode = this;
    this.childNodes.push(child);
    recordMutation("childList", this, { addedNodes: [child], removedNodes: [] });
    return child;
  }
  removeChild(child) {
    const idx = this.childNodes.indexOf(child);
    if (idx < 0) throw new Error("NotFoundError: The node to be removed is not a child of this node");
    this.childNodes.splice(idx, 1);
    child.parentNode = null;
    recordMutation("childList", this, { addedNodes: [], removedNodes: [child] });
    return child;
  }
  replaceChild(next, prev) {
    const idx = this.childNodes.indexOf(prev);
    if (idx >= 0) {
      if (next.parentNode) next.parentNode.removeChild(next);
      prev.parentNode = null;
      next.parentNode = this;
      this.childNodes[idx] = next;
      recordMutation("childList", this, { addedNodes: [next], removedNodes: [prev] });
    }
    return prev;
  }
  insertBefore(next, refChild) {
    if (!refChild) return this.appendChild(next);
    const idx = this.childNodes.indexOf(refChild);
    if (idx < 0) throw new Error("NotFoundError: refChild is not a child of this node");
    if (next.parentNode) next.parentNode.removeChild(next);
    next.parentNode = this;
    this.childNodes.splice(idx, 0, next);
    recordMutation("childList", this, { addedNodes: [next], removedNodes: [] });
    return next;
  }
  contains(other) {
    for (let c = other; c; c = c.parentNode) {
      if (c === this) return true;
    }
    return false;
  }
}

class Text extends Node {
  constructor(val) {
    super(3);
    this.nodeValue = String(val || "");
  }
  get textContent() {
    return this.nodeValue;
  }
  set textContent(v) {
    this.nodeValue = String(v || "");
    recordMutation("characterData", this, {});
  }
}

class Comment extends Node {
  constructor(val) {
    super(8);
    this.nodeValue = String(val || "");
  }
  get textContent() {
    return this.nodeValue;
  }
}

const activeMutationObservers = new Set();
let observerObserveCalls = 0;
let observerDisconnectCalls = 0;
function recordMutation(type, target, extra) {
  if (!activeMutationObservers.size) return;
  for (const obs of Array.from(activeMutationObservers)) {
    for (const entry of obs._targets) {
      const opts = entry.options || {};
      if (type === "childList" && !opts.childList) continue;
      if (type === "characterData" && !opts.characterData) continue;
      if (type === "attributes") {
        if (!opts.attributes) continue;
        if (Array.isArray(opts.attributeFilter) && !opts.attributeFilter.includes(extra.attributeName)) continue;
      }
      const matchesTarget = target === entry.target || (opts.subtree && entry.target.contains(target));
      if (!matchesTarget) continue;
      const rec = Object.assign({ type, target }, extra || {});
      if (type === "attributes" && !opts.attributeOldValue) {
        rec.oldValue = null;
      }
      obs._records.push(rec);
      break;
    }
  }
}

class MutationObserverMock {
  constructor(cb) {
    this._cb = cb;
    this._targets = [];
    this._records = [];
  }
  observe(target, options) {
    observerObserveCalls += 1;
    this._targets.push({ target, options: options || {} });
    activeMutationObservers.add(this);
  }
  disconnect() {
    observerDisconnectCalls += 1;
    this._targets = [];
    this._records = [];
    activeMutationObservers.delete(this);
  }
  takeRecords() {
    const out = this._records.slice();
    this._records.length = 0;
    return out;
  }
}

function flushMutationObservers() {
  for (let guard = 0; guard < 20; guard += 1) {
    let delivered = false;
    for (const obs of Array.from(activeMutationObservers)) {
      if (obs._records.length) {
        const recs = obs.takeRecords();
        delivered = true;
        obs._cb(recs, obs);
      }
    }
    if (!delivered) break;
  }
}

class Element extends Node {
  constructor(tagName, attrs = {}) {
    super(1);
    this.tagName = String(tagName || "DIV").toUpperCase();
    this.attributes = {};
    this.style = {};
    this.computedStyle = {};
    this.isContentEditable = false;
    this._classes = new Set();
    for (const [k, v] of Object.entries(attrs || {})) {
      this.setAttribute(k, v);
    }
    this.classList = {
      add: (c) => {
        const oldValue = Object.prototype.hasOwnProperty.call(this.attributes, "class") ? this.attributes.class : null;
        this._classes.add(c);
        this.attributes.class = this.className;
        recordMutation("attributes", this, { attributeName: "class", oldValue });
      },
      remove: (c) => {
        const oldValue = Object.prototype.hasOwnProperty.call(this.attributes, "class") ? this.attributes.class : null;
        this._classes.delete(c);
        this.attributes.class = this.className;
        recordMutation("attributes", this, { attributeName: "class", oldValue });
      },
      contains: (c) => this._classes.has(c),
      toggle: (c, force) => {
        const oldValue = Object.prototype.hasOwnProperty.call(this.attributes, "class") ? this.attributes.class : null;
        const on = force === true ? true : force === false ? false : !this._classes.has(c);
        if (on) this._classes.add(c);
        else this._classes.delete(c);
        this.attributes.class = this.className;
        recordMutation("attributes", this, { attributeName: "class", oldValue });
        return on;
      },
    };
  }
  get id() {
    return this.attributes.id || "";
  }
  set id(v) {
    this.attributes.id = String(v || "");
  }
  get className() {
    return Array.from(this._classes).join(" ");
  }
  set className(v) {
    this._classes = new Set(String(v || "").split(/\s+/).filter(Boolean));
  }
  setAttribute(name, val, opts) {
    const key = String(name);
    const str = String(val);
    const oldValue = opts && opts.omitOldValue
      ? null
      : (Object.prototype.hasOwnProperty.call(this.attributes, key) ? this.attributes[key] : null);
    this.attributes[key] = str;
    if (key === "class") {
      this.className = str;
    } else if (key === "contenteditable" && (str === "" || str.toLowerCase() === "true")) {
      this.isContentEditable = true;
    } else if (key === "style") {
      this.style = {};
      for (const part of str.split(";")) {
        const idx = part.indexOf(":");
        if (idx > 0) this.style[part.slice(0, idx).trim()] = part.slice(idx + 1).trim();
      }
    }
    recordMutation("attributes", this, { attributeName: key, oldValue });
  }
  getAttribute(name) {
    return Object.prototype.hasOwnProperty.call(this.attributes, name) ? this.attributes[name] : null;
  }
  removeAttribute(name, opts) {
    const key = String(name);
    const oldValue = opts && opts.omitOldValue
      ? null
      : (Object.prototype.hasOwnProperty.call(this.attributes, key) ? this.attributes[key] : null);
    delete this.attributes[key];
    if (key === "class") this._classes.clear();
    else if (key === "style") this.style = {};
    recordMutation("attributes", this, { attributeName: key, oldValue });
  }
  get textContent() {
    return this.childNodes.map((c) => c.textContent).join("");
  }
  set textContent(v) {
    for (const c of this.childNodes.slice()) this.removeChild(c);
    if (v !== undefined && v !== null && String(v).length > 0) this.appendChild(new Text(String(v)));
  }
  get innerText() {
    return this.textContent;
  }
  closest(sel) {
    const tags = new Set(
      String(sel || "")
        .split(",")
        .map((s) => s.trim().toUpperCase())
        .filter((s) => /^[A-Z0-9]+$/.test(s))
    );
    for (let c = this; c && c.nodeType === 1; c = c.parentElement) {
      if (tags.has(c.tagName)) return c;
    }
    return null;
  }
  cloneNode(deep) {
    const copy = new Element(this.tagName, { ...this.attributes });
    copy.style = { ...this.style };
    copy.computedStyle = { ...this.computedStyle };
    copy.isContentEditable = this.isContentEditable;
    if (deep) {
      for (const c of this.childNodes) {
        copy.appendChild(c.nodeType === 3 ? new Text(c.nodeValue) : c.cloneNode(true));
      }
    }
    return copy;
  }
  querySelectorAll(sel) {
    const out = [];
    const parts = String(sel || "")
      .split(",")
      .map((s) => s.trim())
      .filter(Boolean);
    const matchOne = (el, s) => {
      if (s.startsWith("#")) return el.id === s.slice(1);
      if (s.startsWith(".")) return el._classes.has(s.slice(1));
      return /^[a-z0-9]+$/i.test(s) && el.tagName === s.toUpperCase();
    };
    const walk = (n) => {
      for (const c of n.childNodes) {
        if (c.nodeType === 1) {
          if (parts.some((p) => matchOne(c, p))) out.push(c);
          walk(c);
        }
      }
    };
    walk(this);
    return out;
  }
  querySelector(sel) {
    return this.querySelectorAll(sel)[0] || null;
  }
}

function getPathToRoot(node) {
  const path = [];
  for (let c = node; c; c = c.parentNode) path.push(c);
  return path.reverse();
}

function compareBoundaryPointsExact(nodeA, offA, nodeB, offB) {
  if (nodeA === nodeB) return offA < offB ? -1 : offA > offB ? 1 : 0;
  const pA = getPathToRoot(nodeA);
  const pB = getPathToRoot(nodeB);
  if (pA[0] !== pB[0]) throw new Error("WrongDocumentError: nodes in different trees");
  let common = 0;
  while (common + 1 < Math.min(pA.length, pB.length) && pA[common + 1] === pB[common + 1]) {
    common += 1;
  }
  if (common === pA.length - 1) return offA <= nodeA.childNodes.indexOf(pB[common + 1]) ? -1 : 1;
  if (common === pB.length - 1) return nodeB.childNodes.indexOf(pA[common + 1]) < offB ? -1 : 1;
  const parent = pA[common];
  return parent.childNodes.indexOf(pA[common + 1]) < parent.childNodes.indexOf(pB[common + 1]) ? -1 : 1;
}

const BLOCK_TAGS = new Set([
  "P", "DIV", "LI", "TR", "TD", "TH", "H1", "H2", "H3", "H4", "H5", "H6",
  "BLOCKQUOTE", "SECTION", "ARTICLE", "UL", "OL", "TABLE",
]);

class Range {
  constructor() {
    this.startContainer = documentObj.body;
    this.startOffset = 0;
    this.endContainer = documentObj.body;
    this.endOffset = 0;
  }
  get collapsed() {
    return this.startContainer === this.endContainer && this.startOffset === this.endOffset;
  }
  get commonAncestorContainer() {
    const pA = getPathToRoot(this.startContainer);
    const pB = getPathToRoot(this.endContainer);
    let last = pA[0];
    for (let i = 0; i < Math.min(pA.length, pB.length); i += 1) {
      if (pA[i] === pB[i]) last = pA[i];
      else break;
    }
    return last;
  }
  setStart(node, offset) {
    this.startContainer = node;
    this.startOffset = offset;
  }
  setEnd(node, offset) {
    this.endContainer = node;
    this.endOffset = offset;
  }
  selectNodeContents(node) {
    this.startContainer = node;
    this.startOffset = 0;
    this.endContainer = node;
    this.endOffset = node.nodeType === 3 ? node.nodeValue.length : node.childNodes.length;
  }
  cloneRange() {
    const r = new Range();
    r.setStart(this.startContainer, this.startOffset);
    r.setEnd(this.endContainer, this.endOffset);
    return r;
  }
  comparePoint(node, offset) {
    const maxLen = node.nodeType === 3 ? String(node.nodeValue || "").length : node.childNodes.length;
    if (offset < 0 || offset > maxLen) {
      const err = new RangeError(`IndexSizeError: offset ${offset} exceeds ${maxLen}`);
      err.name = "IndexSizeError";
      throw err;
    }
    if (compareBoundaryPointsExact(node, offset, this.startContainer, this.startOffset) < 0) return -1;
    if (compareBoundaryPointsExact(node, offset, this.endContainer, this.endOffset) > 0) return 1;
    return 0;
  }
  compareBoundaryPoints(how, src) {
    if (how === Range.START_TO_START) {
      return compareBoundaryPointsExact(this.startContainer, this.startOffset, src.startContainer, src.startOffset);
    }
    if (how === Range.START_TO_END) {
      return compareBoundaryPointsExact(this.endContainer, this.endOffset, src.startContainer, src.startOffset);
    }
    if (how === Range.END_TO_END) {
      return compareBoundaryPointsExact(this.endContainer, this.endOffset, src.endContainer, src.endOffset);
    }
    if (how === Range.END_TO_START) {
      return compareBoundaryPointsExact(this.startContainer, this.startOffset, src.endContainer, src.endOffset);
    }
    throw new Error("Unsupported compareBoundaryPoints how=" + how);
  }
  getBoundingClientRect() {
    return { x: 40, y: 120, left: 40, top: 120, width: 120, height: 22 };
  }
  getClientRects() {
    return [this.getBoundingClientRect()];
  }
  toString() {
    let out = "";
    const isHidden = (el) =>
      el &&
      el.nodeType === 1 &&
      (el.getAttribute("hidden") !== null ||
        el.style.display === "none" ||
        el.computedStyle.display === "none" ||
        el.style.visibility === "hidden" ||
        el.computedStyle.visibility === "hidden" ||
        el.tagName === "SCRIPT" ||
        el.tagName === "STYLE");
    const walk = (n) => {
      if (n.nodeType === 1) {
        if (isHidden(n)) return;
        if (n.tagName === "BR") {
          if (out.length > 0 && !out.endsWith("\n")) out += "\n";
          return;
        }
        const blk = BLOCK_TAGS.has(n.tagName);
        if (blk && out.length > 0 && !out.endsWith("\n")) out += "\n";
        for (const c of n.childNodes) walk(c);
        if (blk && out.length > 0 && !out.endsWith("\n")) out += "\n";
      } else if (n.nodeType === 3) {
        for (let i = 0; i < n.nodeValue.length; i += 1) {
          if (this.comparePoint(n, i) >= 0 && this.comparePoint(n, i + 1) <= 0) out += n.nodeValue[i];
        }
      }
    };
    walk(this.commonAncestorContainer);
    return out.replace(/^\n+|\n+$/g, "");
  }
}
Range.START_TO_START = 0;
Range.START_TO_END = 1;
Range.END_TO_END = 2;
Range.END_TO_START = 3;

const namedNodes = new Map();
function buildNodeFromSpec(spec) {
  if (typeof spec === "string") return new Text(spec);
  if (spec && typeof spec === "object" && spec.comment !== undefined) return new Comment(spec.comment);
  const attrs = Object.assign({}, spec.attrs || {});
  if (spec.id) attrs.id = spec.id;
  if (spec.class) attrs.class = spec.class;
  const el = new Element(spec.tag || "div", attrs);
  if (spec.style) Object.assign(el.style, spec.style);
  if (spec.computedStyle) Object.assign(el.computedStyle, spec.computedStyle);
  if (spec.ref) namedNodes.set(spec.ref, el);
  for (const ch of spec.children || []) {
    const node = buildNodeFromSpec(ch);
    if (typeof ch === "object" && ch && ch.textRef && node.nodeType === 3) namedNodes.set(ch.textRef, node);
    el.appendChild(node);
  }
  return el;
}

const documentElement = new Element("html");
const headElement = new Element("head");
const bodyElement = new Element("body");
documentElement.appendChild(headElement);
documentElement.appendChild(bodyElement);
if (config.pureMode !== false) documentElement.classList.add("ielts-wb-pure");

const docListeners = new Map();
const winListeners = new Map();
function addListener(store, type, fn) {
  if (!store.has(type)) store.set(type, new Set());
  store.get(type).add(fn);
}
function removeListener(store, type, fn) {
  if (store.has(type)) store.get(type).delete(fn);
}
function emitEvent(store, target, evt) {
  for (const fn of Array.from(store.get(evt.type) || [])) {
    fn.call(target, evt);
  }
}

const parsedInitial = new URL(
  config.pageUrl || "https://liuxue.koolearn.com/ielts/read/answer/?id=4217&label=1097"
);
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
let createRangeCalls = 0;
let storageGetCalls = 0;
const documentObj = {
  title: config.pageTitle || "剑16 Test 1 Passage 1",
  URL: parsedInitial.href,
  readyState: "complete",
  visibilityState: "visible",
  hidden: false,
  documentElement,
  head: headElement,
  body: bodyElement,
  activeElement: bodyElement,
  createElement: (t) => new Element(t),
  createTextNode: (t) => new Text(t),
  createRange: config.disableCreateRange
    ? undefined
    : () => {
        createRangeCalls += 1;
        return new Range();
      },
  getElementById: (id) => documentElement.querySelector("#" + id),
  querySelector: (s) => documentElement.querySelector(s),
  querySelectorAll: (s) => documentElement.querySelectorAll(s),
  addEventListener: (t, fn) => addListener(docListeners, t, fn),
  removeEventListener: (t, fn) => removeListener(docListeners, t, fn),
  dispatchEvent: (evt) => emitEvent(docListeners, documentObj, evt),
};

let nowMs = 1700000000000;
let nextTimerId = 1;
const activeTimers = new Map();
function virtualSetTimeout(fn, delay) {
  const id = nextTimerId++;
  activeTimers.set(id, { id, fn, runAt: nowMs + Math.max(0, Number(delay) || 0) });
  return id;
}
function virtualClearTimeout(id) {
  activeTimers.delete(id);
}
function advanceClock(ms) {
  const target = nowMs + Math.max(0, Number(ms) || 0);
  for (let guard = 0; guard < 500; guard += 1) {
    let earliest = null;
    for (const t of activeTimers.values()) {
      if (t.runAt <= target && (!earliest || t.runAt < earliest.runAt)) earliest = t;
    }
    if (!earliest) {
      nowMs = target;
      break;
    }
    nowMs = earliest.runAt;
    activeTimers.delete(earliest.id);
    earliest.fn();
  }
}

let currentRange = null;
const selectionObj = {
  get isCollapsed() {
    return !currentRange || currentRange.collapsed;
  },
  get rangeCount() {
    return currentRange ? 1 : 0;
  },
  get anchorNode() {
    return currentRange ? currentRange.startContainer : null;
  },
  get focusNode() {
    return currentRange ? currentRange.endContainer : null;
  },
  getRangeAt(i) {
    if (i !== 0 || !currentRange) throw new Error("IndexSizeError");
    return currentRange;
  },
  removeAllRanges() {
    currentRange = null;
  },
  addRange(r) {
    currentRange = r;
  },
  toString() {
    return currentRange ? currentRange.toString() : "";
  },
};

class HighlightMock {
  constructor() {
    this._ranges = [];
  }
  add(r) {
    if (!r || typeof r !== "object") throw new Error("Invalid Range");
    this._ranges.push(r);
  }
  get size() {
    return this._ranges.length;
  }
  values() {
    return this._ranges.slice();
  }
}
const cssHighlightRegistry = new Map();
let cssHighlightSetCalls = 0;
let cssHighlightDeleteCalls = 0;
const origCssHighlightSet = cssHighlightRegistry.set.bind(cssHighlightRegistry);
const origCssHighlightDelete = cssHighlightRegistry.delete.bind(cssHighlightRegistry);
cssHighlightRegistry.set = (k, v) => {
  cssHighlightSetCalls += 1;
  return origCssHighlightSet(k, v);
};
cssHighlightRegistry.delete = (k) => {
  cssHighlightDeleteCalls += 1;
  return origCssHighlightDelete(k);
};
const storageMap = new Map();
let throwOnStorageWrite = false;
const localStorageObj = {
  getItem: (k) => {
    storageGetCalls += 1;
    return storageMap.has(String(k)) ? storageMap.get(String(k)) : null;
  },
  setItem: (k, v) => {
    if (throwOnStorageWrite) throw new Error("QuotaExceededError");
    storageMap.set(String(k), String(v));
  },
  removeItem: (k) => storageMap.delete(String(k)),
};
const postedMessages = [];
const webkitObj = {
  messageHandlers: {
    ieltsWorkbenchSelection: {
      postMessage: (m) => postedMessages.push({ handler: "selection", message: m }),
    },
    ieltsWorkbenchQuickSaveSelection: {
      postMessage: (m) => postedMessages.push({ handler: "quickSave", message: m }),
    },
    ieltsWorkbenchQuickHighlight: {
      postMessage: (m) => postedMessages.push({ handler: "quickHighlight", message: m }),
    },
  },
};
const historyObj = {
  pushState(state, title, url) {
    if (!url) return;
    const n = new URL(String(url), locationObj.href);
    Object.assign(locationObj, {
      href: n.href,
      origin: n.origin,
      protocol: n.protocol,
      host: n.host,
      hostname: n.hostname,
      pathname: n.pathname,
      search: n.search,
      hash: n.hash,
    });
    documentObj.URL = n.href;
  },
  replaceState(s, t, u) {
    this.pushState(s, t, u);
  },
};

let computedStyleCalls = 0;
const sandbox = {
  console,
  URL,
  URLSearchParams,
  Element,
  Node,
  Text,
  Range,
  Highlight: HighlightMock,
  CSS: { highlights: cssHighlightRegistry },
  document: documentObj,
  location: locationObj,
  history: historyObj,
  localStorage: localStorageObj,
  webkit: webkitObj,
  setTimeout: virtualSetTimeout,
  clearTimeout: virtualClearTimeout,
  performance: { now: () => nowMs - 1700000000000 },
  getSelection: () => selectionObj,
  getComputedStyle: (el) => {
    computedStyleCalls += 1;
    if (!el || el.nodeType !== 1) return { display: "block", visibility: "visible" };
    return {
      display: el.computedStyle.display || el.style.display || (BLOCK_TAGS.has(el.tagName) ? "block" : "inline"),
      visibility: el.computedStyle.visibility || el.style.visibility || "visible",
    };
  },
  addEventListener: (t, fn) => addListener(winListeners, t, fn),
  removeEventListener: (t, fn) => removeListener(winListeners, t, fn),
};
if (config.enableMutationObserver) {
  sandbox.MutationObserver = MutationObserverMock;
}
sandbox.window = sandbox;
sandbox.self = sandbox;
sandbox.globalThis = sandbox;

function setBodyChildren(specs) {
  namedNodes.clear();
  for (const c of bodyElement.childNodes.slice()) bodyElement.removeChild(c);
  for (const s of specs || []) bodyElement.appendChild(buildNodeFromSpec(s));
}
if (config.seedStorage) {
  for (const [k, v] of Object.entries(config.seedStorage)) {
    storageMap.set(k, typeof v === "string" ? v : JSON.stringify(v));
  }
}
setBodyChildren(config.body || []);
vm.createContext(sandbox);
vm.runInContext(bridgeCode, sandbox, { filename: "KoolearnCaptureBridge.js" });

function resolveNodeRef(ref) {
  if (ref === "HTML" || ref === "DOCUMENT_ELEMENT") return documentElement;
  if (ref === "HEAD") return headElement;
  if (ref === "BODY") return bodyElement;
  if (typeof ref === "string" && namedNodes.has(ref)) return namedNodes.get(ref);
  if (Array.isArray(ref)) {
    let cur =
      ref[0] === "HTML" || ref[0] === "DOCUMENT_ELEMENT"
        ? documentElement
        : ref[0] === "HEAD"
        ? headElement
        : ref[0] === "BODY"
        ? bodyElement
        : namedNodes.get(ref[0]);
    for (let i = 1; i < ref.length; i += 1) cur = cur.childNodes[ref[i]];
    return cur;
  }
  throw new Error("Unknown node ref: " + JSON.stringify(ref));
}

function applyComputedStylesMap(stylesMap) {
  if (!stylesMap || typeof stylesMap !== "object") return;
  for (const [ref, styles] of Object.entries(stylesMap)) {
    const target = resolveNodeRef(ref);
    Object.assign(target.computedStyle, styles);
  }
}

function getActiveCssHighlightTexts() {
  const hl = cssHighlightRegistry.get("ielts-wb-hl");
  if (!hl) return [];
  return hl.values().map((r) => ({
    text: r.toString(),
    connected: Boolean(r.startContainer.isConnected && r.endContainer.isConnected),
    startOffset: r.startOffset,
    endOffset: r.endOffset,
    startParentTag: r.startContainer.parentElement ? r.startContainer.parentElement.tagName : null,
    endParentTag: r.endContainer.parentElement ? r.endContainer.parentElement.tagName : null,
    startParentAnon: r.startContainer.parentElement ? r.startContainer.parentElement.getAttribute("data-ielts-wb-anon") : null,
    endParentAnon: r.endContainer.parentElement ? r.endContainer.parentElement.getAttribute("data-ielts-wb-anon") : null,
  }));
}

const results = {};
const bridge = sandbox.window.__ieltsWorkbenchBridge;
for (const step of config.steps || []) {
  if (step.op === "select") {
    const r = new Range();
    r.setStart(resolveNodeRef(step.startNode), step.startOffset);
    r.setEnd(resolveNodeRef(step.endNode), step.endOffset);
    selectionObj.removeAllRanges();
    selectionObj.addRange(r);
  } else if (step.op === "clearSelection") {
    selectionObj.removeAllRanges();
  } else if (step.op === "setActiveElement") {
    documentObj.activeElement = step.ref ? resolveNodeRef(step.ref) : bodyElement;
  } else if (step.op === "setStorageThrow") {
    throwOnStorageWrite = Boolean(step.value);
  } else if (step.op === "extract") {
    results[step.name] = bridge.extractSelectionFromDOM();
  } else if (step.op === "state") {
    const key = Array.from(storageMap.keys()).find((k) => k.startsWith("ielts_wb_hl_v1:"));
    let storageCount = 0;
    if (key) {
      try {
        storageCount = JSON.parse(storageMap.get(key)).length;
      } catch (_) {}
    }
    results[step.name] = {
      state: bridge.getPageHighlightState(),
      cssHighlights: getActiveCssHighlightTexts(),
      stylePresent: Boolean(documentObj.getElementById("ielts-wb-hl-style")),
      storageCount,
    };
  } else if (step.op === "highlight") {
    results[step.name] = {
      res: bridge.highlightCurrentSelection(step.fallback),
      cssHighlights: getActiveCssHighlightTexts(),
      stylePresent: Boolean(documentObj.getElementById("ielts-wb-hl-style")),
    };
  } else if (step.op === "remove") {
    results[step.name] = {
      res: bridge.removeHighlightsInCurrentSelection(step.fallback),
      cssHighlights: getActiveCssHighlightTexts(),
    };
  } else if (step.op === "clear") {
    results[step.name] = {
      res: bridge.clearPageHighlights(),
      cssHighlights: getActiveCssHighlightTexts(),
    };
  } else if (step.op === "cmdE") {
    documentObj.dispatchEvent({
      type: "keydown",
      key: "e",
      metaKey: true,
      ctrlKey: false,
      altKey: false,
      preventDefault() {},
      stopPropagation() {},
    });
    results[step.name] = {
      cssHighlights: getActiveCssHighlightTexts(),
      lastQuickHighlight: postedMessages.filter((m) => m.handler === "quickHighlight").slice(-1)[0] || null,
    };
  } else if (step.op === "mousedown") {
    documentObj.dispatchEvent({
      type: "mousedown",
      button: step.button || 0,
      clientX: step.clientX || 0,
      clientY: step.clientY || 0,
    });
  } else if (step.op === "replaceBody") {
    setBodyChildren(step.body || []);
  } else if (step.op === "removeHighlightStyle") {
    const st = documentObj.getElementById("ielts-wb-hl-style");
    if (st && st.parentNode) st.parentNode.removeChild(st);
  } else if (step.op === "advance") {
    advanceClock(step.ms || 0);
  } else if (step.op === "pushState") {
    historyObj.pushState({}, "", step.url);
    if (step.body) setBodyChildren(step.body);
  } else if (step.op === "resetComputedStyleCalls") {
    computedStyleCalls = 0;
    observerObserveCalls = 0;
    observerDisconnectCalls = 0;
    cssHighlightSetCalls = 0;
    cssHighlightDeleteCalls = 0;
  } else if (step.op === "getComputedStyleCalls") {
    results[step.name] = {
      calls: computedStyleCalls,
      activeObservers: activeMutationObservers.size,
      observeCalls: observerObserveCalls,
      disconnectCalls: observerDisconnectCalls,
      cssHighlightSetCalls,
      cssHighlightDeleteCalls,
    };
  } else if (step.op === "subscribeBodySubtree") {
    sandbox.window.__ieltsWorkbenchDomObserver?.subscribeBodySubtree(step.id || "test_body_sub", () => {});
  } else if (step.op === "setAttr") {
    const el = resolveNodeRef(step.ref);
    if (step.computedStyle) Object.assign(el.computedStyle, step.computedStyle);
    applyComputedStylesMap(step.computedStyles);
    el.setAttribute(step.attr, step.value, { omitOldValue: Boolean(step.omitOldValue) });
  } else if (step.op === "removeAttr") {
    const el = resolveNodeRef(step.ref);
    if (step.computedStyle) Object.assign(el.computedStyle, step.computedStyle);
    applyComputedStylesMap(step.computedStyles);
    el.removeAttribute(step.attr, { omitOldValue: Boolean(step.omitOldValue) });
  } else if (step.op === "toggleClass") {
    const el = resolveNodeRef(step.ref);
    applyComputedStylesMap(step.computedStyles);
    el.classList.toggle(step.className, step.force);
  } else if (step.op === "setText") {
    const node = resolveNodeRef(step.ref);
    applyComputedStylesMap(step.computedStyles);
    node.textContent = step.value;
  } else if (step.op === "appendChild") {
    const parent = resolveNodeRef(step.parent || "BODY");
    applyComputedStylesMap(step.computedStyles);
    parent.appendChild(buildNodeFromSpec(step.node));
  } else if (step.op === "removeChild") {
    const node = resolveNodeRef(step.ref);
    if (node && node.parentNode) node.parentNode.removeChild(node);
  } else if (step.op === "flushMutations") {
    flushMutationObservers();
  } else if (step.op === "renderHighlights") {
    results[step.name] = {
      res: bridge.renderHighlights(),
      cssHighlights: getActiveCssHighlightTexts(),
      computedStyleCalls,
    };
  } else if (step.op === "resetMetrics") {
    createRangeCalls = 0;
    storageGetCalls = 0;
  } else if (step.op === "getMetrics") {
    results[step.name] = {
      createRangeCalls,
      storageGetCalls,
    };
  } else if (step.op === "setStorageRaw") {
    if (step.value === null || step.value === undefined) {
      storageMap.delete(String(step.key));
    } else {
      storageMap.set(
        String(step.key),
        typeof step.value === "string" ? step.value : JSON.stringify(step.value)
      );
    }
  } else if (step.op === "click") {
    documentObj.dispatchEvent({ type: "click", button: 0 });
  } else if (step.op === "captureRef") {
    namedNodes.set(step.saveAs, resolveNodeRef(step.ref));
  } else if (step.op === "inspectStyle") {
    const st = documentObj.getElementById("ielts-wb-hl-style");
    results[step.name] = {
      present: Boolean(st),
      cssText: st ? st.textContent : "",
    };
  } else if (step.op === "reactReconcileOnSavedText") {
    const parent = resolveNodeRef(step.parent);
    const bareText = resolveNodeRef(step.textRef);
    const inserted = new Text(step.insertText || " [inserted] ");
    parent.insertBefore(inserted, bareText);
    parent.removeChild(bareText);
    results[step.name] = {
      textStillConnected: bareText.isConnected,
      insertedConnected: inserted.isConnected,
      remainingAnonWrappers: parent.childNodes.filter(
        (c) => c.nodeType === 1 && c.getAttribute("data-ielts-wb-anon") === "1"
      ).length,
      parentText: parent.textContent,
    };
  }
}

process.stdout.write(
  JSON.stringify({
    results,
    postedMessages,
    finalCssHighlights: getActiveCssHighlightTexts(),
    storage: Object.fromEntries(storageMap.entries()),
    computedStyleCalls,
  })
);
"""

def _p(text: str, ref: str = "p1") -> dict[str, Any]:
    return {"tag": "p", "ref": ref, "children": [text]}

def _sel(start: Any, soff: int, end: Any, eoff: int) -> dict[str, Any]:
    return {"op": "select", "startNode": start, "startOffset": soff, "endNode": end, "endOffset": eoff}

def _sel_p1(soff: int, eoff: int) -> dict[str, Any]:
    return _sel(["p1", 0], soff, ["p1", 0], eoff)

def _texts(entry: dict[str, Any]) -> list[str]:
    return [h["text"] for h in entry["cssHighlights"]]

def _run_dom_scenario(
    *,
    body: list[dict[str, Any]],
    steps: list[dict[str, Any]],
    page_url: str = "https://liuxue.koolearn.com/ielts/read/answer/?id=4217&label=1097&source=order",
    pure_mode: bool = True,
    seed_storage: dict[str, Any] | None = None,
    enable_mutation_observer: bool = False,
    disable_create_range: bool = False,
) -> dict[str, Any]:
    node = shutil.which("node")
    assert node is not None, "node executable is required for bridge DOM tests"
    payload: dict[str, Any] = {
        "bridgePath": str(BRIDGE_JS),
        "pageUrl": page_url,
        "pureMode": pure_mode,
        "body": body,
        "steps": steps,
        "enableMutationObserver": enable_mutation_observer,
        "disableCreateRange": disable_create_range,
    }
    if seed_storage is not None:
        payload["seedStorage"] = seed_storage
    proc = subprocess.run(
        [node, "-e", DOM_HARNESS_JS],
        input=json.dumps(payload, ensure_ascii=False),
        text=True,
        capture_output=True,
        check=False,
        timeout=20,
    )
    assert proc.returncode == 0, f"DOM harness failed:\nSTDOUT: {proc.stdout}\nSTDERR: {proc.stderr}"
    return json.loads(proc.stdout)

class TestBug2SupersetSubsetSemantics:
    def test_exact_user_repro_123456_subset_34_then_superset_2345(self) -> None:
        r = _run_dom_scenario(
            body=[_p("123456")],
            steps=[
                _sel_p1(2, 4),
                {"op": "extract", "name": "sel_34_before"},
                {"op": "highlight", "name": "hl_34"},
                _sel_p1(1, 5),
                {"op": "extract", "name": "sel_2345_over_34"},
                {"op": "state", "name": "state_2345_over_34"},
                {"op": "highlight", "name": "hl_2345"},
                _sel_p1(1, 5),
                {"op": "extract", "name": "sel_2345_after"},
                {"op": "remove", "name": "rm_2345"},
                {"op": "state", "name": "state_after_rm"},
            ],
        )["results"]
        assert r["sel_34_before"]["is_fully_highlighted"] is False
        assert r["sel_34_before"]["overlaps_highlight"] is False
        assert r["hl_34"]["res"]["ok"] is True
        assert r["hl_34"]["res"]["count"] == 1
        assert _texts(r["hl_34"]) == ["34"]

        assert r["sel_2345_over_34"]["is_fully_highlighted"] is False
        assert r["sel_2345_over_34"]["overlaps_highlight"] is False
        assert r["state_2345_over_34"]["state"]["selection_is_fully_highlighted"] is False
        assert r["state_2345_over_34"]["state"]["selection_overlaps_highlight"] is False

        assert r["hl_2345"]["res"]["ok"] is True
        assert r["hl_2345"]["res"]["count"] == 1
        assert _texts(r["hl_2345"]) == ["2345"]

        assert r["sel_2345_after"]["is_fully_highlighted"] is True
        assert r["sel_2345_after"]["overlaps_highlight"] is True
        assert r["rm_2345"]["res"]["ok"] is True
        assert r["rm_2345"]["res"]["count"] == 0
        assert r["state_after_rm"]["cssHighlights"] == []

    def test_left_and_right_partial_overlaps_merge_cleanly(self) -> None:
        for soff, eoff, expected in ((1, 3, "234"), (3, 5, "345")):
            r = _run_dom_scenario(
                body=[_p("123456")],
                steps=[
                    _sel_p1(2, 4),
                    {"op": "highlight", "name": "h1"},
                    _sel_p1(soff, eoff),
                    {"op": "extract", "name": "sel"},
                    {"op": "highlight", "name": "h2"},
                ],
            )["results"]
            assert r["sel"]["is_fully_highlighted"] is False
            assert r["h2"]["res"]["count"] == 1
            assert _texts(r["h2"]) == [expected]

    def test_disjoint_highlights_with_gap_show_apply_and_merge(self) -> None:
        r = _run_dom_scenario(
            body=[_p("123456")],
            steps=[
                _sel_p1(0, 2),
                {"op": "highlight", "name": "hl_12"},
                _sel_p1(4, 6),
                {"op": "highlight", "name": "hl_56"},
                _sel_p1(1, 5),
                {"op": "extract", "name": "sel_gap"},
                {"op": "highlight", "name": "hl_bridge"},
            ],
        )["results"]
        assert r["hl_56"]["res"]["count"] == 2
        assert r["sel_gap"]["is_fully_highlighted"] is False
        assert r["hl_bridge"]["res"]["count"] == 1
        assert _texts(r["hl_bridge"]) == ["123456"]

    def test_touching_adjacent_highlights_report_full_coverage(self) -> None:
        r = _run_dom_scenario(
            body=[_p("123456")],
            seed_storage={
                "ielts_wb_hl_v1:read:4217": [
                    {"id": "hl_1", "text": "12", "prefix": "", "suffix": "3456"},
                    {"id": "hl_2", "text": "34", "prefix": "12", "suffix": "56"},
                ]
            },
            steps=[
                _sel_p1(0, 4),
                {"op": "extract", "name": "sel_1234"},
                _sel_p1(1, 3),
                {"op": "extract", "name": "sel_23"},
                _sel_p1(0, 5),
                {"op": "extract", "name": "sel_12345"},
            ],
        )["results"]
        assert r["sel_1234"]["is_fully_highlighted"] is True
        assert r["sel_23"]["is_fully_highlighted"] is True
        assert r["sel_12345"]["is_fully_highlighted"] is False

    def test_strict_subset_unhighlight_splits_cleanly(self) -> None:
        r = _run_dom_scenario(
            body=[_p("123456")],
            steps=[
                _sel_p1(1, 5),
                {"op": "highlight", "name": "hl_2345"},
                _sel_p1(2, 4),
                {"op": "extract", "name": "sel_in"},
                {"op": "remove", "name": "rm_split"},
                _sel_p1(2, 4),
                {"op": "extract", "name": "sel_34_after"},
                _sel_p1(1, 5),
                {"op": "extract", "name": "sel_2345_after"},
                {"op": "highlight", "name": "remerge"},
            ],
        )["results"]
        assert r["sel_in"]["is_fully_highlighted"] is True
        assert r["rm_split"]["res"]["ok"] is True
        assert r["rm_split"]["res"]["count"] == 2
        assert sorted(_texts(r["rm_split"])) == ["2", "5"]
        assert r["sel_34_after"]["is_fully_highlighted"] is False
        assert r["sel_2345_after"]["is_fully_highlighted"] is False
        assert r["remerge"]["res"]["count"] == 1
        assert _texts(r["remerge"]) == ["2345"]

    def test_phrase_subset_split_trims_edge_whitespace(self) -> None:
        r = _run_dom_scenario(
            body=[_p("The quick brown fox")],
            steps=[
                _sel_p1(0, 19),
                {"op": "highlight", "name": "hl_all"},
                _sel_p1(10, 15),
                {"op": "remove", "name": "rm_brown"},
            ],
        )["results"]
        assert r["rm_brown"]["res"]["ok"] is True
        assert _texts(r["rm_brown"]) == ["The quick", "fox"]

    def test_whitespace_padded_selection_and_cross_element_cmd_e_parity(self) -> None:
        ws = _run_dom_scenario(
            body=[_p("  hello world  ")],
            steps=[
                _sel_p1(2, 7),
                {"op": "highlight", "name": "hl_hello"},
                _sel_p1(1, 8),
                {"op": "extract", "name": "sel_padded"},
                _sel_p1(2, 13),
                {"op": "extract", "name": "sel_hello_world"},
            ],
        )["results"]
        assert ws["sel_padded"]["is_fully_highlighted"] is True
        assert ws["sel_hello_world"]["is_fully_highlighted"] is False

        cr = _run_dom_scenario(
            body=[{"tag": "p", "ref": "p1", "children": ["12", {"tag": "b", "ref": "b1", "children": ["34"]}, "56"]}],
            steps=[
                _sel(["b1", 0], 0, ["b1", 0], 2),
                {"op": "cmdE", "name": "add_34"},
                _sel(["p1", 0], 1, ["p1", 2], 1),
                {"op": "extract", "name": "sel_cross"},
                {"op": "cmdE", "name": "add_2345"},
                _sel(["p1", 0], 1, ["p1", 2], 1),
                {"op": "cmdE", "name": "rm_2345"},
            ],
        )["results"]
        assert _texts(cr["add_34"]) == ["34"]
        assert cr["sel_cross"]["is_fully_highlighted"] is False
        assert cr["add_2345"]["lastQuickHighlight"]["message"]["action"] == "added"
        assert _texts(cr["add_2345"]) == ["2345"]
        assert cr["rm_2345"]["lastQuickHighlight"]["message"]["action"] == "removed"
        assert cr["rm_2345"]["cssHighlights"] == []

    def test_repeated_substring_isolation(self) -> None:
        r = _run_dom_scenario(
            body=[_p("123456 and 123456")],
            steps=[
                _sel_p1(2, 4),
                {"op": "highlight", "name": "h1"},
                _sel_p1(13, 15),
                {"op": "extract", "name": "sel_second"},
                {"op": "highlight", "name": "h2"},
            ],
        )["results"]
        assert r["sel_second"]["is_fully_highlighted"] is False
        assert r["h2"]["res"]["count"] == 2
        assert sorted(h["startOffset"] for h in r["h2"]["cssHighlights"]) == [2, 13]

class TestBug1HighlightReliabilityFixes:
    def test_cross_block_paragraphs_and_br_render_highlights(self) -> None:
        r = _run_dom_scenario(
            body=[
                _p("First paragraph.", "p1"),
                _p("Second paragraph.", "p2"),
                {"tag": "p", "ref": "p3", "children": ["Line one", {"tag": "br"}, "Line two"]},
            ],
            steps=[
                _sel(["p1", 0], 6, ["p2", 0], 6),
                {"op": "highlight", "name": "cross_p"},
                _sel(["p3", 0], 5, ["p3", 2], 8),
                {"op": "highlight", "name": "cross_br"},
            ],
        )["results"]
        assert r["cross_p"]["res"]["ok"] is True
        assert r["cross_p"]["res"]["rendered_count"] == 1
        assert len(r["cross_p"]["cssHighlights"]) == 1
        assert "paragraph." in r["cross_p"]["cssHighlights"][0]["text"]
        assert "Second" in r["cross_p"]["cssHighlights"][0]["text"]
        assert r["cross_br"]["res"]["ok"] is True
        assert r["cross_br"]["res"]["rendered_count"] == 2

    def test_element_node_range_container_highlights_exact_occurrence(self) -> None:
        r = _run_dom_scenario(
            body=[_p("energy is vital", "p1"), _p("energy is renewable", "p2")],
            steps=[
                _sel("p2", 0, ["p2", 0], 6),
                {"op": "highlight", "name": "hl_p2"},
                _sel(["p1", 0], 0, ["p1", 0], 6),
                {"op": "extract", "name": "sel_p1"},
                _sel(["p2", 0], 0, ["p2", 0], 6),
                {"op": "extract", "name": "sel_p2"},
            ],
        )["results"]
        assert r["hl_p2"]["res"]["ok"] is True
        assert r["sel_p1"]["is_fully_highlighted"] is False
        assert r["sel_p2"]["is_fully_highlighted"] is True

    def test_stylesheet_hidden_nodes_and_zero_width_chars_do_not_break_highlighting(self) -> None:
        r = _run_dom_scenario(
            body=[
                {
                    "tag": "p",
                    "ref": "p1",
                    "children": [
                        "Hello ",
                        {"tag": "span", "computedStyle": {"display": "none"}, "children": ["VIP SECRET"]},
                        " world",
                    ],
                },
                _p("soft\u00ADhyphen and zero\u200Bwidth", "p2"),
            ],
            steps=[
                _sel(["p1", 0], 0, ["p1", 2], 6),
                {"op": "highlight", "name": "skip_hidden"},
                _sel(["p2", 0], 0, ["p2", 0], 25),
                {"op": "highlight", "name": "zw"},
            ],
        )["results"]
        assert r["skip_hidden"]["res"]["ok"] is True
        assert r["skip_hidden"]["res"]["rendered_count"] == 1
        assert "VIP SECRET" not in r["skip_hidden"]["cssHighlights"][0]["text"]
        assert r["zw"]["res"]["ok"] is True
        assert r["zw"]["res"]["rendered_count"] == 2

    def test_stale_focused_input_does_not_block_passage_highlighting(self) -> None:
        r = _run_dom_scenario(
            body=[
                _p("Polar bears have thick fur."),
                {"tag": "input", "ref": "inp1"},
                {"tag": "div", "ref": "ce1", "attrs": {"contenteditable": "true"}, "children": ["User draft text"]},
            ],
            steps=[
                {"op": "setActiveElement", "ref": "inp1"},
                _sel_p1(17, 26),
                {"op": "highlight", "name": "hl_passage"},
                _sel(["ce1", 0], 0, ["ce1", 0], 10),
                {"op": "highlight", "name": "hl_editable"},
            ],
        )["results"]
        assert r["hl_passage"]["res"]["ok"] is True
        assert _texts(r["hl_passage"]) == ["thick fur"]
        assert r["hl_editable"]["res"]["ok"] is False
        assert r["hl_editable"]["res"]["reason"] == "editable"

    def test_collapsed_selection_recovers_via_js_snapshot_and_swift_fallback(self) -> None:
        sentence = "Polar bears have thick fur underneath their skin."
        r = _run_dom_scenario(
            body=[_p(sentence)],
            steps=[
                _sel_p1(17, 26),
                {"op": "extract", "name": "snap"},
                {"op": "clearSelection"},
                {"op": "highlight", "name": "hl_snap"},
                {"op": "mousedown", "button": 0},
                {"op": "clearSelection"},
                {
                    "op": "highlight",
                    "name": "hl_fb",
                    "fallback": {
                        "selected_text": "underneath their skin",
                        "context_sentence": sentence,
                        "highlight_start": 27,
                        "highlight_end": 48,
                    },
                },
                {
                    "op": "highlight",
                    "name": "hl_bad",
                    "fallback": {
                        "selected_text": "completely absent phrase",
                        "context_sentence": "completely absent phrase",
                        "highlight_start": 0,
                        "highlight_end": 24,
                    },
                },
            ],
        )["results"]
        assert r["hl_snap"]["res"]["ok"] is True
        assert _texts(r["hl_snap"]) == ["thick fur"]
        assert r["hl_fb"]["res"]["ok"] is True
        assert r["hl_fb"]["res"]["count"] == 2
        assert r["hl_bad"]["res"]["ok"] is False
        assert r["hl_bad"]["res"]["reason"] == "unmappable"
        assert r["hl_bad"]["res"]["count"] == 2

    def test_react_dom_replacement_and_style_removal_self_heal(self) -> None:
        r = _run_dom_scenario(
            body=[_p("Polar bears have thick fur.")],
            steps=[
                _sel_p1(17, 26),
                {"op": "highlight", "name": "init"},
                {"op": "replaceBody", "body": [_p("Polar bears have thick fur.")]},
                {"op": "removeHighlightStyle"},
                {"op": "advance", "ms": 200},
                {"op": "state", "name": "after"},
            ],
        )["results"]
        assert r["init"]["res"]["ok"] is True
        after = r["after"]
        assert after["stylePresent"] is True
        assert after["state"]["rendered_count"] == 1
        assert len(after["cssHighlights"]) == 1
        assert after["cssHighlights"][0]["connected"] is True
        assert after["cssHighlights"][0]["text"] == "thick fur"

    def test_storage_failure_in_memory_fallback_and_offscreen_preservation(self) -> None:
        r = _run_dom_scenario(
            body=[_p("Passage two visible text.")],
            seed_storage={
                "ielts_wb_hl_v1:read:4217": [
                    {"id": "hl_part1", "text": "Passage one offscreen highlight", "prefix": "", "suffix": ""}
                ]
            },
            steps=[
                {"op": "setStorageThrow", "value": True},
                _sel_p1(12, 24),
                {"op": "highlight", "name": "hl"},
                {"op": "state", "name": "state"},
            ],
        )["results"]
        assert r["hl"]["res"]["ok"] is True
        assert r["hl"]["res"]["count"] == 2
        assert _texts(r["hl"]) == ["visible text"]
        assert r["state"]["state"]["count"] == 2
        assert r["state"]["state"]["rendered_count"] == 1

    def test_repeated_space_delimited_word_disambiguation_fallback_banner_and_legacy(self) -> None:
        sentence = "The polar bear lives in the Arctic. The brown bear lives in forests."
        assert sentence[10:14] == "bear"
        assert sentence[46:50] == "bear"

        t9a = _run_dom_scenario(
            body=[_p(sentence)],
            steps=[
                {
                    "op": "highlight",
                    "name": "hl",
                    "fallback": {
                        "selected_text": "bear",
                        "context_sentence": "The brown bear lives in forests.",
                        "highlight_start": 10,
                        "highlight_end": 14,
                    },
                }
            ],
        )["results"]["hl"]
        assert t9a["res"]["ok"] is True
        assert len(t9a["cssHighlights"]) == 1
        assert (t9a["cssHighlights"][0]["startOffset"], t9a["cssHighlights"][0]["endOffset"]) == (46, 50)

        t9b = _run_dom_scenario(
            body=[_p(sentence)],
            steps=[
                _sel_p1(46, 50),
                {"op": "highlight", "name": "hl"},
                {
                    "op": "replaceBody",
                    "body": [{"tag": "h1", "ref": "h1", "children": ["Topic: Arctic bear report"]}, _p(sentence)],
                },
                {"op": "state", "name": "after"},
            ],
        )["results"]["after"]["cssHighlights"]
        assert len(t9b) == 1
        assert (t9b[0]["startOffset"], t9b[0]["endOffset"]) == (46, 50)

        t9c = _run_dom_scenario(
            body=[_p(sentence)],
            seed_storage={
                "ielts_wb_hl_v1:read:4217": [
                    {
                        "id": "hl_legacy_1",
                        "text": "bear",
                        "prefix": "in the Arctic. The brown ",
                        "suffix": " lives in forests.",
                    }
                ]
            },
            steps=[{"op": "state", "name": "state"}],
        )["results"]["state"]["cssHighlights"]
        assert len(t9c) == 1
        assert (t9c[0]["startOffset"], t9c[0]["endOffset"]) == (46, 50)

class TestSwiftWebViewHighlightContract:
    def test_webview_swift_contract_and_invariants(self) -> None:
        src = WEBVIEW_SWIFT.read_text(encoding="utf-8")
        for token in (
            "public var onHighlightActionFailed: ((String) -> Void)?",
            "public func highlightCurrentSelection(fallbackDraft: SelectionClipDraft? = nil)",
            "public func removeHighlightsInCurrentSelection(fallbackDraft: SelectionClipDraft? = nil)",
            'dict["is_fully_highlighted"]',
        ):
            assert token in src
        assert "JSONDecoder()" not in src


class TestNormalizedTextMapCachingAndStyleScoping:
    @staticmethod
    def _realistic_multi_paragraph_body() -> list[dict[str, Any]]:
        return [
            {"comment": "top-level template comment"},
            {"tag": "script", "children": ["window.__ignored = true;"]},
            {"tag": "svg", "children": [{"tag": "path"}]},
            {"tag": "div", "attrs": {"hidden": ""}, "children": ["Hidden attribute banner"]},
            {"tag": "div", "attrs": {"aria-hidden": "true"}, "children": ["Aria hidden icon text"]},
            {"tag": "div", "attrs": {"data-ielts-wb-clutter": "1"}, "children": ["Clutter sidebar"]},
            {"tag": "div", "style": {"display": "none"}, "children": ["Inline display none"]},
            {"tag": "span", "ref": "empty_leading"},
            {
                "tag": "article",
                "ref": "art",
                "children": [
                    {
                        "tag": "p",
                        "ref": "p1",
                        "children": [
                            "Polar bears inhabit ",
                            {"tag": "span", "ref": "s1", "children": ["Arctic sea ice"]},
                            " across northern regions.",
                            {"tag": "br"},
                            {"tag": "span", "ref": "empty_after_br"},
                        ],
                    },
                    {
                        "tag": "p",
                        "ref": "p2",
                        "children": [
                            "Their ",
                            {"tag": "span", "computedStyle": {"display": "none"}, "children": ["CSS HIDDEN"]},
                            " ",
                            {"tag": "span", "ref": "s2", "children": ["thick insulation"]},
                            " conserves body heat.",
                        ],
                    },
                    {
                        "tag": "p",
                        "ref": "p3",
                        "children": [
                            {
                                "tag": "span",
                                "computedStyle": {"visibility": "hidden"},
                                "children": [
                                    "Hidden prefix ",
                                    {
                                        "tag": "span",
                                        "ref": "vis_child",
                                        "computedStyle": {"visibility": "visible"},
                                        "children": ["Visible descendant"],
                                    },
                                ],
                            },
                            " remains selectable.",
                        ],
                    },
                ],
            },
        ]

    def test_cmd_e_halves_computed_style_calls_and_skips_cheap_nodes_without_mutation_observer(self) -> None:
        # Elements under body that legitimately require getComputedStyle:
        # article (1), p1 (1), s1 (1), p2 (1), css-hidden span (1), s2 (1),
        # p3 (1), vis-hidden span (1), vis_child span (1) => 9 total.
        # Skipped without getComputedStyle: comment, script, svg (+path),
        # hidden div, aria-hidden div, clutter div, inline display:none div,
        # empty_leading span (prevWasSpace=true), br, empty_after_br span (prevWasSpace=true).
        r = _run_dom_scenario(
            body=self._realistic_multi_paragraph_body(),
            enable_mutation_observer=False,
            steps=[
                {"op": "resetComputedStyleCalls"},
                _sel(["s1", 0], 0, ["s1", 0], 14),
                {"op": "extract", "name": "ext1"},
                {"op": "getComputedStyleCalls", "name": "after_extract"},
                {"op": "resetComputedStyleCalls"},
                {"op": "cmdE", "name": "cmd_e_apply"},
                {"op": "getComputedStyleCalls", "name": "after_cmd_e_apply"},
                {"op": "resetComputedStyleCalls"},
                _sel(["s1", 0], 0, ["s1", 0], 14),
                {"op": "cmdE", "name": "cmd_e_remove"},
                {"op": "getComputedStyleCalls", "name": "after_cmd_e_remove"},
                _sel(["vis_child", 0], 0, ["vis_child", 0], 18),
                {"op": "highlight", "name": "hl_vis_child"},
                _sel(["p2", 0], 0, ["s2", 0], 16),
                {"op": "highlight", "name": "hl_skip_css_hidden"},
            ],
        )["results"]

        single_walk_calls = r["after_extract"]["calls"]
        assert single_walk_calls == 9
        # Cmd+E shares a single precomputed text map across isSelectionFullyHighlighted + apply/remove.
        assert r["after_cmd_e_apply"]["calls"] == single_walk_calls
        assert _texts(r["cmd_e_apply"]) == ["Arctic sea ice"]
        assert r["after_cmd_e_remove"]["calls"] == single_walk_calls
        assert _texts(r["cmd_e_remove"]) == []
        # Stylesheet-hidden and visibility:visible descendant semantics remain exact.
        assert r["hl_vis_child"]["res"]["ok"] is True
        assert _texts(r["hl_vis_child"]) == ["Visible descendant"]
        assert r["hl_skip_css_hidden"]["res"]["ok"] is True
        assert all("CSS HIDDEN" not in t for t in _texts(r["hl_skip_css_hidden"]))

    def test_cached_text_map_reused_across_selections_and_invalidated_on_mutations(self) -> None:
        r = _run_dom_scenario(
            body=self._realistic_multi_paragraph_body(),
            enable_mutation_observer=True,
            steps=[
                {"op": "resetComputedStyleCalls"},
                _sel(["s1", 0], 0, ["s1", 0], 14),
                {"op": "extract", "name": "ext1"},
                {"op": "getComputedStyleCalls", "name": "c_after_ext1"},
                {"op": "resetComputedStyleCalls"},
                _sel(["s2", 0], 0, ["s2", 0], 16),
                {"op": "extract", "name": "ext2"},
                {"op": "state", "name": "state1"},
                {"op": "cmdE", "name": "cmd_e_apply"},
                {"op": "getComputedStyleCalls", "name": "c_after_cached_ops"},
                # Synchronous characterData mutation (without flushing observer callbacks):
                # takeRecords() must catch it and rebuild cleanly.
                {"op": "resetComputedStyleCalls"},
                {"op": "setText", "ref": ["s2", 0], "value": "dense blubber"},
                _sel(["s2", 0], 0, ["s2", 0], 13),
                {"op": "extract", "name": "ext_after_sync_text"},
                {"op": "getComputedStyleCalls", "name": "c_after_sync_text"},
                # Asynchronous childList mutation burst: one-shot observer disconnects on first flush.
                {"op": "appendChild", "parent": "art", "node": {"tag": "p", "ref": "p4", "children": ["Migratory seals travel far."]}},
                {"op": "flushMutations"},
                {"op": "getComputedStyleCalls", "name": "c_after_flush"},
                {"op": "resetComputedStyleCalls"},
                _sel(["p4", 0], 0, ["p4", 0], 15),
                {"op": "extract", "name": "ext_p4"},
                {"op": "getComputedStyleCalls", "name": "c_after_p4"},
                # Visibility attribute mutation invalidates cache cleanly.
                {"op": "resetComputedStyleCalls"},
                {"op": "setAttr", "ref": "s2", "attr": "hidden", "value": ""},
                {"op": "flushMutations"},
                _sel(["p4", 0], 0, ["p4", 0], 15),
                {"op": "extract", "name": "ext_after_attr"},
                {"op": "getComputedStyleCalls", "name": "c_after_attr"},
                # Route change via pushState invalidates cache cleanly.
                {"op": "resetComputedStyleCalls"},
                {
                    "op": "pushState",
                    "url": "https://liuxue.koolearn.com/ielts/read/answer/?id=9999&label=2000&source=order",
                    "body": [_p("Fresh passage text for route two.", "p_new")],
                },
                _sel(["p_new", 0], 0, ["p_new", 0], 13),
                {"op": "extract", "name": "ext_route2"},
                {"op": "getComputedStyleCalls", "name": "c_after_route2"},
            ],
        )["results"]

        assert r["c_after_ext1"]["calls"] == 9
        # Repeated extract, state, and Cmd+E all reuse the cached map with zero getComputedStyle calls.
        assert r["c_after_cached_ops"]["calls"] == 0
        assert _texts(r["cmd_e_apply"]) == ["thick insulation"]
        # Synchronous text change patched cache incrementally via takeRecords() with 0 getComputedStyle calls.
        assert r["ext_after_sync_text"]["selected_text"] == "dense blubber"
        assert r["c_after_sync_text"]["calls"] == 0
        assert r["c_after_sync_text"]["disconnectCalls"] == 0
        assert r["c_after_sync_text"]["observeCalls"] == 0
        # One-shot observer disconnected on flush, then rebuilt cleanly on next extract (+1 for p4 => 10).
        assert r["c_after_flush"]["activeObservers"] < r["c_after_ext1"]["activeObservers"]
        assert r["ext_p4"]["selected_text"] == "Migratory seals"
        assert r["c_after_p4"]["calls"] == 10
        # Visibility attribute mutation invalidated cache; hidden s2 is now skipped (-1 => 9).
        assert r["c_after_attr"]["calls"] == 9
        # Route reset invalidated cache and rebuilt for new single-paragraph body (1 call).
        assert r["ext_route2"]["selected_text"] == "Fresh passage"
        assert r["c_after_route2"]["calls"] == 1

    def test_highlight_restore_skips_duplicate_synchronous_attempt_when_body_exists(self) -> None:
        # Seed an offscreen highlight so initial restore does not satisfy all saved highlights
        # and proceeds into startObs(false). With the duplicate synchronous attempt() removed,
        # initial load only traverses the DOM once (2 calls: art + p1).
        out = _run_dom_scenario(
            body=[
                {
                    "tag": "article",
                    "ref": "art",
                    "children": [_p("Polar bears live in the Arctic.")],
                }
            ],
            enable_mutation_observer=True,
            seed_storage={
                "ielts_wb_hl_v1:read:4217": [
                    {"id": "hl_offscreen", "text": "Offscreen passage highlight", "prefix": "", "suffix": ""}
                ]
            },
            steps=[],
        )
        assert out["computedStyleCalls"] == 2

    def test_cache_invalidates_on_pure_mode_root_attrs_collapsible_and_head_style_updates(self) -> None:
        # Verifies that getNormalizedTextMap's one-shot MutationObserver observes
        # document.documentElement without a narrow attributeFilter, so:
        # 1) Pure Mode `.ielts-wb-pure` toggles on <html>,
        # 2) `data-*` attribute mutations,
        # 3) `aria-expanded` attribute mutations,
        # 4) `<details open>` attribute mutations, and
        # 5) `<head><style>` insertions and textContent updates
        # all invalidate the cached text map (both synchronously via takeRecords()
        # and asynchronously via observer flush) and preserve exact highlight/selection offsets.
        body = [
            {
                "tag": "div",
                "ref": "pure_banner",
                "computedStyle": {"display": "none"},
                "children": ["Pure Mode banner text"],
            },
            {
                "tag": "div",
                "ref": "data_panel",
                "attrs": {"data-state": "closed"},
                "computedStyle": {"display": "none"},
                "children": ["Data panel text"],
            },
            {
                "tag": "button",
                "ref": "accordion_btn",
                "attrs": {"aria-expanded": "false"},
                "children": ["Toggle"],
            },
            {
                "tag": "div",
                "ref": "accordion_panel",
                "computedStyle": {"display": "none"},
                "children": ["Accordion body text"],
            },
            {
                "tag": "details",
                "ref": "details_el",
                "children": [
                    {"tag": "summary", "ref": "details_sum", "children": ["Hint"]},
                    {
                        "tag": "p",
                        "ref": "details_body",
                        "computedStyle": {"display": "none"},
                        "children": ["Collapsible details text"],
                    },
                ],
            },
            {
                "tag": "p",
                "ref": "styled_para",
                "computedStyle": {"display": "block"},
                "children": ["Dynamic head-styled paragraph"],
            },
            {
                "tag": "p",
                "ref": "passage",
                "children": ["Glaciers retreat rapidly in warmer decades."],
            },
        ]

        r = _run_dom_scenario(
            body=body,
            pure_mode=True,
            enable_mutation_observer=True,
            steps=[
                # Warm the cache and highlight a phrase in the passage.
                {"op": "resetComputedStyleCalls"},
                _sel(["passage", 0], 0, ["passage", 0], 16),
                {"op": "highlight", "name": "hl_initial"},
                {"op": "getComputedStyleCalls", "name": "c_initial"},
                # 1) Toggle Pure Mode off on <html> (synchronously, without flushing observers):
                # pure_banner becomes visible; cache must invalidate via takeRecords() and
                # re-render / extract offsets accurately.
                {"op": "resetComputedStyleCalls"},
                {
                    "op": "toggleClass",
                    "ref": "HTML",
                    "className": "ielts-wb-pure",
                    "force": False,
                    "computedStyles": {"pure_banner": {"display": "block"}},
                },
                _sel(["pure_banner", 0], 0, ["pure_banner", 0], 16),
                {"op": "highlight", "name": "hl_after_pure_toggle"},
                {"op": "getComputedStyleCalls", "name": "c_after_pure_toggle"},
                # 2) data-* attribute mutation on data_panel (with flush):
                {"op": "resetComputedStyleCalls"},
                {
                    "op": "setAttr",
                    "ref": "data_panel",
                    "attr": "data-state",
                    "value": "open",
                    "computedStyles": {"data_panel": {"display": "block"}},
                },
                {"op": "flushMutations"},
                _sel(["data_panel", 0], 0, ["data_panel", 0], 15),
                {"op": "highlight", "name": "hl_after_data_attr"},
                {"op": "getComputedStyleCalls", "name": "c_after_data_attr"},
                # 3) aria-expanded attribute mutation (synchronous takeRecords):
                {"op": "resetComputedStyleCalls"},
                {
                    "op": "setAttr",
                    "ref": "accordion_btn",
                    "attr": "aria-expanded",
                    "value": "true",
                    "computedStyles": {"accordion_panel": {"display": "block"}},
                },
                _sel(["accordion_panel", 0], 0, ["accordion_panel", 0], 19),
                {"op": "highlight", "name": "hl_after_aria_expanded"},
                {"op": "getComputedStyleCalls", "name": "c_after_aria_expanded"},
                # 4) <details open> attribute mutation:
                {"op": "resetComputedStyleCalls"},
                {
                    "op": "setAttr",
                    "ref": "details_el",
                    "attr": "open",
                    "value": "",
                    "computedStyles": {"details_body": {"display": "block"}},
                },
                {"op": "flushMutations"},
                _sel(["details_body", 0], 0, ["details_body", 0], 24),
                {"op": "highlight", "name": "hl_after_details_open"},
                {"op": "getComputedStyleCalls", "name": "c_after_details_open"},
                # 5a) <head><style> insertion hiding styled_para:
                {"op": "resetComputedStyleCalls"},
                {
                    "op": "appendChild",
                    "parent": "HEAD",
                    "node": {"tag": "style", "ref": "dyn_style", "children": ["#styled { display: none; }"]},
                    "computedStyles": {"styled_para": {"display": "none"}},
                },
                {"op": "flushMutations"},
                {"op": "renderHighlights", "name": "render_after_head_style_add"},
                {"op": "getComputedStyleCalls", "name": "c_after_head_style_add"},
                # 5b) <head><style> textContent update restoring styled_para (synchronous):
                {"op": "resetComputedStyleCalls"},
                {
                    "op": "setText",
                    "ref": "dyn_style",
                    "value": "#styled { display: block; }",
                    "computedStyles": {"styled_para": {"display": "block"}},
                },
                _sel(["styled_para", 0], 0, ["styled_para", 0], 19),
                {"op": "highlight", "name": "hl_after_head_style_edit"},
                {"op": "getComputedStyleCalls", "name": "c_after_head_style_edit"},
            ],
        )["results"]

        assert r["c_initial"]["calls"] > 0
        assert _texts(r["hl_initial"]) == ["Glaciers retreat"]

        # 1) Pure Mode toggle on <html> invalidated cache and mapped newly visible banner + kept highlight intact.
        assert r["c_after_pure_toggle"]["calls"] > 0
        assert r["hl_after_pure_toggle"]["res"]["ok"] is True
        assert set(_texts(r["hl_after_pure_toggle"])) == {"Glaciers retreat", "Pure Mode banner"}

        # 2) data-* mutation invalidated cache and mapped newly visible data_panel.
        assert r["c_after_data_attr"]["calls"] > 0
        assert r["hl_after_data_attr"]["res"]["ok"] is True
        assert "Data panel text" in _texts(r["hl_after_data_attr"])

        # 3) aria-expanded mutation invalidated cache and mapped newly visible accordion_panel.
        assert r["c_after_aria_expanded"]["calls"] > 0
        assert r["hl_after_aria_expanded"]["res"]["ok"] is True
        assert "Accordion body text" in _texts(r["hl_after_aria_expanded"])

        # 4) <details open> mutation invalidated cache and mapped newly visible details_body.
        assert r["c_after_details_open"]["calls"] > 0
        assert r["hl_after_details_open"]["res"]["ok"] is True
        assert "Collapsible details text" in _texts(r["hl_after_details_open"])

        # 5a) <head><style> insertion invalidated cache and re-resolved highlights cleanly.
        assert r["c_after_head_style_add"]["calls"] > 0
        assert "Glaciers retreat" in _texts(r["render_after_head_style_add"])

        # 5b) <head><style> textContent update invalidated cache and mapped restored styled_para.
        assert r["c_after_head_style_edit"]["calls"] > 0
        assert r["hl_after_head_style_edit"]["res"]["ok"] is True
        assert "Dynamic head-styled" in _texts(r["hl_after_head_style_edit"])
        assert "Glaciers retreat" in _texts(r["hl_after_head_style_edit"])

    def test_unrelated_attribute_mutations_keep_cache_warm_without_observer_churn(self) -> None:
        # Unrelated attribute updates (aria-valuenow, style width, data-seconds, leaf hover class,
        # data-tooltip) must keep normalizedTextMapCache warm without full-document style scans or
        # sharedMutationObserver disconnect churn, while real style/class visibility changes still
        # invalidate the cache cleanly.
        body = [
            {
                "tag": "div",
                "ref": "progress_bar",
                "attrs": {"aria-valuenow": "10", "style": "width: 10%"},
                "children": ["10%"],
            },
            {
                "tag": "span",
                "ref": "timer_label",
                "attrs": {"data-seconds": "120"},
                "children": ["02:00"],
            },
            {
                "tag": "button",
                "ref": "tooltip_btn",
                "attrs": {"data-tooltip": "First hint"},
                "children": ["Hint"],
            },
            {
                "tag": "p",
                "ref": "passage",
                "children": [
                    "Warming ",
                    {"tag": "span", "ref": "hover_word", "attrs": {"class": "word"}, "children": ["glaciers"]},
                    " retreat rapidly.",
                ],
            },
            {
                "tag": "div",
                "ref": "accordion_wrap",
                "attrs": {"class": "accordion"},
                "children": [
                    {
                        "tag": "p",
                        "ref": "accordion_inner",
                        "computedStyle": {"display": "none"},
                        "children": ["Expanded accordion paragraph"],
                    }
                ],
            },
            {
                "tag": "p",
                "ref": "style_toggle_para",
                "attrs": {"style": "display: none"},
                "children": ["Style toggled paragraph"],
            },
        ]

        r = _run_dom_scenario(
            body=body,
            enable_mutation_observer=True,
            steps=[
                # Pre-register a body subscriber so adding NORMALIZED_TEXT_MAP_OBSERVER_ID
                # exercises incremental syncSharedMutationObserver (0 disconnect calls).
                {"op": "subscribeBodySubtree", "id": "existing_body_sub"},
                {"op": "resetComputedStyleCalls"},
                _sel(["passage", 0], 0, ["passage", 0], 7),
                {"op": "extract", "name": "ext_initial"},
                {"op": "getComputedStyleCalls", "name": "c_initial"},
                # 1) aria-valuenow mutation (filtered by attributeFilter)
                {"op": "resetComputedStyleCalls"},
                {"op": "setAttr", "ref": "progress_bar", "attr": "aria-valuenow", "value": "25"},
                {"op": "flushMutations"},
                {"op": "extract", "name": "ext_after_aria_valuenow"},
                {"op": "getComputedStyleCalls", "name": "c_after_aria_valuenow"},
                # 2) style width mutation (neither oldValue nor new style mentions display/visibility)
                {"op": "resetComputedStyleCalls"},
                {"op": "setAttr", "ref": "progress_bar", "attr": "style", "value": "width: 45%"},
                {"op": "flushMutations"},
                {"op": "extract", "name": "ext_after_style_width"},
                {"op": "getComputedStyleCalls", "name": "c_after_style_width"},
                # 3) data-seconds mutation (filtered by attributeFilter)
                {"op": "resetComputedStyleCalls"},
                {"op": "setAttr", "ref": "timer_label", "attr": "data-seconds", "value": "119"},
                {"op": "flushMutations"},
                {"op": "extract", "name": "ext_after_data_seconds"},
                {"op": "getComputedStyleCalls", "name": "c_after_data_seconds"},
                # 4) data-tooltip mutation (filtered by attributeFilter)
                {"op": "resetComputedStyleCalls"},
                {"op": "setAttr", "ref": "tooltip_btn", "attr": "data-tooltip", "value": "Second hint"},
                {"op": "flushMutations"},
                {"op": "extract", "name": "ext_after_data_tooltip"},
                {"op": "getComputedStyleCalls", "name": "c_after_data_tooltip"},
                # 5) hover class mutation on leaf element whose visibility/block state is unchanged
                {"op": "resetComputedStyleCalls"},
                {"op": "toggleClass", "ref": "hover_word", "className": "is-hovered", "force": True},
                {"op": "flushMutations"},
                {"op": "getComputedStyleCalls", "name": "c_hover_flush"},
                {"op": "resetComputedStyleCalls"},
                _sel(["hover_word", 0], 0, ["hover_word", 0], 8),
                {"op": "extract", "name": "ext_after_hover"},
                {"op": "getComputedStyleCalls", "name": "c_after_hover_extract"},
                # 6) Edge case: non-leaf class mutation MUST invalidate (descendant CSS rule)
                {"op": "resetComputedStyleCalls"},
                {
                    "op": "toggleClass",
                    "ref": "accordion_wrap",
                    "className": "is-open",
                    "force": True,
                    "computedStyles": {"accordion_inner": {"display": "block"}},
                },
                {"op": "flushMutations"},
                _sel(["accordion_inner", 0], 0, ["accordion_inner", 0], 18),
                {"op": "extract", "name": "ext_after_non_leaf_class"},
                {"op": "getComputedStyleCalls", "name": "c_after_non_leaf_class"},
                # 7) Edge case: style removing display:none even when oldValue is unavailable (null)
                # MUST fall back to computed style snapshot and invalidate cleanly.
                {"op": "resetComputedStyleCalls"},
                {
                    "op": "setAttr",
                    "ref": "style_toggle_para",
                    "attr": "style",
                    "value": "width: 80%",
                    "omitOldValue": True,
                },
                {"op": "flushMutations"},
                _sel(["style_toggle_para", 0], 0, ["style_toggle_para", 0], 13),
                {"op": "extract", "name": "ext_after_style_reveal"},
                {"op": "getComputedStyleCalls", "name": "c_after_style_reveal"},
                # 8) Edge case: leaf class mutation that actually hides the leaf MUST invalidate.
                {"op": "resetComputedStyleCalls"},
                {
                    "op": "toggleClass",
                    "ref": "hover_word",
                    "className": "is-hidden",
                    "force": True,
                    "computedStyles": {"hover_word": {"display": "none"}},
                },
                {"op": "flushMutations"},
                _sel(["passage", 0], 0, ["passage", 0], 7),
                {"op": "extract", "name": "ext_after_leaf_hide"},
                {"op": "getComputedStyleCalls", "name": "c_after_leaf_hide"},
            ],
        )["results"]

        # Initial build added documentElement incrementally without disconnecting existing body subscriber.
        assert r["c_initial"]["calls"] > 0
        assert r["c_initial"]["disconnectCalls"] == 0
        assert r["c_initial"]["observeCalls"] == 1

        # Unrelated attributes keep cache warm with zero getComputedStyle and zero observer churn.
        for key in (
            "c_after_aria_valuenow",
            "c_after_style_width",
            "c_after_data_seconds",
            "c_after_data_tooltip",
        ):
            assert r[key]["calls"] == 0, f"Expected 0 getComputedStyle calls for {key}, got {r[key]}"
            assert r[key]["disconnectCalls"] == 0, f"Expected 0 disconnects for {key}, got {r[key]}"
            assert r[key]["observeCalls"] == 0, f"Expected 0 observes for {key}, got {r[key]}"

        # Leaf hover class checks only the mutated leaf (1 call, 0 disconnects) and keeps cache warm (0 calls on extract).
        assert r["c_hover_flush"]["calls"] <= 1
        assert r["c_hover_flush"]["disconnectCalls"] == 0
        assert r["c_hover_flush"]["observeCalls"] == 0
        assert r["ext_after_hover"]["selected_text"] == "glaciers"
        assert r["c_after_hover_extract"]["calls"] == 0
        assert r["c_after_hover_extract"]["disconnectCalls"] == 0
        assert r["c_after_hover_extract"]["observeCalls"] == 0

        # Real visibility/layout changes invalidate and rebuild accurately.
        assert r["c_after_non_leaf_class"]["calls"] > 0
        assert r["ext_after_non_leaf_class"]["selected_text"] == "Expanded accordion"
        assert r["c_after_style_reveal"]["calls"] > 0
        assert r["ext_after_style_reveal"]["selected_text"] == "Style toggled"
        assert r["c_after_leaf_hide"]["calls"] > 0
        assert r["ext_after_leaf_hide"]["selected_text"] == "Warming"

    def test_off_tab_highlights_gate_steady_state_clicks_while_part_switch_and_no_observer_restore(self) -> None:
        # Seeds off-tab highlights on Part 2 and asserts steady-state clicks trigger zero
        # getComputedStyle calls, zero observer disconnects/observes, and zero redundant
        # CSS.highlights updates — while a same-URL part switch (replaceBody + click) restores
        # Part 1 highlights within 120ms, and missing MutationObserver never falsely skips re-render.
        off_tab_seed = [
            {"id": "hl_p1_1", "text": "transport booking", "occ": 0, "prefix": "Part 1 ", "suffix": " details."},
            {"id": "hl_p1_2", "text": "airport shuttle", "occ": 0, "prefix": "Use the ", "suffix": " service."},
            {"id": "hl_p1_3", "text": "departure lounge", "occ": 0, "prefix": "Meet at ", "suffix": " early."},
        ]
        part2_body = [
            {
                "tag": "header",
                "ref": "hdr",
                "attrs": {"class": "exam-header"},
                "children": [
                    {"tag": "span", "ref": "timer", "attrs": {"class": "exam-timer"}, "children": ["59:59"]},
                ],
            },
            {
                "tag": "article",
                "ref": "part2_article",
                "children": [
                    _p("Part 2 campus library orientation map.", "p2_1"),
                    _p("Opening hours start at 09:00 every weekday.", "p2_2"),
                ],
            },
        ]
        part1_body = [
            {
                "tag": "header",
                "ref": "hdr",
                "attrs": {"class": "exam-header"},
                "children": [
                    {"tag": "span", "ref": "timer", "attrs": {"class": "exam-timer"}, "children": ["59:50"]},
                ],
            },
            {
                "tag": "article",
                "ref": "part1_article",
                "children": [
                    _p("Part 1 transport booking details.", "p1_1"),
                    _p("Use the airport shuttle service.", "p1_2"),
                    _p("Meet at departure lounge early.", "p1_3"),
                ],
            },
        ]

        # 1) 0 local highlights, 3 off-tab highlights across 5 steady-state clicks, then Part 1 switch.
        steps_zero_local: list[dict[str, Any]] = [{"op": "resetComputedStyleCalls"}]
        for _ in range(5):
            steps_zero_local.extend(
                [
                    {"op": "click"},
                    {"op": "advance", "ms": 150},
                ]
            )
        steps_zero_local.extend(
            [
                {"op": "getComputedStyleCalls", "name": "c_after_steady_clicks"},
                # Same-URL part switch back to Part 1 + click must restore Part 1 highlights in 120ms.
                {"op": "replaceBody", "body": part1_body},
                {"op": "click"},
                {"op": "advance", "ms": 150},
                {"op": "state", "name": "after_part1_switch"},
            ]
        )
        r0 = _run_dom_scenario(
            body=part2_body,
            enable_mutation_observer=True,
            seed_storage={"ielts_wb_hl_v1:read:4217": off_tab_seed},
            steps=steps_zero_local,
        )["results"]

        assert r0["c_after_steady_clicks"]["calls"] == 0
        assert r0["c_after_steady_clicks"]["disconnectCalls"] == 0
        assert r0["c_after_steady_clicks"]["observeCalls"] == 0
        assert r0["c_after_steady_clicks"]["cssHighlightSetCalls"] == 0
        assert r0["c_after_steady_clicks"]["cssHighlightDeleteCalls"] == 0
        assert sorted(_texts(r0["after_part1_switch"])) == [
            "airport shuttle",
            "departure lounge",
            "transport booking",
        ]

        # 2) 1 local highlight + 3 off-tab highlights across 5 steady-state clicks.
        mixed_seed = off_tab_seed + [
            {"id": "hl_p2_local", "text": "campus library", "occ": 0, "prefix": "Part 2 ", "suffix": " orientation map."}
        ]
        steps_one_local: list[dict[str, Any]] = [{"op": "resetComputedStyleCalls"}]
        for _ in range(5):
            steps_one_local.extend(
                [
                    {"op": "click"},
                    {"op": "advance", "ms": 150},
                ]
            )
        steps_one_local.extend(
            [
                {"op": "getComputedStyleCalls", "name": "c_after_steady_clicks"},
                {"op": "replaceBody", "body": part1_body},
                {"op": "click"},
                {"op": "advance", "ms": 150},
                {"op": "state", "name": "after_part1_switch"},
            ]
        )
        r1 = _run_dom_scenario(
            body=part2_body,
            enable_mutation_observer=True,
            seed_storage={"ielts_wb_hl_v1:read:4217": mixed_seed},
            steps=steps_one_local,
        )["results"]

        assert r1["c_after_steady_clicks"]["calls"] == 0
        assert r1["c_after_steady_clicks"]["disconnectCalls"] == 0
        assert r1["c_after_steady_clicks"]["observeCalls"] == 0
        assert r1["c_after_steady_clicks"]["cssHighlightSetCalls"] == 0
        assert r1["c_after_steady_clicks"]["cssHighlightDeleteCalls"] == 0
        assert sorted(_texts(r1["after_part1_switch"])) == [
            "airport shuttle",
            "departure lounge",
            "transport booking",
        ]

        # 3) Hardening: when MutationObserver is unavailable (!normalizedTextMapCache), even a call
        #    passing a precomputedTextMap (via extract/state) must NOT falsely skip re-rendering.
        r_no_obs = _run_dom_scenario(
            body=part2_body,
            enable_mutation_observer=False,
            seed_storage={"ielts_wb_hl_v1:read:4217": off_tab_seed},
            steps=[
                {"op": "replaceBody", "body": part1_body},
                _sel(["p1_1", 0], 7, ["p1_1", 0], 24),
                {"op": "extract", "name": "ext_no_obs"},
                {"op": "state", "name": "state_no_obs"},
            ],
        )["results"]
        assert r_no_obs["ext_no_obs"]["selected_text"] == "transport booking"
        assert sorted(_texts(r_no_obs["state_no_obs"])) == [
            "airport shuttle",
            "departure lounge",
            "transport booking",
        ]

    def test_character_data_mutations_including_shrinking_timer_and_lyric_invalidate_cleanly(self) -> None:
        # All characterData mutations — including shrinking countdown timers ("10:00" -> "9:59")
        # and listening transcript nodes (.lyric-item) — MUST invalidate normalizedTextMapCache
        # and bump highlightDomVersion so projectDomRangeToTextMap never hits IndexSizeError
        # on stale text offsets.
        body = [
            {
                "tag": "header",
                "ref": "hdr",
                "attrs": {"class": "exam-header"},
                "children": [
                    {"tag": "span", "ref": "timer", "attrs": {"class": "exam-timer"}, "children": ["10:00"]},
                ],
            },
            {
                "tag": "section",
                "ref": "listening_wrap",
                "attrs": {"class": "listening-transcript"},
                "children": [
                    {"tag": "div", "ref": "lyric", "attrs": {"class": "lyric-item"}, "children": ["09:59"]},
                ],
            },
            {
                "tag": "article",
                "ref": "article",
                "children": [
                    _p("Urban transit reforms reduce congestion quickly.", "p1"),
                ],
            },
        ]
        r = _run_dom_scenario(
            body=body,
            enable_mutation_observer=True,
            steps=[
                # Warm cache initially
                _sel(["p1", 0], 0, ["p1", 0], 13),
                {"op": "extract", "name": "ext_initial"},
                # 1) Shrink timer text "10:00" -> "9:59": must invalidate cache so bsearch never
                #    probes offset 4/5 on a 4-char Text node (IndexSizeError).
                {"op": "resetComputedStyleCalls"},
                {"op": "setText", "ref": ["timer", 0], "value": "9:59"},
                {"op": "flushMutations"},
                _sel(["p1", 0], 0, ["p1", 0], 13),
                {"op": "extract", "name": "ext_after_timer_shrink"},
                {"op": "highlight", "name": "hl_after_timer_shrink"},
                {"op": "getComputedStyleCalls", "name": "c_after_timer_shrink"},
                {"op": "state", "name": "state_after_timer_shrink"},
                # 2) Mutate .lyric-item transcript text (clock-like -> transcript text):
                #    must invalidate cache and bump highlightDomVersion so click restores newly matching highlights.
                {"op": "resetComputedStyleCalls"},
                {"op": "setText", "ref": ["lyric", 0], "value": "Transcript line ready."},
                {"op": "flushMutations"},
                _sel(["lyric", 0], 0, ["lyric", 0], 15),
                {"op": "extract", "name": "ext_after_lyric_edit"},
                {"op": "highlight", "name": "hl_after_lyric_edit"},
                {"op": "getComputedStyleCalls", "name": "c_after_lyric_edit"},
                {"op": "state", "name": "state_after_lyric_edit"},
            ],
        )["results"]

        assert r["ext_initial"]["selected_text"] == "Urban transit"
        assert r["c_after_timer_shrink"]["calls"] == 0
        assert r["c_after_timer_shrink"]["disconnectCalls"] == 0
        assert r["c_after_timer_shrink"]["observeCalls"] == 0
        assert r["ext_after_timer_shrink"]["selected_text"] == "Urban transit"
        assert r["hl_after_timer_shrink"]["res"]["ok"] is True
        assert r["hl_after_timer_shrink"]["res"]["rendered_count"] == 1
        assert _texts(r["state_after_timer_shrink"]) == ["Urban transit"]

        assert r["c_after_lyric_edit"]["calls"] == 0
        assert r["c_after_lyric_edit"]["disconnectCalls"] == 0
        assert r["c_after_lyric_edit"]["observeCalls"] == 0
        assert r["ext_after_lyric_edit"]["selected_text"] == "Transcript line"
        assert r["hl_after_lyric_edit"]["res"]["ok"] is True
        assert r["hl_after_lyric_edit"]["res"]["rendered_count"] == 2
        assert sorted(_texts(r["state_after_lyric_edit"])) == ["Transcript line", "Urban transit"]

        # 3) Verify characterData mutation bumps highlightDomVersion so an off-tab highlight whose
        #    text appears via characterData in .lyric-item is restored on the next click.
        r_dom_ver = _run_dom_scenario(
            body=body,
            enable_mutation_observer=True,
            seed_storage={
                "ielts_wb_hl_v1:read:4217": [
                    {"id": "hl_lyric", "text": "Transcript line", "occ": 0, "prefix": "", "suffix": " ready."}
                ]
            },
            steps=[
                {"op": "state", "name": "before_lyric_mutation"},
                {"op": "resetComputedStyleCalls"},
                {"op": "setText", "ref": ["lyric", 0], "value": "Transcript line ready."},
                {"op": "flushMutations"},
                {"op": "click"},
                {"op": "advance", "ms": 150},
                {"op": "getComputedStyleCalls", "name": "c_after_lyric_restore"},
                {"op": "state", "name": "after_lyric_mutation_click"},
            ],
        )["results"]
        assert _texts(r_dom_ver["before_lyric_mutation"]) == []
        assert r_dom_ver["c_after_lyric_restore"]["calls"] == 0
        assert r_dom_ver["c_after_lyric_restore"]["disconnectCalls"] == 0
        assert r_dom_ver["c_after_lyric_restore"]["observeCalls"] == 0
        assert _texts(r_dom_ver["after_lyric_mutation_click"]) == ["Transcript line"]

    def test_timed_practice_character_data_ticks_keep_clicks_and_selections_zero_style_zero_churn(self) -> None:
        off_tab_seed = [
            {"id": "hl_p1_1", "text": "transport booking", "occ": 0, "prefix": "Part 1 ", "suffix": " details."},
            {"id": "hl_p1_2", "text": "airport shuttle", "occ": 0, "prefix": "Use the ", "suffix": " service."},
            {"id": "hl_p1_3", "text": "departure lounge", "occ": 0, "prefix": "Meet at ", "suffix": " early."},
        ]
        mixed_seed = off_tab_seed + [
            {"id": "hl_p2_local", "text": "campus library", "occ": 0, "prefix": "Part 2 ", "suffix": " orientation map."}
        ]
        part2_body = [
            {
                "tag": "header",
                "ref": "hdr",
                "attrs": {"class": "exam-header"},
                "children": [
                    {"tag": "span", "ref": "timer", "attrs": {"class": "exam-timer"}, "children": ["10:00"]},
                ],
            },
            {
                "tag": "article",
                "ref": "part2_article",
                "children": [
                    _p("Part 2 campus library orientation map.", "p2_1"),
                    _p("Opening hours start at 09:00 every weekday.", "p2_2"),
                ],
            },
        ]
        part1_body = [
            {
                "tag": "header",
                "ref": "hdr",
                "attrs": {"class": "exam-header"},
                "children": [
                    {"tag": "span", "ref": "timer", "attrs": {"class": "exam-timer"}, "children": ["09:50"]},
                ],
            },
            {
                "tag": "article",
                "ref": "part1_article",
                "children": [
                    _p("Part 1 transport booking details.", "p1_1"),
                    _p("Use the airport shuttle service.", "p1_2"),
                    _p("Meet at departure lounge early.", "p1_3"),
                ],
            },
        ]
        ticks = ["9:59", "9:58", "9:57", "9:56", "9:55", "9:54", "9:53", "9:52", "9:51", "9:50"]

        # 1) 10 steady-state clicks under 1 Hz ticks with 0 local + 3 off-tab highlights, then part switch.
        steps_clicks_zero: list[dict[str, Any]] = [{"op": "resetComputedStyleCalls"}]
        for t in ticks:
            steps_clicks_zero.extend(
                [
                    {"op": "setText", "ref": ["timer", 0], "value": t},
                    {"op": "flushMutations"},
                    {"op": "click"},
                    {"op": "advance", "ms": 150},
                ]
            )
        steps_clicks_zero.extend(
            [
                {"op": "getComputedStyleCalls", "name": "c_clicks"},
                {"op": "replaceBody", "body": part1_body},
                {"op": "click"},
                {"op": "advance", "ms": 150},
                {"op": "state", "name": "after_part1"},
            ]
        )
        r_zero = _run_dom_scenario(
            body=part2_body,
            enable_mutation_observer=True,
            seed_storage={"ielts_wb_hl_v1:read:4217": off_tab_seed},
            steps=steps_clicks_zero,
        )["results"]
        assert r_zero["c_clicks"]["calls"] == 0
        assert r_zero["c_clicks"]["disconnectCalls"] == 0
        assert r_zero["c_clicks"]["observeCalls"] == 0
        assert r_zero["c_clicks"]["cssHighlightSetCalls"] == 0
        assert r_zero["c_clicks"]["cssHighlightDeleteCalls"] == 0
        assert sorted(_texts(r_zero["after_part1"])) == [
            "airport shuttle",
            "departure lounge",
            "transport booking",
        ]

        # 2) 10 steady-state clicks + 10 selections under 1 Hz ticks with 1 local + 3 off-tab highlights.
        steps_mixed: list[dict[str, Any]] = [{"op": "resetComputedStyleCalls"}]
        for t in ticks:
            steps_mixed.extend(
                [
                    {"op": "setText", "ref": ["timer", 0], "value": t},
                    {"op": "flushMutations"},
                    {"op": "click"},
                    {"op": "advance", "ms": 150},
                ]
            )
        steps_mixed.append({"op": "getComputedStyleCalls", "name": "c_clicks"})
        for idx, t in enumerate(["9:49", "9:48", "9:47", "9:46", "9:45", "9:44", "9:43", "9:42", "9:41", "9:40"]):
            steps_mixed.extend(
                [
                    {"op": "setText", "ref": ["timer", 0], "value": t},
                    {"op": "flushMutations"},
                    _sel(["p2_1", 0], 7, ["p2_1", 0], 21) if idx % 2 == 0 else _sel(["p2_2", 0], 0, ["p2_2", 0], 13),
                    {"op": "extract", "name": f"ext_{idx}"},
                ]
            )
        steps_mixed.append({"op": "getComputedStyleCalls", "name": "c_selections"})
        r_mixed = _run_dom_scenario(
            body=part2_body,
            enable_mutation_observer=True,
            seed_storage={"ielts_wb_hl_v1:read:4217": mixed_seed},
            steps=steps_mixed,
        )["results"]
        assert r_mixed["c_clicks"]["calls"] == 0
        assert r_mixed["c_clicks"]["disconnectCalls"] == 0
        assert r_mixed["c_clicks"]["observeCalls"] == 0
        assert r_mixed["c_clicks"]["cssHighlightSetCalls"] == 0
        assert r_mixed["c_clicks"]["cssHighlightDeleteCalls"] == 0
        assert r_mixed["c_selections"]["calls"] == 0
        assert r_mixed["c_selections"]["disconnectCalls"] == 0
        assert r_mixed["c_selections"]["observeCalls"] == 0
        for idx in range(10):
            ext = r_mixed[f"ext_{idx}"]
            if idx % 2 == 0:
                assert ext["selected_text"] == "campus library"
                assert ext["is_fully_highlighted"] is True
            else:
                assert ext["selected_text"] == "Opening hours"
                assert ext["is_fully_highlighted"] is False

    def test_character_data_in_hidden_or_skipped_subtrees_never_enters_text_map(self) -> None:
        body = [
            {"tag": "div", "ref": "disp_none", "style": {"display": "none"}, "children": ["hidden alpha"]},
            {
                "tag": "div",
                "ref": "vis_hidden",
                "style": {"visibility": "hidden"},
                "children": [
                    "hidden beta",
                    {"tag": "span", "ref": "vis_child", "style": {"visibility": "visible"}, "children": ["visible gamma"]},
                ],
            },
            {"tag": "div", "ref": "attr_hidden", "attrs": {"hidden": ""}, "children": ["hidden delta"]},
            {"tag": "script", "ref": "scr", "children": ["var x = 1;"]},
            _p("Visible passage content stays clean.", "p1"),
        ]
        r = _run_dom_scenario(
            body=body,
            enable_mutation_observer=True,
            seed_storage={
                "ielts_wb_hl_v1:read:4217": [
                    {"id": "hl_secret", "text": "secret match", "occ": 0, "prefix": "", "suffix": ""},
                ]
            },
            steps=[
                {"op": "state", "name": "initial_state"},
                {"op": "resetComputedStyleCalls"},
                {"op": "setText", "ref": ["disp_none", 0], "value": "secret match"},
                {"op": "setText", "ref": ["vis_hidden", 0], "value": "secret match"},
                {"op": "setText", "ref": ["attr_hidden", 0], "value": "secret match"},
                {"op": "setText", "ref": ["scr", 0], "value": "secret match"},
                {"op": "flushMutations"},
                {"op": "click"},
                {"op": "advance", "ms": 150},
                {"op": "getComputedStyleCalls", "name": "c_after_hidden_mutations"},
                {"op": "state", "name": "state_after_hidden_mutations"},
                # Mutating the visibility:visible child inside visibility:hidden DOES patch incrementally and restore.
                {"op": "setText", "ref": ["vis_child", 0], "value": "secret match"},
                {"op": "flushMutations"},
                {"op": "click"},
                {"op": "advance", "ms": 150},
                {"op": "getComputedStyleCalls", "name": "c_after_visible_child"},
                {"op": "state", "name": "state_after_visible_child"},
            ],
        )["results"]
        assert _texts(r["initial_state"]) == []
        assert r["c_after_hidden_mutations"]["calls"] == 0
        assert r["c_after_hidden_mutations"]["disconnectCalls"] == 0
        assert r["c_after_hidden_mutations"]["observeCalls"] == 0
        assert r["c_after_hidden_mutations"]["cssHighlightSetCalls"] == 0
        assert _texts(r["state_after_hidden_mutations"]) == []
        assert r["c_after_visible_child"]["calls"] == 0
        assert r["c_after_visible_child"]["disconnectCalls"] == 0
        assert r["c_after_visible_child"]["observeCalls"] == 0
        assert _texts(r["state_after_visible_child"]) == ["secret match"]

    def test_incremental_character_data_patch_preserves_whitespace_boundaries_and_active_highlight_resync(self) -> None:
        body = [
            {
                "tag": "div",
                "ref": "wrap",
                "children": [
                    {"tag": "span", "ref": "a", "children": [""]},
                    {"tag": "br"},
                    {"tag": "span", "ref": "b", "children": ["  \u00a0world\u200b  "]},
                    {"tag": "p", "ref": "p1", "children": ["Active highlight target stays tracked."]},
                ],
            }
        ]
        r = _run_dom_scenario(
            body=body,
            enable_mutation_observer=True,
            steps=[
                _sel(["p1", 0], 7, ["p1", 0], 23),
                {"op": "highlight", "name": "hl_active"},
                {"op": "resetComputedStyleCalls"},
                # Transition empty -> non-empty before <br>, ensuring virtual space separates "hello" and "world".
                {"op": "setText", "ref": ["a", 0], "value": " \u200bhello "},
                {"op": "flushMutations"},
                _sel(["a", 0], 2, ["b", 0], 8),
                {"op": "extract", "name": "ext_cross_br"},
                {"op": "highlight", "name": "hl_cross_br"},
                {"op": "getComputedStyleCalls", "name": "c_after_ws_patch"},
                # Mutate the Text node that contains an active highlight in place.
                {"op": "setText", "ref": ["p1", 0], "value": "Updated Active highlight target here."},
                {"op": "flushMutations"},
                {"op": "advance", "ms": 120},
                {"op": "getComputedStyleCalls", "name": "c_after_active_resync"},
                {"op": "state", "name": "state_after_active_resync"},
            ],
        )["results"]
        assert r["hl_active"]["res"]["ok"] is True
        assert r["c_after_ws_patch"]["calls"] == 0
        assert r["c_after_ws_patch"]["disconnectCalls"] == 0
        assert r["c_after_ws_patch"]["observeCalls"] == 0
        assert r["ext_cross_br"]["selected_text"] == "hello world"
        assert r["hl_cross_br"]["res"]["ok"] is True
        assert r["c_after_active_resync"]["calls"] == 0
        assert r["c_after_active_resync"]["disconnectCalls"] == 0
        assert r["c_after_active_resync"]["observeCalls"] == 0
        assert sorted(_texts(r["state_after_active_resync"])) == ["hello \n  \u00a0world", "highlight target"]


class TestWebKitAnonymousBlockAndSameRouteSelfHeal:
    @staticmethod
    def _koolearn_read_page_body() -> list[dict[str, Any]]:
        # Mirrors real /ielts/read/answer/ .style_read-page__ DOM:
        # a block-level title <div> followed by inline <strong>, <br>, and bare Text nodes.
        return [
            {
                "tag": "div",
                "ref": "read_page",
                "attrs": {"class": "style_read-page__e6J4m"},
                "children": [
                    {
                        "tag": "div",
                        "ref": "title_block",
                        "style": {"text-align": "center"},
                        "children": [
                            {
                                "tag": "strong",
                                "children": ["Plant 'thermometer' triggers springtime growth"],
                            }
                        ],
                    },
                    {"tag": "br"},
                    {"tag": "strong", "ref": "sec_g", "children": ["G"]},
                    " Wigge explains: 'Oak trees rely much more on temperature, whereas ash trees measure day length.'",
                    {"tag": "br"},
                    {"tag": "strong", "ref": "sec_h", "children": ["H"]},
                    " The new findings are the culmination of twelve years of research.",
                ],
            }
        ]

    def test_anonymous_block_bare_text_wrapped_idempotently_with_zero_cache_invalidation_and_react_safety(self) -> None:
        r = _run_dom_scenario(
            body=self._koolearn_read_page_body(),
            enable_mutation_observer=True,
            steps=[
                {"op": "captureRef", "ref": ["read_page", 3], "saveAs": "para_g_text"},
                {"op": "captureRef", "ref": ["read_page", 6], "saveAs": "para_h_text"},
                {"op": "resetComputedStyleCalls"},
                # Select 'Oak trees' inside the bare Text child of .style_read-page__
                _sel("para_g_text", 18, "para_g_text", 27),
                {"op": "extract", "name": "ext_oak"},
                {"op": "getComputedStyleCalls", "name": "c_after_ext"},
                {"op": "resetComputedStyleCalls"},
                {"op": "highlight", "name": "hl_oak"},
                {"op": "inspectStyle", "name": "style_info"},
                {"op": "getComputedStyleCalls", "name": "c_after_hl1"},
                # Second highlight in the SAME already-wrapped Text node reuses warm cache (0 getComputedStyle calls)
                # and does not nest a second <ielts-wb-hl-text> wrapper.
                _sel("para_g_text", 46, "para_g_text", 57),
                {"op": "cmdE", "name": "hl_temp"},
                {"op": "getComputedStyleCalls", "name": "c_after_hl2"},
                # Cross-element selection spanning inline <strong>H</strong> + bare Text node in paragraph H.
                _sel(["sec_h", 0], 0, "para_h_text", 17),
                {"op": "highlight", "name": "hl_cross"},
                {"op": "getComputedStyleCalls", "name": "c_after_hl_cross"},
                # Subset unhighlight inside wrapped bare Text node works cleanly.
                _sel("para_g_text", 18, "para_g_text", 21),
                {"op": "remove", "name": "rm_oak_prefix"},
                # Simulate React fiber reconciliation calling insertBefore/removeChild with the original bare Text node.
                {
                    "op": "reactReconcileOnSavedText",
                    "name": "reconcile_g",
                    "parent": "read_page",
                    "textRef": "para_g_text",
                    "insertText": " Updated G paragraph.",
                },
            ],
        )["results"]

        assert r["ext_oak"]["selected_text"] == "Oak trees"
        assert r["c_after_ext"]["calls"] > 0
        assert r["hl_oak"]["res"]["ok"] is True
        assert len(r["hl_oak"]["cssHighlights"]) == 1
        hl0 = r["hl_oak"]["cssHighlights"][0]
        assert hl0["text"] == "Oak trees"
        assert hl0["connected"] is True
        assert hl0["startParentTag"] == "IELTS-WB-HL-TEXT"
        assert hl0["startParentAnon"] == "1"
        assert "ielts-wb-hl-text[data-ielts-wb-anon=\"1\"]" in r["style_info"]["cssText"]
        assert "rgba(0, 113, 227, 0.20)" in r["style_info"]["cssText"]

        # Internal wrapper insertion did NOT invalidate normalizedTextMapCache!
        assert r["c_after_hl1"]["calls"] == 0
        assert r["c_after_hl2"]["calls"] == 0
        assert set(_texts(r["hl_temp"])) == {"Oak trees", "temperature"}
        for item in r["hl_temp"]["cssHighlights"]:
            assert item["startParentTag"] == "IELTS-WB-HL-TEXT"
            assert item["startParentAnon"] == "1"

        # Cross-element highlight wrapped paragraph H's bare Text node while keeping <strong>H</strong> intact.
        assert r["c_after_hl_cross"]["calls"] == 0
        cross_item = [x for x in r["hl_cross"]["cssHighlights"] if "The new findings" in x["text"]][0]
        assert cross_item["startParentTag"] == "STRONG"
        assert cross_item["endParentTag"] == "IELTS-WB-HL-TEXT"
        assert cross_item["endParentAnon"] == "1"

        # Subset removal split 'Oak trees' -> 'trees' cleanly inside wrapped bare Text node.
        assert "trees" in _texts(r["rm_oak_prefix"])
        assert "Oak trees" not in _texts(r["rm_oak_prefix"])

        # React fiber reconciliation removeChild/insertBefore against original bare Text node succeeded without NotFoundError.
        assert r["reconcile_g"]["textStillConnected"] is False
        assert r["reconcile_g"]["insertedConnected"] is True
        assert r["reconcile_g"]["remainingAnonWrappers"] == 1
        assert "Updated G paragraph." in r["reconcile_g"]["parentText"]

    def test_seed_restore_wraps_mixed_body_bare_text_and_heals_async_node_split_and_same_url_part_switch(self) -> None:
        # Covers:
        # 1) Cold-load seed_storage restore on a mixed block+bare-text container (including direct BODY child),
        # 2) Async DOM node replacement (e.g. Rangy deserialize / React re-render) auto-healing detached ranges in 60ms,
        # 3) Same-URL Part 1 -> Part 2 -> Part 1 DOM swap restoring Part 1 highlights on click in 120ms.
        r = _run_dom_scenario(
            body=[
                {"tag": "h2", "ref": "hdr", "children": ["Listening Section"]},
                "Part 1 transport booking details and airport shuttle.",
            ],
            enable_mutation_observer=True,
            seed_storage={
                "ielts_wb_hl_v1:read:4217": [
                    {
                        "id": "hl_seed_1",
                        "text": "transport booking",
                        "occ": 0,
                        "prefix": "Listening Section Part 1 ",
                        "suffix": " details and airport shuttle.",
                    }
                ]
            },
            steps=[
                {"op": "state", "name": "initial_state"},
                # Simulate async Rangy/React replacing body with fresh nodes after initial restore already completed.
                {
                    "op": "replaceBody",
                    "body": [
                        {"tag": "div", "ref": "part1_box", "children": [
                            {"tag": "p", "children": ["Listening Section"]},
                            "Part 1 transport booking details and airport shuttle.",
                        ]},
                    ],
                },
                {"op": "flushMutations"},
                {"op": "advance", "ms": 80},
                {"op": "state", "name": "after_async_self_heal"},
                # Now simulate switching to Part 2 on the SAME URL (Part 1 unmounts; state refreshes to 0 rendered).
                {
                    "op": "replaceBody",
                    "body": [_p("Part 2 campus library orientation map.", "part2_p")],
                },
                {"op": "flushMutations"},
                {"op": "advance", "ms": 80},
                {"op": "state", "name": "on_part2"},
                # User clicks Part 1 button -> Part 1 mounts back on the SAME URL; click listener heals in 120ms!
                {
                    "op": "replaceBody",
                    "body": [
                        {"tag": "div", "ref": "part1_remount", "children": [
                            {"tag": "p", "children": ["Listening Section"]},
                            "Part 1 transport booking details and airport shuttle.",
                        ]},
                    ],
                },
                {"op": "click"},
                {"op": "advance", "ms": 150},
                {"op": "state", "name": "back_on_part1"},
            ],
        )["results"]

        # 1) Initial seed restore wrapped BODY's bare Text node in <ielts-wb-hl-text>.
        init_hl = r["initial_state"]["cssHighlights"]
        assert len(init_hl) == 1
        assert init_hl[0]["text"] == "transport booking"
        assert init_hl[0]["startParentTag"] == "IELTS-WB-HL-TEXT"

        # 2) Async DOM replacement detached the old range and auto-healed within 60ms without user interaction.
        healed_hl = r["after_async_self_heal"]["cssHighlights"]
        assert len(healed_hl) == 1
        assert healed_hl[0]["text"] == "transport booking"
        assert healed_hl[0]["connected"] is True
        assert healed_hl[0]["startParentTag"] == "IELTS-WB-HL-TEXT"

        # 3) On Part 2, 0 highlights match Part 2's DOM, while storage keeps count == 1.
        assert r["on_part2"]["state"]["count"] == 1
        assert r["on_part2"]["state"]["rendered_count"] == 0
        assert r["on_part2"]["cssHighlights"] == []

        # 4) Switching back to Part 1 via click restored Part 1's highlight automatically within 120ms.
        back_hl = r["back_on_part1"]["cssHighlights"]
        assert len(back_hl) == 1
        assert back_hl[0]["text"] == "transport booking"
        assert back_hl[0]["connected"] is True
        assert back_hl[0]["startParentTag"] == "IELTS-WB-HL-TEXT"


class TestCachedHighlightIntervalReuse:
    STORAGE_KEY = "ielts_wb_hl_v1:read:4217"

    def test_warm_selection_reuses_cached_intervals_with_zero_highlight_range_allocations(self) -> None:
        passage = (
            "Arctic sea ice retreats rapidly. "
            "Polar bears rely on thick insulation. "
            "Migratory seals travel far. "
            "Glaciers melt in warmer decades. "
            "Ocean currents shift global weather."
        )
        seeded = [
            {"id": "hl_1", "text": "Arctic sea ice", "prefix": "", "suffix": " retreats"},
            {"id": "hl_2", "text": "Polar bears", "prefix": "rapidly. ", "suffix": " rely"},
            {"id": "hl_3", "text": "Migratory seals", "prefix": "insulation. ", "suffix": " travel"},
            {"id": "hl_4", "text": "Glaciers melt", "prefix": "far. ", "suffix": " in"},
            {"id": "hl_5", "text": "Ocean currents", "prefix": "decades. ", "suffix": " shift"},
        ]
        r = _run_dom_scenario(
            body=[_p(passage, "p1")],
            enable_mutation_observer=True,
            seed_storage={self.STORAGE_KEY: seeded},
            steps=[
                {"op": "renderHighlights", "name": "warm_render"},
                # Warm getPageHighlightState on a covered selection: 0 Range allocations, 1 storage read.
                {"op": "resetMetrics"},
                _sel_p1(0, 14),  # "Arctic sea ice"
                {"op": "state", "name": "warm_state_covered"},
                {"op": "getMetrics", "name": "metrics_state_covered"},
                # Warm extractSelectionFromDOM on a covered selection: 1 pre-offset Range (0 highlight Ranges), 1 storage read.
                {"op": "resetMetrics"},
                {"op": "extract", "name": "warm_extract_covered"},
                {"op": "getMetrics", "name": "metrics_extract_covered"},
                # Warm extractSelectionFromDOM on an uncovered selection: 1 pre-offset Range (0 highlight Ranges), 1 storage read.
                {"op": "resetMetrics"},
                _sel_p1(15, 31),  # "retreats rapidly"
                {"op": "extract", "name": "warm_extract_uncovered"},
                {"op": "getMetrics", "name": "metrics_extract_uncovered"},
            ],
        )["results"]

        assert r["warm_render"]["res"]["renderedCount"] == 5
        assert r["warm_state_covered"]["state"]["selection_is_fully_highlighted"] is True
        assert r["warm_state_covered"]["state"]["count"] == 5
        assert r["metrics_state_covered"]["createRangeCalls"] == 0
        assert r["metrics_state_covered"]["storageGetCalls"] == 1

        assert r["warm_extract_covered"]["is_fully_highlighted"] is True
        assert r["warm_extract_covered"]["page_highlight_count"] == 5
        # Only the single preferredOffset Range in extractSelectionFromDOM; zero highlight Range allocations.
        assert r["metrics_extract_covered"]["createRangeCalls"] == 1
        assert r["metrics_extract_covered"]["storageGetCalls"] == 1

        assert r["warm_extract_uncovered"]["is_fully_highlighted"] is False
        assert r["metrics_extract_uncovered"]["createRangeCalls"] == 1
        assert r["metrics_extract_uncovered"]["storageGetCalls"] == 1

    def test_cached_intervals_preserve_touching_adjacent_and_partial_coverage_parity(self) -> None:
        seeded = [
            {"id": "hl_a", "text": "12", "prefix": "", "suffix": "3456"},
            {"id": "hl_b", "text": "34", "prefix": "12", "suffix": "56"},
        ]
        r = _run_dom_scenario(
            body=[_p("123456", "p1")],
            enable_mutation_observer=True,
            seed_storage={self.STORAGE_KEY: seeded},
            steps=[
                {"op": "renderHighlights", "name": "warm_render"},
                # Selection spanning two touching highlights ("1234") must report full coverage with 0 Range allocations.
                {"op": "resetMetrics"},
                _sel_p1(0, 4),
                {"op": "state", "name": "touching_state"},
                {"op": "getMetrics", "name": "touching_metrics"},
                # Partial selection extending into unhighlighted "5" ("12345") must report False with 0 Range allocations.
                {"op": "resetMetrics"},
                _sel_p1(0, 5),
                {"op": "state", "name": "partial_state"},
                {"op": "getMetrics", "name": "partial_metrics"},
                # Cmd+E on touching span ("1234") removes both highlights.
                _sel_p1(0, 4),
                {"op": "cmdE", "name": "cmd_e_remove_touching"},
            ],
        )["results"]

        assert r["touching_state"]["state"]["selection_is_fully_highlighted"] is True
        assert r["touching_metrics"]["createRangeCalls"] == 0
        assert r["touching_metrics"]["storageGetCalls"] == 1

        assert r["partial_state"]["state"]["selection_is_fully_highlighted"] is False
        assert r["partial_metrics"]["createRangeCalls"] == 0
        assert r["partial_metrics"]["storageGetCalls"] == 1

        assert _texts(r["cmd_e_remove_touching"]) == []

    def test_dom_mutation_shifting_offsets_with_connected_ranges_falls_back_safely(self) -> None:
        r = _run_dom_scenario(
            body=[
                _p("Lead.", "p_prefix"),
                _p("Alpha beta gamma delta.", "p_main"),
            ],
            enable_mutation_observer=True,
            steps=[
                _sel(["p_main", 0], 6, ["p_main", 0], 16),  # "beta gamma"
                {"op": "highlight", "name": "hl_initial"},
                # Mutate p_prefix so p_main's textMap offsets shift while p_main's Range stays connected.
                {
                    "op": "setText",
                    "ref": ["p_prefix", 0],
                    "value": "Expanded prefix paragraph shifting all downstream textMap offsets significantly.",
                },
                _sel(["p_main", 0], 6, ["p_main", 0], 16),  # "beta gamma"
                {"op": "extract", "name": "ext_covered_after_shift"},
                _sel(["p_main", 0], 0, ["p_main", 0], 5),  # "Alpha"
                {"op": "extract", "name": "ext_uncovered_after_shift"},
            ],
        )["results"]

        assert _texts(r["hl_initial"]) == ["beta gamma"]
        assert r["ext_covered_after_shift"]["is_fully_highlighted"] is True
        assert r["ext_uncovered_after_shift"]["is_fully_highlighted"] is False

    def test_external_local_storage_edit_invalidates_cached_intervals_via_signature(self) -> None:
        r = _run_dom_scenario(
            body=[_p("Alpha beta gamma.", "p1")],
            enable_mutation_observer=True,
            steps=[
                _sel_p1(0, 5),  # "Alpha"
                {"op": "highlight", "name": "hl_alpha"},
                # Externally edit localStorage without invoking bridge APIs (same count, different highlight).
                {
                    "op": "setStorageRaw",
                    "key": self.STORAGE_KEY,
                    "value": [{"id": "hl_ext", "text": "gamma", "prefix": "beta ", "suffix": "."}],
                },
                _sel_p1(0, 5),  # "Alpha" (no longer in storage)
                {"op": "state", "name": "state_alpha_after_ext_edit"},
                _sel_p1(11, 16),  # "gamma" (newly added externally)
                {"op": "state", "name": "state_gamma_after_ext_edit"},
                # Externally clear localStorage completely.
                {"op": "setStorageRaw", "key": self.STORAGE_KEY, "value": None},
                _sel_p1(11, 16),
                {"op": "state", "name": "state_after_ext_clear"},
            ],
        )["results"]

        assert _texts(r["hl_alpha"]) == ["Alpha"]
        assert r["state_alpha_after_ext_edit"]["state"]["selection_is_fully_highlighted"] is False
        assert r["state_gamma_after_ext_edit"]["state"]["selection_is_fully_highlighted"] is True
        assert r["state_after_ext_clear"]["state"]["count"] == 0
        assert r["state_after_ext_clear"]["state"]["selection_is_fully_highlighted"] is False

    def test_cached_intervals_work_when_create_range_is_unavailable(self) -> None:
        seeded = [{"id": "hl_1", "text": "beta gamma", "prefix": "Alpha ", "suffix": " delta."}]
        r = _run_dom_scenario(
            body=[_p("Alpha beta gamma delta.", "p1")],
            enable_mutation_observer=True,
            disable_create_range=True,
            seed_storage={self.STORAGE_KEY: seeded},
            steps=[
                {"op": "renderHighlights", "name": "render_no_range"},
                _sel_p1(6, 16),  # "beta gamma"
                {"op": "extract", "name": "ext_covered"},
                _sel_p1(0, 5),  # "Alpha"
                {"op": "extract", "name": "ext_uncovered"},
            ],
        )["results"]

        assert r["render_no_range"]["res"]["savedCount"] == 1
        assert r["render_no_range"]["res"]["renderedCount"] == 0
        assert r["ext_covered"]["is_fully_highlighted"] is True
        assert r["ext_uncovered"]["is_fully_highlighted"] is False

