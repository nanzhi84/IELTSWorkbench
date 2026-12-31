"use strict";

const vm = require("vm");

function matchCompound(el, compound) {
  let rest = compound.trim();
  if (!rest || !el || el.nodeType !== 1) return false;
  const tag = rest.match(/^([a-zA-Z0-9]+)/);
  if (tag) {
    if (el.tagName !== tag[1].toUpperCase()) return false;
    rest = rest.slice(tag[0].length);
  }
  while (rest.length > 0) {
    let m;
    if ((m = rest.match(/^#([a-zA-Z0-9_-]+)/))) {
      if (el.id !== m[1]) return false;
    } else if ((m = rest.match(/^\.([a-zA-Z0-9_-]+)/))) {
      if (!(el.className || "").split(/\s+/).includes(m[1])) return false;
    } else if ((m = rest.match(/^\[([a-zA-Z0-9_-]+)\*=["']([^"']*)["']\]/))) {
      if (!String(el.getAttribute(m[1]) || "").includes(m[2])) return false;
    } else if ((m = rest.match(/^\[([a-zA-Z0-9_-]+)\^=["']([^"']*)["']\]/))) {
      if (!String(el.getAttribute(m[1]) || "").startsWith(m[2])) return false;
    } else if ((m = rest.match(/^\[([a-zA-Z0-9_-]+)=["']([^"']*)["']\]/))) {
      if (String(el.getAttribute(m[1]) || "") !== m[2]) return false;
    } else if ((m = rest.match(/^:not\(([^)]+)\)/))) {
      if (matchCompound(el, m[1])) return false;
    } else {
      return false;
    }
    rest = rest.slice(m[0].length);
  }
  return true;
}

function tokenizeComplex(sel) {
  const tokens = [];
  const s = sel.trim();
  let i = 0;
  while (i < s.length) {
    if (/\s/.test(s[i])) {
      while (i < s.length && /\s/.test(s[i])) i += 1;
      if (i < s.length && ">~+".includes(s[i])) {
        tokens.push(s[i++]);
        while (i < s.length && /\s/.test(s[i])) i += 1;
      } else if (tokens.length > 0) {
        tokens.push(" ");
      }
      continue;
    }
    if (">~+".includes(s[i])) {
      tokens.push(s[i++]);
      while (i < s.length && /\s/.test(s[i])) i += 1;
      continue;
    }
    const start = i;
    let br = 0, pa = 0;
    while (i < s.length) {
      const ch = s[i];
      if (ch === "[") br++;
      else if (ch === "]") br = Math.max(0, br - 1);
      else if (ch === "(") pa++;
      else if (ch === ")") pa = Math.max(0, pa - 1);
      else if (br === 0 && pa === 0 && (/\s/.test(ch) || ">~+".includes(ch))) break;
      i++;
    }
    tokens.push(s.slice(start, i));
  }
  return tokens;
}

function matchComplex(el, sel) {
  const tokens = tokenizeComplex(sel);
  if (!tokens.length) return false;
  function matchAt(node, idx) {
    if (!node || !matchCompound(node, tokens[idx])) return false;
    if (idx === 0) return true;
    const comb = tokens[idx - 1];
    if (comb === ">") return matchAt(node.parentElement, idx - 2);
    if (comb === " ") {
      for (let c = node.parentElement; c; c = c.parentElement) {
        if (matchAt(c, idx - 2)) return true;
      }
      return false;
    }
    if (comb === "~") {
      const p = node.parentElement;
      if (!p) return false;
      for (let k = p.children.indexOf(node) - 1; k >= 0; k--) {
        if (matchAt(p.children[k], idx - 2)) return true;
      }
    }
    return false;
  }
  return matchAt(el, tokens.length - 1);
}

function matchesSelectorList(el, list) {
  return String(list).split(",").map((s) => s.trim()).filter(Boolean).some((s) => matchComplex(el, s));
}

function makeEl(
  tagName,
  {
    id = "",
    className = "",
    text = "",
    attrs = {},
    onClick = null,
    counters = null,
    onMatches = null,
    onClosest = null,
    onQuerySelectorAll = null,
  } = {},
  countersArg = null
) {
  const activeCounters = countersArg || counters;
  return {
    nodeType: 1,
    tagName: tagName.toUpperCase(),
    id,
    className,
    _text: text,
    children: [],
    parentElement: null,
    isConnected: true,
    attributes: { ...attrs },
    get childElementCount() { return this.children.length; },
    get textContent() {
      if (this.children.length === 0) return this._text;
      return this._text + this.children.map((c) => c.textContent).join("");
    },
    getAttribute(k) {
      if (k === "class") return this.className;
      if (k === "id") return this.id;
      return k in this.attributes ? this.attributes[k] : null;
    },
    setAttribute(k, v) { this.attributes[k] = String(v); },
    removeAttribute(k) { delete this.attributes[k]; },
    hasAttribute(k) { return k in this.attributes; },
    appendChild(child) { child.parentElement = this; this.children.push(child); return child; },
    click() { if (onClick) onClick(); },
    matches(sel) {
      if (onMatches) onMatches(sel, this);
      return matchesSelectorList(this, sel);
    },
    closest(sel) {
      if (onClosest) onClosest(sel, this);
      if (activeCounters) activeCounters.closest += 1;
      for (let cur = this; cur; cur = cur.parentElement) {
        if (matchesSelectorList(cur, sel)) return cur;
      }
      return null;
    },
    querySelectorAll(sel) {
      if (onQuerySelectorAll) onQuerySelectorAll(sel, this);
      if (activeCounters) {
        activeCounters.totalQsa += 1;
        if (this.tagName === "BODY") activeCounters.bodyQsa += 1;
      }
      const out = [];
      (function walk(node) {
        for (const ch of node.children) {
          if (matchesSelectorList(ch, sel)) out.push(ch);
          walk(ch);
        }
      })(this);
      return out;
    },
    querySelector(sel) {
      const out = [];
      (function walk(node) {
        for (const ch of node.children) {
          if (out.length) return;
          if (matchesSelectorList(ch, sel)) { out.push(ch); return; }
          walk(ch);
        }
      })(this);
      return out[0] || null;
    },
  };
}

function createPurifierHarness({
  pathname = "/",
  href = null,
  hostname = "liuxue.koolearn.com",
  readyState = "interactive",
  visibilityState = "visible",
  withBody = true,
  syncTimers = false,
  trackCounters = true,
  observerSource = "",
  onBodyQuerySelectorAll = null,
} = {}) {
  const counters = trackCounters ? { bodyQsa: 0, totalQsa: 0, closest: 0 } : null;
  const boundMakeEl = (tagName, opts = {}) => makeEl(tagName, opts, counters);
  const body = withBody ? boundMakeEl("body", { onQuerySelectorAll: onBodyQuerySelectorAll }) : null;
  const docEl = {
    classList: {
      _set: new Set(["ielts-wb-pure"]),
      toggle(c, f) { f ? this._set.add(c) : this._set.delete(c); },
      contains(c) { return this._set.has(c); },
    },
  };
  const winListeners = {};
  const docListeners = {};
  let nextTimerId = 1;
  const timers = new Map();
  let subscriberCb = null;
  const loc = { href: href || `https://${hostname}${pathname}`, hostname, pathname };
  const doc = {
    readyState,
    visibilityState,
    documentElement: docEl,
    body,
    querySelectorAll: (s) => (doc.body ? doc.body.querySelectorAll(s) : []),
    querySelector: (s) => (doc.body ? doc.body.querySelector(s) : null),
    addEventListener(ev, fn) { (docListeners[ev] ||= []).push(fn); },
  };
  const sandbox = {
    URL,
    console,
    performance: { now: () => 10 },
    setTimeout(fn, delay) {
      if (syncTimers) { fn(); return 1; }
      const id = nextTimerId++;
      timers.set(id, { fn, delay });
      return id;
    },
    clearTimeout(id) { if (!syncTimers) timers.delete(id); },
    location: loc,
    document: doc,
    __ieltsWorkbenchDomObserver: {
      subscribeBodySubtree(_id, cb) { subscriberCb = cb; },
      unsubscribeBodySubtree() { subscriberCb = null; },
    },
    addEventListener(ev, fn) { (winListeners[ev] ||= []).push(fn); },
  };
  sandbox.window = sandbox;
  sandbox.globalThis = sandbox;
  vm.createContext(sandbox);

  return {
    makeEl: boundMakeEl,
    body,
    docEl,
    doc,
    loc,
    counters,
    sandbox,
    run(source = observerSource) { vm.runInContext(source, sandbox); },
    fireWin(ev) { for (const fn of winListeners[ev] || []) fn(); },
    fireDoc(ev) { for (const fn of docListeners[ev] || []) fn(); },
    flushTimers() {
      const pending = Array.from(timers.entries());
      timers.clear();
      for (const [, t] of pending) t.fn();
    },
    mutate(addedNodes) { if (subscriberCb) subscriberCb([{ addedNodes }]); },
  };
}

module.exports = {
  matchCompound,
  tokenizeComplex,
  matchComplex,
  matchesSelectorList,
  makeEl,
  createPurifierHarness,
};
