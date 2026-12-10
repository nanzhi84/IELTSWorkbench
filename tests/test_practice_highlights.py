"""Comprehensive DOM-range & CSS Custom Highlight API tests for Practice highlighting.

Covers:
- Bug #1: cross-block selections (<p>, <br>, <li>), Element-node Range endpoints,
  stylesheet CSS-hidden nodes, zero-width/soft-hyphen chars, stale focused <input>,
  lost DOM selection fallbacks (JS snapshot + Swift fallbackDraft), unmappable
  selection rejection (no phantom highlights), React DOM detachment recovery,
  self-healing ::highlight style tag, localStorage failure fallback, and off-screen
  highlight preservation.
- Bug #2: superset-over-subset ("123456": "34" -> "2345") full-coverage semantics,
  left/right partial overlap merging, disjoint-gap merging, touching full coverage,
  exact & strict-subset split removal, whitespace boundary tolerance, cross-element
  superset/subset, repeated substring isolation, and Cmd+E shortcut parity.
"""

from __future__ import annotations

import json
import shutil
import subprocess
from pathlib import Path
from typing import Any

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
BRIDGE_JS = REPO_ROOT / "app" / "Sources" / "Web" / "KoolearnCaptureBridge.js"
WEBVIEW_SWIFT = REPO_ROOT / "app" / "Sources" / "Web" / "KoolearnWebView.swift"


