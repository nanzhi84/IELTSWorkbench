"use strict";

const vm = require("vm");

class FakeElement {
  constructor(tagName, attrs = {}, parentElement = null, counters = null) {
    this.nodeType = 1;
    this.tagName = tagName;
    this.id = attrs.id || "";
    this.className = attrs.class || "";
    this.style = attrs.style || {};
    this.children = [];
    this.isConnected = true;
    this.parentElement = parentElement;
    this._attrs = attrs;
    this._counts = counters;
    this.currentTime = 0;
    this.duration = 240;
    this.playbackRate = 1.0;
    this.paused = true;
    this.src = attrs.src || "";
    this.currentSrc = attrs.currentSrc !== undefined ? attrs.currentSrc : (attrs.src || "");
  }

  getAttribute(k) {
    if (this._counts && typeof this._counts.getAttribute === "number") {
      this._counts.getAttribute += 1;
    }
    return Object.prototype.hasOwnProperty.call(this._attrs, k) ? this._attrs[k] : null;
  }
}

function createActivityBridgeHarness({
  bridgeSrc = null,
  href = "https://liuxue.koolearn.com/ielts/read/answer/?id=4220",
  isSubframe = false,
  title = "",
  startMs = 1796700000000,
  realTimers = false,
  dxNodes = [],
  withMutationObserver = false,
  fetch: fetchOverride = null,
  XMLHttpRequest: xhrOverride = null,
  messageHandlers = null,
  contextGlobals = null,
  beforeRun = null,
  counts = null,
} = {}) {
  let nowMs = startMs;
  class FakeDate extends Date {
    constructor(...args) {
      super(...(args.length === 0 ? [nowMs] : args));
    }
    static now() {
      return nowMs;
    }
  }

  class HarnessElement extends FakeElement {
    constructor(tagName, attrs = {}, parentElement = null) {
      super(tagName, attrs, parentElement, counts);
    }
  }

  const winListeners = new Map();
  const docListeners = new Map();
  const activityPosts = [];
  const dxloginQsaCalls = [];
  const observerInstances = [];

  const htmlEl = new HarnessElement("HTML", {});
  const bodyEl = new HarnessElement("BODY", {}, htmlEl);
  let activeDxNodes = typeof dxNodes === "function" ? dxNodes(bodyEl, HarnessElement) : dxNodes.slice();

  const dispatchWin = (evt) => {
    for (const fn of winListeners.get(evt.type) || []) {
      fn(evt);
    }
  };
  const dispatchDoc = (evt) => {
    for (const fn of docListeners.get(evt.type) || []) {
      fn(evt);
    }
  };

  const doc = {
    URL: href,
    readyState: "complete",
    title,
    body: bodyEl,
    documentElement: htmlEl,
    querySelectorAll(sel) {
      if (counts && typeof counts.qsa === "number") {
        counts.qsa += 1;
      }
      if (String(sel || "").includes("dxlogin")) {
        dxloginQsaCalls.push(sel);
        return activeDxNodes.slice();
      }
      return [];
    },
    querySelector: () => null,
    addEventListener(type, fn) {
      (docListeners.get(type) || docListeners.set(type, []).get(type)).push(fn);
    },
    removeEventListener() {},
    dispatchEvent: dispatchDoc,
  };

  class MockMutationObserver {
    constructor(cb) {
      this.cb = cb;
      this.targets = [];
      observerInstances.push(this);
    }
    observe(target, opts) {
      this.targets.push({ target, opts });
    }
    disconnect() {
      this.targets = [];
    }
  }

  const defaultFetch = async () => ({
    url: href,
    status: 200,
    headers: { get: () => "application/json" },
    clone: () => ({ text: async () => "{}" }),
  });

  let XHRImpl = xhrOverride;
  if (!XHRImpl) {
    XHRImpl = function XHR() {};
    XHRImpl.prototype.open = function () {};
    XHRImpl.prototype.send = function () {};
  }

  const mergedHandlers = {
    ieltsWorkbenchPracticeActivity: { postMessage: (m) => activityPosts.push(m) },
    ...(messageHandlers || {}),
  };

  const win = {
    location: { href },
    fetch: fetchOverride || defaultFetch,
    XMLHttpRequest: XHRImpl,
    history: { pushState() {}, replaceState() {} },
    webkit: { messageHandlers: mergedHandlers },
    addEventListener(type, fn) {
      (winListeners.get(type) || winListeners.set(type, []).get(type)).push(fn);
    },
    removeEventListener() {},
    dispatchEvent: dispatchWin,
    getComputedStyle(el) {
      if (counts && typeof counts.computedStyle === "number") {
        counts.computedStyle += 1;
      }
      return {
        display: el?.__computedDisplay || el?.style?.display || "block",
        visibility: el?.style?.visibility || "visible",
        opacity: "1",
      };
    },
    Element: HarnessElement,
    document: doc,
  };
  win.self = win;
  win.top = isSubframe ? {} : win;

  const ctxObj = {
    window: win,
    document: doc,
    Date: FakeDate,
    URL,
    URLSearchParams,
    TextEncoder,
    Element: HarnessElement,
    setTimeout: realTimers ? setTimeout : () => 1,
    clearTimeout: realTimers ? clearTimeout : () => {},
    console,
    ...(contextGlobals || {}),
  };
  if (withMutationObserver) {
    ctxObj.MutationObserver = MockMutationObserver;
    win.MutationObserver = MockMutationObserver;
  }

  const ctx = vm.createContext(ctxObj);
  if (typeof beforeRun === "function") {
    beforeRun(ctx, vm);
  }
  const run = (src = bridgeSrc) => {
    if (src) {
      vm.runInContext(src, ctx);
    }
  };
  if (bridgeSrc) {
    run(bridgeSrc);
  }

  const flushActivity = () => win.__ieltsWorkbenchBridge?.flushPracticeActivity?.();
  const drainEvents = () => {
    flushActivity();
    const out = [];
    for (const m of activityPosts.splice(0)) {
      const decoded = typeof m === "string" ? JSON.parse(m) : m;
      out.push(...(decoded?.events || []));
    }
    return out;
  };
  const resetCounts = () => {
    if (counts) {
      for (const k of Object.keys(counts)) {
        if (typeof counts[k] === "number") {
          counts[k] = 0;
        }
      }
    }
    dxloginQsaCalls.length = 0;
  };

  return {
    win,
    doc,
    ctx,
    htmlEl,
    bodyEl,
    FakeElement: HarnessElement,
    activityPosts,
    dxloginQsaCalls,
    observerInstances,
    counts,
    getNowMs: () => nowMs,
    setNowMs: (ms) => {
      nowMs = ms;
    },
    advanceMs: (deltaMs) => {
      nowMs += deltaMs;
      return nowMs;
    },
    getDxNodes: () => activeDxNodes,
    setDxNodes: (nodes) => {
      activeDxNodes = nodes.slice();
    },
    dispatchWin,
    dispatchDoc,
    flushActivity,
    drainEvents,
    resetCounts,
    run,
  };
}

module.exports = {
  FakeElement,
  createActivityBridgeHarness,
};
