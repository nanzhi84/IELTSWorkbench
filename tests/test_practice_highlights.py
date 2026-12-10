"""Comprehensive DOM-range & CSS Custom Highlight API tests for Practice highlighting."""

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
        const on = force === true ? true : force === false ? false : !this._classes.has(c);
        if (on) this._classes.add(c);
        else this._classes.delete(c);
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
        if (idx > 0) this.style[part.slice(0, idx).trim()] = part.slice(idx + 1).trim();
      }
    }
  }
  getAttribute(name) {
    return Object.prototype.hasOwnProperty.call(this.attributes, name) ? this.attributes[name] : null;
  }
  removeAttribute(name) {
    delete this.attributes[name];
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
  createRange: () => new Range(),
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
const storageMap = new Map();
let throwOnStorageWrite = false;
const localStorageObj = {
  getItem: (k) => (storageMap.has(String(k)) ? storageMap.get(String(k)) : null),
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
    if (!el || el.nodeType !== 1) return { display: "block", visibility: "visible" };
    return {
      display: el.computedStyle.display || el.style.display || (BLOCK_TAGS.has(el.tagName) ? "block" : "inline"),
      visibility: el.computedStyle.visibility || el.style.visibility || "visible",
    };
  },
  addEventListener: (t, fn) => addListener(winListeners, t, fn),
  removeEventListener: (t, fn) => removeListener(winListeners, t, fn),
};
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
  if (ref === "BODY") return bodyElement;
  if (typeof ref === "string" && namedNodes.has(ref)) return namedNodes.get(ref);
  if (Array.isArray(ref)) {
    let cur = ref[0] === "BODY" ? bodyElement : namedNodes.get(ref[0]);
    for (let i = 1; i < ref.length; i += 1) cur = cur.childNodes[ref[i]];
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
  }
}

process.stdout.write(
  JSON.stringify({
    results,
    postedMessages,
    finalCssHighlights: getActiveCssHighlightTexts(),
    storage: Object.fromEntries(storageMap.entries()),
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