DOM_HARNESS_JS = r"""
const fs = require("fs");
const vm = require("vm");

const config = JSON.parse(fs.readFileSync(0, "utf8"));
const bridgeCode = fs.readFileSync(config.bridgePath, "utf8");

// --- Minimal faithful W3C DOM + Range + Selection + CSS.highlights runtime ---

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
    return this.childNodes.length > 0 ? this.childNodes[0] : null;
  }
  get nextSibling() {
    if (!this.parentNode) return null;
    const idx = this.parentNode.childNodes.indexOf(this);
    return idx >= 0 && idx + 1 < this.parentNode.childNodes.length
      ? this.parentNode.childNodes[idx + 1]
      : null;
  }
  get isConnected() {
    let cur = this;
    while (cur) {
      if (cur === documentObj.documentElement || cur === documentObj) return true;
      cur = cur.parentNode;
    }
    return false;
  }
  appendChild(child) {
    if (child.parentNode) {
      child.parentNode.removeChild(child);
    }
    child.parentNode = this;
    this.childNodes.push(child);
    return child;
  }
  removeChild(child) {
    const idx = this.childNodes.indexOf(child);
    if (idx >= 0) {
      this.childNodes.splice(idx, 1);
      child.parentNode = null;
    }
    return child;
  }
  replaceChild(next, prev) {
    const idx = this.childNodes.indexOf(prev);
    if (idx >= 0) {
      if (next.parentNode) next.parentNode.removeChild(next);
      prev.parentNode = null;
      next.parentNode = this;
      this.childNodes[idx] = next;
    }
    return prev;
  }
  contains(other) {
    let cur = other;
    while (cur) {
      if (cur === this) return true;
      cur = cur.parentNode;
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
      add: (c) => this._classes.add(c),
      remove: (c) => this._classes.delete(c),
      contains: (c) => this._classes.has(c),
      toggle: (c, force) => {
        if (force === true) {
          this._classes.add(c);
          return true;
        }
        if (force === false) {
          this._classes.delete(c);
          return false;
        }
        if (this._classes.has(c)) {
          this._classes.delete(c);
          return false;
        }
        this._classes.add(c);
        return true;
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
  setAttribute(name, val) {
    const key = String(name);
    const str = String(val);
    this.attributes[key] = str;
    if (key === "class") {
      this.className = str;
    } else if (key === "contenteditable" && (str === "" || str.toLowerCase() === "true")) {
      this.isContentEditable = true;
    } else if (key === "style") {
      for (const part of str.split(";")) {
        const idx = part.indexOf(":");
        if (idx > 0) {
          const prop = part.slice(0, idx).trim();
          const pval = part.slice(idx + 1).trim();
          this.style[prop] = pval;
        }
      }
    }
  }
  getAttribute(name) {
    return Object.prototype.hasOwnProperty.call(this.attributes, name)
      ? this.attributes[name]
      : null;
  }
  removeAttribute(name) {
    delete this.attributes[name];
  }
  get textContent() {
    let out = "";
    for (const ch of this.childNodes) {
      out += ch.textContent;
    }
    return out;
  }
  set textContent(v) {
    for (const ch of this.childNodes.slice()) {
      this.removeChild(ch);
    }
    if (v !== undefined && v !== null && String(v).length > 0) {
      this.appendChild(new Text(String(v)));
    }
  }
  get innerText() {
    return this.textContent;
  }
  closest(selector) {
    const tags = new Set(
      String(selector || "")
        .split(",")
        .map((s) => s.trim().toUpperCase())
        .filter((s) => /^[A-Z0-9]+$/.test(s))
    );
    let cur = this;
    while (cur && cur.nodeType === 1) {
      if (tags.has(cur.tagName)) return cur;
      cur = cur.parentElement;
    }
    return null;
  }
  cloneNode(deep) {
    const copy = new Element(this.tagName, { ...this.attributes });
    copy.style = { ...this.style };
    copy.computedStyle = { ...this.computedStyle };
    copy.isContentEditable = this.isContentEditable;
    if (deep) {
      for (const ch of this.childNodes) {
        copy.appendChild(ch.nodeType === 3 ? new Text(ch.nodeValue) : ch.cloneNode(true));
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
      if (/^[a-z0-9]+$/i.test(s)) return el.tagName === s.toUpperCase();
      return false;
    };
    const walk = (n) => {
      for (const ch of n.childNodes) {
        if (ch.nodeType === 1) {
          if (parts.some((p) => matchOne(ch, p))) out.push(ch);
          walk(ch);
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

// Document boundary point comparison (exact W3C DOM Range order)
function getPathToRoot(node) {
  const path = [];
  let cur = node;
  while (cur) {
    path.push(cur);
    cur = cur.parentNode;
  }
  path.reverse();
  return path;
}

function compareBoundaryPointsExact(nodeA, offA, nodeB, offB) {
  if (nodeA === nodeB) {
    return offA < offB ? -1 : offA > offB ? 1 : 0;
  }
  const pathA = getPathToRoot(nodeA);
  const pathB = getPathToRoot(nodeB);
  if (pathA[0] !== pathB[0]) {
    throw new Error("WrongDocumentError: nodes in different trees");
  }
  let common = 0;
  const minLen = Math.min(pathA.length, pathB.length);
  while (common + 1 < minLen && pathA[common + 1] === pathB[common + 1]) {
    common += 1;
  }
  // Case 1: nodeA is ancestor of nodeB
  if (common === pathA.length - 1) {
    const childB = pathB[common + 1];
    const idxB = nodeA.childNodes.indexOf(childB);
    return offA <= idxB ? -1 : 1;
  }
  // Case 2: nodeB is ancestor of nodeA
  if (common === pathB.length - 1) {
    const childA = pathA[common + 1];
    const idxA = nodeB.childNodes.indexOf(childA);
    return idxA < offB ? -1 : 1;
  }
  // Case 3: diverged siblings under pathA[common]
  const parent = pathA[common];
  const idxA = parent.childNodes.indexOf(pathA[common + 1]);
  const idxB = parent.childNodes.indexOf(pathB[common + 1]);
  return idxA < idxB ? -1 : 1;
}

const BLOCK_TAGS_FOR_TEXT = new Set([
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
    r.startContainer = this.startContainer;
    r.startOffset = this.startOffset;
    r.endContainer = this.endContainer;
    r.endOffset = this.endOffset;
    return r;
  }
  comparePoint(node, offset) {
    const cmpS = compareBoundaryPointsExact(node, offset, this.startContainer, this.startOffset);
    if (cmpS < 0) return -1;
    const cmpE = compareBoundaryPointsExact(node, offset, this.endContainer, this.endOffset);
    if (cmpE > 0) return 1;
    return 0;
  }
  compareBoundaryPoints(how, sourceRange) {
    if (how === Range.START_TO_START) {
      return compareBoundaryPointsExact(
        this.startContainer, this.startOffset,
        sourceRange.startContainer, sourceRange.startOffset
      );
    }
    if (how === Range.START_TO_END) {
      return compareBoundaryPointsExact(
        this.endContainer, this.endOffset,
        sourceRange.startContainer, sourceRange.startOffset
      );
    }
    if (how === Range.END_TO_END) {
      return compareBoundaryPointsExact(
        this.endContainer, this.endOffset,
        sourceRange.endContainer, sourceRange.endOffset
      );
    }
    if (how === Range.END_TO_START) {
      return compareBoundaryPointsExact(
        this.startContainer, this.startOffset,
        sourceRange.endContainer, sourceRange.endOffset
      );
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
    // Emulate WebKit Selection/Range visible text extraction:
    // skips display:none subtrees and emits \n on block boundaries / <br>.
    let out = "";
    const isHidden = (el) => {
      if (!el || el.nodeType !== 1) return false;
      if (el.getAttribute("hidden") !== null) return true;
      if (el.style.display === "none" || el.computedStyle.display === "none") return true;
      if (el.style.visibility === "hidden" || el.computedStyle.visibility === "hidden") return true;
      if (el.tagName === "SCRIPT" || el.tagName === "STYLE") return true;
      return false;
    };
    const walk = (node) => {
      if (node.nodeType === 1) {
        if (isHidden(node)) return;
        if (node.tagName === "BR") {
          if (out.length > 0 && !out.endsWith("\n")) out += "\n";
          return;
        }
        const isBlock = BLOCK_TAGS_FOR_TEXT.has(node.tagName);
        if (isBlock && out.length > 0 && !out.endsWith("\n")) out += "\n";
        for (const ch of node.childNodes) {
          walk(ch);
        }
        if (isBlock && out.length > 0 && !out.endsWith("\n")) out += "\n";
      } else if (node.nodeType === 3) {
        const val = node.nodeValue;
        for (let i = 0; i < val.length; i += 1) {
          if (this.comparePoint(node, i) >= 0 && this.comparePoint(node, i + 1) <= 0) {
            out += val[i];
          }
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

// Build DOM tree from declarative spec:
// { tag, id, class, attrs, style, computedStyle, children: [string | spec] }
const namedNodes = new Map();
function buildNodeFromSpec(spec) {
  if (typeof spec === "string") {
    return new Text(spec);
  }
  const attrs = Object.assign({}, spec.attrs || {});
  if (spec.id) attrs.id = spec.id;
  if (spec.class) attrs.class = spec.class;
  const el = new Element(spec.tag || "div", attrs);
  if (spec.style) Object.assign(el.style, spec.style);
  if (spec.computedStyle) Object.assign(el.computedStyle, spec.computedStyle);
  if (spec.ref) namedNodes.set(spec.ref, el);
  for (const ch of spec.children || []) {
    const childNode = buildNodeFromSpec(ch);
    if (typeof ch === "object" && ch && ch.textRef && childNode.nodeType === 3) {
      namedNodes.set(ch.textRef, childNode);
    }
    el.appendChild(childNode);
  }
  return el;
}

const documentElement = new Element("html");
const headElement = new Element("head");
const bodyElement = new Element("body");
documentElement.appendChild(headElement);
documentElement.appendChild(bodyElement);
if (config.pureMode !== false) {
  documentElement.classList.add("ielts-wb-pure");
}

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
  const listeners = store.get(evt.type);
  if (!listeners) return;
  for (const fn of Array.from(listeners)) {
    fn.call(target, evt);
  }
}

const parsedInitial = new URL(config.pageUrl || "https://liuxue.koolearn.com/ielts/read/answer/?id=4217&label=1097");
const locationObj = {
  href: parsedInitial.href,
  origin: parsedInitial.origin,
  protocol: parsedInitial.protocol,
  host: parsedInitial.host,
  hostname: parsedInitial.hostname,
  pathname: parsedInitial.pathname,
  search: parsedInitial.search,
  hash: parsedInitial.hash,
  toString() { return this.href; },
};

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
  createElement: (tag) => new Element(tag),
  createTextNode: (t) => new Text(t),
  createRange: () => new Range(),
  getElementById: (id) => documentElement.querySelector("#" + id),
  querySelector: (sel) => documentElement.querySelector(sel),
  querySelectorAll: (sel) => documentElement.querySelectorAll(sel),
  addEventListener: (type, fn) => addListener(docListeners, type, fn),
  removeEventListener: (type, fn) => removeListener(docListeners, type, fn),
  dispatchEvent: (evt) => emitEvent(docListeners, documentObj, evt),
};

// Virtual timers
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
  let guard = 0;
  while (guard++ < 500) {
    let earliest = null;
    for (const t of activeTimers.values()) {
      if (t.runAt <= target && (!earliest || t.runAt < earliest.runAt)) {
        earliest = t;
      }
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

// Active selection state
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
  getRangeAt(idx) {
    if (idx !== 0 || !currentRange) throw new Error("IndexSizeError");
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

// CSS Custom Highlight API mock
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
const CSSObj = { highlights: cssHighlightRegistry };

// LocalStorage mock with optional throw mode
const storageMap = new Map();
let throwOnStorageWrite = false;
const localStorageObj = {
  getItem: (k) => (storageMap.has(String(k)) ? storageMap.get(String(k)) : null),
  setItem: (k, v) => {
    if (throwOnStorageWrite) {
      throw new Error("QuotaExceededError");
    }
    storageMap.set(String(k), String(v));
  },
  removeItem: (k) => {
    storageMap.delete(String(k));
  },
};

const postedMessages = [];
const webkitObj = {
  messageHandlers: {
    ieltsWorkbenchSelection: {
      postMessage: (msg) => postedMessages.push({ handler: "selection", message: msg }),
    },
    ieltsWorkbenchQuickSaveSelection: {
      postMessage: (msg) => postedMessages.push({ handler: "quickSave", message: msg }),
    },
    ieltsWorkbenchQuickHighlight: {
      postMessage: (msg) => postedMessages.push({ handler: "quickHighlight", message: msg }),
    },
  },
};

const historyObj = {
  pushState(state, title, url) {
    if (url) {
      const next = new URL(String(url), locationObj.href);
      Object.assign(locationObj, {
        href: next.href, origin: next.origin, protocol: next.protocol,
        host: next.host, hostname: next.hostname, pathname: next.pathname,
        search: next.search, hash: next.hash,
      });
      documentObj.URL = next.href;
    }
  },
  replaceState(state, title, url) {
    this.pushState(state, title, url);
  },
};

const sandbox = {
  console,
  URL,
  URLSearchParams,
  Element,
  Node,
  Text,
  Range,
  Highlight: HighlightMock,
  CSS: CSSObj,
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
    if (!el || el.nodeType !== 1) return { display: "block", visibility: "visible" };
    const defaultDisplay = BLOCK_TAGS_FOR_TEXT.has(el.tagName) ? "block" : "inline";
    return {
      display: el.computedStyle.display || el.style.display || defaultDisplay,
      visibility: el.computedStyle.visibility || el.style.visibility || "visible",
    };
  },
  addEventListener: (type, fn) => addListener(winListeners, type, fn),
  removeEventListener: (type, fn) => removeListener(winListeners, type, fn),
};
sandbox.window = sandbox;
sandbox.self = sandbox;
sandbox.globalThis = sandbox;

// Populate initial DOM tree
function setBodyChildren(childrenSpec) {
  namedNodes.clear();
  for (const ch of bodyElement.childNodes.slice()) {
    bodyElement.removeChild(ch);
  }
  for (const spec of childrenSpec || []) {
    bodyElement.appendChild(buildNodeFromSpec(spec));
  }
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
  if (ref === "BODY") return bodyElement;
  if (typeof ref === "string" && namedNodes.has(ref)) return namedNodes.get(ref);
  if (Array.isArray(ref)) {
    // Path like ["p1", 0] -> namedNodes.get("p1").childNodes[0]
    let cur = ref[0] === "BODY" ? bodyElement : namedNodes.get(ref[0]);
    for (let i = 1; i < ref.length; i += 1) {
      cur = cur.childNodes[ref[i]];
    }
    return cur;
  }
  throw new Error("Unknown node ref: " + JSON.stringify(ref));
}

function getActiveCssHighlightTexts() {
  const hl = cssHighlightRegistry.get("ielts-wb-hl");
  if (!hl) return [];
  return hl.values().map((r) => ({
    text: r.toString(),
    connected: Boolean(r.startContainer.isConnected && r.endContainer.isConnected),
    startOffset: r.startOffset,
    endOffset: r.endOffset,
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
    results[step.name] = {
      state: bridge.getPageHighlightState(),
      cssHighlights: getActiveCssHighlightTexts(),
      stylePresent: Boolean(documentObj.getElementById("ielts-wb-hl-style")),
      storageCount: (() => {
        const key = Array.from(storageMap.keys()).find((k) => k.startsWith("ielts_wb_hl_v1:"));
        if (!key) return 0;
        try { return JSON.parse(storageMap.get(key)).length; } catch (_) { return 0; }
      })(),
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
  }
}

process.stdout.write(JSON.stringify({
  results,
  postedMessages,
  finalCssHighlights: getActiveCssHighlightTexts(),
  storage: Object.fromEntries(storageMap.entries()),
}));
"""


