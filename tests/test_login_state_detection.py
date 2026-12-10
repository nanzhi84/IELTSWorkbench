"""Comprehensive unit tests for Koolearn Practice login-state detection.

Covers real execution of `app/Sources/Web/KoolearnCaptureBridge.js` inside a
Node.js virtual browser harness (with DOM, MutationObserver, fetch, XHR,
History pushState, visibilitychange, and WebKit messageHandlers) plus static
lifecycle/privacy/toolbar contracts on `KoolearnWebView.swift` and
`PracticeStudioView.swift`.
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
from pathlib import Path
from typing import Any

import pytest

from test_design_system_lint import strip_swift_comments_and_strings

REPO_ROOT = Path(__file__).resolve().parent.parent
BRIDGE_JS = REPO_ROOT / "app" / "Sources" / "Web" / "KoolearnCaptureBridge.js"
WEBVIEW_SWIFT = REPO_ROOT / "app" / "Sources" / "Web" / "KoolearnWebView.swift"
PRACTICE_VIEW_SWIFT = (
    REPO_ROOT / "app" / "Sources" / "Views" / "Practice" / "PracticeStudioView.swift"
)
REVIEW_VIEW_SWIFT = REPO_ROOT / "app" / "Sources" / "Views" / "Review" / "ReviewView.swift"
LISTENING_REVIEW_SWIFT = (
    REPO_ROOT / "app" / "Sources" / "Views" / "Review" / "ListeningReviewView.swift"
)
READING_REVIEW_SWIFT = (
    REPO_ROOT / "app" / "Sources" / "Views" / "Review" / "ReadingReviewView.swift"
)
QUESTION_GROUP_SECTION_SWIFT = (
    REPO_ROOT / "app" / "Sources" / "Views" / "Review" / "Components" / "QuestionGroupSection.swift"
)
REVIEW_HELPERS_SWIFT = (
    REPO_ROOT / "app" / "Sources" / "Views" / "Review" / "ReviewHelpers.swift"
)
MAIN_WINDOW_SWIFT = REPO_ROOT / "app" / "Sources" / "App" / "MainWindowView.swift"
WORKBENCH_CONTROLLER_SWIFT = (
    REPO_ROOT / "app" / "Sources" / "App" / "WorkbenchController.swift"
)

LOGIN_HARNESS_RUNNER = r"""
const fs = require("fs");
const vm = require("vm");

const config = JSON.parse(fs.readFileSync(0, "utf8"));
const bridgeSource = fs.readFileSync(config.bridgePath, "utf8");

function stripTags(str) {
  return String(str || "").replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim();
}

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
  const parts = String(selectorList)
    .split(",")
    .map((p) => p.trim())
    .filter(Boolean);
  return nodes.filter((node) => parts.some((part) => matchSingleSelector(node, part)));
}

let allNodes = [];

function buildDom(markup) {
  const src = String(markup || "");
  const tokenRegex =
    /<(\/?)(body|div|section|article|header|main|span|p|a|button|ul|li|h1|h2|h3|img)\b([^>]*?)(\/?)>/gi;
  const bodyNode = {
    nodeType: 1,
    tagName: "BODY",
    className: "",
    id: "",
    parentElement: null,
    parentNode: null,
    children: [],
    get childElementCount() {
      return this.children.length;
    },
    attrs: {},
    style: {},
    hidden: false,
    innerHTML: src,
    textContent: stripTags(src),
    getAttribute(name) {
      const k = String(name).toLowerCase();
      return k in this.attrs ? this.attrs[k] : null;
    },
    querySelector(sel) {
      return matchSelector(allNodes, sel)[0] || null;
    },
    querySelectorAll(sel) {
      return matchSelector(allNodes, sel);
    },
  };

  const nodes = [];
  const stack = [{ tagName: "BODY", node: bodyNode, innerStart: 0 }];
  let match;
  while ((match = tokenRegex.exec(src)) !== null) {
    const isClosing = match[1] === "/";
    const tagName = match[2].toUpperCase();
    const attrsRaw = match[3] || "";
    const selfClosing = match[4] === "/" || tagName === "IMG";
    if (tagName === "BODY") continue;

    if (!isClosing) {
      const attrs = {};
      const attrRegex = /([a-zA-Z0-9_-]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'))?/g;
      let am;
      while ((am = attrRegex.exec(attrsRaw)) !== null) {
        const key = am[1].toLowerCase();
        const val = am[2] !== undefined ? am[2] : am[3] !== undefined ? am[3] : "";
        attrs[key] = val;
      }
      const parent = stack[stack.length - 1].node;
      const styleObj = parseStyleMap(attrs["style"] || "");
      const node = {
        nodeType: 1,
        tagName,
        className: attrs["class"] || "",
        id: attrs["id"] || "",
        parentElement: parent,
        parentNode: parent,
        children: [],
        get childElementCount() {
          return this.children.length;
        },
        attrs,
        style: styleObj,
        hidden: "hidden" in attrs && attrs["hidden"] !== "false",
        innerHTML: "",
        textContent: "",
        getAttribute(name) {
          const k = String(name).toLowerCase();
          return k in this.attrs ? this.attrs[k] : null;
        },
        querySelector(sel) {
          return matchSelector(descendantsOf(this), sel)[0] || null;
        },
        querySelectorAll(sel) {
          return matchSelector(descendantsOf(this), sel);
        },
      };
      parent.children.push(node);
      nodes.push(node);
      if (!selfClosing) {
        stack.push({ tagName, node, innerStart: match.index + match[0].length });
      }
    } else {
      for (let i = stack.length - 1; i >= 1; i -= 1) {
        if (stack[i].tagName === tagName) {
          const frame = stack.splice(i, 1)[0];
          const innerHtml = src.slice(frame.innerStart, match.index);
          frame.node.innerHTML = innerHtml;
          frame.node.textContent = stripTags(innerHtml);
          break;
        }
      }
    }
  }
  allNodes = nodes;
  return { bodyNode, nodes };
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

// Virtual clock & timers
let nowMs = 1000;
let nextTimerId = 1;
const activeTimers = new Map();
const timeoutDelays = [];
const intervalDelays = [];

function fakeSetTimeout(fn, delay) {
  const d = Math.max(0, Number(delay) || 0);
  const id = nextTimerId++;
  timeoutDelays.push(d);
  activeTimers.set(id, { id, fn, runAt: nowMs + d, kind: "timeout" });
  return id;
}

function fakeClearTimeout(id) {
  activeTimers.delete(id);
}

function fakeSetInterval(fn, delay) {
  const d = Math.max(1, Number(delay) || 1);
  const id = nextTimerId++;
  intervalDelays.push(d);
  activeTimers.set(id, { id, fn, runAt: nowMs + d, interval: d, kind: "interval" });
  return id;
}

function fakeClearInterval(id) {
  activeTimers.delete(id);
}

async function flushMicrotasks() {
  for (let i = 0; i < 8; i += 1) {
    await Promise.resolve();
  }
}

async function advanceTime(ms) {
  const target = nowMs + ms;
  while (true) {
    let earliest = null;
    for (const t of activeTimers.values()) {
      if (t.runAt <= target) {
        if (!earliest || t.runAt < earliest.runAt || (t.runAt === earliest.runAt && t.id < earliest.id)) {
          earliest = t;
        }
      }
    }
    if (!earliest) break;
    nowMs = earliest.runAt;
    if (earliest.kind === "timeout") {
      activeTimers.delete(earliest.id);
    } else {
      earliest.runAt = nowMs + earliest.interval;
    }
    try {
      earliest.fn();
    } catch (_) {}
    await flushMicrotasks();
  }
  nowMs = target;
  await flushMicrotasks();
}

// Virtual MutationObserver registry
const activeObservers = [];
class FakeMutationObserver {
  constructor(cb) {
    this._cb = cb;
    this._targets = [];
    this.disconnected = false;
    activeObservers.push(this);
  }
  observe(target, options) {
    this.disconnected = false;
    this._targets.push({ target, options: options || {} });
  }
  disconnect() {
    this.disconnected = true;
    this._targets = [];
  }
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
  for (const obs of activeObservers) {
    if (obs.disconnected || obs._targets.length === 0) continue;
    const matching = [];
    for (const rec of records) {
      for (const entry of obs._targets) {
        if (rec.type === "attributes" && !entry.options.attributes) continue;
        if (rec.type === "childList" && !entry.options.childList) continue;
        if (isTargetMatch(entry.target, rec.target, entry.options)) {
          matching.push(rec);
          break;
        }
      }
    }
    if (matching.length > 0) {
      obs._cb(matching, obs);
    }
  }
}

// Location & History
let currentUrl = new URL(config.pageUrl);
const locationObj = {
  get href() { return currentUrl.href; },
  get hostname() { return currentUrl.hostname; },
  get host() { return currentUrl.host; },
  get pathname() { return currentUrl.pathname; },
  get search() { return currentUrl.search; },
  get origin() { return currentUrl.origin; },
  get protocol() { return currentUrl.protocol; },
  reload() {},
};

const historyObj = {
  pushState(_state, _title, nextUrl) {
    currentUrl = new URL(String(nextUrl), currentUrl.href);
  },
  replaceState(_state, _title, nextUrl) {
    currentUrl = new URL(String(nextUrl), currentUrl.href);
  },
};

// Document & Event listeners
const docListeners = new Map();
const winListeners = new Map();
let domState = buildDom(config.html || "");
let visibilityState = config.visibilityState || "visible";
const documentElement = {
  classList: {
    _set: new Set(config.pureMode === false ? [] : ["ielts-wb-pure"]),
    contains(c) { return this._set.has(c); },
    add(c) { this._set.add(c); },
    remove(c) { this._set.delete(c); },
    toggle(c, force) {
      if (force === undefined) {
        if (this._set.has(c)) this._set.delete(c); else this._set.add(c);
      } else if (force) this._set.add(c); else this._set.delete(c);
    },
  },
};

const documentObj = {
  readyState: "complete",
  title: config.title || "新东方在线雅思",
  get URL() { return currentUrl.href; },
  get body() { return domState.bodyNode; },
  documentElement,
  get visibilityState() { return visibilityState; },
  get hidden() { return visibilityState === "hidden"; },
  querySelector(sel) { return matchSelector(allNodes, sel)[0] || null; },
  querySelectorAll(sel) { return matchSelector(allNodes, sel); },
  addEventListener(type, fn) {
    if (!docListeners.has(type)) docListeners.set(type, []);
    docListeners.get(type).push(fn);
  },
  removeEventListener() {},
};

// Mock fetch & XHR
let nextFetchSpec = null;
let fetchCallCount = 0;
let xhrCallCount = 0;

function fakeFetch(input, init) {
  fetchCallCount += 1;
  const spec = nextFetchSpec || { status: 200, body: {}, contentType: "application/json" };
  nextFetchSpec = null;
  const reqUrl = typeof input === "string" ? input : (input && input.url) || "";
  const resolvedUrl = new URL(reqUrl, currentUrl.href).href;
  const textBody = typeof spec.body === "string" ? spec.body : JSON.stringify(spec.body);
  const ct = spec.contentType || "application/json";
  const makeResp = () => ({
    url: resolvedUrl,
    status: spec.status !== undefined ? spec.status : 200,
    headers: {
      get(k) {
        return String(k).toLowerCase() === "content-type" ? ct : null;
      },
    },
    clone() {
      return makeResp();
    },
    async text() {
      return textBody;
    },
    async json() {
      return JSON.parse(textBody);
    },
  });
  return Promise.resolve(makeResp());
}

let nextXhrSpec = null;
class FakeXMLHttpRequest {
  constructor() {
    this._listeners = {};
    this.status = 0;
    this.responseURL = "";
    this.responseText = "";
    this.response = "";
    this.responseType = "";
    this._contentType = "application/json";
  }
  addEventListener(type, fn) {
    if (!this._listeners[type]) this._listeners[type] = [];
    this._listeners[type].push(fn);
  }
  getResponseHeader(name) {
    return String(name).toLowerCase() === "content-type" ? this._contentType : null;
  }
  open(method, url) {
    this._method = method;
    this._url = url;
  }
  send() {
    xhrCallCount += 1;
    const spec = nextXhrSpec || { status: 200, body: {}, contentType: "application/json" };
    nextXhrSpec = null;
    this.responseURL = new URL(String(this._url || ""), currentUrl.href).href;
    this.status = spec.status !== undefined ? spec.status : 200;
    this._contentType = spec.contentType || "application/json";
    this.responseText = typeof spec.body === "string" ? spec.body : JSON.stringify(spec.body);
    this.response = this.responseType === "json" ? JSON.parse(this.responseText) : this.responseText;
    for (const fn of this._listeners["load"] || []) {
      fn.call(this);
    }
  }
}

// WebKit messageHandlers
const loginMessages = [];
const webkitObj = {
  messageHandlers: {
    ieltsWorkbenchLoginState: {
      postMessage(msg) {
        loginMessages.push({
          atMs: nowMs,
          message: JSON.parse(JSON.stringify(msg)),
        });
      },
    },
  },
};

function fakeGetComputedStyle(el) {
  const inlineDisp = (el && el.style && el.style.display) || "";
  const inlineVis = (el && el.style && el.style.visibility) || "";
  const cls = (el && el.className) || "";
  const isPurifierCls =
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

const sandbox = {
  URL,
  URLSearchParams,
  console,
  performance: { now: () => nowMs },
  setTimeout: fakeSetTimeout,
  clearTimeout: fakeClearTimeout,
  setInterval: fakeSetInterval,
  clearInterval: fakeClearInterval,
  MutationObserver: FakeMutationObserver,
  location: locationObj,
  history: historyObj,
  document: documentObj,
  fetch: fakeFetch,
  XMLHttpRequest: FakeXMLHttpRequest,
  webkit: webkitObj,
  getComputedStyle: fakeGetComputedStyle,
  addEventListener(type, fn) {
    if (!winListeners.has(type)) winListeners.set(type, []);
    winListeners.get(type).push(fn);
  },
  removeEventListener() {},
};
sandbox.window = sandbox;
sandbox.globalThis = sandbox;
sandbox.self = sandbox;

vm.createContext(sandbox);
vm.runInContext(bridgeSource, sandbox);

(async () => {
  await flushMicrotasks();
  const checkpoints = {};
  const bridge = sandbox.__ieltsWorkbenchBridge;

  function countBodySubtreeObservers() {
    return activeObservers.filter(
      (o) =>
        !o.disconnected &&
        o._targets.some((t) => t.target === domState.bodyNode && Boolean(t.options && t.options.subtree))
    ).length;
  }

  for (const action of config.actions || []) {
    if (action.type === "checkpoint") {
      checkpoints[action.name] = {
        detect: bridge.detectLoginState(),
        messageCount: loginMessages.length,
        lastMessage: loginMessages.length ? loginMessages[loginMessages.length - 1].message : null,
        activeTimers: activeTimers.size,
        cachedNetworkCount: bridge.getCachedResponses().length,
        activeObserverCount: activeObservers.filter((o) => !o.disconnected).length,
        activeObservedTargetCount: activeObservers
          .filter((o) => !o.disconnected)
          .reduce((acc, o) => acc + o._targets.length, 0),
        bodySubtreeObserverCount: countBodySubtreeObservers(),
        domObserverStats: sandbox.__ieltsWorkbenchDomObserver
          ? sandbox.__ieltsWorkbenchDomObserver.getStats()
          : null,
      };
    } else if (action.type === "fetch") {
      nextFetchSpec = {
        status: action.status !== undefined ? action.status : 200,
        body: action.body !== undefined ? action.body : {},
        contentType: action.contentType || "application/json",
      };
      await sandbox.fetch(action.url, action.init || {});
      await flushMicrotasks();
    } else if (action.type === "xhr") {
      nextXhrSpec = {
        status: action.status !== undefined ? action.status : 200,
        body: action.body !== undefined ? action.body : {},
        contentType: action.contentType || "application/json",
      };
      const xhr = new sandbox.XMLHttpRequest();
      if (action.responseType) xhr.responseType = action.responseType;
      xhr.open(action.method || "GET", action.url);
      xhr.send(action.reqBody || null);
      await flushMicrotasks();
    } else if (action.type === "mutateHtml") {
      const prevBody = domState.bodyNode;
      const prevNodes = allNodes.slice();
      domState = buildDom(action.html || "");
      // Keep original body reference for observers bound to body while updating children
      prevBody.children = domState.bodyNode.children;
      for (const ch of prevBody.children) {
        ch.parentElement = prevBody;
        ch.parentNode = prevBody;
      }
      domState.bodyNode = prevBody;
      const addedNodes = action.addedClass
        ? matchSelector(allNodes, `[class*="${action.addedClass}"]`)
        : prevBody.children;
      const removedNodes = action.removedClass
        ? matchSelector(prevNodes, `[class*="${action.removedClass}"]`)
        : [];
      const target = action.targetSelector
        ? (matchSelector(prevNodes, action.targetSelector)[0] || prevBody)
        : prevBody;
      emitMutations([
        {
          type: action.mutationType || "childList",
          target,
          addedNodes,
          removedNodes,
        },
      ]);
      await flushMicrotasks();
    } else if (action.type === "mountDxLogin") {
      const dxNode = {
        nodeType: 1,
        tagName: "DIV",
        className: "dxlogin-root",
        id: "",
        parentElement: domState.bodyNode,
        parentNode: domState.bodyNode,
        children: [],
        get childElementCount() { return this.children.length; },
        attrs: { class: "dxlogin-root" },
        style: {},
        hidden: false,
        innerHTML: "",
        textContent: "登录",
        getAttribute(name) { return name === "class" ? "dxlogin-root" : null; },
      };
      domState.bodyNode.children.push(dxNode);
      allNodes.push(dxNode);
      emitMutations([{ type: "childList", target: domState.bodyNode, addedNodes: [dxNode], removedNodes: [] }]);
      await flushMicrotasks();
    } else if (action.type === "unmountDxLogin") {
      const idx = domState.bodyNode.children.findIndex((n) => n.className === "dxlogin-root");
      let removed = [];
      if (idx !== -1) {
        removed = domState.bodyNode.children.splice(idx, 1);
      }
      allNodes = allNodes.filter((n) => n.className !== "dxlogin-root");
      emitMutations([{ type: "childList", target: domState.bodyNode, addedNodes: [], removedNodes: removed }]);
      await flushMicrotasks();
    } else if (action.type === "pushState") {
      if (action.html !== undefined) {
        const prevBody = domState.bodyNode;
        domState = buildDom(action.html);
        prevBody.children = domState.bodyNode.children;
        for (const ch of prevBody.children) {
          ch.parentElement = prevBody;
          ch.parentNode = prevBody;
        }
        domState.bodyNode = prevBody;
      }
      sandbox.history.pushState({}, "", action.url);
      await flushMicrotasks();
    } else if (action.type === "setVisibility") {
      visibilityState = action.state;
      for (const fn of docListeners.get("visibilitychange") || []) {
        fn();
      }
      await flushMicrotasks();
    } else if (action.type === "armLoginWatch") {
      bridge.armLoginWatch();
      await flushMicrotasks();
    } else if (action.type === "checkLoginState") {
      bridge.checkLoginState(action.reason || "manual");
      await flushMicrotasks();
    } else if (action.type === "advance") {
      await advanceTime(action.ms || 0);
    } else if (action.type === "pagehide") {
      for (const fn of winListeners.get("pagehide") || []) {
        fn();
      }
      await flushMicrotasks();
    }
  }

  console.log(
    JSON.stringify({
      loginMessages,
      checkpoints,
      finalDetect: bridge.detectLoginState(),
      activeTimers: activeTimers.size,
      timeoutDelays,
      intervalDelays,
      fetchCallCount,
      xhrCallCount,
      cachedNetworkCount: bridge.getCachedResponses().length,
      activeObserverCount: activeObservers.filter((o) => !o.disconnected).length,
      bodySubtreeObserverCount: countBodySubtreeObservers(),
    })
  );
})();
"""


def _run_login_harness(
    *,
    page_url: str,
    html: str,
    actions: list[dict[str, Any]] | None = None,
    pure_mode: bool = True,
    visibility_state: str = "visible",
    computed_hidden_selector: str | None = None,
) -> dict[str, Any]:
    node_bin = shutil.which("node")
    assert node_bin is not None, "node is required to execute KoolearnCaptureBridge.js tests"
    payload: dict[str, Any] = {
        "bridgePath": str(BRIDGE_JS),
        "pageUrl": page_url,
        "html": html,
        "actions": actions or [],
        "pureMode": pure_mode,
        "visibilityState": visibility_state,
    }
    if computed_hidden_selector:
        payload["computedHiddenSelector"] = computed_hidden_selector
    res = subprocess.run(
        [node_bin, "-e", LOGIN_HARNESS_RUNNER],
        input=json.dumps(payload, ensure_ascii=False),
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert res.returncode == 0, f"Node harness failed:\nstdout: {res.stdout}\nstderr: {res.stderr}"
    return json.loads(res.stdout)


SSR_PRACTICE_HTML = """
<div class="style_header-wrap__Wdsd5">
  <div class="style_login-box__wP3Bh">
    <div class="style_placeholder__8Yeij"></div>
  </div>
</div>
<div class="style_home-wrapper-right__abc12">
  <div class="style_user-panel__ZBg3n style_user-panel-logout__asTUS">
    <div class="style_user-login__nUThr">
      <button class="ant-btn user-login-btn">立即登录</button>
    </div>
  </div>
</div>
"""

HYDRATED_PRACTICE_LOGGED_IN_HTML = """
<div class="style_header-wrap__Wdsd5">
  <div class="style_login-box__wP3Bh">
    <div class="style_personal-center__k91Az">
      <div class="style_personal-info__p22Bc">
        <a href="/ielts/account/userinfo/">个人中心</a>
        <a>退出登录</a>
      </div>
    </div>
  </div>
</div>
<div class="style_home-wrapper-right__abc12">
  <div class="style_user-panel__ZBg3n style_user-panel-login__Xy901">
    <div class="style_user-header-name__ooNjo"><span>Alice</span></div>
  </div>
</div>
"""

HYDRATED_PRACTICE_LOGGED_OUT_HTML = """
<div class="style_header-wrap__Wdsd5">
  <div class="style_login-box__wP3Bh">
    <button class="ant-btn style_button-ieltsLogin__q77Zx">登录</button>
  </div>
</div>
<div class="style_home-wrapper-right__abc12">
  <div class="style_user-panel__ZBg3n style_user-panel-logout__asTUS">
    <button class="ant-btn user-login-btn">立即登录</button>
  </div>
</div>
"""


class TestBridgeLoginStateDetection:
    def test_ssr_initial_login_button_with_placeholder_hydrates_to_logged_in_without_false_logout(
        self,
    ) -> None:
        """Reproduces the exact reported Next.js SSR bug: `.user-login-btn` exists at t=0ms
        while header `style_placeholder__` is still loading before `/chuguoapi/base/user/getInfo`."""
        outcome = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=SSR_PRACTICE_HTML,
            actions=[
                {"type": "checkpoint", "name": "t0_ssr"},
                {
                    "type": "fetch",
                    "url": "/chuguoapi/base/user/getInfo",
                    "body": {
                        "status": 0,
                        "message": "success",
                        "data": {"userId": 10086, "username": "alice_secret_user"},
                    },
                },
                {"type": "checkpoint", "name": "after_get_info"},
                {
                    "type": "mutateHtml",
                    "html": HYDRATED_PRACTICE_LOGGED_IN_HTML,
                    "addedClass": "style_personal-center__",
                },
                {"type": "advance", "ms": 300},
                {"type": "checkpoint", "name": "after_dom_hydration"},
            ],
        )

        # At t=0ms SSR: placeholder overrides unhydrated .user-login-btn -> loading (null), ZERO false messages!
        t0 = outcome["checkpoints"]["t0_ssr"]
        assert t0["detect"]["logged_in"] is None
        assert t0["detect"]["state"] == "loading"
        assert t0["messageCount"] == 0

        # Immediately on /chuguoapi/base/user/getInfo -> authoritative true, zero PII or cache pollution
        after_api = outcome["checkpoints"]["after_get_info"]
        assert after_api["messageCount"] == 1
        assert after_api["lastMessage"]["logged_in"] is True
        assert after_api["lastMessage"]["confidence"] == "authoritative"
        assert after_api["cachedNetworkCount"] == 0
        serialized_msgs = json.dumps(outcome["loginMessages"])
        assert "10086" not in serialized_msgs
        assert "alice_secret_user" not in serialized_msgs

        # After React DOM hydration -> stays true and deduplicates IPC (still exactly 1 message!)
        after_dom = outcome["checkpoints"]["after_dom_hydration"]
        assert after_dom["detect"]["logged_in"] is True
        assert after_dom["detect"]["confidence"] == "dom_positive"
        assert after_dom["messageCount"] == 1
        assert outcome["activeTimers"] == 0

    def test_headerless_ssr_sidebar_button_hydrates_via_mutation_observer(self) -> None:
        """Even without a header `placeholder__`, initial `.user-login-btn` is tagged as tentative
        `dom_sidebar_logout` (never authoritative), and DOM hydration upgrades to `dom_positive`."""
        outcome = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/read/",
            html='<div class="panel"><button class="user-login-btn">立即登录</button></div>',
            actions=[
                {"type": "checkpoint", "name": "t0_ssr"},
                {
                    "type": "mutateHtml",
                    "html": '<div class="panel"><div class="style_user-header-name__abc">Alice</div></div>',
                    "addedClass": "style_user-header-name__",
                },
                {"type": "advance", "ms": 250},
                {"type": "checkpoint", "name": "hydrated"},
            ],
        )

        t0 = outcome["checkpoints"]["t0_ssr"]
        assert t0["detect"]["logged_in"] is False
        assert t0["detect"]["confidence"] == "dom_sidebar_logout"

        hydrated = outcome["checkpoints"]["hydrated"]
        assert hydrated["detect"]["logged_in"] is True
        assert hydrated["detect"]["confidence"] == "dom_positive"
        assert hydrated["lastMessage"]["logged_in"] is True
        assert hydrated["lastMessage"]["confidence"] == "dom_positive"

    def test_newmock_unauth_userinfo_name_never_false_positives_and_hydrates_when_logged_in(
        self,
    ) -> None:
        """`/ielts/newmock/` renders `UserInfo_name__qBXGM` ('累计考试') even when logged out;
        must NEVER be mistaken for `UserInfo_user-name__`."""
        unauth_newmock_html = """
        <div class="style_header-wrap__Wdsd5">
          <div class="style_login-box__wP3Bh">
            <button class="style_button-ieltsLogin__abc">登录</button>
          </div>
        </div>
        <div class="List_sider__99a">
          <div class="UserInfo_wrapper__PZ1mt">
            <div class="UserInfo_avator__yD07C"></div>
            <a class="UserInfo_login__cRIDV">立即登录</a>
            <p class="UserInfo_name__qBXGM">累计考试</p>
          </div>
        </div>
        """
        auth_newmock_html = """
        <div class="List_sider__99a">
          <div class="UserInfo_wrapper__PZ1mt">
            <div class="UserInfo_avator__yD07C UserInfo_isLogin__k12Ab"></div>
            <div class="UserInfo_user-name__z88Pq">Alice</div>
            <p class="UserInfo_name__qBXGM">累计考试</p>
          </div>
        </div>
        """
        outcome = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/newmock/",
            html=unauth_newmock_html,
            actions=[
                {"type": "checkpoint", "name": "logged_out"},
                {
                    "type": "mutateHtml",
                    "html": auth_newmock_html,
                    "addedClass": "UserInfo_isLogin__",
                },
                {"type": "advance", "ms": 250},
                {"type": "checkpoint", "name": "logged_in"},
            ],
        )

        out = outcome["checkpoints"]["logged_out"]
        assert out["detect"]["logged_in"] is False
        assert out["detect"]["confidence"] == "dom_header_logout"

        inn = outcome["checkpoints"]["logged_in"]
        assert inn["detect"]["logged_in"] is True
        assert inn["detect"]["confidence"] == "dom_positive"

    def test_logged_out_api_7206_and_edge_payloads_have_zero_false_positives(self) -> None:
        outcome = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=SSR_PRACTICE_HTML,
            actions=[
                # 403 Forbidden from i.koolearn.com/logininfo and 601 clock-skew must NOT resolve true or false
                {
                    "type": "fetch",
                    "url": "https://i.koolearn.com/logininfo",
                    "body": {"status": 403, "message": "Forbidden!"},
                },
                {
                    "type": "fetch",
                    "url": "/chuguoapi/base/user/getInfo",
                    "body": {"status": 601, "message": "sign error"},
                },
                {
                    "type": "fetch",
                    "url": "/chuguoapi/base/user/getInfo",
                    "body": {"status": 0, "data": {"userId": 0, "nickName": ""}},
                },
                {"type": "checkpoint", "name": "after_ambiguous"},
                # Standard Koolearn 7206 not-login response -> authoritative false
                {
                    "type": "fetch",
                    "url": "/chuguoapi/base/user/getInfo",
                    "body": {"status": 7206, "message": "user not login"},
                },
                {"type": "checkpoint", "name": "after_7206"},
                # Empty data object on getInfo also stays false (deduplicated)
                {
                    "type": "fetch",
                    "url": "/chuguoapi/base/user/getInfo",
                    "body": {"status": 0, "data": {}},
                },
                {"type": "checkpoint", "name": "after_empty_data"},
            ],
        )

        assert outcome["checkpoints"]["after_ambiguous"]["messageCount"] == 0
        assert outcome["checkpoints"]["after_ambiguous"]["detect"]["logged_in"] is None

        after_7206 = outcome["checkpoints"]["after_7206"]
        assert after_7206["messageCount"] == 1
        assert after_7206["lastMessage"]["logged_in"] is False
        assert after_7206["lastMessage"]["confidence"] == "authoritative"
        assert after_7206["detect"]["logged_in"] is False

        assert outcome["checkpoints"]["after_empty_data"]["messageCount"] == 1

    def test_spa_modal_login_without_reload_via_dxlogin_api_and_dom_only(self) -> None:
        # Case A: Logged out -> .dxlogin-root mounts -> XHR to i.koolearn.com/logininfo succeeds
        outcome_api = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=HYDRATED_PRACTICE_LOGGED_OUT_HTML,
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/base/user/getInfo",
                    "body": {"status": 7206, "message": "user not login"},
                },
                {"type": "checkpoint", "name": "initial_out"},
                {"type": "mountDxLogin"},
                {
                    "type": "xhr",
                    "url": "https://i.koolearn.com/logininfo",
                    "body": {"status": 0, "data": {"userId": 98765, "userName": "koo_tester"}},
                },
                {"type": "unmountDxLogin"},
                {"type": "advance", "ms": 300},
                {"type": "checkpoint", "name": "after_modal_xhr"},
            ],
        )
        assert outcome_api["checkpoints"]["initial_out"]["lastMessage"]["logged_in"] is False
        assert outcome_api["checkpoints"]["after_modal_xhr"]["lastMessage"]["logged_in"] is True
        assert outcome_api["checkpoints"]["after_modal_xhr"]["lastMessage"]["confidence"] == "authoritative"

        # Case B: Logged out (7206 earlier on same route!) -> SPA modal login updates ONLY DOM without reload
        outcome_dom = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=HYDRATED_PRACTICE_LOGGED_OUT_HTML,
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/base/user/getInfo",
                    "body": {"status": 7206, "message": "user not login"},
                },
                {"type": "checkpoint", "name": "initial_out"},
                {"type": "mountDxLogin"},
                {
                    "type": "mutateHtml",
                    "html": HYDRATED_PRACTICE_LOGGED_IN_HTML,
                    "addedClass": "style_personal-center__",
                },
                {"type": "unmountDxLogin"},
                {"type": "advance", "ms": 300},
                {"type": "checkpoint", "name": "after_modal_dom"},
            ],
        )
        assert outcome_dom["checkpoints"]["initial_out"]["lastMessage"]["logged_in"] is False
        after_dom = outcome_dom["checkpoints"]["after_modal_dom"]
        assert after_dom["detect"]["logged_in"] is True
        assert after_dom["detect"]["confidence"] == "dom_positive"
        assert after_dom["lastMessage"]["logged_in"] is True
        assert after_dom["lastMessage"]["confidence"] == "dom_positive"

    def test_logout_transitions_cover_session_expiry_7206_401_logout_url_and_spa_dom(
        self,
    ) -> None:
        # 1. Session expiry mid-page (7206 on capture/API call while stale positive navbar is still in DOM!)
        outcome_7206 = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?test=9901",
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[
                {"type": "checkpoint", "name": "signed_in"},
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9901",
                    "body": {"status": 7206, "message": "user not login"},
                },
                {"type": "checkpoint", "name": "after_expiry"},
            ],
        )
        assert outcome_7206["checkpoints"]["signed_in"]["lastMessage"]["logged_in"] is True
        after_exp = outcome_7206["checkpoints"]["after_expiry"]
        assert after_exp["lastMessage"]["logged_in"] is False
        assert after_exp["lastMessage"]["confidence"] == "authoritative"
        # Stale positive DOM must NOT flip detectLoginState() back to true after newer 7206
        assert after_exp["detect"]["logged_in"] is False
        assert after_exp["detect"]["confidence"] == "authoritative"

        # 2. HTTP 401 or /sso/logout.do
        outcome_401 = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/userInfo/cardInfo",
                    "status": 401,
                    "body": {"message": "unauthorized"},
                },
                {"type": "checkpoint", "name": "after_401"},
            ],
        )
        assert outcome_401["checkpoints"]["after_401"]["lastMessage"]["logged_in"] is False
        assert outcome_401["checkpoints"]["after_401"]["lastMessage"]["confidence"] == "authoritative"

        outcome_logout_ep = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[
                {
                    "type": "fetch",
                    "url": "https://login.koolearn.com/sso/logout.do",
                    "status": 200,
                    "contentType": "text/html",
                    "body": "ok",
                },
                {"type": "checkpoint", "name": "after_logout_ep"},
            ],
        )
        assert outcome_logout_ep["checkpoints"]["after_logout_ep"]["lastMessage"]["logged_in"] is False

        # 3. SPA DOM logout on headerless sidebar (style_user-panel-login__ -> .user-login-btn)
        outcome_spa_logout = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html='<div class="style_user-panel__ZBg3n style_user-panel-login__abc"><div class="style_user-header-name__abc">Alice</div></div>',
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/base/user/getInfo",
                    "body": {"status": 0, "data": {"userId": 10086}},
                },
                {"type": "checkpoint", "name": "logged_in"},
                {
                    "type": "mutateHtml",
                    "html": '<div class="style_user-panel__ZBg3n style_user-panel-logout__abc"><button class="user-login-btn">立即登录</button></div>',
                    "targetSelector": ".style_user-panel__ZBg3n",
                    "addedClass": "user-login-btn",
                },
                {"type": "advance", "ms": 250},
                {"type": "checkpoint", "name": "after_spa_logout"},
            ],
        )
        assert outcome_spa_logout["checkpoints"]["logged_in"]["lastMessage"]["logged_in"] is True
        after_spa = outcome_spa_logout["checkpoints"]["after_spa_logout"]
        assert after_spa["lastMessage"]["logged_in"] is False
        assert after_spa["lastMessage"]["confidence"] == "dom_logout_transition"

    def test_absent_navbar_exam_page_preserves_unknown_without_emitting_false_logout(self) -> None:
        outcome = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[
                {"type": "checkpoint", "name": "catalog_logged_in"},
                {
                    "type": "pushState",
                    "url": "/ielts/listen/answer?id=181",
                    "html": '<main class="exam-room"><h1>Part 1</h1><div>Question 1</div></main>',
                },
                {"type": "advance", "ms": 500},
                {"type": "checkpoint", "name": "exam_page"},
            ],
        )

        assert outcome["checkpoints"]["catalog_logged_in"]["lastMessage"]["logged_in"] is True
        exam = outcome["checkpoints"]["exam_page"]
        assert exam["detect"]["logged_in"] is None
        assert exam["detect"]["state"] == "unknown"
        # Must NOT emit any `logged_in: false` message on absent-navbar pages
        assert exam["messageCount"] == 1
        assert exam["lastMessage"]["logged_in"] is True

    def test_hidden_login_button_while_logged_in_is_ignored_while_purifier_hidden_sidebar_still_works(
        self,
    ) -> None:
        # 1. Both positive marker and .user-login-btn present -> positive wins
        both = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html="""
            <div class="style_personal-center__abc">User</div>
            <button class="user-login-btn">立即登录</button>
            """,
        )
        assert both["finalDetect"]["logged_in"] is True
        assert both["finalDetect"]["confidence"] == "dom_positive"

        # 2. Renamed/absent positive classes + site-hidden .user-login-btn (inline display:none / hidden / aria-hidden / class hide / CSS computed display:none)
        for snippet in [
            '<button class="user-login-btn" style="display: none;">立即登录</button>',
            '<button class="user-login-btn" style="visibility: hidden;">立即登录</button>',
            '<button class="user-login-btn" hidden>立即登录</button>',
            '<button class="user-login-btn" aria-hidden="true">立即登录</button>',
            '<div class="hidden"><button class="user-login-btn">立即登录</button></div>',
        ]:
            res = _run_login_harness(
                page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
                html=snippet,
            )
            assert res["finalDetect"]["logged_in"] is None, f"Failed for hidden snippet: {snippet}"
            assert res["loginMessages"] == []

        # Also CSS-class computed display:none directly on .user-login-btn
        css_hidden = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html='<div class="style_home-wrapper-right__abc"><button class="user-login-btn">立即登录</button></div>',
            computed_hidden_selector=".user-login-btn",
        )
        assert css_hidden["finalDetect"]["logged_in"] is None
        assert css_hidden["loginMessages"] == []

        # 3. Purifier-hidden sidebar container with NON-site-hidden .user-login-btn (truly logged out in Pure Mode)
        purifier_only = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html='<div class="style_home-wrapper-right__abc"><button class="user-login-btn">立即登录</button></div>',
            pure_mode=True,
        )
        assert purifier_only["finalDetect"]["logged_in"] is False
        assert purifier_only["finalDetect"]["confidence"] == "dom_sidebar_logout"

    def test_visibility_guard_zero_idle_timers_and_non_koolearn_isolation(self) -> None:
        # 1. Hidden tab suppresses MutationObserver timers until visible
        hidden_outcome = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=SSR_PRACTICE_HTML,
            visibility_state="hidden",
            actions=[
                {
                    "type": "mutateHtml",
                    "html": HYDRATED_PRACTICE_LOGGED_IN_HTML,
                    "addedClass": "style_personal-center__",
                },
                {"type": "checkpoint", "name": "while_hidden"},
                {"type": "advance", "ms": 2000},
                {"type": "checkpoint", "name": "still_hidden"},
                {"type": "setVisibility", "state": "visible"},
                {"type": "checkpoint", "name": "after_visible"},
                {"type": "pagehide"},
                {"type": "checkpoint", "name": "after_pagehide"},
            ],
        )

        assert hidden_outcome["checkpoints"]["while_hidden"]["activeTimers"] == 0
        assert hidden_outcome["checkpoints"]["still_hidden"]["messageCount"] == 0
        assert hidden_outcome["checkpoints"]["after_visible"]["lastMessage"]["logged_in"] is True
        assert hidden_outcome["checkpoints"]["after_pagehide"]["activeObserverCount"] == 0
        assert hidden_outcome["intervalDelays"] == []
        assert hidden_outcome["fetchCallCount"] == 0
        assert hidden_outcome["xhrCallCount"] == 0

        # 2. Non-Koolearn host never triggers login detection
        non_koolearn = _run_login_harness(
            page_url="https://example.com/ielts/practice/listen/",
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
        )
        assert non_koolearn["finalDetect"]["logged_in"] is None
        assert non_koolearn["finalDetect"]["source"] == "non_koolearn"
        assert non_koolearn["loginMessages"] == []

    def test_spa_pushstate_before_dom_commit_never_emits_false_dom_logout_transition(
        self,
    ) -> None:
        """In Next.js router.push, history.pushState executes BEFORE React commits the next route's DOM.
        Verify route_change is debounced (not synchronous against stale DOM), respects visibilityState,
        and never emits a false `dom_logout_transition` when the next route briefly shows an unhydrated
        headerless `.user-login-btn` before hydrating logged-in."""
        outcome = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[
                {"type": "checkpoint", "name": "initial_logged_in"},
                # pushState runs while previous route's style_personal-center__ is STILL in DOM!
                {"type": "pushState", "url": "/ielts/practice/read/"},
                {"type": "advance", "ms": 20},
                # React now commits the new route's unhydrated headerless sidebar with .user-login-btn
                {
                    "type": "mutateHtml",
                    "html": '<div class="panel"><button class="user-login-btn">立即登录</button></div>',
                    "addedClass": "user-login-btn",
                },
                {"type": "advance", "ms": 220},
                {"type": "checkpoint", "name": "unhydrated_new_route"},
                # Client hydration finishes and swaps sidebar to logged-in user header
                {
                    "type": "mutateHtml",
                    "html": '<div class="panel"><div class="style_user-header-name__abc">Alice</div></div>',
                    "addedClass": "style_user-header-name__",
                },
                {"type": "advance", "ms": 220},
                {"type": "checkpoint", "name": "hydrated_new_route"},
            ],
        )

        assert outcome["checkpoints"]["initial_logged_in"]["lastMessage"]["logged_in"] is True
        unhydrated = outcome["checkpoints"]["unhydrated_new_route"]
        # Must stay tentative `dom_sidebar_logout`, NEVER false `dom_logout_transition`!
        assert unhydrated["detect"]["confidence"] == "dom_sidebar_logout"
        confidences = [entry["message"]["confidence"] for entry in outcome["loginMessages"]]
        assert "dom_logout_transition" not in confidences

        hydrated = outcome["checkpoints"]["hydrated_new_route"]
        assert hydrated["detect"]["logged_in"] is True
        assert hydrated["detect"]["confidence"] == "dom_positive"
        assert hydrated["lastMessage"]["logged_in"] is True
        assert outcome["activeTimers"] == 0

        # Also verify pushState while document is hidden schedules ZERO timers and defers until visible
        hidden_push = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[
                {"type": "setVisibility", "state": "hidden"},
                {"type": "pushState", "url": "/ielts/practice/read/"},
                {"type": "checkpoint", "name": "hidden_after_push"},
                {
                    "type": "mutateHtml",
                    "html": HYDRATED_PRACTICE_LOGGED_OUT_HTML,
                    "addedClass": "style_button-ieltsLogin__",
                },
                {"type": "advance", "ms": 500},
                {"type": "checkpoint", "name": "still_hidden"},
                {"type": "setVisibility", "state": "visible"},
                {"type": "checkpoint", "name": "after_resume"},
            ],
        )
        assert hidden_push["checkpoints"]["hidden_after_push"]["activeTimers"] == 0
        assert hidden_push["checkpoints"]["still_hidden"]["activeTimers"] == 0
        assert hidden_push["checkpoints"]["after_resume"]["lastMessage"]["logged_in"] is False

    def test_settled_cold_load_skips_body_subtree_hydration_observer_and_arms_on_dxlogin(
        self,
    ) -> None:
        """Already-settled cold loads must not attach an unnecessary document.body subtree:true observer,
        while still observing auth containers + body direct-child .dxlogin-root portals and arming on demand."""
        settled_in = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[{"type": "checkpoint", "name": "cold"}],
        )
        assert settled_in["checkpoints"]["cold"]["bodySubtreeObserverCount"] == 0
        assert settled_in["checkpoints"]["cold"]["activeObserverCount"] == 1
        assert settled_in["checkpoints"]["cold"]["activeObservedTargetCount"] >= 2

        settled_out = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=HYDRATED_PRACTICE_LOGGED_OUT_HTML,
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/base/user/getInfo",
                    "body": {"status": 7206, "message": "user not login"},
                },
                {"type": "checkpoint", "name": "cold_out"},
                # Clicking triggerLogin -> armLoginWatch clears stale pre-login 7206 & arms body subtree observer
                {"type": "armLoginWatch"},
                {"type": "checkpoint", "name": "after_arm"},
            ],
        )
        assert settled_out["checkpoints"]["cold_out"]["bodySubtreeObserverCount"] == 0
        after_arm = settled_out["checkpoints"]["after_arm"]
        assert after_arm["bodySubtreeObserverCount"] == 1
        # Stale pre-login 7206 was cleared so DOM confidence is reported cleanly instead of blocking retries
        assert after_arm["detect"]["confidence"] == "dom_header_logout"

        # Unsettled SSR cold load (placeholder__) DOES arm the bounded hydration observer until settled
        unsettled_ssr = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=SSR_PRACTICE_HTML,
            actions=[
                {"type": "checkpoint", "name": "ssr_loading"},
                {
                    "type": "fetch",
                    "url": "/chuguoapi/base/user/getInfo",
                    "body": {"status": 0, "data": {"userId": 10086}},
                },
                {"type": "checkpoint", "name": "after_api_settled"},
            ],
        )
        assert unsettled_ssr["checkpoints"]["ssr_loading"]["bodySubtreeObserverCount"] == 1
        assert unsettled_ssr["checkpoints"]["after_api_settled"]["bodySubtreeObserverCount"] == 0

    def test_spa_pushstate_and_200ok_chuguo_api_7206_sync_login_state_and_disconnect_observers(
        self,
    ) -> None:
        """Stage 3 Item #4:
        1. Unsettled SSR hydration observer hard-disconnects via explicit timer after 12s with zero mutations.
        2. Auth container observers clear old detached targets on SPA pushState (no unbounded target accumulation).
        3. 200-OK chuguoapi {code: 7206} on an ignored endpoint emits authoritative logged_in: false via fetch & XHR.
        4. Confirmed logged-in SPA pushState skips arming body-subtree hydration observer.
        """
        # 1. Explicit timeout hard-disconnects login_hydration with zero mutations
        hydration_timeout = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=SSR_PRACTICE_HTML,
            actions=[
                {"type": "checkpoint", "name": "armed"},
                {"type": "advance", "ms": 12500},
                {"type": "checkpoint", "name": "after_timeout"},
            ],
        )
        assert hydration_timeout["checkpoints"]["armed"]["bodySubtreeObserverCount"] == 1
        assert hydration_timeout["checkpoints"]["after_timeout"]["bodySubtreeObserverCount"] == 0
        assert hydration_timeout["checkpoints"]["after_timeout"]["activeTimers"] == 0

        # 2 & 4. Confirmed logged-in SPA pushState clears old container targets & arms 0 body-subtree observers
        spa_actions: list[dict[str, Any]] = [{"type": "checkpoint", "name": "initial"}]
        for idx, route in enumerate(
            [
                "/ielts/practice/read/",
                "/ielts/practice/write/",
                "/ielts/practice/listen/",
                "/ielts/practice/read/?book=19",
                "/ielts/practice/write/?book=19",
            ],
            start=1,
        ):
            spa_actions.append(
                {
                    "type": "pushState",
                    "url": route,
                    "html": HYDRATED_PRACTICE_LOGGED_IN_HTML,
                }
            )
            spa_actions.append({"type": "checkpoint", "name": f"hop_{idx}"})

        spa_outcome = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=spa_actions,
        )
        initial_targets = spa_outcome["checkpoints"]["initial"]["activeObservedTargetCount"]
        assert spa_outcome["checkpoints"]["initial"]["activeObserverCount"] == 1
        assert initial_targets >= 2
        for idx in range(1, 6):
            cp = spa_outcome["checkpoints"][f"hop_{idx}"]
            assert cp["activeObserverCount"] == 1
            assert cp["bodySubtreeObserverCount"] == 0
            assert cp["activeObservedTargetCount"] == initial_targets

        # 3a. 200-OK chuguoapi {code: 7206} on an ignored path (startexam) via fetch
        ignored_fetch = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[
                {"type": "checkpoint", "name": "before"},
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/startexam",
                    "status": 200,
                    "body": {"code": 7206, "message": "not logged in"},
                },
                {"type": "checkpoint", "name": "after_7206"},
            ],
        )
        assert ignored_fetch["checkpoints"]["before"]["lastMessage"]["logged_in"] is True
        after_fetch = ignored_fetch["checkpoints"]["after_7206"]
        assert after_fetch["lastMessage"]["logged_in"] is False
        assert after_fetch["lastMessage"]["confidence"] == "authoritative"
        # Ignored endpoint must NOT pollute the network capture cache
        assert after_fetch["cachedNetworkCount"] == 0

        # 3b. 200-OK chuguoapi {code: 7206} on an ignored path (startexam) via XHR
        ignored_xhr = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[
                {"type": "checkpoint", "name": "before"},
                {
                    "type": "xhr",
                    "url": "/chuguoapi/ielts/study/startexam",
                    "status": 200,
                    "body": {"code": 7206, "message": "session expired"},
                },
                {"type": "checkpoint", "name": "after_7206_xhr"},
            ],
        )
        after_xhr = ignored_xhr["checkpoints"]["after_7206_xhr"]
        assert after_xhr["lastMessage"]["logged_in"] is False
        assert after_xhr["lastMessage"]["confidence"] == "authoritative"
        assert after_xhr["cachedNetworkCount"] == 0


class TestSwiftLoginStateContracts:
    def test_webview_registers_weak_login_message_handler_and_cookie_observer_with_zero_cookie_reads(
        self,
    ) -> None:
        source = WEBVIEW_SWIFT.read_text(encoding="utf-8")
        code = strip_swift_comments_and_strings(source)

        # 1. Login script message handler registered in ScriptMessageName.allNames
        assert 'static let loginState = "ieltsWorkbenchLoginState"' in source
        assert "case ScriptMessageName.loginState:" in source

        # 2. Weak cookie store observer: weak controller reference + removed in tearDown & dealloc
        assert re.search(r"class\s+WeakCookieStoreObserver\s*:\s*NSObject\s*,\s*WKHTTPCookieStoreObserver", code)
        assert "httpCookieStore.add(" in code
        assert "httpCookieStore.remove(" in code

        # 3. Privacy redline: NEVER read or log actual cookies/tokens
        assert "getAllCookies" not in code
        assert "HTTPCookie" not in source.replace("WKHTTPCookieStore", "")
        assert "document.cookie" not in source

        # 4. Hydration-safe scheduleLoginStateChecks does NOT exit on t=0ms false sidebar button
        assert "KoolearnLoginSignalConfidence" in code
        assert "applyLoginStateSignal" in code
        assert "isKoolearnLogoutURL" in code
        assert "hasResolvedLoginState" in code
        assert "shouldShowLoginButton" in code

        # 5. Post-triggerLogin cookie recheck bypasses prior confirmed-false & keeps retrying until true or final check
        assert "self.scheduleLoginStateChecks(in: wv, awaitingLogin: true)" in source
        assert "if loginAuthConfirmedValue == false {" in source
        assert "if awaitingLogin {" in source
        assert "self.loginAuthConfirmedValue == true" in source
        assert "if awaitingLogin && !isFinalCheck {" in source

    def test_practice_toolbar_removes_primary_capture_cta_and_keeps_persistent_controls_and_overflow_fallback(
        self,
    ) -> None:
        source = PRACTICE_VIEW_SWIFT.read_text(encoding="utf-8")
        toolbar_start = source.index("private struct PracticeToolbarView: View {")
        toolbar_end = source.index("private struct PracticeSelectionClipHost: View {")
        toolbar_source = source[toolbar_start:toolbar_end]
        toolbar_code = strip_swift_comments_and_strings(toolbar_source)

        # Practice uses shared SelectionClipHostOverlay (no duplicated PracticeSelectionOverlayView)
        assert "private struct PracticeSelectionOverlayView" not in source
        assert "SelectionClipHostOverlay(" in source
        assert "DSPageToolbar" in toolbar_code
        assert "DSProgressHairline(" in source
        assert "DSInlineBanner(" in source

        # Keep persistent reload (`↻`) & overflow menu (`⋯`) and flicker-free `登录` gate
        assert ".rotateRight," in toolbar_source
        assert 'debugId: "practice.more"' in toolbar_source
        assert "IntentRevealContainer" not in toolbar_source
        assert ".intentReveal(" not in toolbar_source
        assert "if controller.shouldShowLoginButton {" in toolbar_source
        assert 'DSTextButton("登录", flushRail: .trailing, tooltip: "登录新东方")' in toolbar_source

        # Blue `抓取` DSPrimaryButton is completely removed from PracticeToolbarView
        assert "DSPrimaryButton(" not in toolbar_code
        assert 'isCapturing ? "抓取中" : "抓取"' not in toolbar_source

        # Hidden unobtrusive fallback item lives at the bottom of `buildMoreMenuNodes()`
        menu_start = toolbar_source.index("private func buildMoreMenuNodes() -> [DesktopMenuNode] {")
        menu_source = toolbar_source[menu_start:]
        assert '"重新抓取当前页"' in menu_source
        assert "isDisabled: isCapturing" in menu_source
        assert "onTriggerCapture()" in menu_source

    def test_practice_auto_capture_recovery_bar_dismissal_richness_and_webview_isolation_contracts(
        self,
    ) -> None:
        practice_source = PRACTICE_VIEW_SWIFT.read_text(encoding="utf-8")
        practice_code = strip_swift_comments_and_strings(practice_source)
        webview_source = WEBVIEW_SWIFT.read_text(encoding="utf-8")
        webview_code = strip_swift_comments_and_strings(webview_source)

        # 1. Error-only recovery bar & direct diagnostic snapshot persistence
        assert "private struct PracticeCaptureRecoveryBar: View {" in practice_source
        assert '"重试"' in practice_source
        assert '"保存诊断快照"' in practice_source
        assert "db.saveRawSnapshot(" in practice_code
        assert "controller.onAutoCaptureFailed =" in practice_source
        assert "controller.retryAutoCapture()" in practice_source
        assert "controller.$currentURL" in practice_source
        assert "controller.onExplicitReload =" in practice_source

        # 2. Richness-aware dismissal lock cleared on explicit reload + invisible persisted richness auto-upgrade
        assert "var dismissedRichnessByFingerprint: [String: DraftRichness] = [:]" in practice_source
        assert "dismissedFingerprints" not in practice_source
        assert "clearAllDismissed()" in practice_source
        assert "db.fetchPersistedCaptureRichness(forFingerprint:" in practice_source
        assert "db.captureFingerprintExists(" not in practice_code
        assert "persisted.hasUncachedMedia" in practice_source
        assert "persisted.essayNormalizedText" in practice_source
        assert "matchesExpectedBackfill" not in practice_source
        assert "isBackfillActive" not in practice_source

        # 3. WebView failure event, retry API, per-fingerprint parse task isolation, and late bridge injection
        assert "public struct AutoCaptureFailureEvent: Equatable, Sendable {" in webview_source
        assert "public var onAutoCaptureFailed: ((AutoCaptureFailureEvent) -> Void)?" in webview_source
        assert "public func retryAutoCapture()" in webview_source
        assert "window.__ieltsWorkbenchBridge.retryAutoCapture" in webview_source
        assert '"autoCaptureFailed"' in webview_source
        assert "private var activeAutoCaptureParseTasks: [String: Task<Void, Never>] = [:]" in webview_source
        assert "private var activeAutoCaptureParseTask:" not in webview_source
        assert "Boolean(window.__ieltsWorkbenchBridge && window.__ieltsWorkbenchBridge.__installed)" in webview_source
        assert "ensureCaptureBridgeInstalledIfNeeded(in: webView)" in webview_source

    def test_zero_user_facing_backfill_or_missing_diagram_hint_ui_while_preserving_diagram_rendering(
        self,
    ) -> None:
        review_source = REVIEW_VIEW_SWIFT.read_text(encoding="utf-8")
        practice_source = PRACTICE_VIEW_SWIFT.read_text(encoding="utf-8")
        question_group_source = QUESTION_GROUP_SECTION_SWIFT.read_text(encoding="utf-8")
        listening_source = LISTENING_REVIEW_SWIFT.read_text(encoding="utf-8")
        reading_source = READING_REVIEW_SWIFT.read_text(encoding="utf-8")
        helpers_source = REVIEW_HELPERS_SWIFT.read_text(encoding="utf-8")
        main_window_source = MAIN_WINDOW_SWIFT.read_text(encoding="utf-8")
        controller_source = WORKBENCH_CONTROLLER_SWIFT.read_text(encoding="utf-8")

        # Review, Practice, and QuestionGroupSection must contain ZERO user-facing backfill / missing-diagram hint UI
        for path_label, source in [
            ("ReviewView.swift", review_source),
            ("PracticeStudioView.swift", practice_source),
            ("QuestionGroupSection.swift", question_group_source),
            ("ListeningReviewView.swift", listening_source),
            ("ReadingReviewView.swift", reading_source),
            ("MainWindowView.swift", main_window_source),
            ("WorkbenchController.swift", controller_source),
        ]:
            assert "补抓" not in source, f"{path_label} must not expose user-facing '补抓' UI"
            assert "ReviewBackfillTriggerLabel" not in source, f"{path_label} must remove ReviewBackfillTriggerLabel"
            assert "PracticeBackfillStatusBar" not in source, f"{path_label} must remove PracticeBackfillStatusBar"
            assert "题目配图未缓存" not in source, f"{path_label} must not show missing-diagram hint copy"
            assert "isMissingDiagram" not in source, f"{path_label} must not carry isMissingDiagram plumbing"
            assert "missingDiagramHintView" not in source, f"{path_label} must not keep missingDiagramHintView"

        assert "backfillMenuTrigger" not in review_source
        assert "buildBackfillMenuNodes" not in review_source
        assert "legacyBackfillCount" not in review_source
        assert "onRequestBackfillSource" not in review_source
        assert "onRequestBackfillAllLegacy" not in review_source
        assert "matchesExpectedBackfill" not in practice_source
        assert "isBackfillActive" not in practice_source
        assert "activeBackfillTitle" not in practice_source
        assert "backfillQueue" not in controller_source
        assert "handleRequestBackfillSource" not in controller_source
        assert "handleRequestBackfillAllLegacy" not in controller_source
        assert "isVisualDiagramGroup" not in helpers_source
        assert "isGroupMissingDiagram" not in helpers_source
        assert "hasMissingGroupDiagrams" not in helpers_source

        # Seamless diagram rendering & local cache fallback remain 100% intact
        assert "groupDiagramImagesSection" in question_group_source
        assert "resolveGroupImagePaths" in helpers_source
        assert "cachedRelativePath(forRemoteURL:" in helpers_source
        assert "resolveGroupImagePaths" in listening_source
        assert "resolveGroupImagePaths" in reading_source