def _run_dom_scenario(
    *,
    body: list[dict[str, Any]],
    steps: list[dict[str, Any]],
    page_url: str = "https://liuxue.koolearn.com/ielts/read/answer/?id=4217&label=1097&source=order",
    pure_mode: bool = True,
    seed_storage: dict[str, Any] | None = None,
) -> dict[str, Any]:
    node = shutil.which("node")
    assert node is not None, "node executable is required for bridge DOM tests"
    payload: dict[str, Any] = {
        "bridgePath": str(BRIDGE_JS),
        "pageUrl": page_url,
        "pureMode": pure_mode,
        "body": body,
        "steps": steps,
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
    """Bug #2: Highlight coverage must require full coverage (superset wraps subset cleanly)."""

    def test_exact_user_repro_123456_subset_34_then_superset_2345(self) -> None:
        out = _run_dom_scenario(
            body=[{"tag": "p", "ref": "p1", "children": ["123456"]}],
            steps=[
                # 1. Highlight "34"
                {"op": "select", "startNode": ["p1", 0], "startOffset": 2, "endNode": ["p1", 0], "endOffset": 4},
                {"op": "extract", "name": "sel_34_before"},
                {"op": "highlight", "name": "hl_34"},
                # 2. Select superset "2345" -> MUST report NOT fully highlighted (apply icon)
                {"op": "select", "startNode": ["p1", 0], "startOffset": 1, "endNode": ["p1", 0], "endOffset": 5},
                {"op": "extract", "name": "sel_2345_over_34"},
                {"op": "state", "name": "state_2345_over_34"},
                # 3. Click highlight -> merges "34" + "2345" into single "2345" (count == 1)
                {"op": "highlight", "name": "hl_2345"},
                # 4. Re-select "2345" -> NOW reports fully highlighted (unhighlight icon)
                {"op": "select", "startNode": ["p1", 0], "startOffset": 1, "endNode": ["p1", 0], "endOffset": 5},
                {"op": "extract", "name": "sel_2345_after"},
                # 5. Click remove -> cleanly removes with zero ghost "34"
                {"op": "remove", "name": "rm_2345"},
                {"op": "state", "name": "state_after_rm"},
            ],
        )
        r = out["results"]
        assert r["sel_34_before"]["is_fully_highlighted"] is False
        assert r["sel_34_before"]["overlaps_highlight"] is False
        assert r["hl_34"]["res"]["ok"] is True
        assert r["hl_34"]["res"]["count"] == 1
        assert [h["text"] for h in r["hl_34"]["cssHighlights"]] == ["34"]

        # Exact user repro: selecting "2345" while "34" is highlighted shows Apply Highlight!
        assert r["sel_2345_over_34"]["is_fully_highlighted"] is False
        assert r["sel_2345_over_34"]["overlaps_highlight"] is False
        assert r["state_2345_over_34"]["state"]["selection_is_fully_highlighted"] is False
        assert r["state_2345_over_34"]["state"]["selection_overlaps_highlight"] is False

        # Applying highlight merges cleanly into 1 single "2345" range
        assert r["hl_2345"]["res"]["ok"] is True
        assert r["hl_2345"]["res"]["count"] == 1
        assert [h["text"] for h in r["hl_2345"]["cssHighlights"]] == ["2345"]

        # Re-selecting "2345" now shows Remove Highlight, and removing leaves 0 ranges
        assert r["sel_2345_after"]["is_fully_highlighted"] is True
        assert r["sel_2345_after"]["overlaps_highlight"] is True
        assert r["rm_2345"]["res"]["ok"] is True
        assert r["rm_2345"]["res"]["count"] == 0
        assert r["state_after_rm"]["cssHighlights"] == []

    def test_left_and_right_partial_overlaps_merge_cleanly(self) -> None:
        # Left overlap: "34" highlighted -> select "23" -> apply -> single "234"
        left = _run_dom_scenario(
            body=[{"tag": "p", "ref": "p1", "children": ["123456"]}],
            steps=[
                {"op": "select", "startNode": ["p1", 0], "startOffset": 2, "endNode": ["p1", 0], "endOffset": 4},
                {"op": "highlight", "name": "hl_34"},
                {"op": "select", "startNode": ["p1", 0], "startOffset": 1, "endNode": ["p1", 0], "endOffset": 3},
                {"op": "extract", "name": "sel_23"},
                {"op": "highlight", "name": "hl_23"},
            ],
        )
        assert left["results"]["sel_23"]["is_fully_highlighted"] is False
        assert left["results"]["hl_23"]["res"]["count"] == 1
        assert [h["text"] for h in left["results"]["hl_23"]["cssHighlights"]] == ["234"]

        # Right overlap: "34" highlighted -> select "45" -> apply -> single "345"
        right = _run_dom_scenario(
            body=[{"tag": "p", "ref": "p1", "children": ["123456"]}],
            steps=[
                {"op": "select", "startNode": ["p1", 0], "startOffset": 2, "endNode": ["p1", 0], "endOffset": 4},
                {"op": "highlight", "name": "hl_34"},
                {"op": "select", "startNode": ["p1", 0], "startOffset": 3, "endNode": ["p1", 0], "endOffset": 5},
                {"op": "extract", "name": "sel_45"},
                {"op": "highlight", "name": "hl_45"},
            ],
        )
        assert right["results"]["sel_45"]["is_fully_highlighted"] is False
        assert right["results"]["hl_45"]["res"]["count"] == 1
        assert [h["text"] for h in right["results"]["hl_45"]["cssHighlights"]] == ["345"]

    def test_disjoint_highlights_with_gap_show_apply_and_merge(self) -> None:
        out = _run_dom_scenario(
            body=[{"tag": "p", "ref": "p1", "children": ["123456"]}],
            steps=[
                {"op": "select", "startNode": ["p1", 0], "startOffset": 0, "endNode": ["p1", 0], "endOffset": 2},
                {"op": "highlight", "name": "hl_12"},
                {"op": "select", "startNode": ["p1", 0], "startOffset": 4, "endNode": ["p1", 0], "endOffset": 6},
                {"op": "highlight", "name": "hl_56"},
                {"op": "select", "startNode": ["p1", 0], "startOffset": 1, "endNode": ["p1", 0], "endOffset": 5},
                {"op": "extract", "name": "sel_2345_gap"},
                {"op": "highlight", "name": "hl_bridge"},
            ],
        )
        r = out["results"]
        assert r["hl_56"]["res"]["count"] == 2
        assert r["sel_2345_gap"]["is_fully_highlighted"] is False
        assert r["hl_bridge"]["res"]["count"] == 1
        assert [h["text"] for h in r["hl_bridge"]["cssHighlights"]] == ["123456"]

    def test_touching_adjacent_highlights_report_full_coverage(self) -> None:
        # Even if two touching highlights were stored separately, selecting their union or bridge is 100% covered
        out = _run_dom_scenario(
            body=[{"tag": "p", "ref": "p1", "children": ["123456"]}],
            seed_storage={
                "ielts_wb_hl_v1:read:4217": [
                    {"id": "hl_1", "text": "12", "prefix": "", "suffix": "3456"},
                    {"id": "hl_2", "text": "34", "prefix": "12", "suffix": "56"},
                ]
            },
            steps=[
                {"op": "select", "startNode": ["p1", 0], "startOffset": 0, "endNode": ["p1", 0], "endOffset": 4},
                {"op": "extract", "name": "sel_1234"},
                {"op": "select", "startNode": ["p1", 0], "startOffset": 1, "endNode": ["p1", 0], "endOffset": 3},
                {"op": "extract", "name": "sel_23"},
                {"op": "select", "startNode": ["p1", 0], "startOffset": 0, "endNode": ["p1", 0], "endOffset": 5},
                {"op": "extract", "name": "sel_12345"},
            ],
        )
        r = out["results"]
        assert r["sel_1234"]["is_fully_highlighted"] is True
        assert r["sel_23"]["is_fully_highlighted"] is True
        assert r["sel_12345"]["is_fully_highlighted"] is False

    def test_strict_subset_unhighlight_splits_cleanly(self) -> None:
        out = _run_dom_scenario(
            body=[{"tag": "p", "ref": "p1", "children": ["123456"]}],
            steps=[
                {"op": "select", "startNode": ["p1", 0], "startOffset": 1, "endNode": ["p1", 0], "endOffset": 5},
                {"op": "highlight", "name": "hl_2345"},
                {"op": "select", "startNode": ["p1", 0], "startOffset": 2, "endNode": ["p1", 0], "endOffset": 4},
                {"op": "extract", "name": "sel_34_inside"},
                {"op": "remove", "name": "rm_34_split"},
                {"op": "select", "startNode": ["p1", 0], "startOffset": 2, "endNode": ["p1", 0], "endOffset": 4},
                {"op": "extract", "name": "sel_34_after_split"},
                {"op": "select", "startNode": ["p1", 0], "startOffset": 1, "endNode": ["p1", 0], "endOffset": 5},
                {"op": "extract", "name": "sel_2345_after_split"},
                {"op": "highlight", "name": "remerge_2345"},
            ],
        )
        r = out["results"]
        assert r["sel_34_inside"]["is_fully_highlighted"] is True
        assert r["rm_34_split"]["res"]["ok"] is True
        assert r["rm_34_split"]["res"]["count"] == 2
        assert sorted(h["text"] for h in r["rm_34_split"]["cssHighlights"]) == ["2", "5"]
        assert r["sel_34_after_split"]["is_fully_highlighted"] is False
        assert r["sel_2345_after_split"]["is_fully_highlighted"] is False
        assert r["remerge_2345"]["res"]["count"] == 1
        assert [h["text"] for h in r["remerge_2345"]["cssHighlights"]] == ["2345"]

    def test_phrase_subset_split_trims_edge_whitespace(self) -> None:
        out = _run_dom_scenario(
            body=[{"tag": "p", "ref": "p1", "children": ["The quick brown fox"]}],
            steps=[
                {"op": "select", "startNode": ["p1", 0], "startOffset": 0, "endNode": ["p1", 0], "endOffset": 19},
                {"op": "highlight", "name": "hl_all"},
                {"op": "select", "startNode": ["p1", 0], "startOffset": 10, "endNode": ["p1", 0], "endOffset": 15},
                {"op": "remove", "name": "rm_brown"},
            ],
        )
        assert out["results"]["rm_brown"]["res"]["ok"] is True
        assert [h["text"] for h in out["results"]["rm_brown"]["cssHighlights"]] == ["The quick", "fox"]

    def test_whitespace_padded_selection_and_cross_element_cmd_e_parity(self) -> None:
        # Whitespace tolerance: "hello" highlighted -> select " hello " -> true; "hello world" -> false
        ws = _run_dom_scenario(
            body=[{"tag": "p", "ref": "p1", "children": ["  hello world  "]}],
            steps=[
                {"op": "select", "startNode": ["p1", 0], "startOffset": 2, "endNode": ["p1", 0], "endOffset": 7},
                {"op": "highlight", "name": "hl_hello"},
                {"op": "select", "startNode": ["p1", 0], "startOffset": 1, "endNode": ["p1", 0], "endOffset": 8},
                {"op": "extract", "name": "sel_padded_hello"},
                {"op": "select", "startNode": ["p1", 0], "startOffset": 2, "endNode": ["p1", 0], "endOffset": 13},
                {"op": "extract", "name": "sel_hello_world"},
            ],
        )
        assert ws["results"]["sel_padded_hello"]["is_fully_highlighted"] is True
        assert ws["results"]["sel_hello_world"]["is_fully_highlighted"] is False

        # Cross-element superset <p>12<b>34</b>56</p> + Cmd+E parity
        cross = _run_dom_scenario(
            body=[
                {
                    "tag": "p",
                    "ref": "p1",
                    "children": [
                        "12",
                        {"tag": "b", "ref": "b1", "children": ["34"]},
                        "56",
                    ],
                }
            ],
            steps=[
                {"op": "select", "startNode": ["b1", 0], "startOffset": 0, "endNode": ["b1", 0], "endOffset": 2},
                {"op": "cmdE", "name": "cmd_e_add_34"},
                {"op": "select", "startNode": ["p1", 0], "startOffset": 1, "endNode": ["p1", 2], "endOffset": 1},
                {"op": "extract", "name": "sel_cross_2345"},
                {"op": "cmdE", "name": "cmd_e_add_2345"},
                {"op": "select", "startNode": ["p1", 0], "startOffset": 1, "endNode": ["p1", 2], "endOffset": 1},
                {"op": "cmdE", "name": "cmd_e_remove_2345"},
            ],
        )
        cr = cross["results"]
        assert [h["text"] for h in cr["cmd_e_add_34"]["cssHighlights"]] == ["34"]
        assert cr["sel_cross_2345"]["is_fully_highlighted"] is False
        assert cr["cmd_e_add_2345"]["lastQuickHighlight"]["message"]["action"] == "added"
        assert [h["text"] for h in cr["cmd_e_add_2345"]["cssHighlights"]] == ["2345"]
        assert cr["cmd_e_remove_2345"]["lastQuickHighlight"]["message"]["action"] == "removed"
        assert cr["cmd_e_remove_2345"]["cssHighlights"] == []

    def test_repeated_substring_isolation(self) -> None:
        out = _run_dom_scenario(
            body=[{"tag": "p", "ref": "p1", "children": ["123456 and 123456"]}],
            steps=[
                # Highlight 1st "34"
                {"op": "select", "startNode": ["p1", 0], "startOffset": 2, "endNode": ["p1", 0], "endOffset": 4},
                {"op": "highlight", "name": "hl_first_34"},
                # Select 2nd "34" -> MUST report NOT highlighted
                {"op": "select", "startNode": ["p1", 0], "startOffset": 13, "endNode": ["p1", 0], "endOffset": 15},
                {"op": "extract", "name": "sel_second_34"},
                {"op": "highlight", "name": "hl_second_34"},
            ],
        )
        r = out["results"]
        assert r["sel_second_34"]["is_fully_highlighted"] is False
        assert r["hl_second_34"]["res"]["count"] == 2
        assert sorted(h["startOffset"] for h in r["hl_second_34"]["cssHighlights"]) == [2, 13]


class TestBug1HighlightReliabilityFixes:
    """Bug #1: Fix every root cause where highlighting silently failed or rendered nothing."""

    def test_cross_block_paragraphs_and_br_render_highlights(self) -> None:
        out = _run_dom_scenario(
            body=[
                {"tag": "p", "ref": "p1", "children": ["First paragraph."]},
                {"tag": "p", "ref": "p2", "children": ["Second paragraph."]},
                {"tag": "p", "ref": "p3", "children": ["Line one", {"tag": "br"}, "Line two"]},
            ],
            steps=[
                {"op": "select", "startNode": ["p1", 0], "startOffset": 6, "endNode": ["p2", 0], "endOffset": 6},
                {"op": "highlight", "name": "hl_cross_p"},
                {"op": "select", "startNode": ["p3", 0], "startOffset": 5, "endNode": ["p3", 2], "endOffset": 8},
                {"op": "highlight", "name": "hl_cross_br"},
            ],
        )
        r = out["results"]
        assert r["hl_cross_p"]["res"]["ok"] is True
        assert r["hl_cross_p"]["res"]["rendered_count"] == 1
        assert len(r["hl_cross_p"]["cssHighlights"]) == 1
        assert "paragraph." in r["hl_cross_p"]["cssHighlights"][0]["text"]
        assert "Second" in r["hl_cross_p"]["cssHighlights"][0]["text"]

        assert r["hl_cross_br"]["res"]["ok"] is True
        assert r["hl_cross_br"]["res"]["rendered_count"] == 2

    def test_element_node_range_container_highlights_exact_occurrence(self) -> None:
        # Triple-click / margin drag produces Element-node startContainer (nodeType === 1)
        out = _run_dom_scenario(
            body=[
                {"tag": "p", "ref": "p1", "children": ["energy is vital"]},
                {"tag": "p", "ref": "p2", "children": ["energy is renewable"]},
            ],
            steps=[
                {"op": "select", "startNode": "p2", "startOffset": 0, "endNode": ["p2", 0], "endOffset": 6},
                {"op": "highlight", "name": "hl_p2_energy"},
                # Select 1st "energy" in p1 -> must NOT be highlighted!
                {"op": "select", "startNode": ["p1", 0], "startOffset": 0, "endNode": ["p1", 0], "endOffset": 6},
                {"op": "extract", "name": "sel_p1_energy"},
                # Select 2nd "energy" in p2 -> MUST be highlighted!
                {"op": "select", "startNode": ["p2", 0], "startOffset": 0, "endNode": ["p2", 0], "endOffset": 6},
                {"op": "extract", "name": "sel_p2_energy"},
            ],
        )
        r = out["results"]
        assert r["hl_p2_energy"]["res"]["ok"] is True
        assert r["sel_p1_energy"]["is_fully_highlighted"] is False
        assert r["sel_p2_energy"]["is_fully_highlighted"] is True

    def test_stylesheet_hidden_nodes_and_zero_width_chars_do_not_break_highlighting(self) -> None:
        out = _run_dom_scenario(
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
                {
                    "tag": "p",
                    "ref": "p2",
                    "children": ["soft\u00ADhyphen and zero\u200Bwidth"],
                },
            ],
            steps=[
                {"op": "select", "startNode": ["p1", 0], "startOffset": 0, "endNode": ["p1", 2], "endOffset": 6},
                {"op": "highlight", "name": "hl_skip_hidden"},
                {"op": "select", "startNode": ["p2", 0], "startOffset": 0, "endNode": ["p2", 0], "endOffset": 25},
                {"op": "highlight", "name": "hl_zw"},
            ],
        )
        r = out["results"]
        assert r["hl_skip_hidden"]["res"]["ok"] is True
        assert r["hl_skip_hidden"]["res"]["rendered_count"] == 1
        assert "VIP SECRET" not in r["hl_skip_hidden"]["cssHighlights"][0]["text"]
        assert r["hl_zw"]["res"]["ok"] is True
        assert r["hl_zw"]["res"]["rendered_count"] == 2

    def test_stale_focused_input_does_not_block_passage_highlighting(self) -> None:
        out = _run_dom_scenario(
            body=[
                {"tag": "p", "ref": "p1", "children": ["Polar bears have thick fur."]},
                {"tag": "input", "ref": "inp1"},
                {"tag": "div", "ref": "ce1", "attrs": {"contenteditable": "true"}, "children": ["User draft text"]},
            ],
            steps=[
                # Input holds activeElement while user selects non-editable passage text
                {"op": "setActiveElement", "ref": "inp1"},
                {"op": "select", "startNode": ["p1", 0], "startOffset": 17, "endNode": ["p1", 0], "endOffset": 26},
                {"op": "highlight", "name": "hl_passage_while_input_focused"},
                # Selecting inside genuine contenteditable is still blocked
                {"op": "select", "startNode": ["ce1", 0], "startOffset": 0, "endNode": ["ce1", 0], "endOffset": 10},
                {"op": "highlight", "name": "hl_inside_contenteditable"},
            ],
        )
        r = out["results"]
        assert r["hl_passage_while_input_focused"]["res"]["ok"] is True
        assert [h["text"] for h in r["hl_passage_while_input_focused"]["cssHighlights"]] == ["thick fur"]
        assert r["hl_inside_contenteditable"]["res"]["ok"] is False
        assert r["hl_inside_contenteditable"]["res"]["reason"] == "editable"

    def test_collapsed_selection_recovers_via_js_snapshot_and_swift_fallback(self) -> None:
        out = _run_dom_scenario(
            body=[{"tag": "p", "ref": "p1", "children": ["Polar bears have thick fur underneath their skin."]}],
            steps=[
                # 1. Extract captures JS snapshot -> selection collapses -> highlight succeeds via snapshot!
                {"op": "select", "startNode": ["p1", 0], "startOffset": 17, "endNode": ["p1", 0], "endOffset": 26},
                {"op": "extract", "name": "snap_extract"},
                {"op": "clearSelection"},
                {"op": "highlight", "name": "hl_via_snapshot"},
                # 2. Clear snapshot via mousedown + collapse selection -> highlight succeeds via Swift fallbackDraft!
                {"op": "mousedown", "button": 0},
                {"op": "clearSelection"},
                {
                    "op": "highlight",
                    "name": "hl_via_swift_fallback",
                    "fallback": {
                        "selected_text": "underneath their skin",
                        "context_sentence": "Polar bears have thick fur underneath their skin.",
                        "highlight_start": 27,
                        "highlight_end": 48,
                    },
                },
                # 3. Unmappable fallback on real DOM must NOT save phantom highlight or return ok=True
                {
                    "op": "highlight",
                    "name": "hl_unmappable",
                    "fallback": {
                        "selected_text": "completely absent phrase",
                        "context_sentence": "completely absent phrase",
                        "highlight_start": 0,
                        "highlight_end": 24,
                    },
                },
            ],
        )
        r = out["results"]
        assert r["hl_via_snapshot"]["res"]["ok"] is True
        assert [h["text"] for h in r["hl_via_snapshot"]["cssHighlights"]] == ["thick fur"]
        assert r["hl_via_swift_fallback"]["res"]["ok"] is True
        assert r["hl_via_swift_fallback"]["res"]["count"] == 2
        assert r["hl_unmappable"]["res"]["ok"] is False
        assert r["hl_unmappable"]["res"]["reason"] == "unmappable"
        assert r["hl_unmappable"]["res"]["count"] == 2

    def test_react_dom_replacement_and_style_removal_self_heal(self) -> None:
        out = _run_dom_scenario(
            body=[{"tag": "p", "ref": "p1", "children": ["Polar bears have thick fur."]}],
            steps=[
                {"op": "select", "startNode": ["p1", 0], "startOffset": 17, "endNode": ["p1", 0], "endOffset": 26},
                {"op": "highlight", "name": "hl_initial"},
                # Simulate React re-mounting DOM + stripping <style> right after action
                {"op": "replaceBody", "body": [{"tag": "p", "ref": "p1", "children": ["Polar bears have thick fur."]}]},
                {"op": "removeHighlightStyle"},
                {"op": "advance", "ms": 200},
                {"op": "state", "name": "after_react_remount"},
            ],
        )
        r = out["results"]
        assert r["hl_initial"]["res"]["ok"] is True
        assert r["after_react_remount"]["stylePresent"] is True
        assert r["after_react_remount"]["state"]["rendered_count"] == 1
        assert len(r["after_react_remount"]["cssHighlights"]) == 1
        assert r["after_react_remount"]["cssHighlights"][0]["connected"] is True
        assert r["after_react_remount"]["cssHighlights"][0]["text"] == "thick fur"

    def test_storage_failure_in_memory_fallback_and_offscreen_preservation(self) -> None:
        out = _run_dom_scenario(
            body=[{"tag": "p", "ref": "p1", "children": ["Passage two visible text."]}],
            seed_storage={
                "ielts_wb_hl_v1:read:4217": [
                    {"id": "hl_part1", "text": "Passage one offscreen highlight", "prefix": "", "suffix": ""}
                ]
            },
            steps=[
                {"op": "setStorageThrow", "value": True},
                {"op": "select", "startNode": ["p1", 0], "startOffset": 12, "endNode": ["p1", 0], "endOffset": 24},
                {"op": "highlight", "name": "hl_while_storage_throws"},
                {"op": "state", "name": "state_after_storage_throw"},
            ],
        )
        r = out["results"]
        assert r["hl_while_storage_throws"]["res"]["ok"] is True
        assert r["hl_while_storage_throws"]["res"]["count"] == 2
        assert [h["text"] for h in r["hl_while_storage_throws"]["cssHighlights"]] == ["visible text"]
        assert r["state_after_storage_throw"]["state"]["count"] == 2
        assert r["state_after_storage_throw"]["state"]["rendered_count"] == 1

    def test_repeated_space_delimited_word_disambiguation_fallback_banner_and_legacy(self) -> None:
        """Regression for T9A/T9B/T9C: prefix/suffix boundary spaces must be preserved in
        findBestTextMatchIndex so repeated English words disambiguate via Swift fallback,
        cross-page prepended banners (occ shift), and legacy v1 storage entries without occ."""
        sentence = "The polar bear lives in the Arctic. The brown bear lives in forests."
        # "polar bear" -> bear at [10, 14); "brown bear" -> bear at [46, 50)
        assert sentence[10:14] == "bear"
        assert sentence[46:50] == "bear"

        # T9A: Swift fallback on 2nd "bear" with selection & snapshot cleared
        t9a = _run_dom_scenario(
            body=[{"tag": "p", "ref": "p1", "children": [sentence]}],
            steps=[
                {
                    "op": "highlight",
                    "name": "hl_second_bear_fallback",
                    "fallback": {
                        "selected_text": "bear",
                        "context_sentence": "The brown bear lives in forests.",
                        "highlight_start": 10,
                        "highlight_end": 14,
                    },
                },
            ],
        )
        hl_t9a = t9a["results"]["hl_second_bear_fallback"]
        assert hl_t9a["res"]["ok"] is True
        assert len(hl_t9a["cssHighlights"]) == 1
        assert hl_t9a["cssHighlights"][0]["startOffset"] == 46
        assert hl_t9a["cssHighlights"][0]["endOffset"] == 50

        # T9B: Cross-page restore when prepended <h1> introduces an extra "bear" (shifting occ 1 -> 2)
        t9b = _run_dom_scenario(
            body=[{"tag": "p", "ref": "p1", "children": [sentence]}],
            steps=[
                {"op": "select", "startNode": ["p1", 0], "startOffset": 46, "endNode": ["p1", 0], "endOffset": 50},
                {"op": "highlight", "name": "hl_brown_bear"},
                {
                    "op": "replaceBody",
                    "body": [
                        {"tag": "h1", "ref": "h1", "children": ["Topic: Arctic bear report"]},
                        {"tag": "p", "ref": "p1", "children": [sentence]},
                    ],
                },
                {"op": "state", "name": "after_banner_prepend"},
            ],
        )
        hl_t9b = t9b["results"]["after_banner_prepend"]["cssHighlights"]
        assert len(hl_t9b) == 1
        assert hl_t9b[0]["startOffset"] == 46
        assert hl_t9b[0]["endOffset"] == 50

        # T9C: Legacy v1 localStorage entry without `occ`
        t9c = _run_dom_scenario(
            body=[{"tag": "p", "ref": "p1", "children": [sentence]}],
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
            steps=[
                {"op": "state", "name": "legacy_restore"},
            ],
        )
        hl_t9c = t9c["results"]["legacy_restore"]["cssHighlights"]
        assert len(hl_t9c) == 1
        assert hl_t9c[0]["startOffset"] == 46
        assert hl_t9c[0]["endOffset"] == 50


class TestSwiftWebViewHighlightContract:
    """Verify KoolearnWebView.swift preserves the Swift<->JS contract and Stage 3 invariants."""

    def test_webview_swift_contract_and_invariants(self) -> None:
        src = WEBVIEW_SWIFT.read_text(encoding="utf-8")
        assert "public var onHighlightActionFailed: ((String) -> Void)?" in src
        assert "public func highlightCurrentSelection(fallbackDraft: SelectionClipDraft? = nil)" in src
        assert "public func removeHighlightsInCurrentSelection(fallbackDraft: SelectionClipDraft? = nil)" in src
        assert 'dict["is_fully_highlighted"]' in src
        assert "JSONDecoder()" not in src
